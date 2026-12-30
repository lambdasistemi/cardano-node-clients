{-# LANGUAGE DataKinds #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NumericUnderscores #-}
{-# LANGUAGE OverloadedStrings #-}

{- |
Module      : Cardano.Node.Client.E2E.Protocol11GenesisSpec
Description : E2E test for a devnet that starts at protocol version 11
License     : Apache-2.0
-}
module Cardano.Node.Client.E2E.Protocol11GenesisSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently)
import Control.Exception (ErrorCall (..), SomeException, try)
import Data.Aeson (Value (..), toJSON)
import Data.Aeson.KeyMap qualified as KM
import Data.List (isInfixOf)
import Lens.Micro ((^.))
import System.Directory (copyFile, createDirectory, listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec (Expectation, Spec, describe, it, shouldBe, shouldThrow)

import Cardano.Ledger.Api (PParams, coinTxOutL)
import Cardano.Ledger.Api.PParams (ppProtocolVersionL)
import Cardano.Ledger.BaseTypes (ProtVer (..), natVersion)
import Cardano.Ledger.Coin (Coin (..))
import Cardano.Ledger.Conway (ConwayEra)

import Cardano.Node.Client.E2E.PV11GovernanceSpec (
    settlesScriptSpend,
 )
import Cardano.Node.Client.E2E.PlominScript (protocol11Script)
import Cardano.Node.Client.E2E.Setup (
    DevnetConfig (..),
    PV11Route (..),
    TargetPV (..),
    assertPV11Enacted,
    defaultDevnetConfig,
    ensurePV11,
    genesisAddr,
    genesisDir,
    genesisDirProtocol11,
    withDevnetConfig,
    withDevnetFromGenesis,
 )
import Cardano.Node.Client.N2C.Provider (mkN2CProvider)
import Cardano.Node.Client.N2C.Types (LSQChannel, LTxSChannel)
import Cardano.Node.Client.Provider (
    Provider,
    queryProtocolParams,
    queryUTxOs,
 )

spec :: Spec
spec = describe "devnet that starts at protocol version 11" $ do
    it "reports version 11 at its first successful parameter query" $
        fromProtocol11 $ \lsq _ -> do
            pp <- firstParameters (mkN2CProvider lsq)
            let ProtVer major _ = pp ^. ppProtocolVersionL
            major `shouldBe` natVersion @11
            hasMadeNoTransaction lsq

    it "passes assertPV11Enacted" $
        fromProtocol11 $ \lsq _ ->
            assertPV11Enacted (mkN2CProvider lsq)

    it "has the parameters of a chain that enactPV11Transition moved to version 11" $ do
        version10 <- genesisDir
        (started, (route, enacted)) <-
            concurrently
                ( fromProtocol11 $ \lsq _ ->
                    firstParameters (mkN2CProvider lsq)
                )
                ( withDevnetFromGenesis version10 $ \lsq ltxs ->
                    (,)
                        <$> ensurePV11 lsq ltxs
                        <*> queryProtocolParams (mkN2CProvider lsq)
                )
        route `shouldBe` EnactedPV11
        differences started enacted `shouldBe` []
        started `shouldBe` enacted

    it "settles a transaction that runs a PlutusV3 script of version 11" $
        fromProtocol11 (settlesScriptSpend protocol11Script)

    it "is not sent the governance transition" $ do
        genesis <- genesisDirProtocol11
        withDevnetConfig
            defaultDevnetConfig
                { devnetTargetPV = PV11
                , devnetGenesisDir = Just genesis
                }
            $ \lsq ltxs -> do
                hasMadeNoTransaction lsq
                ensurePV11 lsq ltxs >>= (`shouldBe` StartedAtPV11)
                hasMadeNoTransaction lsq

    it "is refused when its genesis lacks the version 11 cost model" $
        withoutCostModel $ \genesis ->
            withDevnetFromGenesis genesis ensurePV11
                `shouldThrow` \(ErrorCall why) ->
                    "expected 350 PlutusV3" `isInfixOf` why

-- | A devnet from the genesis that starts at version 11, untouched.
fromProtocol11 :: (LSQChannel -> LTxSChannel -> IO a) -> IO a
fromProtocol11 action = do
    genesis <- genesisDirProtocol11
    withDevnetFromGenesis genesis action

{- | The genesis funds are still the one output the genesis made.
Every step of the governance transition spends it.
-}
hasMadeNoTransaction :: LSQChannel -> Expectation
hasMadeNoTransaction lsq = do
    utxos <- queryUTxOs (mkN2CProvider lsq) genesisAddr
    map ((^. coinTxOutL) . snd) utxos
        `shouldBe` [Coin 30_000_000_000_000_000]

-- | The answer of the first parameter query that succeeds.
firstParameters :: Provider IO -> IO (PParams ConwayEra)
firstParameters provider = go (30 :: Int)
  where
    go left =
        try (queryProtocolParams provider) >>= \case
            Right pp -> pure pp
            Left why
                | left == 0 ->
                    fail ("no parameters: " <> show (why :: SomeException))
                | otherwise -> threadDelay 500_000 >> go (left - 1)

-- | The parameters two chains disagree on, by name, with both values.
differences ::
    PParams ConwayEra ->
    PParams ConwayEra ->
    [(String, Maybe Value, Maybe Value)]
differences one other =
    [ (show key, KM.lookup key a, KM.lookup key b)
    | key <- KM.keys (KM.union a b)
    , KM.lookup key a /= KM.lookup key b
    ]
  where
    a = fields one
    b = fields other
    fields pp = case toJSON pp of
        Object o -> o
        v -> KM.singleton "not an object" v

{- | The version 11 genesis with the Alonzo file of the version 10
one, which has no 350-entry PlutusV3 cost model.
-}
withoutCostModel :: (FilePath -> IO a) -> IO a
withoutCostModel action =
    withSystemTempDirectory "g11" $ \dir -> do
        eleven <- genesisDirProtocol11
        ten <- genesisDir
        let keys = "delegate-keys"
            alonzo = "alonzo-genesis.json"
        createDirectory (dir </> keys)
        files <- filter (/= keys) <$> listDirectory eleven
        keyFiles <- map (keys </>) <$> listDirectory (eleven </> keys)
        mapM_
            (\name -> copyFile (eleven </> name) (dir </> name))
            (files <> keyFiles)
        copyFile (ten </> alonzo) (dir </> alonzo)
        action dir
