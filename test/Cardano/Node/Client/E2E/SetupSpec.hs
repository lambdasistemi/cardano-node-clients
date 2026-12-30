{-# LANGUAGE OverloadedStrings #-}

module Cardano.Node.Client.E2E.SetupSpec (spec) where

import Control.Monad (filterM)
import Data.Aeson (Value (..), decodeFileStrict, object, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.List (sort)
import System.Directory (listDirectory)
import System.FilePath ((</>))
import Test.Hspec (Spec, describe, it, shouldBe)

import Cardano.Node.Client.E2E.Setup (
    DevnetConfig (..),
    TargetPV (..),
    defaultDevnetConfig,
 )

spec :: Spec
spec = describe "Cardano.Node.Client.E2E.Setup" $ do
    it "decodes pparams-pv11-mainnet.json fixture correctly" $ do
        mVal <- decodeFileStrict "e2e-test/fixtures/pparams-pv11-mainnet.json"
        case mVal of
            Just (Object top) -> do
                case (KM.lookup "protocolVersion" top, KM.lookup "costModels" top) of
                    (Just (Object pv), Just (Object cm)) -> do
                        case (KM.lookup "major" pv, KM.lookup "PlutusV3" cm) of
                            (Just (Number 11), Just (Array v3)) ->
                                length v3 `shouldBe` 350
                            other ->
                                error $ "Unexpected PV or PlutusV3: " <> show other
                    other ->
                        error $ "Missing protocolVersion or costModels: " <> show other
            _ -> error "Failed to parse JSON fixture"

    it "has backward-compatible defaultDevnetConfig" $ do
        defaultDevnetConfig
            `shouldBe` DevnetConfig
                { devnetTargetPV = PV10
                , devnetGenesisDir = Nothing
                }

    it "starts at version 11 from a genesis that differs only where listed" $ do
        let ten = "e2e-test/genesis"
            eleven = "e2e-test/genesis-protocol-11"
            keys = "delegate-keys"
            inKeys dir = map (keys </>) <$> listDirectory (dir </> keys)
            allFiles dir = do
                names <- listDirectory dir
                (filter (/= keys) names <>) <$> inKeys dir
        names <- sort <$> allFiles ten
        allFiles eleven >>= (`shouldBe` names) . sort
        changed <-
            filterM
                ( \name ->
                    (/=)
                        <$> BS.readFile (ten </> name)
                        <*> BS.readFile (eleven </> name)
                )
                names
        changed
            `shouldBe` ["alonzo-genesis.json", "shelley-genesis.json"]

        Just shelley <- decodeFileStrict (ten </> "shelley-genesis.json")
        decodeFileStrict (eleven </> "shelley-genesis.json")
            >>= ( `shouldBe`
                    Just
                        ( within
                            "protocolParams"
                            ( KM.insert
                                "protocolVersion"
                                (object ["major" .= (11 :: Int), "minor" .= (0 :: Int)])
                            )
                            shelley
                        )
                )

        Just (Object production) <-
            decodeFileStrict "e2e-test/fixtures/pparams-pv11-mainnet.json"
        Object models <- field "costModels" production
        v3 <- field "PlutusV3" models
        limits <- field "maxTxExecutionUnits" production
        Just alonzo <- decodeFileStrict (ten </> "alonzo-genesis.json")
        decodeFileStrict (eleven </> "alonzo-genesis.json")
            >>= ( `shouldBe`
                    Just
                        ( KM.insert "maxTxExUnits" limits $
                            KM.insert
                                "extraConfig"
                                (object ["costModels" .= object ["PlutusV3" .= v3]])
                                alonzo
                        )
                )
  where
    within key change o = case KM.lookup key o of
        Just (Object inner) -> KM.insert key (Object (change inner)) o
        _ -> o
    field key o =
        maybe (fail ("no field " <> show key)) pure (KM.lookup key o)
