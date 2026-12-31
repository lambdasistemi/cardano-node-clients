{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}

{- |
Module      : Cardano.Node.Client.E2E.OwnedCommandSpec
Description : What happens between the fork and the command of an owned command, and what the command is given
License     : Apache-2.0

The start of an owned command forks the launcher and sets the child up
before the command replaces it. That child must run nothing of the
launcher's runtime, the command must get the signals its launcher ignores
and blocks and no descriptor beyond the three standard ones, the launcher
must keep its own signal masks, a command given by name must be found the
way the system finds one, and a start that fails must say at which step
and why.

A child is looked at only while it is held before its command, never for
a length of time: with a guardian, the launching thread waits on a variable
of the example before it forks the guardian, so the start byte cannot be
sent; with the kernel's parent-death signal, the child stops itself. An
example that holds a child ends the start that forked it on every way out.
-}
module Cardano.Node.Client.E2E.OwnedCommandSpec (
    spec,
    reportVariable,
    report,
) where

import Cardano.Node.Client.E2E.OwnedProcess.Internal (
    Ending (..),
    Hooks (..),
    InChild (..),
    OwnedProcess,
    ParentDeath (..),
    defaultParentDeath,
    defaultSearchPath,
    noHooks,
    ownedPid,
    pollOwned,
    searchCandidates,
    spawnOwnedUsing,
    spawnOwnedWith,
    stopOwned,
 )
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (Async, async, poll, wait)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, readMVar, takeMVar, tryPutMVar, tryReadMVar)
import Control.Exception (Exception, IOException, bracket, evaluate, finally, throwIO, try, tryJust)
import Control.Monad (filterM, forM, forM_, forever, guard, unless, void, when, zipWithM_)
import Data.Bits (testBit)
import Data.Char (isDigit)
import Data.Either (isRight)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (intercalate, isInfixOf, sort)
import Data.Maybe (isJust, isNothing)
import GHC.IO.Encoding (getFileSystemEncoding, mkTextEncoding, setFileSystemEncoding)
import Numeric (readHex)
import System.Directory (createDirectory, doesDirectoryExist, doesFileExist, findExecutable, getSymbolicLinkTarget, listDirectory, renameFile)
import System.Environment (getEnv, getEnvironment, getExecutablePath, lookupEnv, setEnv, unsetEnv)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath (takeFileName, (</>))
import System.IO (IOMode (WriteMode), openFile)
import System.IO.Error (isDoesNotExistError)
import System.IO.Temp (withSystemTempDirectory)
import System.Info (os)
import System.Posix.Files (setFileMode)
import System.Posix.IO (FdOption (CloseOnExec), closeFd, dupTo, handleToFd, queryFdOption, setFdOption, stdError, stdOutput)
import System.Posix.Process (getProcessID)
import System.Posix.Resource (Resource (ResourceOpenFiles), ResourceLimit (..), ResourceLimits (..), getResourceLimit, setResourceLimit)
import System.Posix.Signals (Handler (Catch), installHandler, sigCONT, sigKILL, sigSTOP, sigUSR1, signalProcess)
import System.Posix.Types (Fd, FileMode, ProcessID)
import System.Process (CreateProcess (..), ProcessHandle, createProcess, getPid, proc, waitForProcess)
import System.Timeout (timeout)
import Test.Hspec (Spec, describe, expectationFailure, it, pendingWith, shouldBe)

-- | The environment variable that turns this binary into a launcher for one of these examples; its value is the 'Role'.
reportVariable :: String
reportVariable = "NODE_CLIENTS_OWNED_COMMAND_REPORT"

-- | What the binary does as a launcher, and the directory it writes in.
data Role
    = -- | write its own status and the status each mechanism's command sees
      Signals FilePath
    | -- | start a command with each mechanism while its log handle is descriptor 1
      ClosedOutput FilePath
    | -- | start a command whose child stops itself, and wait to be killed
      StoppedStart FilePath
    deriving stock (Read, Show)

-- | The kernel's parent-death signal, named: the default is not it everywhere.
kernelSignal :: ParentDeath
kernelSignal = ParentDeathSignal (fromIntegral sigKILL)

-- | The mechanisms this platform has.
mechanisms :: [(String, ParentDeath)]
mechanisms = [("kernel signal", kernelSignal) | os == "linux"] <> [("guardian", ParentWatcher)]

-- | Be the launcher the value asks for.
report :: String -> IO ()
report value = case read value of
    Signals directory -> do
        readFile "/proc/self/status" >>= writeFile (directory </> "launcher")
        forM_ mechanisms $ \(name, strategy) -> do
            out <- openFile (directory </> name) WriteMode
            run strategy "cat" ["/proc/self/status"] out
    ClosedOutput directory ->
        forM_ mechanisms $ \(name, strategy) -> do
            _ <- try (closeFd stdOutput) :: IO (Either IOException ())
            logH <- openFile (directory </> name) WriteMode
            -- the handle took the free number 1; an inheritable descriptor would hide a close-on-exec left set
            setFdOption stdOutput CloseOnExec True
            getSymbolicLinkTarget "/proc/self/fd/1" >>= writeFile (directory </> name <> ".descriptor-1")
            run strategy "sh" ["-c", "echo to-output; echo to-error >&2"] logH
    StoppedStart directory -> do
        devNull <- openFile "/dev/null" WriteMode
        let record child = do
                writeFile (directory </> "child.part") (show child)
                renameFile (directory </> "child.part") (directory </> "child")
        void (spawnOwnedUsing kernelSignal noHooks{inChild = InChildStops, afterFork = record} "touch" [directory </> "ran"] devNull)
        forever (threadDelay 1_000_000)
  where
    run strategy command args out = do
        owned <- spawnOwnedWith strategy command args out
        void (awaitEnd owned)
        stopOwned owned

spec :: Spec
spec = do
    describe "between the fork and the command" $ do
        it "the default mechanism is the kernel's signal on Linux and the guardian elsewhere" $
            defaultParentDeath `shouldBe` if os == "linux" then ParentDeathSignal 9 else ParentWatcher
        forM_ mechanisms $ \(name, strategy) -> do
            it ("the child has one thread, " <> name) $
                needingProc $
                    withMarker $ \marker ->
                        holding strategy noHooks marker (countThreads strategy) $ \seen _ -> do
                            ran <- appears marker
                            (seen, ran) `shouldBe` ((1, True), True)
            forM_ [("giving up before the child is forked", BeforeTheFork), ("a failure while the held child is looked at", DuringTheLook)] $
                \(lapse, point) ->
                    it (lapse <> " leaves no child behind, " <> name) $
                        needingProc $
                            withMarker $
                                \marker -> givingUp point strategy marker
        it "a signal sent to the child is the child's: the launcher's handler does not run and the command never does" $
            needingProc $
                withMarker $ \marker -> do
                    heard <- newEmptyMVar
                    bracket
                        (installHandler sigUSR1 (Catch (void (tryPutMVar heard ()))) Nothing)
                        (\previous -> installHandler sigUSR1 previous Nothing)
                        $ \_ -> do
                            -- control: the handler does hear a signal sent to the launcher
                            getProcessID >>= signalProcess sigUSR1
                            control <- timeout 5_000_000 (takeMVar heard)
                            let signalled child = do
                                    signalProcess sigUSR1 child
                                    fromChild <- timeout 1_000_000 (takeMVar heard)
                                    ended <- timeout 5_000_000 (waitFor (hasEnded child))
                                    pure (isNothing fromChild, isJust ended)
                            holding ParentWatcher noHooks marker signalled $ \seen owned -> do
                                ending <- timeout 10_000_000 (awaitEnd owned)
                                ran <- doesFileExist marker
                                (isJust control, seen, ending, ran) `shouldBe` (True, (True, True), Just (Signalled sigUSR1), False)
        forM_ [("never runs when its launcher was killed meanwhile", True), ("runs when its launcher is still there (control)", False)] $
            \(outcome, lose) ->
                it ("the command of a stopped child " <> outcome) $
                    needingProc $
                        withSystemTempDirectory "owned-stopped" $ \root -> do
                            let marker = root </> "ran"
                            launcher <- startLauncher [] (StoppedStart root)
                            ran <- flip finally (endLauncher launcher) $ do
                                launcherPid <- getPid launcher >>= maybe (ioError (userError "the launcher is gone")) pure
                                child <- heldChildOf 10_000_000 launcherPid kernelSignal []
                                gone <- newIORef False
                                flip finally (readIORef gone >>= \seen -> unless seen (killIfOurs child)) $ do
                                    when lose $ signalProcess sigKILL launcherPid >> reap launcher
                                    signalProcess sigCONT child
                                    ended <- timeout 10_000_000 (waitFor (hasEnded child))
                                    writeIORef gone (isJust ended)
                                    ran <- if lose then doesFileExist marker else appears marker
                                    pure (isJust ended, ran)
                            ran `shouldBe` (True, not lose)
        it "giving up on an outside launcher leaves neither it nor its stopped child" $
            needingProc $
                withSystemTempDirectory "owned-stopped" $ \root -> do
                    launcher <- startLauncher [] (StoppedStart root)
                    outcome <- try $ flip finally (endLauncher launcher) $ do
                        appears (root </> "child") >>= (`shouldBe` True)
                        throwIO Lapse
                    child <- read <$> readFile (root </> "child")
                    ended <- timeout 10_000_000 (waitFor (hasEnded child))
                    uncollected <- getPid launcher
                    (outcome, isJust ended, uncollected) `shouldBe` (Left Lapse :: Either Lapse (), True, Nothing)
        when (os == "linux") $
            it "writes nothing to a descriptor that took the number of the start pipe it had closed" $
                withSystemTempDirectory "owned-number" $ \root -> do
                    let other = root </> "other"
                    taken <- newIORef Nothing
                    -- what another thread of the launcher may do at that moment: open something, and get that number
                    let takeNumber number = do
                            opened <- openFile other WriteMode >>= handleToFd
                            unless (opened == number) $ dupTo opened number >> closeFd opened
                            writeIORef taken (Just number)
                    devNull <- openFile "/dev/null" WriteMode
                    bracket (spawnOwnedUsing kernelSignal noHooks{startClosed = takeNumber} "true" [] devNull) stopOwned $ \_ -> do
                        number <- readIORef taken >>= maybe (ioError (userError "the number was not taken")) pure
                        stillOpen <- isRight <$> (try (queryFdOption number CloseOnExec) :: IO (Either IOException Bool))
                        written <- readFile other >>= \text -> length text `seq` pure text
                        when stillOpen $ closeFd number
                        (stillOpen, written) `shouldBe` (True, "")
    describe "what an owned command is given" $ do
        it "the signals its launcher ignores, and none of its handlers" $
            signalsSeen "--ignore-signal=USR1" ignored 9
        it "the signals its launcher blocks, and none of its handlers" $
            signalsSeen "--block-signal=USR2" blocked 11
        forM_ mechanisms $ \(name, strategy) ->
            it ("the forking thread has the signal mask after the fork that it had before, " <> name) $
                needingProc $ do
                    devNull <- openFile "/dev/null" WriteMode
                    sampled <- newEmptyMVar
                    let sample = noHooks{beforeFork = currentThread >>= putMVar sampled}
                    bracket (spawnOwnedUsing strategy sample "sleep" ["300"] devNull) stopOwned $ \_ -> do
                        (thread, before) <-
                            timeout 10_000_000 (takeMVar sampled) >>= maybe (ioError (userError "the forking thread was not sampled")) pure
                        -- read while the thread lives: stopping the command ends it
                        after <- readFile ("/proc/self/task/" <> thread <> "/status") >>= evaluate . blocked . signalSets
                        after `shouldBe` before
        forM_ mechanisms $ \(name, strategy) ->
            forM_ [("", False), (", closing them one by one", True)] $ \(how, byLoop) ->
                it ("descriptors 0, 1 and 2 only, whatever its launcher holds open, above 1000 and above its limit, " <> name <> how) $
                    needingProc $
                        withHighDescriptor $ do
                            devNull <- openFile "/dev/null" WriteMode
                            let start = spawnOwnedUsing strategy noHooks{closeByLoop = byLoop} "sleep" ["300"] devNull
                            bracket start stopOwned $ \owned -> do
                                seen <- newIORef []
                                let expected = ["0", "1", "2"]
                                    -- the command may hold files of its own while it loads; one it was handed never goes away
                                    look = do
                                        held <- sort <$> listDirectory ("/proc/" <> show (ownedPid owned) <> "/fd")
                                        writeIORef seen held
                                        pure (held == expected)
                                _ <- timeout 5_000_000 (waitFor look)
                                readIORef seen >>= (`shouldBe` expected)
        it "both its streams on the log when the log handle is descriptor 1" $
            needingProc $
                withSystemTempDirectory "owned-log" $ \root -> do
                    launcher <- startLauncher [] (ClosedOutput root)
                    finished launcher
                    seen <- forM mechanisms $ \(name, _) ->
                        (,) <$> readFile (root </> name <> ".descriptor-1") <*> readFile (root </> name)
                    seen `shouldBe` [(root </> name, "to-output\nto-error\n") | (name, _) <- mechanisms]
    describe "a command given by name" $
        forM_ mechanisms $ \(name, strategy) -> do
            let runs entries = withPath entries $ \marker -> do
                    devNull <- openFile "/dev/null" WriteMode
                    bracket (spawnOwnedWith strategy "owned-tool" [] devNull) stopOwned $ \_ ->
                        appears marker >>= (`shouldBe` True)
                script = "#!/bin/sh\n\"$TOUCH\" \"$MARKER\"\n"
            it ("is the first file of that name in PATH that may be executed, " <> name) $
                runs [Tool 0o644 "exit 1\n", Tool 0o755 script]
            it ("is found past a plain file standing in PATH, " <> name) $
                runs [PlainFile, Tool 0o755 script]
            it ("is run by the shell when it is a script that names no interpreter, " <> name) $
                runs [Tool 0o755 "\"$TOUCH\" \"$MARKER\"\n"]
            it ("is found past an entry of PATH too long in bytes, though not in letters, " <> name) $
                withUtf8Names $
                    withPath [Tool 0o755 script] $ \marker -> do
                        places <- getEnv "PATH"
                        -- 2049 letters and 4097 bytes: no directory can have this name
                        setEnv "PATH" (('/' : replicate 2048 '\233') <> ":" <> places)
                        devNull <- openFile "/dev/null" WriteMode
                        bracket (spawnOwnedWith strategy "owned-tool" [] devNull) stopOwned $ \_ ->
                            appears marker >>= (`shouldBe` True)
            it ("gets its arguments as they were given, run by the shell too, " <> name) $
                forM_ ["#!/bin/sh\n", ""] $ \interpreter ->
                    withPath [Tool 0o755 (interpreter <> "printf '%s|' \"$@\" >\"$MARKER\"\n")] $ \marker -> do
                        devNull <- openFile "/dev/null" WriteMode
                        let arguments = ["one", "", "two words", "-x"]
                        bracket (spawnOwnedWith strategy "owned-tool" arguments devNull) stopOwned $ \_ -> do
                            let written = (== "one||two words|-x|") <$> (readFile marker >>= \text -> length text `seq` pure text)
                            appears marker >>= (`shouldBe` True)
                            timeout 5_000_000 (waitFor written) >>= (`shouldBe` Just ())
            it ("is refused as not permitted when the only file of that name may not be executed, " <> name) $
                withPath [Tool 0o644 script, EmptyDirectory] $ \marker -> do
                    refused strategy noHooks "owned-tool" ["permission denied"]
                    doesFileExist marker >>= (`shouldBe` False)
    describe "the files tried for a command, compared as names: none is run" $ do
        let here = if os == "darwin" then "./tool" else "tool"
        it "are one for each entry of PATH, in order, the working directory for an empty entry" $
            searchCandidates "/fallback" (Just "/a::/b:") "tool" >>= (`shouldBe` ["/a/tool", here, "/b/tool", here])
        it "are those of the platform's default when PATH is unset, and not when it is set and empty" $ do
            searchCandidates "/d:/e" Nothing "tool" >>= (`shouldBe` ["/d/tool", "/e/tool"])
            searchCandidates "/d:/e" (Just "") "tool" >>= (`shouldBe` [here])
        it "start from a default that has /bin and /usr/bin and neither directory of system programs" $ do
            entries <- words . map (\c -> if c == ':' then ' ' else c) <$> defaultSearchPath
            filter (`elem` ["/bin", "/usr/bin", "/sbin", "/usr/sbin"]) (sort entries) `shouldBe` ["/bin", "/usr/bin"]
        it "are the name itself when it has a slash" $
            searchCandidates "/d" (Just "/a") "./x/tool" >>= (`shouldBe` ["./x/tool"])
    describe "a start that fails says at which step and why" $ do
        it "the session" $
            refused kernelSignal noHooks{inChild = InChildLeadsGroup} "true" ["createSession", "permission denied"]
        it "the parent-death setup" $
            refused (ParentDeathSignal 1000) noHooks "true" $
                if defaultParentDeath == ParentWatcher then ["not available on this platform"] else ["prctl(PR_SET_PDEATHSIG)", "invalid argument"]
        forM_ mechanisms $ \(name, strategy) ->
            it ("the command, " <> name) $
                refused strategy noHooks "no-such-command-anywhere" ["executeFile", "does not exist"]

-- | The start must fail, naming the command and containing each of the texts.
refused :: ParentDeath -> Hooks -> String -> [String] -> IO ()
refused strategy hooks command texts = do
    devNull <- openFile "/dev/null" WriteMode
    outcome <- try (spawnOwnedUsing strategy hooks command [] devNull)
    case outcome :: Either IOException OwnedProcess of
        Right owned -> stopOwned owned >> expectationFailure "the command was started"
        Left problem ->
            filter (not . (`isInfixOf` show problem)) (("cannot start " <> command) : texts) `shouldBe` []

{- | A launcher that ignores or blocks one signal, by number bit, starts a command with each mechanism: the command ignores and blocks what the launcher
does, the signal asked for among them, and catches nothing.
-}
signalsSeen :: String -> (SignalSets -> Integer) -> Int -> IO ()
signalsSeen option chosen bit = needingProc $
    withSystemTempDirectory "owned-signals" $ \root -> do
        launcher <- startLauncher ["env", option] (Signals root)
        finished launcher
        own <- signalSets <$> readFile (root </> "launcher")
        testBit (chosen own) bit `shouldBe` True
        seen <- forM mechanisms $ \(name, _) -> signalSets <$> readFile (root </> name)
        [(ignored s, blocked s, caught s) | s <- seen] `shouldBe` replicate (length mechanisms) (ignored own, blocked own, 0)

-- | Start this binary as a launcher in the given role, through the wrapping command if one is given.
startLauncher :: [String] -> Role -> IO ProcessHandle
startLauncher wrapper role = do
    exe <- getExecutablePath
    environment <- getEnvironment
    let (program, args) = case wrapper of
            [] -> (exe, [])
            first : rest -> (first, rest <> [exe])
    (_, _, _, launcher) <-
        createProcess
            (proc program args)
                { env = Just ((reportVariable, show role) : filter ((/= reportVariable) . fst) environment)
                }
    pure launcher

-- | Wait a minute at most for the launcher to end by itself, successfully.
finished :: ProcessHandle -> IO ()
finished launcher = do
    ended <- timeout 60_000_000 (waitForProcess launcher)
    case ended of
        Just code -> code `shouldBe` ExitSuccess
        Nothing -> do
            getPid launcher >>= mapM_ (signalProcess sigKILL)
            reap launcher
            expectationFailure "the launcher did not end"

-- | Collect a launcher that was killed, ten seconds at most.
reap :: ProcessHandle -> IO ()
reap launcher =
    timeout 10_000_000 (waitForProcess launcher) >>= maybe (expectationFailure "the launcher did not end when killed") (const (pure ()))

{- | End a launcher and any child it has, if it is still there: stopped first and seen stopped, every thread of it, so that no fork is under way while
its children are listed. A child left stopped would stay so for good. The launcher is killed and collected whatever the listing does.
-}
endLauncher :: ProcessHandle -> IO ()
endLauncher launcher =
    getPid launcher >>= mapM_ end
  where
    end pid = flip finally (signalProcess sigKILL pid >> reap launcher) $ do
        signalProcess sigSTOP pid
        stopped <- timeout 10_000_000 (waitFor (allStopped pid))
        when (isNothing stopped) $ expectationFailure "the launcher did not stop"
        childrenOf pid >>= mapM_ killIfOurs
    allStopped pid = do
        threads <- listDirectory ("/proc/" <> show pid <> "/task")
        states <- mapM (statFields . read) threads
        pure (all (maybe True ((`elem` [["T"], ["Z"]]) . take 1)) states)

-- | What an example learns of a start it holds a child of.
data Trace = Trace
    { cleaningUp :: MVar ()
    -- ^ filled when the clean-up of the start begins
    , forkedAs :: MVar ProcessID
    -- ^ the child's number, from the fork
    , cameToAnEnd :: MVar ()
    -- ^ filled when the start has returned and what it returned is stopped
    }

newTrace :: IO Trace
newTrace = Trace <$> newEmptyMVar <*> newEmptyMVar <*> newEmptyMVar

{- | Start @touch marker@ with its child held before the command, run the first action on the held child, let the child go and run the second on what
the first saw and the start returned. On every way out the start is brought to its end and what it returned is stopped.
-}
holding :: ParentDeath -> Hooks -> FilePath -> (ProcessID -> IO a) -> (a -> OwnedProcess -> IO b) -> IO b
holding strategy extra marker look andThen = do
    trace <- newTrace
    holdingWith trace strategy extra marker (pure ()) look andThen

-- | 'holding', with its trace, and an action to run before the child is waited for.
holdingWith :: Trace -> ParentDeath -> Hooks -> FilePath -> IO () -> (ProcessID -> IO a) -> (a -> OwnedProcess -> IO b) -> IO b
holdingWith trace strategy extra marker first look andThen = do
    devNull <- openFile "/dev/null" WriteMode
    gate <- newEmptyMVar
    let (holds, letGo) = case strategy of
            ParentWatcher -> (extra{beforeGuardian = takeMVar gate}, \_ -> void (tryPutMVar gate ()))
            ParentDeathSignal _ -> (extra{inChild = InChildStops}, signalProcess sigCONT)
        hooks = holds{afterFork = void . tryPutMVar (forkedAs trace)}
        release = tryPutMVar (cleaningUp trace) () >> void (tryPutMVar gate ())
    bracket
        (async (try (spawnOwnedUsing strategy hooks "touch" [marker] devNull)))
        (\starting -> endStart release (tryReadMVar (forkedAs trace)) starting >> void (tryPutMVar (cameToAnEnd trace) ()))
        $ \starting -> do
            first
            child <- timeout 10_000_000 (readMVar (forkedAs trace)) >>= maybe (ioError (userError "no child was forked")) pure
            held <- timeout 10_000_000 (waitFor (isHeld strategy child))
            when (isNothing held) $ ioError (userError "the child was not held before its command")
            seen <- look child
            letGo child
            returned <- timeout 20_000_000 (wait starting)
            case returned of
                Just (Right owned) -> andThen seen owned
                Just (Left problem) -> throwIO problem
                Nothing -> ioError (userError "the start did not return after the child was let go")

-- | The failure the examples of clean-up throw, and the only one they accept.
data Lapse = Lapse
    deriving stock (Eq, Show)
    deriving anyclass (Exception)

-- | Where an example of clean-up gives up.
data LapsePoint = BeforeTheFork | DuringTheLook

{- | Give up on a held start at that point and see that the clean-up did its work: the very failure thrown comes out, a child was forked, the start came
to an end, that child is gone and collected, and no other child is left. Before the fork, the fork waits until the clean-up has begun, so that it is
made to fork late.
-}
givingUp :: LapsePoint -> ParentDeath -> FilePath -> IO ()
givingUp point strategy marker = do
    trace <- newTrace
    looked <- newIORef Nothing
    self <- getProcessID
    before <- childrenOf self
    let (extra, first, look) = case point of
            BeforeTheFork -> (noHooks{beforeFork = takeMVar (cleaningUp trace)}, throwIO Lapse, \_ -> pure ())
            DuringTheLook -> (noHooks, pure (), \child -> writeIORef looked (Just child) >> throwIO Lapse)
    outcome <- try (holdingWith trace strategy extra marker first look (\_ _ -> pure ()))
    accountFor point trace looked outcome
    left <- filter (`notElem` before) <$> childrenOf self
    left `shouldBe` []

accountFor :: LapsePoint -> Trace -> IORef (Maybe ProcessID) -> Either Lapse () -> IO ()
accountFor point trace looked outcome = do
    forked <- tryReadMVar (forkedAs trace)
    settled <- isJust <$> tryReadMVar (cameToAnEnd trace)
    status <- maybe (pure Nothing) statFields forked
    seen <- readIORef looked
    (outcome, isJust forked, settled, status) `shouldBe` (Left Lapse, True, True, Nothing)
    seen `shouldBe` case point of
        BeforeTheFork -> Nothing
        DuringTheLook -> forked

{- | Bring a start to its end and stop what it returned. While it has not returned, a child it forked is killed, stopped or not, as soon as its number is
known, so that the start can return.
-}
endStart :: IO () -> IO (Maybe ProcessID) -> Async (Either IOException OwnedProcess) -> IO ()
endStart release forkedChild starting = do
    release
    outcome <- timeout 30_000_000 settle
    case outcome of
        Nothing -> expectationFailure "the start did not come to an end"
        Just (Right owned) -> stopOwned owned
        Just (Left _) -> pure ()
  where
    settle =
        poll starting >>= \case
            Just returned -> either throwIO pure returned
            Nothing -> do
                forkedChild >>= mapM_ killIfOurs
                threadDelay 100_000
                settle

-- | How many threads a held child has, and whether it is still held once they are counted.
countThreads :: ParentDeath -> ProcessID -> IO (Int, Bool)
countThreads strategy child = do
    threads <- length <$> listDirectory ("/proc/" <> show child <> "/task")
    (,) threads <$> isHeld strategy child

{- | The one child of the process that was not there before and is held before its command, waiting that long at most for there to be exactly one;
none is a failure.
-}
heldChildOf :: Int -> ProcessID -> ParentDeath -> [ProcessID] -> IO ProcessID
heldChildOf patience parent strategy before = do
    found <- timeout patience loop
    maybe (ioError (userError "no child was held before its command")) pure found
  where
    loop = do
        new <- filter (`notElem` before) <$> childrenOf parent
        held <- filterM (isHeld strategy) new
        case held of
            [child] -> pure child
            _ -> threadDelay 20_000 >> loop

{- | Whether a child is held before its command: it leads a session of its own, so its setup has begun, it still runs this program, and with the
kernel's signal it is stopped.
-}
isHeld :: ParentDeath -> ProcessID -> IO Bool
isHeld strategy pid = do
    fields <- statFields pid
    ours <- runsThisProgram pid
    pure $ case fields of
        Just (state : _ : _ : session : _) ->
            ours && session == show pid && (strategy == ParentWatcher || state == "T")
        _ -> False

-- | Whether the process runs this program: not if it is gone or has ended. Any other failure to look is a failure.
runsThisProgram :: ProcessID -> IO Bool
runsThisProgram pid = do
    own <- getSymbolicLinkTarget "/proc/self/exe"
    image <- tryJust (guard . isDoesNotExistError) (getSymbolicLinkTarget ("/proc/" <> show pid <> "/exe"))
    pure (either (const False) (== own) image)

-- | Kill a process that still runs this program, and no other that may have taken its number, and see it end.
killIfOurs :: ProcessID -> IO ()
killIfOurs pid = do
    ours <- runsThisProgram pid
    when ours $ do
        void (try (signalProcess sigKILL pid) :: IO (Either IOException ()))
        ended <- timeout 10_000_000 (waitFor (hasEnded pid))
        when (isNothing ended) $ expectationFailure ("the child " <> show pid <> " did not end when killed")

-- | Whether a process has ended: it is gone, or waits to be reaped.
hasEnded :: ProcessID -> IO Bool
hasEnded pid = maybe True ((== ["Z"]) . take 1) <$> statFields pid

-- | Wait until the owned command has ended and give how.
awaitEnd :: OwnedProcess -> IO Ending
awaitEnd owned = pollOwned owned >>= maybe (threadDelay 20_000 >> awaitEnd owned) pure

-- | The thread this runs on, by number, and the signals it blocks. Meaningful on a bound thread only.
currentThread :: IO (String, Integer)
currentThread = do
    thread <- takeFileName <$> getSymbolicLinkTarget "/proc/thread-self"
    status <- readFile "/proc/thread-self/status"
    length status `seq` pure (thread, blocked (signalSets status))

-- | Give file names to the system as UTF-8, whatever the locale of the run, and put the encoding back afterwards.
withUtf8Names :: IO a -> IO a
withUtf8Names action = do
    utf8Names <- mkTextEncoding "UTF-8//ROUNDTRIP"
    bracket getFileSystemEncoding setFileSystemEncoding $ \_ -> setFileSystemEncoding utf8Names >> action

-- | One entry of a @PATH@ under test.
data Entry
    = -- | a directory holding @owned-tool@ with this mode and content
      Tool FileMode String
    | -- | a plain file where a directory is expected
      PlainFile
    | -- | a directory without the tool
      EmptyDirectory

{- | Make @PATH@ the entries and nothing else, name in @MARKER@ the file the tool creates when it runs and in @TOUCH@ the program that creates it. All
three are restored afterwards.
-}
withPath :: [Entry] -> (FilePath -> IO a) -> IO a
withPath entries action =
    withSystemTempDirectory "owned-path" $ \root -> do
        places <- forM (zip [0 :: Int ..] entries) $ \(index, entry) -> do
            let place = root </> show index
            case entry of
                Tool mode content -> do
                    createDirectory place
                    writeFile (place </> "owned-tool") content
                    setFileMode (place </> "owned-tool") mode
                PlainFile -> writeFile place "not a directory\n"
                EmptyDirectory -> createDirectory place
            pure place
        touch <- findExecutable "touch" >>= maybe (ioError (userError "no touch in PATH")) pure
        let marker = root </> "ran"
            names = ["PATH", "MARKER", "TOUCH"]
            restore name = maybe (unsetEnv name) (setEnv name)
        bracket
            (mapM lookupEnv names)
            (zipWithM_ restore names)
            $ \_ -> do
                setEnv "PATH" (intercalate ":" places)
                setEnv "MARKER" marker
                setEnv "TOUCH" touch
                action marker

{- | Hold a descriptor above 1024 open and inheritable, and set the soft open-file limit back below it, so that it is above any fixed bound of 1024 and
above the limit at the time of the start. The limit is restored afterwards.
-}
withHighDescriptor :: IO a -> IO a
withHighDescriptor action = do
    original <- getResourceLimit ResourceOpenFiles
    let enough = case hardLimit original of
            ResourceLimit most -> most >= 1501
            ResourceLimitInfinity -> True
            ResourceLimitUnknown -> False
    unless enough (expectationFailure "the hard open-file limit is below 1501: no descriptor up to 1500 can be held")
    free <- filterM (fmap not . isOpen) [1500, 1499 .. 1025]
    target <- case free of
        first : _ -> pure first
        [] -> ioError (userError "every descriptor from 1025 to 1500 is in use")
    let limit soft = setResourceLimit ResourceOpenFiles original{softLimit = ResourceLimit soft}
    flip finally (setResourceLimit ResourceOpenFiles original) $ do
        limit 1501
        bracket (dupTo stdError target) closeFd $ \_ -> limit 1024 >> action
  where
    isOpen :: Fd -> IO Bool
    isOpen descriptor = isRight <$> (try (queryFdOption descriptor CloseOnExec) :: IO (Either IOException Bool))

-- | A file name in a directory of its own, for a command to create.
withMarker :: (FilePath -> IO a) -> IO a
withMarker action = withSystemTempDirectory "owned-held" $ \root -> action (root </> "ran")

-- | Whether the file appears within ten seconds.
appears :: FilePath -> IO Bool
appears file = isJust <$> timeout 10_000_000 (waitFor (doesFileExist file))

-- | Look ten times a second until the condition holds.
waitFor :: IO Bool -> IO ()
waitFor condition = condition >>= \holds -> unless holds (threadDelay 100_000 >> waitFor condition)

-- | The signals a process or thread ignores, blocks and catches, as bit sets.
data SignalSets = SignalSets
    { ignored :: Integer
    , blocked :: Integer
    , caught :: Integer
    }

-- | Read them from a @status@ file of @/proc@.
signalSets :: String -> SignalSets
signalSets status = SignalSets (field "SigIgn:") (field "SigBlk:") (field "SigCgt:")
  where
    field name = case [value | [label, value] <- words <$> lines status, label == name] of
        [value] | [(bits, "")] <- readHex value -> bits
        _ -> error ("no " <> name <> " in a status file")

-- | The processes whose parent is this one.
childrenOf :: ProcessID -> IO [ProcessID]
childrenOf parent = do
    entries <- listDirectory "/proc"
    filterM
        (fmap childOfParent . statFields)
        [fromIntegral (read entry :: Int) | entry <- entries, not (null entry), all isDigit entry]
  where
    childOfParent = maybe False ((== [show parent]) . take 1 . drop 1)

-- | The fields of a process's @stat@ that follow its name: state, parent, group, session and on. 'Nothing' for a process that is gone, and only then.
statFields :: ProcessID -> IO (Maybe [String])
statFields pid = do
    stat <-
        tryJust (guard . isDoesNotExistError) $
            readFile ("/proc/" <> show pid <> "/stat") >>= \text -> length text `seq` pure text
    pure $ either (const Nothing) (Just . words . drop 1 . dropWhile (/= ')')) stat

-- | The examples read @/proc@; where there is none they are pending, not failing.
needingProc :: IO () -> IO ()
needingProc action = do
    available <- doesDirectoryExist "/proc"
    if available then action else pendingWith "needs /proc to look at the processes"
