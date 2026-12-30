module Main (main) where

import System.Environment (lookupEnv)
import Test.Hspec (Spec, hspec)

import Cardano.Node.Client.E2E.AssetDisclosureSpec qualified as AssetDisclosureSpec
import Cardano.Node.Client.E2E.AssetQuerySpec qualified as AssetQuerySpec
import Cardano.Node.Client.E2E.AssetRestartSpec qualified as AssetRestartSpec
import Cardano.Node.Client.E2E.ChainSyncSpec qualified as ChainSyncSpec
import Cardano.Node.Client.E2E.DevnetIsolationSpec qualified as DevnetIsolationSpec
import Cardano.Node.Client.E2E.DevnetStartSpec qualified as DevnetStartSpec
import Cardano.Node.Client.E2E.GovernanceEnactmentSpec qualified as GovernanceEnactmentSpec
import Cardano.Node.Client.E2E.HorizonSpec qualified as HorizonSpec
import Cardano.Node.Client.E2E.Issue97ReproSpec qualified as Issue97ReproSpec
import Cardano.Node.Client.E2E.N2CFullSpec qualified as N2CFullSpec
import Cardano.Node.Client.E2E.NodeDiesWithLauncherSpec qualified as NodeDiesWithLauncherSpec
import Cardano.Node.Client.E2E.PV11GovernanceSpec qualified as PV11GovernanceSpec
import Cardano.Node.Client.E2E.Protocol11GenesisSpec qualified as Protocol11GenesisSpec
import Cardano.Node.Client.E2E.ProviderSpec qualified as ProviderSpec
import Cardano.Node.Client.E2E.RestartHookSpec qualified as RestartHookSpec
import Cardano.Node.Client.E2E.UTxOIndexerReconnectSpec qualified as UTxOIndexerReconnectSpec

main :: IO ()
main = do
    helper <- lookupEnv NodeDiesWithLauncherSpec.holdVariable
    case helper of
        Just what -> NodeDiesWithLauncherSpec.hold what
        Nothing -> hspec specs

specs :: Spec
specs = do
    ProviderSpec.spec
    ChainSyncSpec.spec
    N2CFullSpec.spec
    UTxOIndexerReconnectSpec.spec
    AssetQuerySpec.spec
    AssetDisclosureSpec.spec
    AssetRestartSpec.spec
    HorizonSpec.spec
    Issue97ReproSpec.spec
    PV11GovernanceSpec.spec
    Protocol11GenesisSpec.spec
    GovernanceEnactmentSpec.spec
    DevnetIsolationSpec.spec
    DevnetStartSpec.spec
    RestartHookSpec.spec
    NodeDiesWithLauncherSpec.spec
