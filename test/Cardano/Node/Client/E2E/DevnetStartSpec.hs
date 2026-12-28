{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

{- |
Module      : Cardano.Node.Client.E2E.DevnetStartSpec
Description : A devnet start that fails says why
License     : Apache-2.0

What the devnet brackets do when their node does not come up: a node
that ends, one that never opens its socket, one that is ready too late
for its chain to begin.

Most examples put a small script named @cardano-node@ first on @PATH@:
it ends, hangs or starts the real node after a delay, and it writes one
line per launch, so an example can count the launches. Each example
points @TMPDIR@ at a private root, restores both afterwards, and relies
on hspec running the examples one after another.
-}
module Cardano.Node.Client.E2E.DevnetStartSpec (spec) where

import Cardano.Node.Client.E2E.Devnet (
    RestartableNode (..),
    StartFailure (..),
    StartReason (..),
    StartSettings (..),
    StartTiming (..),
    defaultStartSettings,
    withCardanoNode,
    withRestartableNode,
    withRestartableNodeUsing,
 )
import Cardano.Node.Client.E2E.NodeStart (
    awaitNode,
    genesisHorizon,
    logTail,
    tooLateForEmptyChain,
 )
import Cardano.Node.Client.E2E.OwnedProcess (
    Ending (..),
    OwnedProcess,
    ownedPid,
    spawnOwned,
    stopOwned,
 )
import Cardano.Node.Client.E2E.Setup (devnetMagic, genesisDir)
import Cardano.Node.Client.N2C.Connection (
    newLSQChannel,
    newLTxSChannel,
    runNodeClient,
 )
import Cardano.Node.Client.N2C.LocalStateQuery (queryLSQ)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Exception (
    IOException,
    SomeException,
    bracket,
    finally,
    fromException,
    try,
 )
import Control.Monad (filterM, forever)
import Data.Aeson (Value (..), eitherDecodeFileStrict)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.Char (isDigit)
import Data.Either (fromRight)
import Data.List (isInfixOf, isPrefixOf, stripPrefix, tails)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime, addUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (
    posixSecondsToUTCTime,
    utcTimeToPOSIXSeconds,
 )
import Data.Time.Format (defaultTimeLocale, formatTime)
import GHC.Clock (getMonotonicTime)
import GHC.IO.Handle (hDuplicate, hDuplicateTo)
import Ouroboros.Consensus.Ledger.Query (Query (GetChainBlockNo))
import System.Directory (
    createDirectory,
    findExecutable,
    listDirectory,
    removePathForcibly,
 )
import System.Environment (getEnv, lookupEnv, setEnv, unsetEnv)
import System.FilePath ((</>))
import System.IO (
    IOMode (WriteMode),
    hClose,
    hFlush,
    hPutStr,
    hSetEncoding,
    mkTextEncoding,
    openFile,
    stderr,
    withFile,
 )
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (
    ownerModes,
    setFileMode,
 )
import System.Posix.Signals (sigKILL, signalProcess)
import System.Posix.Types (ProcessID)
import System.Timeout (timeout)
import Test.Hspec (
    Expectation,
    Spec,
    around,
    describe,
    expectationFailure,
    it,
    shouldBe,
 )

spec :: Spec
spec = describe "devnet start" $ do
    describe "the chain that can no longer begin" $ do
        let start = posixSecondsToUTCTime 1_000_000
            after seconds = addUTCTime seconds start
        it "an empty chain seen soon after its start may still begin" $
            map (tooLateForEmptyChain start 3 . after) [-4, 0, 3, 4]
                `shouldBe` [False, False, False, False]
        it "an empty chain seen well after its horizon never will" $
            map (tooLateForEmptyChain start 3 . after) [6, 60]
                `shouldBe` [True, True]
        it "the horizon is the genesis's own, not a fixed one" $
            tooLateForEmptyChain start 600 (after 60) `shouldBe` False
        it "the horizon of the devnet genesis is 30 slots of 0.1 s" $ do
            gDir <- genesisDir
            genesisHorizon (gDir </> "shelley-genesis.json")
                >>= (`shouldBe` 3)
        it "another genesis has another horizon" $
            withSystemTempDirectory "horizon" $ \dir -> do
                let genesis = dir </> "shelley-genesis.json"
                writeFile
                    genesis
                    "{\"securityParam\":100,\"activeSlotsCoeff\":0.5,\"slotLength\":1}"
                genesisHorizon genesis >>= (`shouldBe` 600)
    describe "one wait of a start" $ do
        it "a node that ended just before its step succeeded fails the start" $
            withWaitedNode $ \node logPath now -> do
                outcome <-
                    attempt 20 $
                        awaitNode node logPath now now Nothing NoSocket 10 $ do
                            -- let the first look at the process pass, then
                            -- end it and succeed before the next one
                            threadDelay 30_000
                            signalProcess sigKILL (ownedPid node)
                            untilEnded (ownedPid node)
                failure <- startFailureOf outcome
                startReason failure `shouldBe` NodeEnded (Signalled 9)
        it "a limit below zero is a limit of zero, not none" $
            withWaitedNode $ \node logPath now -> do
                (seconds, outcome) <-
                    timed $
                        attempt 20 $
                            awaitNode node logPath now now Nothing NoSocket (-10) $
                                forever (threadDelay 1_000_000)
                failure <- startFailureOf outcome
                startReason failure `shouldBe` NoSocket 0
                (seconds < 5, seconds) `shouldBe` (True, seconds)
        it "a log that is not plain text can be printed in any encoding" $
            withSystemTempDirectory "log" $ \dir -> do
                let logPath = dir </> "node.log"
                    printed = dir </> "printed"
                -- a letter outside ASCII, and a byte that is not UTF-8
                BS.writeFile logPath "caf\195\169 \255 end\n"
                logged <- logTail logPath
                withFile printed WriteMode $ \handle -> do
                    mkTextEncoding "ASCII" >>= hSetEncoding handle
                    hPutStr handle (unlines logged)
                last logged `shouldBe` "caf\\233 \\65533 end"
    around withPrivateTmp $ do
        it "a node that exits at once fails the start with its exit code and log" $
            \root ->
                failsFast
                    root
                    "echo said-before-leaving; exit 3"
                    (Exited 3, "exit code 3")
                    "said-before-leaving"
        it "a node killed by a signal fails the start with the signal" $ \root ->
            failsFast
                root
                "echo about-to-be-killed; kill -KILL $$"
                (Signalled 9, "signal 9")
                "about-to-be-killed"
        it "a node that ends after its socket appeared fails the start" $ \root ->
            failsFast
                root
                "touch \"$socket\"; echo socket-made; sleep 600 & sleep 1; exit 7"
                (Exited 7, "exit code 7")
                "socket-made"
        it "the real node refusing a too long socket path says so" longSocketPath
        it "a node that never opens its socket fails at the limit" neverOpens
        it "a node that never answers on its socket fails at the limit" neverAnswers
        it "a node ready 4 s late works as before" promptEnough
        it "a chain missed by 10 s is started once more" $ \root ->
            -- the second chain begins later than this limit is long, so
            -- the limit must count from the chain start
            startsAgain
                (withRestartableNodeUsing defaultStartSettings{socketLimit = 15})
                root
                10
        it "a node slower than 30 s is waited for, then started once more" $
            \root -> startsAgain withRestartableNode root 36
        it "a chain missed twice fails with both times" missedTwice
        it "a restart that finds no block, or no node, fails too" restarts

-- | A node that only fails: the start must fail within seconds, having launched it once.
failsFast :: FilePath -> String -> (Ending, String) -> String -> Expectation
failsFast root body (ending, said) line = do
    gDir <- genesisDir
    before <- listDirectory root
    withFakeNode root body $ \launches -> do
        (seconds, outcome) <-
            timed $
                attempt 60 $
                    withCardanoNode gDir $
                        \_ _ -> pure ()
        failure <- startFailureOf outcome
        startReason failure `shouldBe` NodeEnded ending
        logHas failure (== line)
        containsAll (show failure) [said, line]
        (seconds < 5, seconds) `shouldBe` (True, seconds)
        launches >>= (`shouldBe` 1)
    nothingLeft root ("fake" : before)

longSocketPath :: FilePath -> Expectation
longSocketPath root = do
    gDir <- genesisDir
    let deep = root </> replicate 100 'x'
    createDirectory deep
    (seconds, outcome) <-
        timed $
            withEnv "TMPDIR" deep $
                attempt 60 $
                    withCardanoNode gDir $
                        \_ _ -> pure ()
    failure <- startFailureOf outcome
    startReason failure `shouldBe` NodeEnded (Exited 1)
    logHas failure ("path is too long" `isInfixOf`)
    containsAll (show failure) ["exit code 1", "path is too long"]
    (seconds < 20, seconds) `shouldBe` (True, seconds)
    listDirectory deep >>= (`shouldBe` [])

neverOpens :: FilePath -> Expectation
neverOpens root = do
    gDir <- genesisDir
    before <- listDirectory root
    withFakeNode root "echo still-thinking; exec sleep 600" $ \launches -> do
        (seconds, outcome) <-
            timed
                $ attempt 60
                $ withRestartableNodeUsing
                    defaultStartSettings{socketLimit = 3}
                    gDir
                $ \_ -> pure ()
        failure <- startFailureOf outcome
        startReason failure `shouldBe` NoSocket 3
        logHas failure (== "still-thinking")
        containsAll (show failure) ["no socket", "still-thinking"]
        waited <- numberAfter "waited " (show failure)
        -- the limit counts from the chain start, some 4 s after the launch:
        -- so the failure is no sooner than that, whatever the text says
        (waited >= 6.5, waited) `shouldBe` (True, waited)
        (seconds >= 6.5, seconds < 20, seconds) `shouldBe` (True, True, seconds)
        launches >>= (`shouldBe` 1)
    nothingLeft root ("fake" : before)

-- | A node that is alive, has its socket, and answers nothing.
neverAnswers :: FilePath -> Expectation
neverAnswers root = do
    gDir <- genesisDir
    before <- listDirectory root
    withFakeNode root "touch \"$socket\"; echo socket-made; exec sleep 600" $
        \launches -> do
            (seconds, outcome) <-
                timed
                    $ attempt 60
                    $ withRestartableNodeUsing
                        defaultStartSettings{firstBlockLimit = 5}
                        gDir
                    $ \_ -> pure ()
            failure <- startFailureOf outcome
            startReason failure `shouldBe` NoFirstBlock 5
            logHas failure (== "socket-made")
            containsAll (show failure) ["no first block", "socket-made"]
            waited <- numberAfter "waited " (show failure)
            (waited >= 8.5, waited) `shouldBe` (True, waited)
            (seconds >= 8.5, seconds < 25, seconds) `shouldBe` (True, True, seconds)
            launches >>= (`shouldBe` 1)
    nothingLeft root ("fake" : before)

promptEnough :: FilePath -> Expectation
promptEnough root = do
    gDir <- genesisDir
    delayed <- delayedNode "4"
    withFakeNode root delayed $ \launches -> do
        (_, printed) <-
            capturingStderr root $
                attemptOrFail 90 $
                    withCardanoNode gDir $
                        \sock _ -> chainGrows sock
        secondStarts printed `shouldBe` 0
        launches >>= (`shouldBe` 1)

{- | Every launch is late by the same delay, as on a slow machine: the
first chain is missed, the second begins late enough. The caller gets
the start time of the second.
-}
startsAgain ::
    (FilePath -> (RestartableNode -> IO ()) -> IO ()) ->
    FilePath ->
    Int ->
    Expectation
startsAgain start root delay = do
    gDir <- genesisDir
    delayed <- delayedNode (show delay)
    withFakeNode root delayed $ \launches -> do
        called <- posixMs
        (_, printed) <-
            capturingStderr root $
                attemptOrFail 200 $
                    start gDir $ \node -> do
                        chainGrows (nodeSocket node)
                        -- later than the first chain start, which was 5 s after the call
                        nodeStartMs node - called
                            > fromIntegral delay * 1_000
                            `shouldBe` True
                        genesisStartsAt node
        secondStarts printed `shouldBe` 1
        needed <- numberAfter "(socket " printed
        (needed >= fromIntegral delay, needed) `shouldBe` (True, needed)
        ahead <- numberAfter "chain start " printed
        (ahead > needed, needed, ahead) `shouldBe` (True, needed, ahead)
        launches >>= (`shouldBe` 2)

missedTwice :: FilePath -> Expectation
missedTwice root = do
    gDir <- genesisDir
    before <- listDirectory root
    real <- realNode
    -- different delays, so that one time given twice shows
    let body =
            "if [ \"$(wc -l < \"$launches\")\" -eq 1 ]; then sleep 8; else sleep 30; fi\n"
                <> "exec "
                <> real
                <> " \"$@\""
    withFakeNode root body $ \launches -> do
        (outcome, printed) <-
            capturingStderr root $
                attempt 150 $
                    withCardanoNode gDir $
                        \_ _ -> pure ()
        failure <- startFailureOf outcome
        case startReason failure of
            ChainPassed first second ->
                ( socketAfter first >= 8
                , socketAfter second >= 30
                , chainStartedAfter second > socketAfter first
                )
                    `shouldBe` (True, True, True)
            other -> expectationFailure ("another reason: " <> show other)
        let text = show failure
        containsAll
            text
            ["can no longer make a block", "chain began ", "last 50 lines"]
        earlier <- numberAfter "first start: socket " text
        later <- numberAfter "second start: socket " text
        (earlier >= 8, later >= 30, later - earlier > 10, earlier, later)
            `shouldBe` (True, True, True, earlier, later)
        logHas failure ("[20" `isPrefixOf`)
        secondStarts printed `shouldBe` 1
        launches >>= (`shouldBe` 2)
    nothingLeft root ("fake" : "stderr" : before)

restarts :: FilePath -> Expectation
restarts root = do
    gDir <- genesisDir
    path <- getEnv "PATH"
    let gone = root </> "gone"
    createDirectory gone
    writeScript (gone </> "cardano-node") "#!/bin/sh\necho gone-again\nexit 9\n"
    flip finally (setEnv "PATH" path)
        $ attemptOrFail 120
        $ withRestartableNodeUsing
            defaultStartSettings{firstBlockLimit = 10}
            gDir
        $ \node -> do
            emptied <-
                attempt 60 $
                    restartNodeWith node $ do
                        -- an empty chain can no longer begin once
                        -- its horizon has passed
                        threadDelay 6_000_000
                        removePathForcibly (nodeDbDir node)
                        createDirectory (nodeDbDir node)
            silent <- startFailureOf emptied
            startReason silent `shouldBe` NoFirstBlock 10
            logHas silent ("[20" `isPrefixOf`)
            containsAll (show silent) ["no first block", "last 50 lines"]
            (seconds, ended) <-
                timed $
                    attempt 60 $
                        restartNodeWith node $
                            setEnv "PATH" (gone <> ":" <> path)
            gave <- startFailureOf ended
            startReason gave `shouldBe` NodeEnded (Exited 9)
            logHas gave (== "gone-again")
            containsAll (show gave) ["exit code 9", "gone-again"]
            (seconds < 10, seconds) `shouldBe` (True, seconds)

-- | Run an example with @TMPDIR@ pointed at a fresh root.
withPrivateTmp :: (FilePath -> IO ()) -> IO ()
withPrivateTmp action =
    withSystemTempDirectory "ds" $ \root ->
        withEnv "TMPDIR" root (action root)

withEnv :: String -> String -> IO a -> IO a
withEnv name value action =
    bracket (lookupEnv name) restore $ \_ -> do
        setEnv name value
        action
  where
    restore = maybe (unsetEnv name) (setEnv name)

{- | Put a @cardano-node@ script first on @PATH@. Its body sees
@$socket@, the socket path it was given, and @$launches@, the file that
holds one line per launch; the action is handed the count of launches.
-}
withFakeNode :: FilePath -> String -> (IO Int -> IO a) -> IO a
withFakeNode root body action = do
    let fake = root </> "fake"
        launches = fake </> "launches"
    createDirectory fake
    BS.writeFile launches ""
    writeScript (fake </> "cardano-node") $
        unlines
            [ "#!/bin/sh"
            , "launches=" <> launches
            , "echo launched >> \"$launches\""
            , "previous="
            , "for argument in \"$@\"; do"
            , "  [ \"$previous\" = --socket-path ] && socket=$argument"
            , "  previous=$argument"
            , "done"
            , body
            ]
    path <- getEnv "PATH"
    withEnv "PATH" (fake <> ":" <> path) $
        action (length . BS8.lines <$> BS.readFile launches)

writeScript :: FilePath -> String -> IO ()
writeScript file text = do
    writeFile file text
    setFileMode file ownerModes

realNode :: IO FilePath
realNode =
    findExecutable "cardano-node"
        >>= maybe (fail "no cardano-node on PATH") pure

delayedNode :: String -> IO String
delayedNode seconds = do
    real <- realNode
    pure ("sleep " <> seconds <> "\nexec " <> real <> " \"$@\"")

{- | Run a start under a bound of its own, so that a start that waits for
ever fails the example. The bound's own interruption is not caught.
-}
attempt :: Int -> IO a -> IO (Either SomeException (Maybe a))
attempt seconds action = try (timeout (seconds * 1_000_000) action)

attemptOrFail :: Int -> IO () -> IO ()
attemptOrFail seconds action =
    attempt seconds action >>= \case
        Right (Just ()) -> pure ()
        Right Nothing ->
            expectationFailure $
                "still waiting after " <> show seconds <> " s"
        Left e -> expectationFailure (show e)

{- | A process standing for a node in one wait: the process, the path of
its empty log, and the present time.
-}
withWaitedNode :: (OwnedProcess -> FilePath -> UTCTime -> IO a) -> IO a
withWaitedNode action =
    withSystemTempDirectory "wait" $ \dir -> do
        let logPath = dir </> "node.log"
        BS.writeFile logPath ""
        withFile "/dev/null" WriteMode $ \devNull ->
            bracket (spawnOwned "sleep" ["600"] devNull) stopOwned $ \node ->
                getCurrentTime >>= action node logPath

-- | Wait until the process has ended, without taking its status.
untilEnded :: ProcessID -> IO ()
untilEnded pid = do
    stat <-
        try (BS.readFile ("/proc/" <> show pid <> "/stat")) ::
            IO (Either IOException BS.ByteString)
    case stat of
        Right text
            | BS8.take 3 (BS8.dropWhile (/= ')') text) /= ") Z" ->
                threadDelay 1_000 >> untilEnded pid
        _ -> pure ()

-- | The typed failure the start raised; anything else fails the example.
startFailureOf :: Either SomeException (Maybe a) -> IO StartFailure
startFailureOf = \case
    Left e
        | Just failure <- fromException e -> pure failure
        | otherwise -> fail ("not a StartFailure: " <> show e)
    Right Nothing -> fail "the start was still waiting at the example's bound"
    Right (Just _) -> fail "the start succeeded"

{- | The failure carries the end of the node's own log, and prints it: its
heading, then among the lines one that only that log has.
-}
logHas :: StartFailure -> (String -> Bool) -> Expectation
logHas failure wanted = case startLog failure of
    "last 50 lines of the node log:" : logged
        | any wanted logged
        , startLog failure `isInfixOf` lines (show failure) ->
            pure ()
    _ ->
        expectationFailure $
            "the node's own lines are missing in:\n" <> show failure

-- | The number that follows the label, where the text first has it.
numberAfter :: String -> String -> IO Double
numberAfter label text =
    case [ takeWhile numeral rest
         | suffix <- tails text
         , Just rest <- [stripPrefix label suffix]
         ] of
        digits@(_ : _) : _ -> pure (read digits)
        _ -> fail ("no number after " <> show label <> " in:\n" <> text)
  where
    numeral c = isDigit c || c == '.'

containsAll :: String -> [String] -> Expectation
containsAll text expected =
    case filter (not . (`isInfixOf` text)) expected of
        [] -> pure ()
        missing ->
            expectationFailure $
                "missing " <> show missing <> " in:\n" <> text

timed :: IO a -> IO (Double, a)
timed action = do
    begin <- getMonotonicTime
    result <- action
    end <- getMonotonicTime
    pure (end - begin, result)

posixMs :: IO Integer
posixMs = floor . (* 1_000) . utcTimeToPOSIXSeconds <$> getCurrentTime

-- | The action's result and what it wrote on this process's standard error.
capturingStderr :: FilePath -> IO a -> IO (a, String)
capturingStderr root action = do
    let file = root </> "stderr"
    result <-
        bracket (hDuplicate stderr) hClose $ \saved -> do
            capture <- openFile file WriteMode
            hFlush stderr
            hDuplicateTo capture stderr
            action
                `finally` (hFlush stderr >> hDuplicateTo saved stderr >> hClose capture)
    printed <- BS8.unpack <$> BS.readFile file
    pure (result, printed)

secondStarts :: String -> Int
secondStarts = length . filter ("starting once more" `isInfixOf`) . lines

-- | A chain that works: its block number rises.
chainGrows :: FilePath -> IO ()
chainGrows sock = do
    lsq <- newLSQChannel 16
    ltxs <- newLTxSChannel 16
    withAsync (runNodeClient devnetMagic sock lsq ltxs) $ \_ -> do
        earlier <- queryLSQ lsq GetChainBlockNo
        threadDelay 1_000_000
        later <- queryLSQ lsq GetChainBlockNo
        (later > earlier) `shouldBe` True

-- | Both genesis files of the run carry the start time the caller was given.
genesisStartsAt :: RestartableNode -> IO ()
genesisStartsAt node = do
    let field name file =
            eitherDecodeFileStrict (nodeRunDir node </> file) >>= \case
                Right (Object o) -> pure (KeyMap.lookup name o)
                other -> fail ("unreadable " <> file <> ": " <> show other)
        seconds = fromIntegral (nodeStartMs node) / 1_000
    byron <- field "startTime" "byron-genesis.json"
    -- a whole second by design: a genesis file holds no fraction
    nodeStartMs node `mod` 1_000 `shouldBe` 0
    byron `shouldBe` Just (Number seconds)
    shelley <- field "systemStart" "shelley-genesis.json"
    shelley
        `shouldBe` Just
            ( String . T.pack $
                formatTime
                    defaultTimeLocale
                    "%Y-%m-%dT%H:%M:%SZ"
                    (posixSecondsToUTCTime (realToFrac seconds))
            )

{- | The private root holds nothing the run made, and no process of the
run is left. A process is the run's when its command line or
environment names the root.
-}
nothingLeft :: FilePath -> [FilePath] -> Expectation
nothingLeft root expected = do
    entries <- listDirectory root
    filter (`notElem` expected) entries `shouldBe` []
    pids <- filter (all isDigit) <$> listDirectory "/proc"
    self <- BS.readFile "/proc/self/stat"
    let selfPid = BS8.unpack (BS8.takeWhile (/= ' ') self)
    left <- filterM (names root) (filter (/= selfPid) pids)
    left `shouldBe` []
  where
    names directory pid = do
        let readProc file =
                fromRight ""
                    <$> (try (BS.readFile ("/proc" </> pid </> file)) :: IO (Either IOException BS.ByteString))
        cmdline <- readProc "cmdline"
        environ <- readProc "environ"
        pure (BS8.pack directory `BS.isInfixOf` (cmdline <> "\0" <> environ))
