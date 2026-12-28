{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

{- |
Module      : Cardano.Node.Client.E2E.NodeStart
Description : Waiting for a devnet node, and saying why it did not start
License     : Apache-2.0

The waits of a devnet start and the one failure they raise. Every wait
ends: the node may end first, or the wait may reach its limit.

A devnet chain begins at a time fixed before the node is launched, and
its only producer is that node. From an empty chain the node can look
'genesisHorizon' ahead: once that much time has passed since the chain
began and the chain is still empty, no block can ever be made.
-}
module Cardano.Node.Client.E2E.NodeStart (
    -- * Limits
    StartSettings (..),
    defaultStartSettings,

    -- * The failure
    StartFailure (..),
    StartReason (..),
    StartTiming (..),

    -- * Waiting
    awaitNode,
    startFailed,
    awaitSocket,
    FirstBlock (..),
    awaitFirstBlock,

    -- * A chain that can no longer begin
    genesisHorizon,
    tooLateForEmptyChain,

    -- * The node log
    logTail,
) where

import Cardano.Ledger.BaseTypes (PositiveUnitInterval, unboundRational)
import Cardano.Node.Client.E2E.OwnedProcess (
    Ending (..),
    OwnedProcess,
    pollOwned,
 )
import Cardano.Node.Client.N2C.Connection (
    newLSQChannel,
    newLTxSChannel,
    runNodeClient,
 )
import Cardano.Node.Client.N2C.LocalStateQuery (queryLSQ)
import Cardano.Node.Client.Types (Block)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Exception (
    Exception,
    IOException,
    SomeAsyncException (..),
    SomeException,
    fromException,
    throwIO,
    try,
    tryJust,
 )
import Control.Monad (unless)
import Data.Aeson (eitherDecodeFileStrict, withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.ByteString qualified as BS
import Data.Char (isAscii, ord)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.Encoding.Error qualified as T
import Data.Time.Clock (
    NominalDiffTime,
    UTCTime,
    addUTCTime,
    diffUTCTime,
    getCurrentTime,
 )
import Numeric (showFFloat)
import Ouroboros.Consensus.Ledger.Query (Query (GetChainPoint))
import Ouroboros.Network.Block qualified as Network
import Ouroboros.Network.Magic (NetworkMagic)
import Ouroboros.Network.Point qualified as Network.Point
import System.Directory (doesFileExist)
import System.Timeout (timeout)

{- | How long a start may take, step by step. A limit below zero is
zero.
-}
data StartSettings = StartSettings
    { socketLimit :: NominalDiffTime
    -- ^ for the node socket to appear, counted from the launch or from
    -- the chain start, whichever is later
    , firstBlockLimit :: NominalDiffTime
    -- ^ then for the node to show its first block
    }
    deriving stock (Eq, Show)

-- | Three minutes for each step: a loaded machine is slow, not broken.
defaultStartSettings :: StartSettings
defaultStartSettings =
    StartSettings{socketLimit = 180, firstBlockLimit = 180}

-- | Why a start failed.
data StartReason
    = -- | the node's process ended
      NodeEnded Ending
    | -- | no socket within the limit
      NoSocket NominalDiffTime
    | -- | a socket, but no block within the limit
      NoFirstBlock NominalDiffTime
    | -- | ready too late for its chain twice: first and second start
      ChainPassed StartTiming StartTiming
    deriving stock (Eq, Show)

-- | The times of one start, reported when its node was ready too late.
data StartTiming = StartTiming
    { chainStartedAt :: UTCTime
    -- ^ when the chain began
    , chainStartedAfter :: NominalDiffTime
    -- ^ how long after the launch that was
    , socketAfter :: NominalDiffTime
    -- ^ how long after the launch the socket appeared
    }
    deriving stock (Eq, Show)

{- | A devnet node that did not start. 'show' gives the whole account:
the reason, how long the start waited, and the end of the node log.
-}
data StartFailure = StartFailure
    { startReason :: StartReason
    , startWaited :: NominalDiffTime
    -- ^ from the launch of the failing start to the failure
    , startAfter :: Maybe StartTiming
    -- ^ set when this was a second start: what made the first too late
    , startLog :: [String]
    -- ^ the last lines of the node log, or why there are none
    }

instance Show StartFailure where
    show failure =
        unlines $
            ["cardano-node did not start: " <> reason (startReason failure)]
                <> [ "this was the second start; the first was too late for its chain ("
                    <> late first
                    <> ")"
                   | Just first <- [startAfter failure]
                   ]
                <> ["waited " <> seconds (startWaited failure)]
                <> startLog failure
      where
        reason = \case
            NodeEnded (Exited code) ->
                "the node ended (exit code " <> show code <> ")"
            NodeEnded (Signalled signal) ->
                "the node ended (signal " <> show signal <> ")"
            NodeEnded Unknown ->
                "the node ended (its status is not known)"
            NoSocket limit ->
                "no socket within " <> seconds limit
            NoFirstBlock limit ->
                "no first block within " <> seconds limit
            ChainPassed first second ->
                "the node was ready too late both times, so its chain can no longer make a block"
                    <> "\nfirst start: "
                    <> late first
                    <> "\nsecond start: "
                    <> late second
        late start =
            "socket "
                <> seconds (socketAfter start)
                <> " after launch, chain began "
                <> seconds (chainStartedAfter start)
                <> " after launch, at "
                <> show (chainStartedAt start)

instance Exception StartFailure

-- | A duration to a tenth of a second.
seconds :: NominalDiffTime -> String
seconds d = showFFloat (Just 1) (realToFrac d :: Double) " s"

{- | Raise the 'StartFailure' of the start launched at @launched@,
with the end of the node log as it is now.
-}
startFailed ::
    FilePath -> UTCTime -> Maybe StartTiming -> StartReason -> IO a
startFailed logPath launched earlier reason = do
    now <- getCurrentTime
    logged <- logTail logPath
    throwIO
        StartFailure
            { startReason = reason
            , startWaited = diffUTCTime now launched
            , startAfter = earlier
            , startLog = logged
            }

{- | Wait for one step of a start while the node lives and within the
step's limit; otherwise raise the 'StartFailure' that says which.

A limit below zero is zero. It counts from now, or from the chain start
when that is still ahead: a node that is ready early opens its socket
only when its chain begins.
-}
awaitNode ::
    OwnedProcess ->
    -- | the node log
    FilePath ->
    -- | when this start launched the node
    UTCTime ->
    -- | when its chain begins
    UTCTime ->
    -- | the first start, when this is a second one
    Maybe StartTiming ->
    -- | the reason to give when the limit is reached
    (NominalDiffTime -> StartReason) ->
    -- | the limit
    NominalDiffTime ->
    IO a ->
    IO a
awaitNode node logPath launched chainStart earlier onLimit limit step = do
    now <- getCurrentTime
    let bounded = max 0 limit
        allowed = max 0 (diffUTCTime chainStart now) + bounded
    outcome <-
        timeout (ceiling (allowed * 1_000_000)) $
            race (awaitEnding node) step
    case outcome of
        -- the node may have ended since it was last looked at
        Just (Right a) ->
            pollOwned node >>= maybe (pure a) (failed . NodeEnded)
        Just (Left ending) -> failed (NodeEnded ending)
        -- a node that ended at the limit is reported as ended
        Nothing ->
            pollOwned node >>= failed . maybe (onLimit bounded) NodeEnded
  where
    failed = startFailed logPath launched earlier

awaitEnding :: OwnedProcess -> IO Ending
awaitEnding node =
    pollOwned node
        >>= maybe (threadDelay 100_000 >> awaitEnding node) pure

-- | Wait for the socket file, without a limit of its own.
awaitSocket :: FilePath -> IO ()
awaitSocket path = do
    exists <- doesFileExist path
    unless exists $ do
        threadDelay 100_000
        awaitSocket path

-- | What the first wait for a block found.
data FirstBlock
    = -- | the chain has a block
      BlockMade
    | -- | the chain is empty and can no longer begin
      ChainTooOld
    deriving stock (Eq, Show)

{- | Ask the node for its tip until it has a block, or until it answers
that it has none at a time when it never will. Without a limit of its
own.
-}
awaitFirstBlock ::
    NetworkMagic ->
    -- | when the chain began
    UTCTime ->
    -- | the chain's 'genesisHorizon'
    NominalDiffTime ->
    -- | the node socket
    FilePath ->
    IO FirstBlock
awaitFirstBlock magic chainStart horizon sock = do
    -- the time before asking: the answer describes a later moment
    asked <- getCurrentTime
    askTip magic sock >>= \case
        Just (Network.Point (Network.Point.At _)) -> pure BlockMade
        Just (Network.Point Network.Point.Origin)
            | tooLateForEmptyChain chainStart horizon asked ->
                pure ChainTooOld
        _ -> do
            threadDelay 100_000
            awaitFirstBlock magic chainStart horizon sock

-- | One question to the node; 'Nothing' when it does not answer.
askTip ::
    NetworkMagic ->
    FilePath ->
    IO (Maybe (Network.Point Block))
askTip magic sock = do
    lsq <- newLSQChannel 1
    ltxs <- newLTxSChannel 1
    answered <-
        tryJust synchronous $
            timeout 5_000_000 $
                race
                    (runNodeClient magic sock lsq ltxs)
                    (queryLSQ lsq GetChainPoint)
    pure $ case answered of
        Right (Just (Right point)) -> Just point
        _ -> Nothing
  where
    synchronous e = case fromException e of
        Just (SomeAsyncException _) -> Nothing
        Nothing -> Just (e :: SomeException)

{- | Whether a chain that is still empty at @asked@ can never have a
block: it began more than its horizon, and two seconds, before.
-}
tooLateForEmptyChain ::
    -- | when the chain began
    UTCTime ->
    -- | the chain's 'genesisHorizon'
    NominalDiffTime ->
    -- | when the chain was found empty
    UTCTime ->
    Bool
tooLateForEmptyChain chainStart horizon asked =
    asked > addUTCTime (horizon + 2) chainStart

{- | How far ahead of its tip the node can forge, read from a Shelley
genesis file: @3 * securityParam \/ activeSlotsCoeff@ slots.
-}
genesisHorizon :: FilePath -> IO NominalDiffTime
genesisHorizon file = do
    parsed <- eitherDecodeFileStrict file
    either unreadable pure $ parsed >>= parseEither horizon
  where
    unreadable why =
        ioError (userError ("cannot read " <> file <> ": " <> why))
    horizon = withObject "shelley genesis" $ \genesis -> do
        securityParam <- genesis .: "securityParam"
        active <- genesis .: "activeSlotsCoeff"
        slotLength <- genesis .: "slotLength"
        pure $
            fromRational
                ( 3
                    * toRational (securityParam :: Word)
                    / unboundRational (active :: PositiveUnitInterval)
                )
                * (slotLength :: NominalDiffTime)

{- | The last 50 lines of the node log, under a heading, or a line
saying why they cannot be shown. Never fails, and the lines are plain
ASCII, so that printing them cannot fail for want of an encoding:
any other character is shown as its number.
-}
logTail :: FilePath -> IO [String]
logTail path = map (concatMap ascii) <$> lastLines path
  where
    ascii c
        | isAscii c = [c]
        | otherwise = '\\' : show (ord c)

-- | 'logTail' before its lines are made plain ASCII.
lastLines :: FilePath -> IO [String]
lastLines path =
    try (BS.readFile path) >>= \case
        Left e ->
            pure ["the node log could not be read: " <> show (e :: IOException)]
        Right content -> do
            let logged = T.lines (T.decodeUtf8With T.lenientDecode content)
            pure $
                if null logged
                    then ["the node log is empty"]
                    else
                        "last 50 lines of the node log:"
                            : map T.unpack (drop (length logged - 50) logged)
