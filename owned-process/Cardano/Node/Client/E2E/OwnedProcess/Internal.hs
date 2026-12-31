{-# LANGUAGE CPP #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE TupleSections #-}

{- |
Module      : Cardano.Node.Client.E2E.OwnedProcess.Internal
Description : A subprocess that cannot outlive the process that started it, with the places where its own tests reach into the start
License     : Apache-2.0

This module is private to this package: "Cardano.Node.Client.E2E.OwnedProcess" is what other packages use, and it has everything here except the
'Hooks' and 'spawnOwnedUsing', which only this package's tests need.

A child started here is the leader of a session of its own (so it and anything it starts form one process group that can be signalled whole)
and is made to die when its parent does. The parent cannot be relied on to run its own clean-up: it may be killed by @SIGKILL@, by the
out-of-memory killer or by a crash, and a child that merely waits to be terminated by it is then left running with the init process as its parent.

Two mechanisms, chosen by 'ParentDeath':

* 'ParentDeathSignal': the kernel signals the child the moment its parent dies, @prctl(PR_SET_PDEATHSIG)@ set between the fork and the exec.
  Linux only. The signal is tied to the parent /thread/ that created the child, not to the process, so the thread that forks is kept for the life of
  the child: with the threaded runtime it is an operating-system thread of its own (@forkOS@) that stays blocked until the child is stopped.
* 'ParentWatcher': a small guardian process, started next to the child, that notices its own parent change (the launcher died) and kills the
  child's group. The platform default wherever the kernel signal does not exist, macOS included. Its limit: the
  guardian is started after the child, so a launcher killed in the instants between the two leaves the child running.

A failure of the parent-death setup, like a failure to execute the command, is reported to the caller as an 'IOException' before the command runs.

Between the fork and the command the child runs no Haskell: all it does there is one C function, so the runtime starts no thread in it and no
handler of the launcher's runs in it. The command keeps the signals its launcher ignores or blocks, and gets descriptors 0, 1 and 2 only. A command
given by name is looked for in @PATH@ as the platform's @execvp@ looks.
-}
module Cardano.Node.Client.E2E.OwnedProcess.Internal (
    Hooks (..),
    InChild (..),
    Ending (..),
    OwnedProcess,
    ParentDeath (..),
    defaultParentDeath,
    noHooks,
    ownedPid,
    pollOwned,
    defaultSearchPath,
    searchCandidates,
    spawnOwned,
    spawnOwnedUsing,
    spawnOwnedWith,
    stopOwned,
) where

import Control.Concurrent (forkIO, forkOS, rtsSupportsBoundThreads, threadDelay)
import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newEmptyMVar, newMVar, putMVar, takeMVar, tryPutMVar)
import Control.Exception (BlockedIndefinitelyOnMVar (..), IOException, SomeException, bracket, catch, mask_, onException, try, uninterruptibleMask_)
import Control.Monad (filterM, forM_, forever, unless, void, when)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, writeIORef)
import Data.Int (Int32)
import Data.Maybe (fromMaybe, isJust)
import Foreign.C.Error (Errno (..), errnoToIOError, throwErrnoIfMinus1)
import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca, allocaBytes)
import Foreign.Marshal.Array (withArray0)
import Foreign.Marshal.Utils (fromBool, withMany)
import Foreign.Ptr (Ptr, nullPtr)
import Foreign.Storable (peek, peekByteOff)
import GHC.Foreign qualified as Encoded
import GHC.IO.Encoding (getFileSystemEncoding)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.IO (Handle, hClose, hGetBuf, hGetContents', hPutStr, hSetBinaryMode)
import System.Posix.IO (
    FdOption (CloseOnExec),
    closeFd,
    createPipe,
    fdToHandle,
    handleToFd,
    setFdOption,
 )
import System.Posix.Internals (withFilePath)
import System.Posix.Process (
    createSession,
    exitImmediately,
    forkProcess,
    getParentProcessID,
    getProcessID,
    getProcessStatus,
 )
import System.Posix.Process qualified as Process (ProcessStatus (..))
import System.Posix.Signals (Signal, nullSignal, sigKILL, sigTERM, signalProcess, signalProcessGroup)
import System.Posix.Types (CPid (..), Fd (..), ProcessID)

-- the whole child, from the fork to the exec; @safe@, so that garbage collection does not wait for the fork
foreign import ccall safe "owned_spawn"
    c_spawn ::
        Ptr CString ->
        Ptr CString ->
        Fd ->
        Fd ->
        Fd ->
        Fd ->
        Fd ->
        CInt ->
        CInt ->
        ProcessID ->
        CInt ->
        CInt ->
        Ptr CInt ->
        IO ProcessID

foreign import ccall unsafe "owned_default_path"
    c_defaultPath :: CString -> CSize -> IO ()

-- | The search path the platform's @execvp@ uses when @PATH@ is unset.
defaultSearchPath :: IO String
defaultSearchPath = do
    encoding <- getFileSystemEncoding
    allocaBytes 4096 $ \buffer -> do
        c_defaultPath buffer 4096
        Encoded.peekCString encoding buffer

{- | The files to try for a command, in order, given the platform's default search path and the value of @PATH@. A command with a @/@ is itself; an
empty entry is the working directory; an entry too long to be a directory is passed over, its length counted in the bytes the file system gets.
-}
searchCandidates :: String -> Maybe String -> FilePath -> IO [FilePath]
searchCandidates fallback path command
    | null command || '/' `elem` command = pure [command]
    | otherwise = do
        encoding <- getFileSystemEncoding
        let bytes text = Encoded.withCStringLen encoding text (pure . snd)
        map candidate <$> filterM (fits bytes) (entries (fromMaybe fallback path))
  where
    entries text = case break (== ':') text of
        (entry, []) -> [entry]
        (entry, _ : rest) -> entry : entries rest
#if defined(darwin_HOST_OS)
    fits bytes entry = do
        place <- bytes (if null entry then "." else entry)
        named <- bytes command
        pure (place + named + 2 <= 1024)
    candidate entry = (if null entry then "." else entry) <> "/" <> command
#else
    fits bytes entry = (< 4096) <$> bytes entry
    candidate entry = if null entry then command else entry <> "/" <> command
#endif

-- | The words for a child that gave up at a step, with the system's error where the step has one.
startFailure :: FilePath -> Int32 -> Int32 -> String
startFailure command step number = show $ case step of
    1 -> system "createSession" Nothing
    2 -> system "prctl(PR_SET_PDEATHSIG)" Nothing
    3 -> userError "the kernel parent-death signal is not available on this platform"
    4 -> userError "the launcher ended before the command started"
    5 -> userError "the launcher ended before supervision was established"
    6 -> userError "the launcher closed the start signal before supervision was established"
    7 -> userError "unexpected start signal"
    8 -> system "createProcessGroupFor" Nothing
    9 -> system "dupTo" Nothing
    10 -> system "close_range" Nothing
    11 -> system "fcntl(F_GETFD)" Nothing
    12 -> system "fcntl(F_SETFD)" Nothing
    13 -> system "fcntl(F_DUPFD_CLOEXEC)" Nothing
    14 -> system "poll" Nothing
    15 -> system "read" Nothing
    16 -> system "sigaction" Nothing
    17 -> system "sigprocmask" Nothing
    18 -> system "executeFile" (Just command)
    _ -> userError ("the child gave up at an unknown step " <> show step)
  where
    system what = errnoToIOError what (Errno (fromIntegral number)) Nothing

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
    , ownedEnding :: MVar (Maybe Ending)
    -- ^ filled once the child has been stopped; its lock lets one caller at a time take the child's status or signal it
    }

-- | How a child ended.
data Ending
    = -- | it exited with this code
      Exited Int
    | -- | it was killed by this signal
      Signalled Signal
    | -- | it is gone and its status was not seen
      Unknown
    deriving stock (Eq, Show)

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
    { inChild :: InChild
    -- ^ what the child does while it sets itself up
    , beforeReadinessPipe :: IO ()
    -- ^ run by the launching thread before the guardian's readiness pipe is created; a failure of it stands for a failed allocation
    , beforeGuardian :: IO ()
    -- ^ run by the launching thread before the guardian is forked; a failure of it stands for a failed fork
    , inGuardian :: IO ()
    -- ^ run in the guardian once forked, before it reports itself ready
    , beforeFork :: IO ()
    -- ^ run by the launching thread just before it forks the child
    , afterFork :: ProcessID -> IO ()
    -- ^ run by the launching thread once the child is forked and owned, with its number
    , startClosed :: Fd -> IO ()
    -- ^ run by the launching thread once it has closed its end of the start pipe without writing to it, with the number that end had
    , closeByLoop :: Bool
    -- ^ close the descriptors above 2 one by one, as where no single call closes them all
    }

-- | What a test can ask of the child while it sets itself up: a closed list, because nothing of the caller's runs between the fork and the command.
data InChild
    = -- | nothing
      InChildNothing
    | -- | lead a process group before its session is created, so that the session cannot be created
      InChildLeadsGroup
    | -- | stop itself (@SIGSTOP@) once its session is created and before the parent-death setup, until it is continued
      InChildStops
    deriving stock (Eq, Show)

-- | No hooks.
noHooks :: Hooks
noHooks =
    Hooks
        { inChild = InChildNothing
        , beforeReadinessPipe = pure ()
        , beforeGuardian = pure ()
        , inGuardian = pure ()
        , beforeFork = pure ()
        , afterFork = \_ -> pure ()
        , startClosed = \_ -> pure ()
        , closeByLoop = False
        }

{- | What one launch owns while it is starting: every descriptor it opened and every child it forked, each released at most once. They are released on
every way the start can fail, an exception included, and forgotten only when the start has succeeded.
-}
newtype Ownership = Ownership (IORef [IO ()])

newOwnership :: IO Ownership
newOwnership = Ownership <$> newIORef []

-- | Release everything still owned, most recent first; a failure of a release never hides the failure that caused it.
releaseAll :: Ownership -> IO ()
releaseAll (Ownership stack) = do
    releases <- atomicModifyIORef' stack ([],)
    forM_ releases (void . try @SomeException)

-- | Forget everything owned: the start succeeded, the children now belong to the 'OwnedProcess'.
keepAll :: Ownership -> IO ()
keepAll (Ownership stack) = writeIORef stack []

-- | A descriptor owned until it is closed or handed to a 'Handle'.
data OwnedFd = OwnedFd
    { ownedFd :: Fd
    , closeOwned :: IO ()
    -- ^ close it, once
    , handOver :: IO Handle
    -- ^ turn it into a handle, which closes it from now on
    }

ownFd :: Ownership -> Fd -> IO OwnedFd
ownFd (Ownership stack) fd = do
    open <- newIORef True
    let closeOnce = do
            wasOpen <- atomicModifyIORef' open (False,)
            when wasOpen (closeFd fd)
        convert = do
            handle <- fdToHandle fd
            writeIORef open False
            pure handle
    modifyIORef' stack (closeOnce :)
    pure OwnedFd{ownedFd = fd, closeOwned = closeOnce, handOver = convert}

ownPipe :: Ownership -> IO (OwnedFd, OwnedFd)
ownPipe ownership = do
    (readEnd, writeEnd) <- createPipe
    -- the first end is owned at once, so a failure to record the second cannot leak it
    r <- ownFd ownership readEnd
    w <- ownFd ownership writeEnd
    pure (r, w)

-- | A forked child, killed and reaped if the start fails.
ownChild :: Ownership -> ProcessID -> IO ()
ownChild (Ownership stack) child = do
    live <- newIORef True
    let killAndReapOnce = do
            wasLive <- atomicModifyIORef' live (False,)
            when wasLive $ do
                void (try @IOException (signalProcess sigKILL child))
                void (try @IOException (getProcessStatus True False child))
    modifyIORef' stack (killAndReapOnce :)

{- | Start @command@ with @args@ in a session of its own, with its standard output and error on the handle, to die when this process does by the given
mechanism. The handle is given up to the child.

The command runs only once its supervision is established: with a guardian, the child does its setup and then waits for a start signal that the launcher
sends only after the guardian has reported itself ready; a child that sees its launcher gone or the signal pipe closed ends without running the command. A
failure of the session, of the mechanism, of the guardian (fork or setup) or of the exec is raised here, as is any other failure of the start (descriptor
exhaustion included), with its original message; whatever had been opened or started is released, killed and reaped.
-}
spawnOwnedUsing :: ParentDeath -> Hooks -> FilePath -> [String] -> Handle -> IO OwnedProcess
spawnOwnedUsing strategy hooks command args logH = do
    parent <- getProcessID
    logFd <- handleToFd logH
    started <- newEmptyMVar
    release <- newEmptyMVar
    ending <- newMVar Nothing
    let fork' = if rtsSupportsBoundThreads then forkOS else forkIO
        launch = do
            ownership <- newOwnership
            launchWith ownership `onException` releaseAll ownership
        launchWith ownership = do
            logOwned <- ownFd ownership logFd
            -- the child reports a failed setup or exec through this pipe, closed by the exec itself when it succeeds: an empty read is a started command
            (reportR, reportW) <- ownPipe ownership
            setFdOption (ownedFd reportW) CloseOnExec True
            -- the start signal: the child runs the command only after a byte arrives here
            (goR, goW) <- ownPipe ownership
            candidates <- do
                fallback <- defaultSearchPath
                path <- lookupEnv "PATH"
                searchCandidates fallback path command
            let withStrings strings continue = withMany withFilePath strings (\pointers -> withArray0 nullPtr pointers continue)
                (watch, deathSignal) = case strategy of
                    ParentWatcher -> (True, 0)
                    ParentDeathSignal signal -> (False, signal)
                inChildCode = case inChild hooks of
                    InChildNothing -> 0
                    InChildLeadsGroup -> 1
                    InChildStops -> 2
            beforeFork hooks
            pid <- mask_ $ alloca $ \maskError -> do
                forked <- withStrings (command : args) $ \argv -> withStrings candidates $ \files ->
                    throwErrnoIfMinus1 "forkProcess" $
                        c_spawn
                            argv
                            files
                            (ownedFd logOwned)
                            (ownedFd reportR)
                            (ownedFd reportW)
                            (ownedFd goR)
                            (ownedFd goW)
                            (fromBool watch)
                            (fromIntegral deathSignal)
                            parent
                            inChildCode
                            (fromBool (closeByLoop hooks))
                            maskError
                ownChild ownership forked
                -- raised with the child owned, so that it is cleaned up
                unrestored <- peek maskError
                unless (unrestored == 0) $ ioError (errnoToIOError "pthread_sigmask" (Errno unrestored) Nothing Nothing)
                pure forked
            afterFork hooks pid
            closeOwned logOwned
            closeOwned reportW
            closeOwned goR
            guardian <- case strategy of
                -- the signal is armed by the child itself, which waits for nothing: the pipe is closed, and its number may be anyone's after that
                ParentDeathSignal _ -> do
                    closeOwned goW
                    startClosed hooks (ownedFd goW)
                    pure Nothing
                ParentWatcher -> do
                    started' <- startGuardian ownership parent pid reportR goW
                    -- supervision is established: let the command run
                    void . try @IOException $ do
                        goHandle <- handOver goW
                        hPutStr goHandle "G"
                        hClose goHandle
                    pure (Just started')
            -- a record of two words, or nothing: nothing is a started command
            problem <- bracket (handOver reportR) hClose $ \reportHandle -> do
                hSetBinaryMode reportHandle True
                allocaBytes 9 $ \record -> do
                    count <- hGetBuf reportHandle record 9
                    case count of
                        0 -> pure ""
                        8 -> startFailure command <$> peekByteOff record 0 <*> peekByteOff record 4
                        _ -> pure "the child's report was cut short"
            if null problem
                then do
                    -- the children now belong to the owned process
                    keepAll ownership
                    putMVar started (Right (pid, guardian))
                    -- the forking thread stays until the child is stopped: its end is the signal. A caller that drops its handle leaves this
                    -- thread the only holder of the variable, which the runtime would end with BlockedIndefinitelyOnMVar and so kill the child:
                    -- a dropped handle means the child lives as long as the launcher.
                    takeMVar release `catch` \BlockedIndefinitelyOnMVar -> forever (threadDelay 3_600_000_000)
                else do
                    releaseAll ownership
                    putMVar started (Left problem)
        failed :: SomeException -> IO ()
        failed e = void (tryPutMVar started (Left (show e)))
        -- fork the guardian and wait until it reports itself ready; anything but readiness is raised, and the caller's cleanup releases what is owned
        startGuardian ownership launcher leader reportR goW = do
            beforeReadinessPipe hooks
            (readyR, readyW) <- ownPipe ownership
            beforeGuardian hooks
            guardian <- mask_ $ do
                forked <- forkProcess (guardianMain launcher leader readyR readyW reportR goW)
                ownChild ownership forked
                pure forked
            closeOwned readyW
            readyHandle <- handOver readyR
            answer <- hGetContents' readyHandle
            hClose readyHandle
            unless (answer == "R") (ioError (userError ("the guardian did not become ready: " <> answer)))
            pure guardian
        guardianMain launcher leader readyR readyW reportR goW = do
            closeFd (ownedFd readyR)
            closeFd (ownedFd reportR)
            closeFd (ownedFd goW)
            outcome <- try @IOException (void createSession >> inGuardian hooks)
            let tellLauncher message = do
                    readyHandle <- fdToHandle (ownedFd readyW)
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
        Right (pid, guardian) -> pure OwnedProcess{ownedPid = pid, ownedGuardian = guardian, ownedRelease = release, ownedEnding = ending}
        Left problem -> ioError (userError ("cannot start " <> command <> ": " <> problem))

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

{- | Look whether the child has ended: 'Nothing' while it runs. The look that finds it ended takes its status and finishes the stop in the same
uninterruptible step, so that no later call signals a process group whose number may by then be somebody else's; how it ended is kept and answered
again to later calls. After 'stopOwned' the answer is 'Unknown', unless an earlier look had seen the end. Does not block while the child runs.
-}
pollOwned :: OwnedProcess -> IO (Maybe Ending)
pollOwned owned = uninterruptibleMask_ $
    modifyMVar (ownedEnding owned) $ \case
        Just ending -> pure (Just ending, Just ending)
        Nothing ->
            try @IOException (getProcessStatus False False (ownedPid owned)) >>= \case
                Right Nothing -> pure (Nothing, Nothing)
                status -> do
                    finishStop owned
                    let ending = either (const Unknown) (maybe Unknown endingOf) status
                    pure (Just ending, Just ending)
  where
    endingOf = \case
        Process.Exited ExitSuccess -> Exited 0
        Process.Exited (ExitFailure code) -> Exited code
        Process.Terminated signal _ -> Signalled signal
        Process.Stopped _ -> Unknown

{- | Stop the child and everything in its process group: @SIGTERM@ to the group, up to ten seconds for the leader to be reaped and the group to be
empty, then @SIGKILL@ and up to ten more; then the guardian, if any, is reaped. Safe to call when the child has already gone, and does nothing once
the child has been stopped, by this or by 'pollOwned'. The escalation is uninterruptible (it is bounded), so a cancellation arriving during a wait is
delivered once the group has been dealt with. The wait polls: a blocking @waitpid@ is a safe foreign call and could not be bounded by a timeout.
-}
stopOwned :: OwnedProcess -> IO ()
stopOwned owned = uninterruptibleMask_ $
    modifyMVar_ (ownedEnding owned) $ \case
        Nothing -> finishStop owned >> pure (Just Unknown)
        ended -> pure ended

-- | The stop itself, for the one caller that holds 'ownedEnding' and found the child not yet stopped.
finishStop :: OwnedProcess -> IO ()
finishStop owned = do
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
