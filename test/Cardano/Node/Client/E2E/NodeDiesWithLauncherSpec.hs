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
    OwnedProcess,
    ParentDeath (..),
    defaultParentDeath,
    spawnOwnedUsing,
    spawnOwnedWith,
    stopOwned,
 )
import Cardano.Node.Client.E2E.Setup (genesisDir)
import Control.Concurrent (threadDelay)
import Control.Exception (IOException, finally, try)
import Control.Monad (filterM, forM, forM_, forever, void)
import Data.Char (isDigit)
import Data.Function ((&))
import Data.List (isInfixOf)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.Environment (getEnvironment, getExecutablePath)
import System.FilePath ((</>))
import System.IO (Handle, IOMode (WriteMode), openFile)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Process (createProcessGroupFor, getProcessID)
import System.Posix.Signals (Signal, sigABRT, sigKILL, sigTERM, signalProcess)
import System.Process (
    CreateProcess (..),
    createProcess,
    getPid,
    proc,
    waitForProcess,
 )
import System.Timeout (timeout)
import Test.Hspec (Spec, describe, it, pendingWith, shouldBe)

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
    _ -> holdSleep ParentWatcher
  where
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
            refusedBefore (\devNull marker -> spawnOwnedWith (ParentDeathSignal 1000) "touch" [marker] devNull)
        it "a session that cannot be created is reported to the caller and the command is not started" $
            -- a process group leader may not create a session: the child is made one first
            refusedBefore
                ( \devNull marker ->
                    spawnOwnedUsing defaultParentDeath (getProcessID >>= void . createProcessGroupFor) "touch" [marker] devNull
                )
        it "an unavailable command is still reported to the caller" $
            refusedBefore (\devNull _ -> spawnOwnedWith defaultParentDeath "no-such-command-anywhere" [] devNull)
        it "the same call with the platform's mechanism starts the command" $
            withSystemTempDirectory "owned-setup" $ \root -> do
                let marker = root </> "started"
                devNull <- openFile "/dev/null" WriteMode
                owned <- spawnOwnedWith defaultParentDeath "touch" [marker] devNull
                appeared <- untilTrue 10 (doesFileExist marker)
                stopOwned owned
                appeared `shouldBe` True

{- | Run the launch and require that it raises an 'IOException' naming the command, that the command did not run (no file at the marker), and that
the failed launch left no child of this process behind, not even an unreaped one.
-}
refusedBefore :: (Handle -> FilePath -> IO OwnedProcess) -> IO ()
refusedBefore launch = needingProc $
    withSystemTempDirectory "owned-setup" $ \root -> do
        let marker = root </> "started"
        devNull <- openFile "/dev/null" WriteMode
        before <- childrenOfSelf
        failure <- try (launch devNull marker)
        threadDelay 500_000
        started <- doesFileExist marker
        children <- filter (`notElem` before) <$> childrenOfSelf
        ( either show (const "it started") (failure :: Either IOException OwnedProcess) & ("cannot start" `isInfixOf`)
            , started
            , children
            )
            `shouldBe` (True, False, [])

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
