{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE NumericUnderscores #-}

{- |
Module      : Cardano.Node.Client.E2E.OwnedProcess
Description : A subprocess that cannot outlive the process that started it
License     : Apache-2.0

A child started here is the leader of a session of its own (so it and anything it starts form one process group that can be signalled whole) and is
told by the kernel to die the moment its parent does: @prctl(PR_SET_PDEATHSIG, SIGKILL)@, set between the fork and the exec. The parent cannot
be relied on to run its own clean-up: it may be killed by @SIGKILL@, by the out-of-memory killer or by a crash, and a child that merely waits to be
terminated by it is then left running with the init process as its parent.

The signal is tied to the parent /thread/ that created the child, not to the process. The thread that forks is therefore kept for the life of the
child: with the threaded runtime it is an operating-system thread of its own (@forkOS@) that stays blocked until the child is stopped.
-}
module Cardano.Node.Client.E2E.OwnedProcess (
    OwnedProcess,
    ownedPid,
    spawnOwned,
    stopOwned,
) where

import Control.Concurrent (forkIO, forkOS, rtsSupportsBoundThreads, threadDelay)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, takeMVar, tryPutMVar)
import Control.Exception (IOException, catch, try, uninterruptibleMask_)
import Control.Monad (unless, void, when)
import Data.Maybe (isJust)
import Foreign.C.Types (CInt (..), CULong (..))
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
import System.Posix.Signals (nullSignal, sigKILL, sigTERM, signalProcessGroup)
import System.Posix.Types (ProcessID)

foreign import ccall unsafe "prctl"
    c_prctl :: CInt -> CULong -> CULong -> CULong -> CULong -> IO CInt

-- | A running subprocess and the thread that keeps its parent-death signal armed.
data OwnedProcess = OwnedProcess
    { ownedPid :: ProcessID
    , ownedRelease :: MVar ()
    -- ^ filled when the child has been stopped, so the thread that forked it may end
    }

{- | Start @command@ with @args@ in a session of its own, with its standard output and error on the handle, to die when this process does. The
handle is given up to the child.
-}
spawnOwned :: FilePath -> [String] -> Handle -> IO OwnedProcess
spawnOwned command args logH = do
    parent <- getProcessID
    logFd <- handleToFd logH
    started <- newEmptyMVar
    release <- newEmptyMVar
    let fork' = if rtsSupportsBoundThreads then forkOS else forkIO
        launch = do
            -- the child reports a failed exec through this pipe, closed by the exec itself when it succeeds: an empty read is a started command
            (reportR, reportW) <- createPipe
            setFdOption reportW CloseOnExec True
            pid <- forkProcess $ do
                closeFd reportR
                void createSession
                -- PR_SET_PDEATHSIG = 1: the kernel kills this child when the thread that forked it ends
                void (c_prctl 1 (fromIntegral (fromEnum' sigKILL)) 0 0 0)
                -- the parent may have died between the fork and the prctl: then nothing would ever signal this child
                now <- getParentProcessID
                when (now /= parent) (exitImmediately (ExitFailure 1))
                void (dupTo logFd stdOutput)
                void (dupTo logFd stdError)
                closeFd logFd
                failure <- try @IOException (executeFile command True args Nothing)
                case failure of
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
                    putMVar started (Right pid)
                    -- the forking thread stays until the child is stopped: its end is the signal
                    takeMVar release
                else do
                    void (getProcessStatus True False pid)
                    putMVar started (Left problem)
        failed e = void (tryPutMVar started (Left (show (e :: IOException))))
    _ <- fork' (launch `catch` failed)
    outcome <- takeMVar started
    case outcome of
        Right pid -> pure OwnedProcess{ownedPid = pid, ownedRelease = release}
        Left problem -> ioError (userError ("cannot start " <> command <> ": " <> problem))
  where
    fromEnum' signal = fromIntegral signal :: Int

{- | Stop the child and everything in its process group: @SIGTERM@ to the group, up to ten seconds for the leader to be reaped and the group to be
empty, then @SIGKILL@ and up to ten more. Safe to call when the child has already gone. The escalation is uninterruptible (it is bounded), so a
cancellation arriving during a wait is delivered once the group has been dealt with. The wait polls: a blocking @waitpid@ is a safe foreign call and
could not be bounded by a timeout.
-}
stopOwned :: OwnedProcess -> IO ()
stopOwned owned = uninterruptibleMask_ $ do
    let pid = ownedPid owned
        group signal = void (try @IOException (signalProcessGroup signal pid))
        -- the leader is reaped here, once; afterwards the answer is cached by the platform as "no such child"
        leaderGone = do
            status <- try @IOException (getProcessStatus False False pid)
            pure (either (const True) isJust status)
        groupAlive = either (const False) (const True) <$> try @IOException (signalProcessGroup nullSignal pid)
        gone = (&&) <$> leaderGone <*> (not <$> groupAlive)
        settled :: Int -> IO Bool
        settled remaining = do
            done <- gone
            if done
                then pure True
                else
                    if remaining <= 0
                        then pure False
                        else threadDelay 50_000 >> settled (remaining - 1)
    already <- gone
    unless already $ do
        group sigTERM
        byTerm <- settled 200
        unless byTerm $ do
            group sigKILL
            void (settled 200)
    -- the forking thread may end now: its end is the parent-death signal, and the child is gone
    void (tryPutMVar (ownedRelease owned) ())
