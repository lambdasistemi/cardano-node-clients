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
sent; with the kernel's parent-death signal, the child stops itself.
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
    noHooks,
    ownedPid,
    pollOwned,
    spawnOwnedUsing,
    spawnOwnedWith,
    stopOwned,
 )
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, wait)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, tryPutMVar)
import Control.Exception (IOException, bracket, evaluate, finally, onException, try)
import Control.Monad (filterM, forM, forM_, forever, unless, void, when)
import Data.Bits (testBit)
import Data.Char (isDigit)
import Data.List (intercalate, isInfixOf, sort)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Numeric (readHex)
import System.Directory (createDirectory, doesDirectoryExist, doesFileExist, getSymbolicLinkTarget, listDirectory)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv, setEnv)
import System.FilePath (takeFileName, (</>))
import System.IO (IOMode (WriteMode), openFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (setFileMode)
import System.Posix.IO (FdOption (CloseOnExec), closeFd, dupTo, setFdOption, stdError, stdOutput)
import System.Posix.Process (getProcessID)
import System.Posix.Resource (Resource (ResourceOpenFiles), ResourceLimit (..), ResourceLimits (..), getResourceLimit, setResourceLimit)
import System.Posix.Signals (Handler (Catch), installHandler, sigCONT, sigKILL, sigUSR1, signalProcess)
import System.Posix.Types (FileMode, ProcessID)
import System.Process (CreateProcess (..), ProcessHandle, createProcess, getPid, proc, terminateProcess, waitForProcess)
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

mechanisms :: [(String, ParentDeath)]
mechanisms = [("kernel signal", defaultParentDeath), ("guardian", ParentWatcher)]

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
        void (spawnOwnedUsing defaultParentDeath noHooks{inChild = InChildStops} "touch" [directory </> "ran"] devNull)
        forever (threadDelay 1_000_000)
  where
    run strategy command args out = do
        owned <- spawnOwnedWith strategy command args out
        void (awaitEnd owned)
        stopOwned owned

spec :: Spec
spec = do
    describe "between the fork and the command" $ do
        forM_ mechanisms $ \(name, strategy) ->
            it ("the child has one thread, " <> name) $
                needingProc $
                    withMarker $ \marker -> do
                        (seen, owned) <- holding strategy marker $ \child -> do
                            threads <- length <$> listDirectory ("/proc/" <> show child <> "/task")
                            stillHeld <- isHeld strategy child
                            pure (threads, stillHeld)
                        ran <- appears marker
                        stopOwned owned
                        (seen, ran) `shouldBe` ((1, True), True)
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
                            (seen, owned) <- holding ParentWatcher marker $ \child -> do
                                signalProcess sigUSR1 child
                                fromChild <- timeout 1_000_000 (takeMVar heard)
                                ended <- timeout 5_000_000 (waitFor (hasEnded child))
                                pure (isNothing fromChild, isJust ended)
                            ending <- timeout 10_000_000 (awaitEnd owned)
                            ran <- doesFileExist marker
                            stopOwned owned
                            (isJust control, seen, ending, ran) `shouldBe` (True, (True, True), Just (Signalled sigUSR1), False)
        forM_ [("never runs when its launcher was killed meanwhile", True), ("runs when its launcher is still there (control)", False)] $
            \(outcome, lose) ->
                it ("the command of a stopped child " <> outcome) $
                    needingProc $
                        withSystemTempDirectory "owned-stopped" $ \root -> do
                            let marker = root </> "ran"
                            launcher <- startLauncher [] (StoppedStart root)
                            launcherPid <- getPid launcher >>= maybe (ioError (userError "the launcher is gone")) pure
                            -- a child the example did not find is still stopped: kill it before its launcher, which would leave it stopped for good
                            let cleanUp = do
                                    childrenOf launcherPid >>= mapM_ killIfOurs
                                    terminateProcess launcher
                                    void (waitForProcess launcher)
                            ran <- flip finally cleanUp $ do
                                child <- heldChildOf launcherPid defaultParentDeath []
                                flip finally (killIfOurs child) $ do
                                    when lose $ signalProcess sigKILL launcherPid >> void (waitForProcess launcher)
                                    signalProcess sigCONT child
                                    ended <- timeout 10_000_000 (waitFor (hasEnded child))
                                    ran <- if lose then doesFileExist marker else appears marker
                                    pure (isJust ended, ran)
                            ran `shouldBe` (True, not lose)
    describe "what an owned command is given" $ do
        it "the signals its launcher ignores, and none of its handlers" $
            signalsSeen "--ignore-signal=USR1" ignored 9
        it "the signals its launcher blocks, and none of its handlers" $
            signalsSeen "--block-signal=USR2" blocked 11
        it "the forking thread has the signal mask after the fork that it had before" $ needingProc $ do
            forM_ mechanisms $ \(_, strategy) -> do
                -- a start takes the log handle over, so each needs its own
                devNull <- openFile "/dev/null" WriteMode
                sampled <- newEmptyMVar
                owned <-
                    spawnOwnedUsing strategy noHooks{beforeFork = currentThread >>= putMVar sampled} "sleep" ["300"] devNull
                (thread, before) <- takeMVar sampled
                -- read while the thread lives: stopping the command ends it
                after <- readFile ("/proc/self/task/" <> thread <> "/status") >>= evaluate . blocked . signalSets
                stopOwned owned
                after `shouldBe` before
        forM_ [("", False), (", closing them one by one", True)] $ \(how, byLoop) ->
            it ("descriptors 0, 1 and 2 only, whatever its launcher holds open, above 1000 and above its limit" <> how) $
                needingProc $
                    withHighDescriptor $ do
                        forM_ mechanisms $ \(_, strategy) -> do
                            devNull <- openFile "/dev/null" WriteMode
                            owned <- spawnOwnedUsing strategy noHooks{closeByLoop = byLoop} "sleep" ["300"] devNull
                            let held = sort <$> listDirectory ("/proc/" <> show (ownedPid owned) <> "/fd")
                            -- the command may hold files of its own while it loads; one it was handed never goes away
                            _ <- timeout 5_000_000 (waitFor ((== ["0", "1", "2"]) <$> held))
                            descriptors <- held
                            stopOwned owned
                            descriptors `shouldBe` ["0", "1", "2"]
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
                    owned <- spawnOwnedWith strategy "owned-tool" [] devNull
                    ran <- appears marker
                    stopOwned owned
                    ran `shouldBe` True
            it ("is the first file of that name in PATH that may be executed, " <> name) $
                runs [Tool 0o644 "exit 1\n", Tool 0o755 "#!/bin/sh\ntouch \"$MARKER\"\n"]
            it ("is found past a plain file standing in PATH, " <> name) $
                runs [PlainFile, Tool 0o755 "#!/bin/sh\ntouch \"$MARKER\"\n"]
            it ("is run by the shell when it is a script that names no interpreter, " <> name) $
                runs [Tool 0o755 "touch \"$MARKER\"\n"]
            it ("is refused as not permitted when the only file of that name may not be executed, " <> name) $
                withPath [Tool 0o644 "touch \"$MARKER\"\n", EmptyDirectory] $ \marker -> do
                    refused strategy noHooks "owned-tool" ["permission denied"]
                    doesFileExist marker >>= (`shouldBe` False)
    describe "a start that fails says at which step and why" $ do
        it "the session" $
            refused defaultParentDeath noHooks{inChild = InChildLeadsGroup} "true" ["createSession", "permission denied"]
        it "the parent-death setup" $
            refused (ParentDeathSignal 1000) noHooks "true" ["prctl(PR_SET_PDEATHSIG)", "invalid argument"]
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

-- | Wait a minute at most for the launcher to end by itself.
finished :: ProcessHandle -> IO ()
finished launcher = do
    ended <- timeout 60_000_000 (waitForProcess launcher)
    when (null ended) $ do
        terminateProcess launcher
        void (waitForProcess launcher)
        expectationFailure "the launcher did not end"

{- | Start @touch marker@ with its child held before the command, run the action on the held child, let the child go and give what the action saw with
what the start returned. A child that is still held when anything fails is killed.
-}
holding :: ParentDeath -> FilePath -> (ProcessID -> IO a) -> IO (a, OwnedProcess)
holding strategy marker look = do
    devNull <- openFile "/dev/null" WriteMode
    gate <- newEmptyMVar
    self <- getProcessID
    before <- childrenOf self
    let (hooks, letGo) = case strategy of
            ParentWatcher -> (noHooks{beforeGuardian = takeMVar gate}, \_ -> void (tryPutMVar gate ()))
            ParentDeathSignal _ -> (noHooks{inChild = InChildStops}, signalProcess sigCONT)
        clean = do
            childrenOf self >>= mapM_ killIfOurs . filter (`notElem` before)
            void (tryPutMVar gate ())
    starting <- async (spawnOwnedUsing strategy hooks "touch" [marker] devNull)
    flip onException clean $ do
        child <- heldChildOf self strategy before
        seen <- look child
        letGo child
        returned <- timeout 20_000_000 (wait starting)
        owned <- maybe (ioError (userError "the start did not return after the child was let go")) pure returned
        pure (seen, owned)

{- | The one child of the process that was not there before and is held before its command, waiting ten seconds at most for there to be exactly one;
none is a failure.
-}
heldChildOf :: ProcessID -> ParentDeath -> [ProcessID] -> IO ProcessID
heldChildOf parent strategy before = do
    found <- timeout 10_000_000 loop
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

runsThisProgram :: ProcessID -> IO Bool
runsThisProgram pid = do
    own <- getSymbolicLinkTarget "/proc/self/exe"
    image <- try (getSymbolicLinkTarget ("/proc/" <> show pid <> "/exe"))
    pure (either (const False) (== own) (image :: Either IOException FilePath))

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

-- | One entry of a @PATH@ under test.
data Entry
    = -- | a directory holding @owned-tool@ with this mode and content
      Tool FileMode String
    | -- | a plain file where a directory is expected
      PlainFile
    | -- | a directory without the tool
      EmptyDirectory

-- | Put the entries at the front of @PATH@, in order, and name in @MARKER@ the file the tool creates when it runs. @PATH@ is restored afterwards.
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
        let marker = root </> "ran"
        bracket
            (fromMaybe "" <$> lookupEnv "PATH")
            (setEnv "PATH")
            $ \path -> do
                setEnv "PATH" (intercalate ":" (places <> [path]))
                setEnv "MARKER" marker
                action marker

{- | Hold descriptor 1500 open and inheritable, and set the soft open-file limit back below it, so that it is above any fixed bound of 1024 and above
the limit at the time of the start. The limit is restored afterwards.
-}
withHighDescriptor :: IO a -> IO a
withHighDescriptor action = do
    original <- getResourceLimit ResourceOpenFiles
    let room = case hardLimit original of
            ResourceLimit most -> most >= 4096
            ResourceLimitInfinity -> True
            ResourceLimitUnknown -> False
    unless room (expectationFailure "the hard open-file limit is below 4096: no descriptor above 1000 can be held")
    let limit soft = setResourceLimit ResourceOpenFiles original{softLimit = ResourceLimit soft}
    bracket
        (limit 4096 >> dupTo stdError 1500)
        (\high -> closeFd high >> setResourceLimit ResourceOpenFiles original)
        (const (limit 1024 >> action))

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

-- | The fields of a process's @stat@ that follow its name: state, parent, group, session and on. 'Nothing' for a process that is gone.
statFields :: ProcessID -> IO (Maybe [String])
statFields pid = do
    stat <- try (readFile ("/proc/" <> show pid <> "/stat") >>= \text -> length text `seq` pure text)
    pure $ case stat :: Either IOException String of
        Right text -> Just (words (drop 1 (dropWhile (/= ')') text)))
        Left _ -> Nothing

-- | The examples read @/proc@; where there is none they are pending, not failing.
needingProc :: IO () -> IO ()
needingProc action = do
    available <- doesDirectoryExist "/proc"
    if available then action else pendingWith "needs /proc to look at the processes"
