{-# LANGUAGE NumericUnderscores #-}

{- |
Module      : Cardano.Node.Client.E2E.NodeDiesWithLauncherSpec
Description : A devnet node never outlives the process that launched it
License     : Apache-2.0

'withCardanoNode' stops its node when its callback ends, however it
ends. A launcher that is killed (@SIGKILL@, the out-of-memory killer, a
crash) cannot run that clean-up, and a node that merely waited to be
terminated by it stayed alive with the init process as its parent: a
leak of a whole chain, its memory and its disk, for every run that was
cut short.

The example starts a helper (this test binary, told by the environment
to hold a devnet node), waits for the node to run, kills the helper with
@SIGKILL@ and requires the node to be gone within seconds. The node is
identified by its run directory, which only it names, under a private
@TMPDIR@; whatever the example leaves running it kills, so a failing
example leaves no node behind.
-}
module Cardano.Node.Client.E2E.NodeDiesWithLauncherSpec (
    spec,
    holdVariable,
    hold,
) where

import Cardano.Node.Client.E2E.Devnet (withCardanoNode)
import Cardano.Node.Client.E2E.OwnedProcess (
    Hooks (..),
    OwnedProcess,
    ParentDeath (..),
    defaultParentDeath,
    noHooks,
    spawnOwnedUsing,
    spawnOwnedWith,
    stopOwned,
 )
import Cardano.Node.Client.E2E.Setup (genesisDir)
import Control.Concurrent (threadDelay)
import Control.Exception (IOException, bracket, finally, try)
import Control.Monad (filterM, forM, forM_, forever, replicateM, void)
import Data.Char (isDigit)
import Data.List (isInfixOf, sort)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.Environment (getEnv, getEnvironment, getExecutablePath)
import System.FilePath ((</>))
import System.IO (Handle, IOMode (WriteMode), openFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.IO (closeFd, dup, stdError)
import System.Posix.Process (createProcessGroupFor, getProcessID)
import System.Posix.Resource (Resource (ResourceOpenFiles), ResourceLimit (ResourceLimit), ResourceLimits (..), getResourceLimit, setResourceLimit)
import System.Posix.Signals (Signal, sigABRT, sigKILL, sigTERM, signalProcess)
import System.Posix.Types (Fd)
import System.Process (
    CreateProcess (..),
    createProcess,
    getPid,
    proc,
    waitForProcess,
 )
import System.Timeout (timeout)
import Test.Hspec (Spec, describe, it, pendingWith, shouldBe)

-- | The file the helper's command creates if it runs.
markerVariable :: String
markerVariable = "NODE_CLIENTS_OWNED_PROCESS_MARKER"

-- | The environment variable that turns this binary into the helper; its value says what the helper holds.
holdVariable :: String
holdVariable = "NODE_CLIENTS_OWNED_PROCESS_HELPER"

{- | The helper: hold what its variable names until killed. @node@ is a devnet node; @signal@ and @watcher@ are a plain @sleep@ owned through the
kernel parent-death signal and through the guardian process.
-}
hold :: String -> IO ()
hold what = case what of
    "node" -> do
        gDir <- genesisDir
        withCardanoNode gDir $ \_ _ -> forever (threadDelay 1_000_000)
    "signal" -> holdSleep (ParentDeathSignal 9)
    "startup" -> holdStarting 5_000_000
    "startup-stuck" -> holdStarting 600_000_000
    _ -> holdSleep ParentWatcher
  where
    -- a guardian that takes this long to be ready: the window in which the launcher is lost
    holdStarting microseconds = do
        marker <- getEnv markerVariable
        devNull <- openFile "/dev/null" WriteMode
        void (spawnOwnedUsing ParentWatcher noHooks{inGuardian = threadDelay microseconds} "touch" [marker] devNull)
        forever (threadDelay 1_000_000)
    holdSleep strategy = do
        devNull <- openFile "/dev/null" WriteMode
        void (spawnOwnedWith strategy "sleep" ["300"] devNull)
        forever (threadDelay 1_000_000)

spec :: Spec
spec = do
    describe "a devnet node and its launcher" $
        forM_ endings $ \(name, signal) ->
            it ("the node is gone within seconds of a launcher that ends by " <> name) $
                goneAfter "node" signal
    describe "a command owned by its launcher" $
        forM_ [("the kernel parent-death signal", "signal"), ("the guardian process", "watcher")] $ \(mechanism, what) ->
            forM_ endings $ \(name, signal) ->
                it ("is gone within seconds, through " <> mechanism <> ", of a launcher that ends by " <> name) $
                    goneAfter what signal
    describe "the setup of an owned command" $ do
        it "a parent-death setup the kernel refuses is reported to the caller and the command is not started" $
            -- no signal has this number
            refusedBefore "" (\devNull marker -> spawnOwnedWith (ParentDeathSignal 1000) "touch" [marker] devNull)
        it "a session that cannot be created is reported to the caller and the command is not started" $
            -- a process group leader may not create a session: the child is made one first
            refusedBefore
                ""
                ( \devNull marker ->
                    spawnOwnedUsing defaultParentDeath noHooks{inChild = getProcessID >>= void . createProcessGroupFor} "touch" [marker] devNull
                )
        it "an unavailable command is still reported to the caller" $
            refusedBefore "" (\devNull _ -> spawnOwnedWith defaultParentDeath "no-such-command-anywhere" [] devNull)
        it "a guardian whose setup fails is reported to the caller and the command is not started" $
            refusedBefore
                ""
                ( \devNull marker ->
                    spawnOwnedUsing ParentWatcher noHooks{inGuardian = threadDelay 1_000_000 >> ioError (userError "guardian setup refused")} "touch" [marker] devNull
                )
        it "a guardian that cannot be forked is reported to the caller and the command is not started" $
            refusedBefore
                ""
                ( \devNull marker ->
                    spawnOwnedUsing ParentWatcher noHooks{beforeGuardian = threadDelay 1_000_000 >> ioError (userError "fork refused")} "touch" [marker] devNull
                )
        it "a readiness pipe that cannot be allocated is reported with its own message, and what was started is released" $
            refusedBefore
                "readiness pipe refused"
                ( \devNull marker ->
                    spawnOwnedUsing ParentWatcher noHooks{beforeReadinessPipe = ioError (userError "readiness pipe refused")} "touch" [marker] devNull
                )
        it "descriptor exhaustion at every allocation point leaves no descriptor, no child and no command run" (exhaustionSweep False)
        it "the same with free descriptor numbers below the highest one in use, as in a long-lived test process" (exhaustionSweep True)
        it "the same call with the platform's mechanism starts the command" $
            withSystemTempDirectory "owned-setup" $ \root -> do
                let marker = root </> "started"
                devNull <- openFile "/dev/null" WriteMode
                owned <- spawnOwnedWith defaultParentDeath "touch" [marker] devNull
                appeared <- untilTrue 10 (doesFileExist marker)
                stopOwned owned
                appeared `shouldBe` True

    describe "a launcher lost while its command is starting" $ do
        it "the command never runs and nothing is left" $ lostDuringStart "startup" False
        it "the command runs once supervision is established (control)" $ lostDuringStart "startup" True
        it "with a guardian that never becomes ready the child ends by itself and the command never runs" $
            lostDuringStart "startup-stuck" False

{- | Start the helper whose guardian is slow to be ready. With the launcher lost in that window the command must never run and every process must go; the
control lets the startup finish first and requires the command to run, so that the marker can show a command that ran.
-}
lostDuringStart :: String -> Bool -> IO ()
lostDuringStart helperMode letItFinish = needingProc $
    withSystemTempDirectory "owned-start" $ \root -> do
        let marker = root </> "started"
        exe <- getExecutablePath
        environment <- getEnvironment
        let overridden = ["TMPDIR", holdVariable, markerVariable]
        (_, _, _, helper) <-
            createProcess
                (proc exe [])
                    { env =
                        Just
                            ( [("TMPDIR", root), (holdVariable, helperMode), (markerVariable, marker)]
                                <> filter ((`notElem` overridden) . fst) environment
                            )
                    }
        helperPid <- getPid helper
        let others = filter (\p -> Just (fromIntegral p) /= helperPid) <$> naming root
            sweep = naming root >>= \pids -> forM_ pids (try' . signalProcess sigKILL . fromIntegral)
            lose = do
                started <- untilTrue 60 (not . null <$> others)
                ran <- if letItFinish then untilTrue 30 (doesFileExist marker) else pure False
                forM_ helperPid (try' . signalProcess sigKILL)
                void (waitForProcess helper)
                -- the stuck guardian is not expected to go by itself: only the child must, so one process may remain
                gone <- untilTrue 15 ((<= (if helperMode == "startup-stuck" then 1 else 0)) . length <$> naming root)
                ranAfter <- doesFileExist marker
                pure (started, ran, gone, ranAfter)
        (started, ran, gone, ranAfter) <- lose `finally` sweep
        (started, gone, if letItFinish then ran else not ranAfter) `shouldBe` (True, True, True)
  where
    try' :: IO () -> IO ()
    try' action = void (try action :: IO (Either IOException ()))

{- | Lower the descriptor limit so that allocation fails one step further along at each round (the first round before anything is allocated, the last
after the whole start has what it needs), and require of every round that the launch either started the command or raised an error naming the
command, and that it left no descriptor open, no child (reaped or not) and, when it failed, no command run. The limit applies to the launch alone.
-}
exhaustionSweep :: Bool -> IO ()
exhaustionSweep withGaps = needingProc $ withGapsInTable withGaps $ do
    original <- getResourceLimit ResourceOpenFiles
    outcomes <- forM [0 .. 9] $ \extra -> withSystemTempDirectory "owned-exhaust" $ \root -> do
        let marker = root </> "started"
        descriptors <- openDescriptors
        devNull <- openFile "/dev/null" WriteMode
        inUse <- openDescriptors
        before <- childrenOfSelf
        let highest = maximum inUse
            ceiling' = fromIntegral (highest + 1 + extra)
            limited = original{softLimit = ResourceLimit ceiling'}
        -- allocation takes the lowest free number: with free numbers below the highest in use the limit would never be reached, so they are occupied
        launched <- bracket (occupyGaps highest) (mapM_ closeFd) $ \_ ->
            (setResourceLimit ResourceOpenFiles limited >> try (spawnOwnedWith ParentWatcher "touch" [marker] devNull))
                `finally` setResourceLimit ResourceOpenFiles original
        started <- case launched :: Either IOException OwnedProcess of
            Right owned -> stopOwned owned >> pure True
            Left _ -> pure False
        threadDelay 300_000
        ran <- doesFileExist marker
        children <- filter (`notElem` before) <$> childrenOfSelf
        after <- openDescriptors
        let message = either show (const "") launched
        pure
            ( extra
            , started
            , started || "cannot start" `isInfixOf` message
            , started || not ran
            , children
            , after == descriptors
            )
    let failures = [extra | (extra, _, named, notRun, children, closed) <- outcomes, not (named && notRun && null children && closed)]
        refusedSome = any (\(_, started, _, _, _, _) -> not started) outcomes
        startedSome = any (\(_, started, _, _, _, _) -> started) outcomes
    (failures, refusedSome, startedSome) `shouldBe` ([], True, True)

{- | Run the launch and require that it raises
 an 'IOException' naming the command, that the command did not run (no file at the marker), and that
the failed launch left no child of this process behind, not even an unreaped one.
-}
refusedBefore :: String -> (Handle -> FilePath -> IO OwnedProcess) -> IO ()
refusedBefore original launch = needingProc $
    withSystemTempDirectory "owned-setup" $ \root -> do
        let marker = root </> "started"
        descriptors <- openDescriptors
        devNull <- openFile "/dev/null" WriteMode
        before <- childrenOfSelf
        failure <- try (launch devNull marker)
        threadDelay 500_000
        started <- doesFileExist marker
        children <- filter (`notElem` before) <$> childrenOfSelf
        after <- openDescriptors
        let message = either show (const "it started") (failure :: Either IOException OwnedProcess)
        ( "cannot start" `isInfixOf` message && original `isInfixOf` message
            , started
            , children
            , after == descriptors
            )
            `shouldBe` (True, False, [], True)

{- | The descriptors this process has open, by number. The listing itself holds one while it reads, the same one each time, so two listings of an
unchanged process are equal.
-}
openDescriptors :: IO [Int]
openDescriptors = sort . map read <$> listDirectory "/proc/self/fd"

{- | Occupy every free descriptor number up to the highest one in use, so that the next allocation takes a number above it. The descriptors are duplicates
of standard error, to be closed by the caller.
-}
occupyGaps :: Int -> IO [Fd]
occupyGaps highest = go []
  where
    go occupied = do
        fd <- dup stdError
        if fromIntegral fd > highest then closeFd fd >> pure occupied else go (fd : occupied)

{- | Leave free descriptor numbers below the highest one in use, as a long-lived test process (captured output, helper processes, earlier examples) does:
forty are opened and the thirty lowest closed. The rest stay open while the action runs.
-}
withGapsInTable :: Bool -> IO a -> IO a
withGapsInTable False action = action
withGapsInTable True action = do
    opened <- replicateM 40 (dup stdError)
    let (low, high) = splitAt 30 opened
    forM_ low closeFd
    action `finally` forM_ high closeFd

-- | The processes whose parent is this process, reaped or not.
childrenOfSelf :: IO [Int]
childrenOfSelf = do
    self <- getProcessID
    entries <- listDirectory "/proc"
    fmap concat . forM [read entry | entry <- entries, not (null entry), all isDigit entry] $ \pid -> do
        stat <- try (readFile ("/proc/" <> show (pid :: Int) <> "/stat") >>= \text -> length text `seq` pure text)
        pure $ case stat :: Either IOException String of
            Right text
                | (_ : parentField : _) <- drop 1 (words (dropWhile (/= ')') text))
                , parentField == show self ->
                    [pid]
            _ -> []

-- | The examples find processes through @/proc@; where there is none they are pending, not failing.
needingProc :: IO () -> IO ()
needingProc action = do
    available <- doesDirectoryExist "/proc"
    if available then action else pendingWith "needs /proc to find the processes"

-- | How a launcher is made to end without running its own clean-up: terminated, killed, or crashed.
endings :: [(String, Signal)]
endings = [("SIGTERM", sigTERM), ("SIGKILL", sigKILL), ("a crash (SIGABRT)", sigABRT)]

{- | Start the helper holding @what@, wait for what it owns to run, end the helper with the signal, and require what it owned gone within seconds.
What it owns is found by the private @TMPDIR@ in its command line or its environment; the helper itself is not counted.
-}
goneAfter :: String -> Signal -> IO ()
goneAfter what signal = needingProc $
    withSystemTempDirectory "node-dies" $ \root -> do
        exe <- getExecutablePath
        environment <- getEnvironment
        let overridden = ["TMPDIR", holdVariable]
        (_, _, _, helper) <-
            createProcess
                (proc exe [])
                    { env =
                        Just
                            ( [("TMPDIR", root), (holdVariable, what)]
                                <> filter ((`notElem` overridden) . fst) environment
                            )
                    }
        helperPid <- getPid helper
        let others = filter (\p -> Just (fromIntegral p) /= helperPid) <$> naming root
            sweep = naming root >>= \pids -> forM_ pids (try' . signalProcess sigKILL . fromIntegral)
            survivors =
                do
                    running <- untilTrue 120 (not . null <$> others)
                    forM_ helperPid (try' . signalProcess signal)
                    void (waitForProcess helper)
                    gone <- untilTrue 15 (null <$> naming root)
                    left <- naming root
                    pure (running, gone, left)
        (running, gone, left) <- survivors `finally` sweep
        (running, gone, left) `shouldBe` (True, True, [])
  where
    try' :: IO () -> IO ()
    try' action = void (try action :: IO (Either IOException ()))

-- | Poll twice a second, for at most the given seconds, until the condition holds.
untilTrue :: Int -> IO Bool -> IO Bool
untilTrue seconds condition = do
    result <- timeout (seconds * 1_000_000) loop
    pure (result == Just True)
  where
    loop = do
        ok <- condition
        if ok then pure True else threadDelay 500_000 >> loop

-- | The processes whose command line or environment names the directory (what a helper starts under its private @TMPDIR@ does).
naming :: FilePath -> IO [Int]
naming directory = do
    entries <- listDirectory "/proc"
    filterM named [read entry | entry <- entries, not (null entry), all isDigit entry]
  where
    named pid = do
        cmdline <- readProc pid "cmdline"
        environ <- readProc pid "environ"
        pure (any (directory `isInfixOf`) (either (const []) pure cmdline <> either (const []) pure environ))
    readProc :: Int -> FilePath -> IO (Either IOException String)
    readProc pid file = try (readFile ("/proc/" <> show pid <> "/" <> file) >>= \t -> length t `seq` pure t)
