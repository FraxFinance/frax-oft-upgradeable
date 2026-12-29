# OFT rate limits

Every OFT and lockbox on v1.2.0 has a rate limiter. It stays off until the owner sets limits. This folder sets them.

- [`RateLimitTable.sol`](RateLimitTable.sol) holds the limits: an 8 hour window, a floor per token, and the lanes set above the floor. Change limits there, in review.
- [`RateLimits.s.sol`](RateLimits.s.sol) brings one chain to the table. It reads the chain and works out the calls. It executes them on a fork as the owner Safe, re-reads the result, and writes Safe Transaction Builder files to `txs/`. It never signs or sends anything.

## How the limits work

Each OFT keeps two buckets per remote eid:

- **Outbound** is checked in `send`. A transfer over it reverts with `RateLimitExceeded`, and the user keeps the tokens. `quoteOFT` reports what is left in `oftLimit.maxAmountLD`.
- **Inbound** is checked in `lzReceive`. A delivery over it reverts and waits at the destination endpoint until someone retries it after the bucket refills. Inbound limits are what cap a compromised lane.

A bucket refills continuously at limit / window per second. With 1,000,000 per 8 hours, 125,000 comes back every hour.

The mesh is hub and spoke. Every spoke, Ethereum included, peers only Fraxtal (eid 30255). Fraxtal peers every spoke and Solana. So the script sets:

- on a spoke, the default config to that spoke's lane limit;
- on Fraxtal, the default config to the token's floor, plus a per-eid config for each lane the table sets above the floor.

One lane is four settings, all from the same table entry. For Arbitrum frxUSD they are:

- Arbitrum's outbound and inbound for eid 30255;
- Fraxtal's outbound and inbound for eid 30110.

Outbound is the table's number. Inbound is 10% more, on the same window, so a chain never admits less than its peer lets out. The 10% also absorbs deliveries that bunch up after a delay. Over an 8 hour window, it covers a delay of up to 48 minutes.

The table is in whole tokens. The script converts with each OFT's decimals: 18 everywhere, except 6 for Tempo's frxUSD. It also checks those decimals against the token's `decimals()`.

Every setter is `onlyOwner`, and the owner is the chain's Safe. No timelock is involved. On Ethereum, the frxUSD lockbox has its own owner Safe, so an Ethereum run writes files for two Safes.

Each OFT also has a global switch that bypasses every limit and keeps the configs and usage. `disable` uses it.

## Commands

One chain per run. `run` and `disable` need `--ffi` to write the files. `simulate` and the checks do not.

```bash
# Execute on a fork as the owner Safe(s), re-read, write the batches
forge script scripts/ops/RateLimits/RateLimits.s.sol --rpc-url "$RPC_URL" --ffi

# The same, without writing files
forge script scripts/ops/RateLimits/RateLimits.s.sol --sig "simulate()" --rpc-url "$RPC_URL"

# Somnia (5031) and zkSync Era (324) cannot run on a fork: each call is checked with
# eth_call from the owner Safe instead. No --rpc-url.
forge script scripts/ops/RateLimits/RateLimits.s.sol --sig "runRemote(uint256)" 5031 --ffi

# Limits, usage and registration per lane; DRIFT marks each difference from the table
forge script scripts/ops/RateLimits/RateLimits.s.sol --sig "check()" --rpc-url "$RPC_URL"
forge script scripts/ops/RateLimits/RateLimits.s.sol --sig "checkRemote(uint256)" 324

# Every active EVM chain over eth_call, with a summary at the end
forge script scripts/ops/RateLimits/RateLimits.s.sol --sig "checkAll()"

# Emergency: turn enforcement off on one chain (see Emergencies)
forge script scripts/ops/RateLimits/RateLimits.s.sol --sig "disable()" --rpc-url "$RPC_URL" --ffi
forge script scripts/ops/RateLimits/RateLimits.s.sol --sig "disableRemote(uint256)" 5031 --ffi
```

| Variable | Effect |
| --- | --- |
| `RATE_LIMITS_OUTBOUND_ONLY=true` | Arm outbound only and leave inbound off (round 1 of the rollout). `check` then compares against that. |
| `RATE_LIMITS_TOKENS=frxUSD,sfrxUSD` | Only these tokens, from WFRAX, sfrxUSD, sfrxETH, frxUSD, frxETH. |
| `RATE_LIMITS_MAX_BATCH_BYTES` | Most MultiSendCallOnly calldata per Safe transaction. The default is 4000, and larger batches are split into parts. `0` keeps one file per Safe. |
| `RPC_URL_<chainid>` | RPC for the remote entry points and `checkAll`, in place of the one in `scripts/L0Config.json`. |

The script looks at every eid in `scripts/L0Config.json` and acts on the ones each OFT peers. It refuses retired chains and Blast.

## Output

Files are written to:

```
txs/RateLimits-<chainid>-<apply|outbound|disable>-<Safe>[-part<i>of<n>].json
```

A re-run replaces that chain's files for the same mode. Propose each Safe's parts at consecutive nonces, in part order.

Per OFT, the calls come in this order:

1. register the lanes (`checkpointRateLimits`);
2. set the per-eid configs;
3. set the default;
4. turn the global switch back on.

Executing only the first calls of a batch never leaves an unsafe state, so the batch can be split anywhere.

The run prints, per OFT:

- the change in tokens, for example `default: off -> out 1,000,000 per 8h, in 1,100,000 per 8h`;
- the eids it registers;
- a WARNING for any lane whose usage is already above its new limit. That lane stays empty until it refills.

Batches set absolute values. If an older batch is executed after a newer one, it undoes the newer one, so reject any proposal that a new run replaces.

Registering first matters. The first write of a lane's state also adds the eid to the OFT's list of lanes, which costs about 60,000 more gas. If that happens inside `lzReceive`, with 200,000 gas enforced, it could fail the first delivery. Once registered, an armed lane costs about 10,000 more gas per delivery.

## Rollout

Arm in three rounds, so that a chain's inbound limit never goes live before the outbound limit on the other end of that lane:

1. **Fraxtal, outbound only.** Run `run` on Fraxtal with `RATE_LIMITS_OUTBOUND_ONLY=true`. This also registers all of Fraxtal's lanes.
2. **Every spoke, both directions.** Run `run` on each spoke, `runRemote` for 5031 and 324, and the Solana task (see Solana). A spoke's inbound (lane + 10%) is above Fraxtal's outbound to it, which is already live.
3. **Fraxtal, both directions.** Run `run` on Fraxtal again, which adds inbound. Every spoke's outbound is live by then.

After each round, run `checkAll`. After round 1, check Fraxtal with `check` and `RATE_LIMITS_OUTBOUND_ONLY=true` instead.

Before round 1:

- **Hop routes.** A spoke-to-spoke transfer crosses two lanes. Its second leg is sent from `lzCompose` on the Fraxtal hop, which does not catch a failed send.
  - If the amount is above what Fraxtal's outbound bucket to the destination has left, the compose reverts. The tokens sit in the hop until someone retries the compose at Fraxtal's endpoint.
  - If the amount is above that lane's limit outright, no retry can succeed, and the hop admin has to recover the tokens.
  - Frontends and route APIs should cap hop transfers at the lower of the two lanes' limits, or better at what is left of them.
- **Large moves by the team**, such as moving liquidity between chains. A move above a lane's limit needs a temporary raise on both ends of the lane, or several windows.

## Changing a limit

Edit the table and run the tests (below). Then `run` the two chains of each lane that changed: the spoke and Fraxtal.

Each run sets both directions. Between the two executions, one side's outbound can be above the other side's inbound, so a transfer above the old limit can wait at the destination until it is retried. To avoid that window, repeat the three rounds on the chains involved, with `RATE_LIMITS_TOKENS` set to the token. Round 1 then turns Fraxtal's inbound off for that token until round 3.

For the Solana lane, run the Solana task again after round 1: it follows Fraxtal.

## Emergencies

- **A limit is blocking legitimate transfers.** Run `disable` on the chain whose limit is in the way: the destination for a delivery waiting at its endpoint, or the source for a send that reverts. Set `RATE_LIMITS_TOKENS` to narrow it to one token.
  - The batch is one call per OFT and keeps every config and its usage.
  - Afterwards, retry the waiting deliveries at the destination endpoint.
  - `run` turns enforcement back on.
- **On Solana**, the Solana task with `--remove` deletes both buckets, and running it again without the flag sets them back.
- **A narrower fix:** raise that one lane in the table and `run`.

## Solana

The Solana OFTs peer only Fraxtal, and Solana's OFT program keeps its own two buckets per peer. [`tasks/solana/setRateLimitsSquad.ts`](../../../tasks/solana/setRateLimitsSquad.ts) sets them like an EVM spoke: outbound gets the lane limit and inbound 10% more, on the same window.

The task reads the lane limit from what Fraxtal enforces for Solana (eid 30168). So it runs in round 2, after round 1 has executed, and refuses before that.

```bash
# Plan and simulate as the OFT admin (the Squads vault), without writing files. This is also the Solana check.
npx hardhat lz:oft:solana:rate-limits:squads --dry-run

# Write txs/RateLimits-111111111-apply-<token>.txt: one Squads transaction per token
npx hardhat lz:oft:solana:rate-limits:squads

# Emergency: remove both buckets
npx hardhat lz:oft:solana:rate-limits:squads --remove
```

Import each file into Squads as a base58 transaction. Before a file is written, its transaction is simulated as the admin and the resulting peer config is checked.

| Option | Effect |
| --- | --- |
| `--tokens frxUSD,sfrxUSD` | Only these tokens. |
| `--squads-authority <vault>` | Refuse if the OFT admin is a different account. |
| `--fraxtal-rpc <url>` | Fraxtal RPC, in place of the one in `scripts/L0Config.json`. |
| `--out-dir <dir>` | Write the files somewhere else. |

Solana's buckets work differently from the EVM limiter:

- **They measure net flow.** A send refills the inbound bucket, and a delivery refills the outbound bucket. So a holder who receives tokens can send that much more within the window, on top of the outbound limit.
  - Fraxtal counts each direction on its own. If more than the lane limit + 10% leaves Solana within 8 hours, round trips included, the rest waits at Fraxtal's endpoint until the bucket refills and someone retries it.
  - Fraxtal's inbound limit still caps what a compromised Solana lane can move to Fraxtal.
- **Setting a bucket fills it.** A change resets that bucket's usage, so a lowered limit starts with a full bucket. The task only sends the directions that change.

`npx hardhat lz:oft:solana:get-rate-limits` reads one token's buckets. The mint, program id and OFT store of each token are in `deployments/solana-mainnet/`.

## A new chain

First wire the chain into the mesh: add it to `scripts/L0Config.json` and set the peers on both ends. Then, before traffic starts:

1. `run` on the new chain. Fraxtal's default applies to the new eid as soon as Fraxtal peers it, so the new chain's outbound has to go live before Fraxtal's inbound meets it.
2. `run` on Fraxtal. This registers the new eid, so the first delivery does not pay for that.

A new lane gets the floor unless the table names it.

## Monitoring

`checkAll` reads every active EVM chain and prints each lane's usage. It prints DRIFT for every difference from the table:

- a changed or missing limit;
- a lane that was never registered, such as a newly peered chain;
- a global switch left off.

It returns the number of chains that differ or could not be read. A chain whose check reverts, for example because its RPC does not answer or fails partway, is reported with the reason and skipped, and the chains after it are still read. For Solana, run the Solana task with `--dry-run`: it prints each bucket and whether it matches Fraxtal.

On chain:

- every transfer emits `RateLimitConsumed(eid, isOutbound, amountLD, usage, limit)`;
- a refused transfer reverts with `RateLimitExceeded(eid, isOutbound, amountLD, availableLD)`.

## Tests

```bash
forge test --match-path test/foundry/scripts/ops/RateLimits/RateLimits.t.sol --no-match-test testnetConfigs -j 1
```

The unit tests check the table, the batch splitter and the printed revert reasons. Every lane must be at least its floor, and every limit must be valid in both 6 and 18 decimals.

The fork tests run the script against the live state of Fraxtal and Arbitrum. Set `FRAXTAL_RPC_URL` and `ARBITRUM_RPC_URL` to use your own RPCs. They check that:

- every lane ends up as the table says;
- a second run plans nothing;
- outbound first, then inbound, works;
- a delivery over the inbound limit is refused, and the bucket then refills;
- registering a lane keeps its first delivery cheap.

The remote tests run the `*Remote` entry points and `checkAll` over eth_call. `FRAXTAL_RPC_URL` and `ARBITRUM_RPC_URL` apply to them too, and `RPC_URL_5031` and `RPC_URL_324` set the RPCs of Somnia and zkSync Era. They check that:

- on Fraxtal and Arbitrum, a remote run reads and plans what a fork run does, and on Arbitrum `disableRemote` plans what `disable` does;
- reads one call at a time, as on Somnia, which has no Multicall3, give the same state as reads through Multicall3;
- `runRemote` and `disableRemote` plan on Somnia and zkSync Era, and every call passes eth_call from its owner;
- a call its owner cannot make is refused with the call's name, and so is a call whose request fails;
- an RPC of another chain is refused;
- `checkAll` skips a chain whose RPC fails partway, and still reads the chains after it.

About the flags:

- `--no-match-test testnetConfigs`: forge takes `BaseL0Script`'s public `testnetConfigs` getter for a fuzz test.
- `-j 1`: runs one test at a time. The fork tests read thousands of storage slots, and in parallel the RPCs drop connections. A test that fails after `Failed to send/recv storage` lost its connection; run it again.
