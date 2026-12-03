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
    Hooks (..),
    OwnedProcess,
    ParentDeath (..),
    defaultParentDeath,
    noHooks,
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
import System.IO (Handle, hClose, hGetChar, hGetContents', hPutStr, hWaitForInput)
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
import System.Posix.Types (Fd, ProcessID)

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

-- | 'spawnOwnedUsing' with no failures injected.
spawnOwnedWith :: ParentDeath -> FilePath -> [String] -> Handle -> IO OwnedProcess
spawnOwnedWith strategy = spawnOwnedUsing strategy noHooks

{- | Places where a caller can make the start fail, or slow it down, on purpose: a launcher that reports and cleans up every failure of its start must be
shown to, and the start has windows (a slow guardian) in which the launcher itself may be lost.
-}
data Hooks = Hooks
    { inChild :: IO ()
    -- ^ run in the child first, before its session is created
    , beforeGuardian :: IO ()
    -- ^ run by the launching thread before the guardian is forked; a failure of it stands for a failed fork
    , inGuardian :: IO ()
    -- ^ run in the guardian once forked, before it reports itself ready
    }

-- | No hooks.
noHooks :: Hooks
noHooks = Hooks{inChild = pure (), beforeGuardian = pure (), inGuardian = pure ()}

{- | Start @command@ with @args@ in a session of its own, with its standard output and error on the handle, to die when this process does by the given
mechanism. The handle is given up to the child.

The command runs only once its supervision is established: with a guardian, the child does its setup and then waits for a start signal that the launcher
sends only after the guardian has reported itself ready; a child that sees its launcher gone or the signal pipe closed ends without running the command. A
failure of the session, of the mechanism, of the guardian (fork or setup) or of the exec is raised here, and what had been started is killed and reaped.
-}
spawnOwnedUsing :: ParentDeath -> Hooks -> FilePath -> [String] -> Handle -> IO OwnedProcess
spawnOwnedUsing strategy hooks command args logH = do
    parent <- getProcessID
    logFd <- handleToFd logH
    started <- newEmptyMVar
    release <- newEmptyMVar
    let fork' = if rtsSupportsBoundThreads then forkOS else forkIO
        launch = do
            -- the child reports a failed setup or exec through this pipe, closed by the exec itself when it succeeds: an empty read is a started command
            (reportR, reportW) <- createPipe
            setFdOption reportW CloseOnExec True
            -- the start signal: the child runs the command only after a byte arrives here
            (goR, goW) <- createPipe
            pid <- forkProcess $ do
                closeFd reportR
                closeFd goW
                outcome <- try @IOException $ do
                    -- what the caller asked to be done in the child first; a failure of it, of the session or of the parent-death setup is reported like a failed exec
                    inChild hooks
                    void createSession
                    case strategy of
                        ParentDeathSignal signal -> setParentDeathSignal signal
                        ParentWatcher -> pure ()
                    -- the parent may have died between the fork and the setup: then nothing would ever signal this child
                    now <- getParentProcessID
                    when (now /= parent) (ioError (userError "the launcher ended before the command started"))
                    case strategy of
                        ParentWatcher -> waitForStart goR parent
                        ParentDeathSignal _ -> closeFd goR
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
            closeFd goR
            let quietly :: IO () -> IO ()
                quietly = void . try @IOException
                reap target = quietly (void (getProcessStatus True False target))
                killAndReap target = quietly (signalProcess sigKILL target) >> reap target
                abort guardian message = do
                    quietly (closeFd goW)
                    killAndReap pid
                    forM_ guardian killAndReap
                    putMVar started (Left message)
            supervision <- case strategy of
                ParentDeathSignal _ -> quietly (closeFd goW) >> pure (Right Nothing)
                ParentWatcher -> fmap Just <$> startGuardian parent pid reportR goW
            case supervision of
                Left (guardian, message) -> abort guardian message
                Right guardian -> do
                    -- supervision is established: let the command run
                    quietly $ do
                        goHandle <- fdToHandle goW
                        hPutStr goHandle "G"
                        hClose goHandle
                    reportHandle <- fdToHandle reportR
                    problem <- hGetContents' reportHandle
                    hClose reportHandle
                    if null problem
                        then do
                            putMVar started (Right (pid, guardian))
                            -- the forking thread stays until the child is stopped: its end is the signal. A caller that drops its handle leaves this
                            -- thread the only holder of the variable, which the runtime would end with BlockedIndefinitelyOnMVar and so kill the child:
                            -- a dropped handle means the child lives as long as the launcher.
                            takeMVar release `catch` \BlockedIndefinitelyOnMVar -> forever (threadDelay 3_600_000_000)
                        else do
                            reap pid
                            forM_ guardian killAndReap
                            putMVar started (Left problem)
        failed e = void (tryPutMVar started (Left (show (e :: IOException))))
        -- fork the guardian and wait until it reports itself ready: Left carries the guardian if one was forked
        startGuardian launcher leader reportR goW = do
            (readyR, readyW) <- createPipe
            forked <- try @IOException (beforeGuardian hooks >> forkProcess (guardianMain launcher leader readyR readyW reportR goW))
            case forked of
                Left e -> do
                    closeFd readyR
                    closeFd readyW
                    pure (Left (Nothing, "the guardian could not be started: " <> show e))
                Right guardian -> do
                    closeFd readyW
                    readyHandle <- fdToHandle readyR
                    answer <- hGetContents' readyHandle
                    hClose readyHandle
                    pure
                        ( if answer == "R"
                            then Right guardian
                            else Left (Just guardian, "the guardian did not become ready: " <> answer)
                        )
        guardianMain launcher leader readyR readyW reportR goW = do
            closeFd readyR
            closeFd reportR
            closeFd goW
            outcome <- try @IOException (void createSession >> inGuardian hooks)
            let tellLauncher message = do
                    readyHandle <- fdToHandle readyW
                    hPutStr readyHandle message
                    hClose readyHandle
            case outcome of
                Left e -> tellLauncher (show e) >> exitImmediately (ExitFailure 1)
                Right () -> do
                    now <- getParentProcessID
                    if now /= launcher
                        then killTarget leader >> exitImmediately (ExitFailure 1)
                        else tellLauncher "R" >> guardLoop launcher leader
    _ <- fork' (launch `catch` failed)
    outcome <- takeMVar started
    case outcome of
        Right (pid, guardian) -> pure OwnedProcess{ownedPid = pid, ownedGuardian = guardian, ownedRelease = release}
        Left problem -> ioError (userError ("cannot start " <> command <> ": " <> problem))

-- | The child waits for the launcher's start byte, ending without running the command if the launcher is gone or closes the pipe first.
waitForStart :: Fd -> ProcessID -> IO ()
waitForStart goR launcher = do
    goHandle <- fdToHandle goR
    let loop = do
            now <- getParentProcessID
            when (now /= launcher) (ioError (userError "the launcher ended before supervision was established"))
            input <- try @IOException (hWaitForInput goHandle 100)
            case input of
                Left _ -> ioError (userError "the launcher closed the start signal before supervision was established")
                Right False -> loop
                Right True -> do
                    byte <- hGetChar goHandle
                    unless (byte == 'G') (ioError (userError "unexpected start signal"))
    loop
    hClose goHandle

-- | Kill the child, and its group once it has one.
killTarget :: ProcessID -> IO ()
killTarget leader = do
    void (try @IOException (signalProcessGroup sigKILL leader))
    void (try @IOException (signalProcess sigKILL leader))

{- | The guardian's life: every 200 ms check that the launcher is still its parent, killing the child (and its group) when it is not, and end once the
child no longer exists.
-}
guardLoop :: ProcessID -> ProcessID -> IO ()
guardLoop launcher leader = do
    let loop = do
            now <- getParentProcessID
            if now /= launcher
                then killTarget leader
                else do
                    exists <- either (const False) (const True) <$> try @IOException (signalProcess nullSignal leader)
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
