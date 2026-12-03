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
    holdNodeVariable,
    holdNode,
) where

import Cardano.Node.Client.E2E.Devnet (withCardanoNode)
import Cardano.Node.Client.E2E.Setup (genesisDir)
import Control.Concurrent (threadDelay)
import Control.Exception (IOException, finally, try)
import Control.Monad (filterM, forM_, forever, void)
import Data.Char (isDigit)
import Data.List (isInfixOf)
import System.Directory (listDirectory)
import System.Environment (getEnvironment, getExecutablePath)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Signals (Signal, sigABRT, sigKILL, sigTERM, signalProcess)
import System.Process (
    CreateProcess (..),
    createProcess,
    getPid,
    proc,
    waitForProcess,
 )
import System.Timeout (timeout)
import Test.Hspec (Spec, describe, it, shouldBe)

-- | The environment variable that turns this binary into the helper.
holdNodeVariable :: String
holdNodeVariable = "NODE_CLIENTS_HOLD_DEVNET_NODE"

-- | The helper: hold a devnet node until killed.
holdNode :: IO ()
holdNode = do
    gDir <- genesisDir
    withCardanoNode gDir $ \_ _ -> forever (threadDelay 1_000_000)

spec :: Spec
spec =
    describe "a devnet node and its launcher" $
        forM_ endings $ \(name, signal) ->
            it ("the node is gone within seconds of a launcher that ends by " <> name) $
                nodeGoneAfter signal

-- | How a launcher is made to end without running its own clean-up: terminated, killed, or crashed.
endings :: [(String, Signal)]
endings = [("SIGTERM", sigTERM), ("SIGKILL", sigKILL), ("a crash (SIGABRT)", sigABRT)]

-- | Start the helper, wait for its node, end the helper with the signal, and require the node gone within seconds.
nodeGoneAfter :: Signal -> IO ()
nodeGoneAfter signal =
    withSystemTempDirectory "node-dies" $ \root -> do
        exe <- getExecutablePath
        environment <- getEnvironment
        let overridden = ["TMPDIR", holdNodeVariable]
        (_, _, _, helper) <-
            createProcess
                (proc exe [])
                    { env =
                        Just
                            ( [("TMPDIR", root), (holdNodeVariable, "1")]
                                <> filter ((`notElem` overridden) . fst) environment
                            )
                    }
        let sweep = naming root >>= \pids -> forM_ pids (try' . signalProcess sigKILL . fromIntegral)
            survivors =
                do
                    running <- untilTrue 120 (not . null <$> naming root)
                    pid <- getPid helper
                    forM_ pid (try' . signalProcess signal)
                    void (waitForProcess helper)
                    gone <- untilTrue 15 (null <$> naming root)
                    left <- naming root
                    pure (running, gone, left)
        (running, gone, left) <- survivors `finally` sweep
        (running, gone, left) `shouldBe` (True, True, [])
  where
    try' :: IO () -> IO ()
    try' action = void (try action :: IO (Either IOException ()))

-- | Poll once a second, for at most the given seconds, until the condition holds.
untilTrue :: Int -> IO Bool -> IO Bool
untilTrue seconds condition = do
    result <- timeout (seconds * 1_000_000) loop
    pure (result == Just True)
  where
    loop = do
        ok <- condition
        if ok then pure True else threadDelay 500_000 >> loop

-- | The processes whose command line names the directory (a node does).
naming :: FilePath -> IO [Int]
naming directory = do
    entries <- listDirectory "/proc"
    filterM named [read entry | entry <- entries, not (null entry), all isDigit entry]
  where
    named pid = do
        text <- try (readFile ("/proc/" <> show pid <> "/cmdline") >>= \t -> length t `seq` pure t)
        pure (either (const False) (directory `isInfixOf`) (text :: Either IOException String))
