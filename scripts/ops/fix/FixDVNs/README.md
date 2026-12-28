# Fix DVNs

This folder is reused for DVN stack updates, including the original Frax DVN rollout and the Canary + Nethermind DVN addition.

The current scripts read desired stacks from `config/dvn`, read explicit effective ULN confirmations from `config/confirmations`, and write Canary + Nethermind Safe transaction JSON to `scripts/ops/fix/FixDVNs/generated/canary-nethermind/`.

Route filtering follows the Fraxtal hub model: Fraxtal connects to every spoke, and the only direct spoke-to-spoke exception is Ethereum <-> Solana.

Phase 2 `setConfig` batches read confirmations from `config/confirmations/<source-chain-id>.json` while replacing the required DVN stack. The JSON values are explicit so future overrides are reviewable before the Safe batch is generated.

`txs/` contains historical Frax DVN artifacts. Do not use it for newly generated batches.

ZK source-chain batches for Abstract and zkSync are generated manually because those zkVM chains require the Foundry zkSync toolchain and do not support the normal `vm.writeJson`/FFI transaction serialization path:

```bash
node scripts/ops/fix/FixDVNs/generate-zk-manual-batches.js
```

Generate the full Canary + Nethermind Safe JSON set with:

```bash
bash scripts/ops/fix/FixDVNs/run-op-confirmation-msigs.sh
```

To remove stale generated JSON first and regenerate from scratch:

```bash
bash scripts/ops/fix/FixDVNs/run-op-confirmation-msigs.sh fresh
```

If an RPC rate limit interrupts a run, resume from a route with:

```bash
START_ROUTE=1329-252 bash scripts/ops/fix/FixDVNs/run-op-confirmation-msigs.sh
```

Run the relevant scripts in order:

```bash
forge script scripts/ops/fix/FixDVNs/1a_SetBlockSendLibEVM.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/1b_SetBlockSendLibZK.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/1c_SetBlockSendLibSolana.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/1d_SetBlockSendLibMovementAptos.s.sol --rpc-url <rpc> --ffi

forge script scripts/ops/fix/FixDVNs/2a_FixDVNsEVM.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/2b_FixDVNsZK.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/2c_FixDVNsSolana.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/2d_FixDVNsMovementAptos.s.sol --rpc-url <rpc> --ffi

forge script scripts/ops/fix/FixDVNs/3a_SetSendLibEVM.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/3b_SetSendLibZK.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/3c_SetSendLibSolana.s.sol --rpc-url <rpc> --ffi
forge script scripts/ops/fix/FixDVNs/3d_SetSendLibMovementAptos.s.sol --rpc-url <rpc> --ffi
```

Use filters for targeted batches:

```bash
SOURCE_CHAIN_ID=252 forge script scripts/ops/fix/FixDVNs/2a_FixDVNsEVM.s.sol --rpc-url <rpc> --ffi
DST_CHAIN_ID=111111111 forge script scripts/ops/fix/FixDVNs/2c_FixDVNsSolana.s.sol --rpc-url <rpc> --ffi
SOURCE_CHAIN_ID=252 DST_CHAIN_ID=111111111 forge script scripts/ops/fix/FixDVNs/2c_FixDVNsSolana.s.sol --rpc-url <rpc> --ffi
```

The `3*_SetSendLib*` simulations may hit `LZ_SameValue()` before the corresponding `1*_SetBlockSendLib*` transactions execute onchain. The restore transactions are intended to execute after the blocked-send-library transactions.

Commit generated JSON from `generated/canary-nethermind/` when it is ready for signer review.

## Adding a DVN to one lane

`LaneDVNs.s.sol` changes the required DVN stack of a single lane. It reads both chains over JSON-RPC instead of forking them, so it also works on chains forge cannot fork (Somnia), and it sends no transaction. `LaneReads.sol` is never deployed: the script runs it inside eth_calls to read, each from one state, a route's payload hashes, and its packets sent together with its send config. It reads the desired stack from `config/dvn` and `config/confirmations` through `SetDVNs.s.sol`, and skips token slots with no OFT on a chain and routes whose peer is 0 (retired lanes such as the sealed FPI routes, which the forge scripts above would reopen). It writes nothing if a peer, delegate or library on either end differs from what it expects, or if `config/confirmations` has a receive end asking for more confirmations than its sender sends with. Every call, and then the whole batch through MultiSendCallOnly, is simulated from the Safe that executes it.

`sendStep` and `receiveStep` take the lane's two chain ids, a folder under `generated/` for the batches and, last, `true` to write them or `false` for a dry run. `status` and `packet` only read. Each chain's RPC is the one in `scripts/L0Config.json`, or `RPC_URL_<chain id>` when that is set; it must apply eth_call state overrides, which the batch simulation and `LaneReads.sol` use. `LANE_DVN_TOKENS` (for example `FRXUSD,SFRXUSD`) limits a run to those L0Constants token slots; without it a run covers all of them.

A packet is verified by the DVNs its source's send config names, and its destination's receive config decides which DVNs must have verified it. So a new DVN goes in two steps, each on both ends of the lane:

1. `sendStep`: the send configs name the new stack. New packets pay the new DVN, and the receive side still needs only the old stack.
2. `receiveStep`: the new stack becomes required. On a lane to Fraxtal, its `uint32` argument also sets `RemoteHopV2.numDVNs` on the spoke end (the one that is not Fraxtal); 0 leaves the hop as it is, and a lane without Fraxtal takes 0.

A receive config executed before the other end's send config would leave every packet sent in between waiting for a DVN that was never assigned to it. So step 2 on a chain waits until all of this holds:

- Step 1 has executed on both chains. Step 1 on one chain alone is safe: packets from that chain pay the new DVN and still commit under the old receive configs.
- A packet sent after step 1 in each direction passes `packet`, given its source chain id, its destination chain id and the hash of the send transaction: its source paid the new DVN, and the new DVN verified it with the confirmations the destination needs (`gate: OK`). `gate: WAITING` means the new DVN has not verified it yet, so check again later; `gate: not a test packet` means it was sent before its source's step 1. Any transfer works, a small frxUSD send for example.
- Nothing sent before step 1 is still waiting. Right after step 1 executes on a chain, note the `sent` numbers `status` shows for its routes, from a run that shows that chain's `send: NEW` on each of them (the two come from one read). Step 2 on the other chain waits until `committed on` reaches them and no nonce up to them is listed as `nilified`, also under `nilified ahead of sending` (`not committed 0` on every route, in a run that shows `send: NEW` there, also does). A nonce the receiving OFT nilified is not committed, however old: it commits only once it is verified again, under the receive config in force then. The OFT's delegate can burn it instead, once a later nonce has been delivered.

Right before proposing a step-2 batch, run the receive step again with the same arguments but `false` as the last one: that batch's chain must show `same calls as` the batch and no `WARNING`, with one exception. The warning about packets not committed yet counts them on each route, also ones sent after step 1, and gives the first one's nonce (`from nonce`): when each is above the `sent` number noted after step 1, all of them get the new DVN and step 2 can go ahead. The run reads the packets sent together with the send config it checks, so that count includes everything sent before the other chain's step 1. It also warns while the other chain's RPC answers fewer packets sent than are committed, nonces nilified before they were sent aside (it is behind, so the run cannot tell). Propose step 2 only once all of this holds: a proposal waiting at a Safe's next nonce holds up every later transaction of that Safe.

When a packet commits, ReceiveUln302 deletes the entries of the DVNs in the receive config, so `packet` shows them as `no entry, cleared at commit`; the commit is their proof. Before step 2 the new DVN is not in the receive config, so it keeps its entry, and that entry is what the gate reads.

If the new DVN does not verify a delivered test packet, do not run step 2. Some DVNs skip a packet that already committed without them. To tell that apart from a DVN that does not serve the lane, ask the DVN's operator, or send a packet that cannot commit without it. The mock FRAX pair of `scripts/ops/FraxDVNTest` can carry one once its owner (the dev EOA) has set the new DVN into its send and receive configs on both chains, four `setConfig` calls. A test packet the DVN never verifies then blocks that pair until its receive config is put back or the packet is skipped. If the DVN does not serve the lane, back out step 1.

### Backing out

Set the new DVN's entries in `config/dvn` back to zero and generate into a separate folder, for example `<lane>-rollback`.

- After step 1 only: `sendStep`. Its batches put the old send configs back.
- After step 2: `receiveStep` first (with the hop's old DVN count if the spoke's hop changed), executed on both chains, then `sendStep`. Packets already waiting for the new DVN can commit once the old receive config is back; if `status` still shows one as not committed, anyone can commit it with `commitVerification(packetHeader, payloadHash)` on ReceiveUln302. Backing out the send step first would leave new packets waiting for a DVN they did not pay, so the send step warns while the other end still requires it. The warning names that DVN by its address, since `config/dvn` no longer lists it.

Replacing a DVN takes two changes: add the new one as above, then remove the old one the way this section backs one out.

### Fraxtal <> Somnia: Canary

The five live OFTs (WFRAX, sfrxUSD, sfrxETH, frxUSD, frxETH) go from 4/4 (Frax, Horizen, LayerZero Labs, Nethermind) to 5/5 with Canary: `0x6398e91001cc1682bba103e6b2489fa5675a5a64` on Fraxtal, `0xc9ca319f6da263910fd9b037ec3d817a814ef3d8` on Somnia. Confirmations stay 5 from Fraxtal and 200 from Somnia, with no optional DVNs. FPI's lane is sealed and is left as it is.

| Step | File in `generated/somnia-canary/evm/` | Safe | Calls |
| --- | --- | --- | --- |
| 1 | `1-SetSendConfig-252-to-5031.json` | Fraxtal `0x5f25218ed9474b721d6a38c115107428E832fA2E` | 5 × `setConfig` on SendUln302 for eid 30380 |
| 1 | `1-SetSendConfig-5031-to-252.json` | Somnia `0x9527e19F55d1afCE9F1e9Edcea79552bF41983F9` | 5 × `setConfig` on SendUln302 for eid 30255 |
| 2 | `2-SetReceiveConfig-252-to-5031.json` | Fraxtal `0x5f25218ed9474b721d6a38c115107428E832fA2E` | 5 × `setConfig` on ReceiveUln302 for eid 30380 |
| 2 | `2-SetReceiveConfig-5031-to-252.json` | Somnia `0x9527e19F55d1afCE9F1e9Edcea79552bF41983F9` | 5 × `setConfig` on ReceiveUln302 for eid 30255, then `RemoteHopV2.setNumDVNs(5)` |

`setNumDVNs(5)` puts the Somnia hop in line with the hub and the other spokes, whose `numDVNs` is the DVN count of their lane to Fraxtal: five on every Fraxtal lane once this one has Canary. The V1 `RemoteMintRedeemHop` on Somnia keeps `numDVNs` 4: there it multiplies a local DVN fee of a fraction of a cent, so no sensible value of it covers Canary. Its `hopFee` marks up only its `quoteHop()` estimate of the hub leg, and covering Canary through it would take a markup of several hundred percent. So once the Fraxtal step 1 executes, the Fraxtal hub pays Canary's $1 on V1 hop legs into Somnia.

Canary adds its $1 floor, the same as on the other Fraxtal lanes, to every message on this lane: a few FRAX per Fraxtal → Somnia send and about 6 SOMI per Somnia → Fraxtal send, at LayerZero's price feed. Two hop fee follow-ups:

- From the moment the Fraxtal step-1 batch executes, the hub pays Canary on every Fraxtal → Somnia leg, while the spokes still price that leg without it. Rerun `hop-v2/scripts/generateFeeMultipliers.ts` after that batch executes and set the new multipliers into Somnia on every spoke. The script prices each destination from the Fraxtal lockboxes' live `quoteSend` and reads each spoke's `numDVNs`. Until then the hub's FRAX covers the difference.
- Somnia's own multipliers were fitted with `numDVNs` 4, so after the Somnia step-2 batch the DVN part of its hop quotes runs 25% high until they are regenerated too. A run of the script after that batch covers both.

Regenerate, check between the steps, check a test packet, and recheck step 2 right before proposing it with:

```bash
forge script scripts/ops/fix/FixDVNs/LaneDVNs.s.sol --sig "sendStep(uint256,uint256,string,bool)" 252 5031 somnia-canary true
forge script scripts/ops/fix/FixDVNs/LaneDVNs.s.sol --sig "receiveStep(uint256,uint256,string,uint32,bool)" 252 5031 somnia-canary 5 true
forge script scripts/ops/fix/FixDVNs/LaneDVNs.s.sol --sig "status(uint256,uint256)" 252 5031
forge script scripts/ops/fix/FixDVNs/LaneDVNs.s.sol --sig "packet(uint256,uint256,bytes32)" 252 5031 <txHash>
forge script scripts/ops/fix/FixDVNs/LaneDVNs.s.sol --sig "packet(uint256,uint256,bytes32)" 5031 252 <txHash>
forge script scripts/ops/fix/FixDVNs/LaneDVNs.s.sol --sig "receiveStep(uint256,uint256,string,uint32,bool)" 252 5031 somnia-canary 5 false
```

Test transfers go through the dev wallets, after step 1. The dev EOA that owns them runs the task and pays the LayerZero fee: after step 1 a few FRAX from Fraxtal and about 8 SOMI from Somnia, Canary's share included. Fund it on both chains before step 1, so the gate does not wait on funding while the hub already pays Canary. Send Fraxtal → Somnia first and wait until it is delivered: the second transfer sends back what the first delivered to the Somnia dev wallet. Run each with `--dry-run` first: it prints the fee and checks the balance.

```bash
pnpm exec hardhat frax:wallet:send --src-eid 30255 --dst-eid 30380 --tokens frxUSD=0.5 --route direct
pnpm exec hardhat frax:wallet:send --src-eid 30380 --dst-eid 30255 --tokens frxUSD=0.5 --route direct
```

The L0Config RPC for Somnia prunes old receipts; for an older transaction set `RPC_URL_5031=https://api.infra.mainnet.somnia.network`.

`LaneDVNs.t.sol` tests the ordering checks, the eth_getLogs layouts the script reads, the payload-hash scan and the warnings about packets not committed. It builds the four batches above from `config/dvn`, L0Constants and L0Config and matches them byte for byte, checks that they set the stack `config/dvn` names, and reads a sent packet of the lane in each direction:

```bash
forge test --match-path test/foundry/scripts/ops/fix/FixDVNs/LaneDVNs.t.sol --no-match-test testnetConfigs
```

`--no-match-test testnetConfigs`: forge takes `BaseL0Script`'s public `testnetConfigs` getter for a fuzz test.

## Frax DVN Rollout

Team, the frax DVN upgrade transactions are queued. 

`It will be sigged and executed in sync call tomorrow at 1PM PDT`

Note : The simulation for SetSendLibrary will fail right now with `Errors.LZ_SameValue()` as LZ contracts doesn't allow to set same library. Rest assure, that will not the case after `SetBlockSendLibrary` is executed.


**SetBlockSendLibrary**

Ethereum(1) : 1750130051-1a_SetBlockSendLibEVM-1.json

Fraxtal(252) : 1750130009-1a_SetBlockSendLibEVM-252.json

Optimism(10) (#19) : https://app.safe.global/transactions/tx?safe=oeth:0x419e672d625f998dd07a7ecf2E06B896F8717cb2&id=multisig_0x419e672d625f998dd07a7ecf2E06B896F8717cb2_0xfe34c192c97a8f4ca4ad5fce9d1a91c7924619c6b6bd0399786f46ad22be1996

bsc(56) (#16) : https://app.safe.global/transactions/tx?safe=bnb:0xB1eff95B323D60cc04B1a44Ca1dBcbC935ae2C84&id=multisig_0xB1eff95B323D60cc04B1a44Ca1dBcbC935ae2C84_0xa9dd398bba7144622da98e35617d4d3da0b3a4e02802283ec5dd4a1c0a4cbfb4

polygon(137) (#18) : https://app.safe.global/transactions/tx?safe=matic:0xDbf59edA454679bB157b3B048Ba54C4D762b559E&id=multisig_0xDbf59edA454679bB157b3B048Ba54C4D762b559E_0xbb31d7d90ffcda807fee07a38fb61042da5857feb1ec6c32f6a2f92da5273e0f

sonic(146) (#67) : https://app.safe.global/transactions/tx?safe=sonic:0x87c7A1ef67c67cd57CBF101522a0c3B19D2C3aAc&id=multisig_0x87c7A1ef67c67cd57CBF101522a0c3B19D2C3aAc_0x5c3c61911131d5ee102d1919f25bb23e2b1faa5d1929f7730d2c46ce4edc8854

xlayer(196) (#31) : https://app.safe.global/transactions/tx?safe=xlayer:0xe7Cc52f0C86f4FAB6630f1E26167B487fbF66a61&id=multisig_0xe7Cc52f0C86f4FAB6630f1E26167B487fbF66a61_0x4a5c1df7b94c2f1a702d403180ab1f4d2b616f32619ca7325d79a9795038b320

zkpolygon(1101) (#16) : https://app.safe.global/transactions/tx?safe=zkevm:0x57445fD8d544e5D313e4f715220103b091814df4&id=multisig_0x57445fD8d544e5D313e4f715220103b091814df4_0x9adc1e1862a38da9fbdaae83a4a977814e0f95385adf6d08b547520cbf4fac14

sei(1329) (#35) : https://sei-safe.protofire.io/transactions/tx?safe=sei:0x0357D02fc95320b990322d3ff69204c3D251171b&id=multisig_0x0357D02fc95320b990322d3ff69204c3D251171b_0xa67db5d899e6c16bab3acfe7a3347b6b6317a672c2939e734e63c740e5c06346

base(8453) (#33) : https://app.safe.global/transactions/tx?safe=base:0xCBfd4Ef00a8cf91Fd1e1Fe97dC05910772c15E53&id=multisig_0xCBfd4Ef00a8cf91Fd1e1Fe97dC05910772c15E53_0xb3ccbb5e7b5096168dd61e35905aaa27000dafd124550a5d1cd94e92740bff7f

mode(34443) (#35) : https://safe.optimism.io/transactions/tx?safe=mode:0x6336CFA6eDBeC2A459d869031DB77fC2770Eaa66&id=multisig_0x6336CFA6eDBeC2A459d869031DB77fC2770Eaa66_0x0f3bbd27f8694c554d88a6aef8b676f38e85c49df8661f9f65bf9d32d004e52d

arbitrum(42161) (#22) : https://app.safe.global/transactions/tx?safe=arb1:0x3da490b19F300E7cb2280426C8aD536dB2df445c&id=multisig_0x3da490b19F300E7cb2280426C8aD536dB2df445c_0xb7c666a1f5afc01158c8852449086165e07820e61b8b9e281858b85bf2899720

avalanche(43114) (#18) : https://app.safe.global/transactions/tx?safe=avax:0xBF1fF4D8B05F0871ca3f49e49fF1cA8AeeBD3b4b&id=multisig_0xBF1fF4D8B05F0871ca3f49e49fF1cA8AeeBD3b4b_0xfdefc4aa60d7078e8c55ac8147bb1c909bd76ffc433b21d50b74f13306fd643c

ink(57073) (#23) : https://app.safe.global/transactions/tx?safe=ink:0x91eBC17cD330DD694225133455583FBCA54b8eC8&id=multisig_0x91eBC17cD330DD694225133455583FBCA54b8eC8_0xb366118cdfae46578f0b60e86f13ccc4a64b91a27cea654cb8b56d0b2e4d04ac

linea(59144) (#8) : https://safe.linea.build/transactions/tx?safe=linea:0x0E5a5284820E350ffce7fe7ba3364FaC1C53eaFD&id=multisig_0x0E5a5284820E350ffce7fe7ba3364FaC1C53eaFD_0x850b07ce52b6fe5c77b284a8f5df6a6c5e4e9bba30daee44c3bf5a59c0fb0a20

bera(80094) (#9) : https://safe.berachain.com/transactions/tx?safe=berachain:0x436b303dAf4b95e94ad86cA3821d5E50eB0De3aA&id=multisig_0x436b303dAf4b95e94ad86cA3821d5E50eB0De3aA_0xcaa1ab4b2a81beac67f70522fb7dcd63c6ffd798bd776de7351c37c370deee0e

blast(81457) : 1750130897-1a_SetBlockSendLibEVM-81457.json

worldchain(480) (#2) : https://app.safe.global/transactions/tx?safe=wc:0xf57d47c3EA11c12253dBc0BeAf097d5c206e8773&id=multisig_0xf57d47c3EA11c12253dBc0BeAf097d5c206e8773_0xdb9f66ce94ef5a6b638cd26f3b5fcd522aa85d0d61c083cb8f423508c90726ba

unichain(130) (#1) : https://app.safe.global/transactions/tx?safe=unichain:0x6f8FDdfD4F6a1456BA5632C919bEF74b64DD032D&id=multisig_0x6f8FDdfD4F6a1456BA5632C919bEF74b64DD032D_0x456e9fae5964aede974e10878d4c0439ede1606d5230f2e2bdd2884fe22071ba

abstract(2741) (#3) : https://safe.abs.xyz/transactions/tx?safe=abstract:0xcC20eAE3CdC554E96291708B362dF349CC443808&id=multisig_0xcC20eAE3CdC554E96291708B362dF349CC443808_0x52ad570eb4b68914af40ebdb611f0b4a5f2d532b8c38cedfe7b45e2b7e06f9d3

zksync(324) (#6) : https://app.safe.global/transactions/tx?safe=zksync:0x66716ae60898dD4479B52aC4d92ef16C1821f420&id=multisig_0x66716ae60898dD4479B52aC4d92ef16C1821f420_0x6363dd1c35e61a7f3ba91506954b4a2baea6fc3df86287cc525bbbbb976f1614

**AddFraxDVN**

Ethereum(1) : 1750133747-2a_FixDVNsEVM-1.json

Fraxtal(252) : 1750132751-2a_FixDVNsEVM-252.json , 1750133253-2a_FixDVNsEVM-252.json , 1750133313-2a_FixDVNsEVM-252.json

Optimism (10) (#20) : https://app.safe.global/transactions/tx?safe=oeth:0x419e672d625f998dd07a7ecf2E06B896F8717cb2&id=multisig_0x419e672d625f998dd07a7ecf2E06B896F8717cb2_0x760133fa49bbe7b9ef382024d873290da18bd87eafbb7612315da5f46fdeef7a

bsc(56) (#17) : https://app.safe.global/transactions/tx?safe=bnb:0xB1eff95B323D60cc04B1a44Ca1dBcbC935ae2C84&id=multisig_0xB1eff95B323D60cc04B1a44Ca1dBcbC935ae2C84_0x3d2965993bcdc0e24d1eb59894a21646a3ad54f37a4d0b95abaa1241e98ff6c2

polygon(137) (#19) : https://app.safe.global/transactions/tx?safe=matic:0xDbf59edA454679bB157b3B048Ba54C4D762b559E&id=multisig_0xDbf59edA454679bB157b3B048Ba54C4D762b559E_0xcf39c241c04b3c29f2c0236406ceabd61003d227ba62bc5ee1d3c1a53a53cecf

sonic(!46) (#68) : https://app.safe.global/transactions/tx?safe=sonic:0x87c7A1ef67c67cd57CBF101522a0c3B19D2C3aAc&id=multisig_0x87c7A1ef67c67cd57CBF101522a0c3B19D2C3aAc_0xf26fd40e949b9b2375bf99e956a4dbff622470be54c9bb35b7ba91211a148eb9

xlayer(196) (#32) : https://app.safe.global/transactions/tx?safe=xlayer:0xe7Cc52f0C86f4FAB6630f1E26167B487fbF66a61&id=multisig_0xe7Cc52f0C86f4FAB6630f1E26167B487fbF66a61_0x7c7b873a035a6164a093acc228917127bdb03a77edb894209f22a6b31981b5bd

zkpolygon(1101) (#17) : https://app.safe.global/transactions/tx?safe=zkevm:0x57445fD8d544e5D313e4f715220103b091814df4&id=multisig_0x57445fD8d544e5D313e4f715220103b091814df4_0xc592552a343f3c64c52ccdb672e760cd160a3148b588858a616fc652ff412863

sei(1329) (#36) : https://sei-safe.protofire.io/transactions/tx?safe=sei:0x0357D02fc95320b990322d3ff69204c3D251171b&id=multisig_0x0357D02fc95320b990322d3ff69204c3D251171b_0xd958b47b8a030c42bd8d93b57e73f9b70ca6472945084bb36925922fe7456092

base(8453) (#34) : https://app.safe.global/transactions/tx?safe=base:0xCBfd4Ef00a8cf91Fd1e1Fe97dC05910772c15E53&id=multisig_0xCBfd4Ef00a8cf91Fd1e1Fe97dC05910772c15E53_0x3c39bb3b6f970d6baa4b2099dc68b38bedfbd8ed62a7b048ba62385bbc180a9c

mode(34443) (#36) : https://safe.optimism.io/transactions/tx?safe=mode:0x6336CFA6eDBeC2A459d869031DB77fC2770Eaa66&id=multisig_0x6336CFA6eDBeC2A459d869031DB77fC2770Eaa66_0x153563fb3d1b91ceeab3ac3048e86ea3ff2c3deac38be1cf4933f3434edb1bb2

arbitrum(42161) (#23) : https://app.safe.global/transactions/tx?safe=arb1:0x3da490b19F300E7cb2280426C8aD536dB2df445c&id=multisig_0x3da490b19F300E7cb2280426C8aD536dB2df445c_0x89c27f3d9f94710057b2275264726cde0686a8f55b99cfb94948f9a0a5df482c

avalanche(43114) (#19) : https://app.safe.global/transactions/tx?safe=avax:0xBF1fF4D8B05F0871ca3f49e49fF1cA8AeeBD3b4b&id=multisig_0xBF1fF4D8B05F0871ca3f49e49fF1cA8AeeBD3b4b_0x25c969519044d469869fa5df63d1a945bd7771627e132225fd0df857e697e0e3

ink(57073) (#24) : https://app.safe.global/transactions/tx?safe=ink:0x91eBC17cD330DD694225133455583FBCA54b8eC8&id=multisig_0x91eBC17cD330DD694225133455583FBCA54b8eC8_0x64fae5c4959fefe3161f54db45f2ea83a51cf582aa8c9b624ad787506d02d82c

linea(59144) (#9) : https://safe.linea.build/transactions/tx?safe=linea:0x0E5a5284820E350ffce7fe7ba3364FaC1C53eaFD&id=multisig_0x0E5a5284820E350ffce7fe7ba3364FaC1C53eaFD_0x13b2d7ef0fc1ca9bb5b3e772ef216f95a0cd800892153a4238ad4ec6e1fa84c8

bera(80094) (#9) : https://safe.berachain.com/transactions/tx?safe=berachain:0x436b303dAf4b95e94ad86cA3821d5E50eB0De3aA&id=multisig_0x436b303dAf4b95e94ad86cA3821d5E50eB0De3aA_0x5dced7747da96047d8565a257759568a76d65cdabb8078c70a9f4afa69730ba1

blast(81457) : 1750134291-2a_FixDVNsEVM-81457.json

worldchain(480) (#3) : https://app.safe.global/transactions/tx?safe=wc:0xf57d47c3EA11c12253dBc0BeAf097d5c206e8773&id=multisig_0xf57d47c3EA11c12253dBc0BeAf097d5c206e8773_0xa6ec8076f37a0d087ef11e7ce04344355fd857a20075f0cb77c22d45e0402ef8

unichain(130) (#2) : https://app.safe.global/transactions/tx?safe=unichain:0x6f8FDdfD4F6a1456BA5632C919bEF74b64DD032D&id=multisig_0x6f8FDdfD4F6a1456BA5632C919bEF74b64DD032D_0x61cca3e23885f7a038282cc5984a8359cc68fb9ce84e7abce373b1ec95c2cbc5

abstract(2741) (#4) : https://safe.abs.xyz/transactions/tx?safe=abstract:0xcC20eAE3CdC554E96291708B362dF349CC443808&id=multisig_0xcC20eAE3CdC554E96291708B362dF349CC443808_0xd9f798319e8f21cbb52a67bc69f56d791c2c44749428cb2fc57465c1809f4200

zksync(324) (#7) : https://app.safe.global/transactions/tx?safe=zksync:0x66716ae60898dD4479B52aC4d92ef16C1821f420&id=multisig_0x66716ae60898dD4479B52aC4d92ef16C1821f420_0x1194fb13f607c62fefd88ec97bb3f84b03db9374afce4c213152ce2fef5d1b59

**SetSendLibrary**

Ethereum(1) : 1750136135-3a_SetSendLibEVM-1.json

Fraxtal(252) : 1750135869-3a_SetSendLibEVM-252.json

Optimism (10) (#21) : https://app.safe.global/transactions/tx?safe=oeth:0x419e672d625f998dd07a7ecf2E06B896F8717cb2&id=multisig_0x419e672d625f998dd07a7ecf2E06B896F8717cb2_0xefe2d2f3896e3a5073fd7c3e2c8b92ab24115566c78f21151958b1badcda85c9 

bsc(56) (#18) : https://app.safe.global/transactions/tx?safe=bnb:0xB1eff95B323D60cc04B1a44Ca1dBcbC935ae2C84&id=multisig_0xB1eff95B323D60cc04B1a44Ca1dBcbC935ae2C84_0x6a141d8f146fbc85593bc7428ea556630ab5b883d8b120a21bb05dc656b63495 

polygon(137) (#20) : https://app.safe.global/transactions/tx?safe=matic:0xDbf59edA454679bB157b3B048Ba54C4D762b559E&id=multisig_0xDbf59edA454679bB157b3B048Ba54C4D762b559E_0x4be486dc477b9660fa1c09152f44b77a29a593eeccf65a5a8954b3c46b25e0c7

sonic(146) (#69) : https://app.safe.global/transactions/tx?safe=sonic:0x87c7A1ef67c67cd57CBF101522a0c3B19D2C3aAc&id=multisig_0x87c7A1ef67c67cd57CBF101522a0c3B19D2C3aAc_0x3b3fa7a79b5921ba141fbd98c6f4c26cb5a8ef55fee3d0abb757cca5f0b18368

xlayer(196) (#33) : https://app.safe.global/transactions/tx?safe=xlayer:0xe7Cc52f0C86f4FAB6630f1E26167B487fbF66a61&id=multisig_0xe7Cc52f0C86f4FAB6630f1E26167B487fbF66a61_0x95f16ba61bf74b4f1da83e626c8f6058346eb478abd65a031994d5a82305ebc8

zkpolygon(1101) (#18) : https://app.safe.global/transactions/tx?safe=zkevm:0x57445fD8d544e5D313e4f715220103b091814df4&id=multisig_0x57445fD8d544e5D313e4f715220103b091814df4_0x22b595361d4d4fe7e1686f24e4a0c0ff9e42aa047d4eda4dd50e67b6ae0b3fa6

sei(1329) (#37) : https://sei-safe.protofire.io/transactions/tx?safe=sei:0x0357D02fc95320b990322d3ff69204c3D251171b&id=multisig_0x0357D02fc95320b990322d3ff69204c3D251171b_0xafd494cc6c460004a5ee76ac6af6387f31d4f8cd53d5dede10eab564b0fa5607

base(8453) (#35) : https://app.safe.global/transactions/tx?safe=base:0xCBfd4Ef00a8cf91Fd1e1Fe97dC05910772c15E53&id=multisig_0xCBfd4Ef00a8cf91Fd1e1Fe97dC05910772c15E53_0xbbd8e92dcd5b9e4bd092a2009ba41e089cb3cfdc3e82c1afc108706c9995e83e

mode(34443) (#37) : https://safe.optimism.io/transactions/tx?safe=mode:0x6336CFA6eDBeC2A459d869031DB77fC2770Eaa66&id=multisig_0x6336CFA6eDBeC2A459d869031DB77fC2770Eaa66_0x55071493017dde99ac8020ead25d34f5c8ca0a17d71bf8122fac7d251f389de9

arbitrum(42161) (#24) : https://app.safe.global/transactions/tx?safe=arb1:0x3da490b19F300E7cb2280426C8aD536dB2df445c&id=multisig_0x3da490b19F300E7cb2280426C8aD536dB2df445c_0xc07174dd0b26689783f3e95494c630181680a9d5f78e258a4935d66b8c954b97

avalanche(43114) (#20) : https://app.safe.global/transactions/tx?safe=avax:0xBF1fF4D8B05F0871ca3f49e49fF1cA8AeeBD3b4b&id=multisig_0xBF1fF4D8B05F0871ca3f49e49fF1cA8AeeBD3b4b_0x9a05e0c36ddd13034157e58ca617e5e5d8b67a5e554f3a15f7deec03403ff3b7

ink(57073) (#25) : https://app.safe.global/transactions/tx?safe=ink:0x91eBC17cD330DD694225133455583FBCA54b8eC8&id=multisig_0x91eBC17cD330DD694225133455583FBCA54b8eC8_0x0471074fa55ba7dd1a9dae19c66cca6aa4f0b071f070c1f49cfc8279a72f85e0

linea(59144) (#10) : https://safe.linea.build/transactions/tx?safe=linea:0x0E5a5284820E350ffce7fe7ba3364FaC1C53eaFD&id=multisig_0x0E5a5284820E350ffce7fe7ba3364FaC1C53eaFD_0x765eb248d4237b27ab3c5dddb5c79488d8b89df4577a7c8cb1a2fa636c4ed522

bera(80094) (#11) : https://safe.berachain.com/transactions/tx?safe=berachain:0x436b303dAf4b95e94ad86cA3821d5E50eB0De3aA&id=multisig_0x436b303dAf4b95e94ad86cA3821d5E50eB0De3aA_0xf60f6226b88ccbddc42f36ac3c13336d4d73d57c226e332c674b0cdb2bfdf7b0

blast(81457) : 1750136157-3a_SetSendLibEVM-81457.json

worldchain(480) (#4) : https://app.safe.global/transactions/tx?safe=wc:0xf57d47c3EA11c12253dBc0BeAf097d5c206e8773&id=multisig_0xf57d47c3EA11c12253dBc0BeAf097d5c206e8773_0x342491234beb870aab3a29673f174a6f5ccdd74e09cbec240dbfdbaf5a95720b

unichain(130) (#3) : https://app.safe.global/transactions/tx?safe=unichain:0x6f8FDdfD4F6a1456BA5632C919bEF74b64DD032D&id=multisig_0x6f8FDdfD4F6a1456BA5632C919bEF74b64DD032D_0x65449ec05faf290f33d266bde0931ca34441c69d83405c0f352c9471eed129f0

abstract(2741) (#5) : https://safe.abs.xyz/transactions/tx?safe=abstract:0xcC20eAE3CdC554E96291708B362dF349CC443808&id=multisig_0xcC20eAE3CdC554E96291708B362dF349CC443808_0x66f37b9049a821e64c881cf93f0c8f9a17e51321e6cd6e2d6d73538982c2480c

zksync(324) (#8) : https://app.safe.global/transactions/tx?safe=zksync:0x66716ae60898dD4479B52aC4d92ef16C1821f420&id=multisig_0x66716ae60898dD4479B52aC4d92ef16C1821f420_0xbad8ff1833a2c42766cffc83700a0f4845130b9ec6c489190165df7d175e0a58
