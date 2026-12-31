# Changelog

## 0.1.0.0

- Initial release
- N2C LocalStateQuery and LocalTxSubmission clients
- Provider and Submitter record-of-functions interfaces
- Transaction balancing utilities

## Unreleased

## [0.2.0.0](https://github.com/lambdasistemi/cardano-node-clients/compare/v0.1.4.0...v0.2.0.0) (2026-12-31)

### Breaking Changes

* drop Hooks, noHooks and spawnOwnedUsing; start with spawnOwned or spawnOwnedWith ([223e305](https://github.com/lambdasistemi/cardano-node-clients/commit/223e3055729c2541445e4c51ab7f38482f7089b8))

### Features

* **devnet:** support protocol version 11 and full PlutusV3 cost model (#188) ([a10cdb7](https://github.com/lambdasistemi/cardano-node-clients/commit/a10cdb73317a2b6d5375b216f72f40b71736e648))
* acquire Globals with N2C provider snapshot ([bb01006](https://github.com/lambdasistemi/cardano-node-clients/commit/bb010066cb8e5181534d2e1d48e5a4e785493fc7))
* index live outputs by policy ID and asset name ([ce16b6d](https://github.com/lambdasistemi/cardano-node-clients/commit/ce16b6da387e0ad53c834eee6d1408473e75bf4f))
* answer policy-and-asset queries on the utxo-indexer socket ([624c5e9](https://github.com/lambdasistemi/cardano-node-clients/commit/624c5e9f329240e2a1449b8960824d36ec13a905))
* asset answer states network, coverage and freshness ([1e39e66](https://github.com/lambdasistemi/cardano-node-clients/commit/1e39e66a602fc11c5fe1a47892c05e3e456665f1))
* **devnet:** run a hook while the restartable node is down ([9d3bc4f](https://github.com/lambdasistemi/cardano-node-clients/commit/9d3bc4ffbff9ee51b7bdabea69c2f8aeaa6bcd40))
* **utxo-indexer:** upgrade pre-asset stores in place and keep the asset index across restart ([dfdcd89](https://github.com/lambdasistemi/cardano-node-clients/commit/dfdcd8924cc837329234e350aaebb6bbc7249201))
* **utxo-indexer:** rebuild the asset index from the CLI and keep it across daemon restart ([bb4e3cc](https://github.com/lambdasistemi/cardano-node-clients/commit/bb4e3cccf43a6f7282e0bbf708fa7648d1c54047))
* **utxo-indexer:** record the store's build coverage and serve it on asset answers ([cf91e2b](https://github.com/lambdasistemi/cardano-node-clients/commit/cf91e2b86925bc0492e314275b6dd5a08b6857f2))
* add atomic indexed read views ([3dde6c7](https://github.com/lambdasistemi/cardano-node-clients/commit/3dde6c7fe68251171cb763c3858a103273b19898))
* serve atomic socket read views for #220 ([2c6ce05](https://github.com/lambdasistemi/cardano-node-clients/commit/2c6ce05f1a2be9f98de0e26d60339060736c1078))

### Bug Fixes

* **n2c:** recover LSQ callers from connection loss ([2726c00](https://github.com/lambdasistemi/cardano-node-clients/commit/2726c00029007b749da61d2ec585d22af4ee0c7b))
* **devnet:** stock committee arrangement blocks all governance enactment (#191) ([7c7e3d7](https://github.com/lambdasistemi/cardano-node-clients/commit/7c7e3d76e9668cf43eb407390f4e7e03cfd39ea1))
* decode stored outputs whose coin needs eight bytes ([7c5d10a](https://github.com/lambdasistemi/cardano-node-clients/commit/7c5d10a90e8c1a90dd641610acc61e460e22de22))
* **devnet:** unique per-run working directory ([638c70e](https://github.com/lambdasistemi/cardano-node-clients/commit/638c70e8002d6bcf10000fa4f0f482ef61779d0e))
* name both routes to the warm-boot no-intersection error ([09bbc49](https://github.com/lambdasistemi/cardano-node-clients/commit/09bbc49d7d84308fb51c5905ec74f01e0422be48))
* a devnet node dies with the launcher that started it ([bf9ae46](https://github.com/lambdasistemi/cardano-node-clients/commit/bf9ae466c651c7c0b2cd0d4bec97fd544c267abd))
* owned-process setup failures reach the caller; a platform without the kernel signal is covered ([579fc8b](https://github.com/lambdasistemi/cardano-node-clients/commit/579fc8b50a4adbca343b19d75b042c6a81d99196))
* the command runs only once its guardian is supervising ([1deb434](https://github.com/lambdasistemi/cardano-node-clients/commit/1deb434c98fcdb99666cc7a0f757542d5c7cae19))
* a start that fails part way releases what it opened and started ([5b7be47](https://github.com/lambdasistemi/cardano-node-clients/commit/5b7be4706717f34e33e8a0e24be2221f31a413ba))
* **n2c:** negotiate NodeToClientV_23 in standalone ChainSync ([1257f7f](https://github.com/lambdasistemi/cardano-node-clients/commit/1257f7fa85d0d33d64bcc27312e9716a25eee3bc))
* a devnet that does not start says why ([dc23657](https://github.com/lambdasistemi/cardano-node-clients/commit/dc2365746200f3d04cc64463799526208bb6e1b4))
* **devnet:** run no Haskell between the fork and the command of an owned command ([3bbda70](https://github.com/lambdasistemi/cardano-node-clients/commit/3bbda70fc4ee5c3b724ede9d3e5b16d70cf8822a))
* **devnet:** write the start byte only to a guardian's pipe ([83c9913](https://github.com/lambdasistemi/cardano-node-clients/commit/83c991311f7c944b5c7591debc1f51af990012e4))

## [0.1.4.0](https://github.com/lambdasistemi/cardano-node-clients/compare/v0.1.3.0...v0.1.4.0) (2026-07-10)

### Features

* **utxo-indexer:** factor withChainSyncFollower out of runDaemon ([5844654](https://github.com/lambdasistemi/cardano-node-clients/commit/5844654564a30b58ae48ec3ea22ddac8a512b4af))
* **utxo-indexer:** interest-set address filter on withChainSyncFollower ([daaad88](https://github.com/lambdasistemi/cardano-node-clients/commit/daaad8853c22230e795995b1a4fceba58c392798))
* **utxo-indexer:** csStartPoint on ChainSyncConfig honors cold-boot intersection ([0e73121](https://github.com/lambdasistemi/cardano-node-clients/commit/0e73121dc1df516b69d69bdd554b12bebd28d072))
* **utxo-indexer:** expose chain-sync block + tip tracers on withChainSyncFollower ([540c34e](https://github.com/lambdasistemi/cardano-node-clients/commit/540c34e927fa308f81e014d34634e0ca9bb5452d))
* **utxo-indexer:** chain-follower Runner wrapper for tip-distance phase ([bc0fb96](https://github.com/lambdasistemi/cardano-node-clients/commit/bc0fb96fbe1ff7ee024c17aa8fb04c1bfe7976ef))
* **utxo-indexer:** port Byron block extraction from cardano-utxo-csmt ([6f7527b](https://github.com/lambdasistemi/cardano-node-clients/commit/6f7527b0b9e163088fe0586a35c074e6e481fb9f))
* **utxo-indexer:** add ChainSyncConfig handler list ([60c1d89](https://github.com/lambdasistemi/cardano-node-clients/commit/60c1d89ec83063954343aa815bce06ab46c7b1b3))
* **utxo-indexer:** use ChainSyncConfig handlers ([e380cbe](https://github.com/lambdasistemi/cardano-node-clients/commit/e380cbecb3bb329764ffe5b03f7d0dcd44725938))
* **utxo-indexer:** add typed provider modes ([1e56206](https://github.com/lambdasistemi/cardano-node-clients/commit/1e56206817a21a8483db540ff46df99909d22476))
* **utxo-indexer:** expose indexer transaction runner ([4986c3f](https://github.com/lambdasistemi/cardano-node-clients/commit/4986c3fcc1bd59199158328ffb0e32763790f6de))
* **tx-history:** add tenant-prefixed history storage ([89d5d61](https://github.com/lambdasistemi/cardano-node-clients/commit/89d5d61cf6b3d5ffe73d97b48ea75d06008d6624))
* **tx-history:** share chain-sync with history indexing ([06e0733](https://github.com/lambdasistemi/cardano-node-clients/commit/06e07334ef153e8aa724ea59901b5d1863780980))
* **tx-history:** add detailed transaction lookup ([a42c597](https://github.com/lambdasistemi/cardano-node-clients/commit/a42c5977685e5846a02692aeb4f86e51b77ce965))
* **tx-history:** store transaction direction ([4339657](https://github.com/lambdasistemi/cardano-node-clients/commit/43396575397486aff8e37b1164b0c45f887b03d8))
* **adversary:** land N2N adversary module (PV12/Dijkstra-capable) (#179) ([76ae585](https://github.com/lambdasistemi/cardano-node-clients/commit/76ae585019cd239f3f43dbec55ea4af36b8cd0cd))

### Bug Fixes

* **utxo-indexer:** skip Byron EBBs in the apply path ([30c8869](https://github.com/lambdasistemi/cardano-node-clients/commit/30c88698604c77e54d8d701129a3d13db472efe3))
* **N2C:** import Data.List.foldl' for May-stack build ([1f869d6](https://github.com/lambdasistemi/cardano-node-clients/commit/1f869d6e90551cd733d26c829d7b8e90fe317b18))
* **N2C:** qualify foldl' import for May stack (#175) ([0f44f49](https://github.com/lambdasistemi/cardano-node-clients/commit/0f44f49c6d7ecf84e8e93750a3bcd9987310690e))
* **tx-history:** pass block slot to history decoder ([cdcdab2](https://github.com/lambdasistemi/cardano-node-clients/commit/cdcdab2ba3bc8b5addbcf8c75f121bc4b2c81d71))
* **tx-history:** stamp block hash on processed summaries ([3a9bd3d](https://github.com/lambdasistemi/cardano-node-clients/commit/3a9bd3d8b25cc93dee355c2511c6bd573c7aad9c))
* **tx-history:** satisfy lint on lookup rows ([7960dc1](https://github.com/lambdasistemi/cardano-node-clients/commit/7960dc11ca120b1a4420f60bba3e464fd528ad32))
* **n2c:** bound stalled LSQ responses ([16fa3e3](https://github.com/lambdasistemi/cardano-node-clients/commit/16fa3e3d1da12feedbe00f0f1543a32e734714af))
* **n2c:** monitor LSQ liveness at connection scope ([e056141](https://github.com/lambdasistemi/cardano-node-clients/commit/e0561419051b7e8abf89288d2a9d55ed0f1af5eb))

## [0.1.3.0](https://github.com/lambdasistemi/cardano-node-clients/compare/v0.1.2.0...v0.1.3.0) (2026-05-15)

### Features

* tx-diff core supports resolved inputs ([199b55b](https://github.com/lambdasistemi/cardano-node-clients/commit/199b55b8a07c58cd52b75d118f2253b3461d0c61))
* tx-diff resolver chain ([8b0bd42](https://github.com/lambdasistemi/cardano-node-clients/commit/8b0bd420e38dd1eb9e8a2194942f24182a83cd2c))
* tx-diff N2C resolver ([5658993](https://github.com/lambdasistemi/cardano-node-clients/commit/565899326d40299496e0bd328fdef4090b94a79a))
* tx-diff Blockfrost web2 resolver ([b47914e](https://github.com/lambdasistemi/cardano-node-clients/commit/b47914ec288d8fa3191ff2509623f2b3050f36bf))
* tx-diff CLI wires N2C and web2 resolvers ([0c6b620](https://github.com/lambdasistemi/cardano-node-clients/commit/0c6b6201853af3a27fd91f93749f26a65026c419))

### Bug Fixes

* **release:** avoid duplicate AppImage assets ([c2d0247](https://github.com/lambdasistemi/cardano-node-clients/commit/c2d0247e14724f7482ebab2d4ee7f4bc8153684a))

## [0.1.2.0](https://github.com/lambdasistemi/cardano-node-clients/compare/v0.1.1.0...v0.1.2.0) (2026-05-14)

### Features

* **tx-diff:** add named collapse views ([d7c124d](https://github.com/lambdasistemi/cardano-node-clients/commit/d7c124dce97376d2ea7e0cf986d6581213d737aa))

## [0.1.1.0](https://github.com/lambdasistemi/cardano-node-clients/compare/v0.1.0.0...v0.1.1.0) (2026-05-14)

### Features

* **tx-diff:** add tree render modes ([4bb7b2f](https://github.com/lambdasistemi/cardano-node-clients/commit/4bb7b2faae8f5d7bc33c5a886a6d18ae2ed0a91d))

