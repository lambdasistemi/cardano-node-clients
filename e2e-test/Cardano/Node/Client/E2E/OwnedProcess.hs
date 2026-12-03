{-# LANGUAGE CPP #-}
{-# LANGUAGE NumericUnderscores #-}

{- |
Module      : Cardano.Node.Client.E2E.OwnedProcess
Description : A subprocess that cannot outlive the process that started it
License     : Apache-2.0

A child started here is the leader of a session of its own (so it and anything it starts form one process group that can be signalled whole)
and is made to die when its parent does. The parent cannot be relied on to run its own clean-up: it may be killed by @SIGKILL@, by the
out-of-memory killer or by a crash, and a child that merely waits to be terminated by it is then left running with the init process as its parent.

Two mechanisms, chosen by 'ParentDeath':

* 'ParentDeathSignal': the kernel signals the child the moment its parent dies, @prctl(PR_SET_PDEATHSIG)@ set between the fork and the exec.
  Linux only. The signal is tied to the parent /thread/ that created the child, not to the process, so the thread that forks is kept for the life of
  the child: with the threaded runtime it is an operating-system thread of its own (@forkOS@) that stays blocked until the child is stopped.
* 'ParentWatcher': a small guardian process, started next to the child, that notices its own parent change (the launcher died) and kills the
  child's group. Portable (no foreign call); the platform default wherever the kernel signal does not exist, macOS included. Its limit: the
  guardian is started after the child, so a launcher killed in the instants between the two leaves the child running.

A failure of the parent-death setup, like a failure to execute the command, is reported to the caller as an 'IOException' before the command runs.
-}
module Cardano.Node.Client.E2E.OwnedProcess (
    OwnedProcess,
    ParentDeath (..),
    defaultParentDeath,
    ownedPid,
    spawnOwned,
    spawnOwnedUsing,
    spawnOwnedWith,
    stopOwned,
) where

import Control.Concurrent (forkIO, forkOS, rtsSupportsBoundThreads, threadDelay)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, takeMVar, tryPutMVar)
import Control.Exception (BlockedIndefinitelyOnMVar (..), IOException, catch, try, uninterruptibleMask_)
import Control.Monad (forM_, forever, unless, void, when)
import Data.Maybe (isJust)
import System.Exit (ExitCode (..))
import System.IO (Handle, hClose, hGetContents', hPutStr)
import System.Posix.IO (
    FdOption (CloseOnExec),
    closeFd,
    createPipe,
    dupTo,
    fdToHandle,
    handleToFd,
    setFdOption,
    stdError,
    stdOutput,
 )
import System.Posix.Process (
    createSession,
    executeFile,
    exitImmediately,
    forkProcess,
    getParentProcessID,
    getProcessID,
    getProcessStatus,
 )
import System.Posix.Signals (nullSignal, sigKILL, sigTERM, signalProcess, signalProcessGroup)
import System.Posix.Types (ProcessID)

#if defined(linux_HOST_OS) && !defined(NODE_CLIENTS_NO_PRCTL)
import Foreign.C.Error (throwErrnoIfMinus1_)
import Foreign.C.Types (CInt (..), CULong (..))

foreign import ccall unsafe "prctl"
    c_prctl :: CInt -> CULong -> CULong -> CULong -> CULong -> IO CInt

-- | @prctl(PR_SET_PDEATHSIG, signal)@: the kernel sends the signal to this process when its parent thread ends. Fails with the system's error.
setParentDeathSignal :: Int -> IO ()
setParentDeathSignal signal =
    throwErrnoIfMinus1_ "prctl(PR_SET_PDEATHSIG)" (c_prctl 1 (fromIntegral signal) 0 0 0)
#else
-- | There is no kernel parent-death signal on this platform: the request fails, so the caller learns it before the command runs.
setParentDeathSignal :: Int -> IO ()
setParentDeathSignal _ =
    ioError (userError "the kernel parent-death signal is not available on this platform")
#endif

-- | How a child is made to die with the process that started it.
data ParentDeath
    = -- | the kernel signals the child (the number of the signal) when its parent dies; Linux only
      ParentDeathSignal Int
    | -- | a guardian process kills the child's group when its own parent changes
      ParentWatcher
    deriving stock (Eq, Show)

-- | The kernel's @SIGKILL@ signal where it exists, the watcher everywhere else.
defaultParentDeath :: ParentDeath
#if defined(linux_HOST_OS) && !defined(NODE_CLIENTS_NO_PRCTL)
defaultParentDeath = ParentDeathSignal 9
#else
defaultParentDeath = ParentWatcher
#endif

-- | A running subprocess, its guardian if it has one, and the thread that keeps its parent-death signal armed.
data OwnedProcess = OwnedProcess
    { ownedPid :: ProcessID
    , ownedGuardian :: Maybe ProcessID
    , ownedRelease :: MVar ()
    -- ^ filled when the child has been stopped, so the thread that forked it may end
    }

-- | 'spawnOwnedWith' the platform's 'defaultParentDeath'.
spawnOwned :: FilePath -> [String] -> Handle -> IO OwnedProcess
spawnOwned = spawnOwnedWith defaultParentDeath

-- | 'spawnOwnedUsing' with nothing to do before the session is created.
spawnOwnedWith :: ParentDeath -> FilePath -> [String] -> Handle -> IO OwnedProcess
spawnOwnedWith strategy = spawnOwnedUsing strategy (pure ())

{- | Start @command@ with @args@ in a session of its own, with its standard output and error on the handle, to die when this process does by the given
mechanism. The handle is given up to the child. A failure of the session, of the mechanism or of the exec is raised here, before the command runs, and the
failed launch is reaped. @beforeSession@ runs in the child first: a place for a caller to make the setup fail on purpose.
-}
spawnOwnedUsing :: ParentDeath -> IO () -> FilePath -> [String] -> Handle -> IO OwnedProcess
spawnOwnedUsing strategy beforeSession command args logH = do
    parent <- getProcessID
    logFd <- handleToFd logH
    started <- newEmptyMVar
    release <- newEmptyMVar
    let fork' = if rtsSupportsBoundThreads then forkOS else forkIO
        launch = do
            -- the child reports a failed setup or exec through this pipe, closed by the exec itself when it succeeds: an empty read is a started command
            (reportR, reportW) <- createPipe
            setFdOption reportW CloseOnExec True
            pid <- forkProcess $ do
                closeFd reportR
                outcome <- try @IOException $ do
                    -- what the caller asked to be done in the child first; a failure of it, of the session or of the parent-death setup is reported like a failed exec
                    beforeSession
                    void createSession
                    case strategy of
                        ParentDeathSignal signal -> setParentDeathSignal signal
                        ParentWatcher -> pure ()
                    -- the parent may have died between the fork and the setup: then nothing would ever signal this child
                    now <- getParentProcessID
                    when (now /= parent) (ioError (userError "the launcher ended before the command started"))
                    void (dupTo logFd stdOutput)
                    void (dupTo logFd stdError)
                    closeFd logFd
                    executeFile command True args Nothing :: IO ()
                case outcome of
                    Left e -> do
                        reportHandle <- fdToHandle reportW
                        hPutStr reportHandle (show e)
                        hClose reportHandle
                    Right () -> pure ()
                exitImmediately (ExitFailure 127)
            closeFd logFd
            closeFd reportW
            reportHandle <- fdToHandle reportR
            problem <- hGetContents' reportHandle
            hClose reportHandle
            if null problem
                then do
                    guardian <- case strategy of
                        ParentWatcher -> Just <$> forkProcess (guard' parent pid)
                        ParentDeathSignal _ -> pure Nothing
                    putMVar started (Right (pid, guardian))
                    -- the forking thread stays until the child is stopped: its end is the signal. A caller that drops its handle leaves this
                    -- thread the only holder of the variable, which the runtime would end with BlockedIndefinitelyOnMVar and so kill the child:
                    -- a dropped handle means the child lives as long as the launcher.
                    takeMVar release `catch` \BlockedIndefinitelyOnMVar -> forever (threadDelay 3_600_000_000)
                else do
                    void (getProcessStatus True False pid)
                    putMVar started (Left problem)
        failed e = void (tryPutMVar started (Left (show (e :: IOException))))
    _ <- fork' (launch `catch` failed)
    outcome <- takeMVar started
    case outcome of
        Right (pid, guardian) -> pure OwnedProcess{ownedPid = pid, ownedGuardian = guardian, ownedRelease = release}
        Left problem -> ioError (userError ("cannot start " <> command <> ": " <> problem))

{- | The guardian: in a session of its own, until the child's group is gone, check every 200 ms that the launcher is still its parent; when the
launcher has gone, kill the group.
-}
guard' :: ProcessID -> ProcessID -> IO ()
guard' launcher leader = do
    void createSession
    let loop = do
            parent <- getParentProcessID
            if parent /= launcher
                then void (try @IOException (signalProcessGroup sigKILL leader))
                else do
                    exists <- either (const False) (const True) <$> try @IOException (signalProcessGroup nullSignal leader)
                    when exists (threadDelay 200_000 >> loop)
    loop
    exitImmediately ExitSuccess

{- | Stop the child and everything in its process group: @SIGTERM@ to the group, up to ten seconds for the leader to be reaped and the group to be
empty, then @SIGKILL@ and up to ten more; then the guardian, if any, is reaped. Safe to call when the child has already gone. The escalation is
uninterruptible (it is bounded), so a cancellation arriving during a wait is delivered once the group has been dealt with. The wait polls: a
blocking @waitpid@ is a safe foreign call and could not be bounded by a timeout.
-}
stopOwned :: OwnedProcess -> IO ()
stopOwned owned = uninterruptibleMask_ $ do
    let pid = ownedPid owned
        group signal = void (try @IOException (signalProcessGroup signal pid))
        -- the leader is reaped here, once; afterwards the platform answers "no such child", which is also gone
        exited target = do
            status <- try @IOException (getProcessStatus False False target)
            pure (either (const True) isJust status)
        groupAlive = either (const False) (const True) <$> try @IOException (signalProcessGroup nullSignal pid)
        gone = (&&) <$> exited pid <*> (not <$> groupAlive)
        settled :: IO Bool -> Int -> IO Bool
        settled condition remaining = do
            done <- condition
            if done
                then pure True
                else
                    if remaining <= 0
                        then pure False
                        else threadDelay 50_000 >> settled condition (remaining - 1)
    already <- gone
    unless already $ do
        group sigTERM
        byTerm <- settled gone 200
        unless byTerm $ do
            group sigKILL
            void (settled gone 200)
    -- the guardian ends by itself once the group is gone; make sure it does, and reap it
    forM_ (ownedGuardian owned) $ \guardian -> do
        ended <- settled (exited guardian) 40
        unless ended $ do
            void (try @IOException (signalProcess sigKILL guardian))
            void (try @IOException (getProcessStatus True False guardian))
    -- the forking thread may end now: its end is the parent-death signal, and the child is gone
    void (tryPutMVar (ownedRelease owned) ())
