import fs from 'fs'
import path from 'path'
import { performance } from 'perf_hooks'

import { BigNumber, Contract, Signer, Wallet, constants, utils } from 'ethers'
import { task, types } from 'hardhat/config'
import { HardhatRuntimeEnvironment } from 'hardhat/types'

import {
    ACTIVE_ASSETS,
    Batch,
    Chains,
    FRAXTAL_EID,
    FRAXTAL_HOP,
    GAS_BUFFER_BPS,
    HUB_LOCKBOX,
    Leg,
    NeedsAction,
    OnSent,
    REMOTE_HOP,
    StateOverride,
    eq,
    executeBatch,
    feeOverrides,
    legFromAsset,
    loadChains,
    maxFeePerGas,
    nativeOverride,
    planBatch,
    resolveAsset,
    sendBlockers,
    sendTx,
    simulateBatch,
    tip20Override,
    walletOn,
    withBps,
} from './fraxWallet'

/**
 * Ring smoketest of the mesh through the dev FraxOFTWallets: every chain on the route sends and receives all five
 * active assets once, as a relay. Each leg is one frax:wallet:send batch (direct, or HopV2 through Fraxtal when the
 * chains have no direct peers), and the next leg starts once LayerZero Scan shows every message of the last one
 * delivered.
 *
 *   frax:wallet:smoketest                      dry run (no key): checks, a zero-amount simulation of every leg, fees,
 *                                              expected waits, and what the owner and the hub hop need
 *   frax:wallet:smoketest --execute            send the legs; resumable through .frax-wallet-smoketest.json
 *   frax:wallet:smoketest --execute --max-legs 1    canary: only the next leg
 *   frax:wallet:smoketest --route fraxtal,plume,xlayer,fraxtal --via-hop    the HopV2 paths the default ring skips
 *   frax:wallet:smoketest ... --tokens frxUSD    relay only the listed assets: fewer messages, so less native gas
 *
 * X Layer goes last on the default route: its OFTs wait 225,000 confirmations (~62.5 h) before a message leaves
 * X Layer, so its out-leg must not hold up the rest of the ring. Recipients are always the destination's dev wallet
 * with empty hop data; non-empty data to the wallet makes the destination hop's compose revert and strands the tokens.
 *
 * HopV2 coverage. Every spoke -> spoke leg goes through HopV2: the source RemoteHopV2's sendOFT, then the Fraxtal hub's
 * lzCompose, which sends the second message. With empty hop data that message goes straight to the recipient, so no
 * destination hop composes. The default ring's legs from and to Fraxtal are direct OFT sends; --via-hop sends them
 * through HopV2 too (the hub's own sendOFT, and a RemoteHopV2 sendOFT to Fraxtal, which also skips the hub's compose).
 * Plume is not on the default route: its wallet still runs an implementation without the HopV2 batch call. On a route
 * that includes it, the owner takes the tokens out of the wallet (withdrawOFT) and calls the RemoteHopV2's sendOFT
 * itself, one tx per asset.
 */

const OWNER = '0x45DCE8e4F2Dc005A5F28206A46cb034697eEDA8e'
const LZ_SCAN_API = 'https://scan.layerzero-api.com/v1/messages/tx/'
const LZ_SCAN = 'https://layerzeroscan.com/tx/'
const EVIDENCE_DIR = 'scripts/FraxtalHub/4_SendFraxOFTFraxtalHub'
const FEE_BPS = 200 // msg.value over the quoted fee; any surplus stays in the wallet
const GAS_BPS = 3_000
const SKIPPED_TRANSFER_GAS = 400_000 // token transfers a zero-amount simulation skips
const FALLBACK_GAS = 3_500_000 // when the RPC cannot estimate with a state override
const OWNER_CALL_FALLBACK_GAS = 500_000 // per owner tx (withdrawOFT, approve, sendOFT) the RPC cannot estimate
const HUB_PLAN_BPS = 1_500
const HUB_EXECUTE_BPS = 2_500
const DELIVERY_OVERHEAD_S = 120 // DVN signing + executor per LayerZero message (LayerZero Scan history)
const LONG_LEG_S = 3 * 3600
const LZ_POLL_MS = 30_000 // LayerZero Scan polling while a leg is in flight
const SHARED_DECIMALS = 6

/// @dev Names for the route and the report; eids not listed print as their eid.
const CHAIN_INFO: Record<number, [key: string, name: string, symbol: string]> = {
    30255: ['fraxtal', 'Fraxtal', 'FRAX'],
    30280: ['sei', 'Sei', 'SEI'],
    30165: ['zksync', 'zkSync', 'ETH'],
    30184: ['base', 'Base', 'ETH'],
    30110: ['arbitrum', 'Arbitrum', 'ETH'],
    30111: ['optimism', 'Optimism', 'ETH'],
    30320: ['unichain', 'Unichain', 'ETH'],
    30339: ['ink', 'Ink', 'ETH'],
    30319: ['worldchain', 'World Chain', 'ETH'],
    30183: ['linea', 'Linea', 'ETH'],
    30375: ['katana', 'Katana', 'ETH'],
    30416: ['robinhood', 'Robinhood', 'ETH'],
    30125: ['celo', 'Celo', 'CELO'],
    30109: ['polygon', 'Polygon', 'POL'],
    30106: ['avalanche', 'Avalanche', 'AVAX'],
    30102: ['bnb', 'BNB Chain', 'BNB'],
    30367: ['hyperevm', 'HyperEVM', 'HYPE'],
    30332: ['sonic', 'Sonic', 'S'],
    30390: ['monad', 'Monad', 'MON'],
    30396: ['stable', 'Stable', 'USDT0'],
    30380: ['somnia', 'Somnia', 'SOMI'],
    30410: ['tempo', 'Tempo', 'USD'],
    30101: ['ethereum', 'Ethereum', 'ETH'],
    30274: ['xlayer', 'X Layer', 'OKB'],
    30370: ['plume', 'Plume', 'PLUME'],
    30243: ['blast', 'Blast', 'ETH'],
}
// Order chosen to cost the least (measured 2026-12-01). Every leg's LayerZero messages cost the same whatever the
// order: a hop's first message costs what a direct send to Fraxtal does, and the hub's second leg what a direct
// Fraxtal send does. What the order changes is the surcharge the owner pays on each spoke -> spoke leg: the source
// RemoteHopV2's own quoteHop for the second leg, which stays in that contract. It depends on the chain pair, and is
// $118-185 into Katana from every chain (the hub's real cost there is ~$6.5), so Katana is reached directly from
// Fraxtal. This order's surcharge was $227 against a $223 lower bound ($352 for the previous order).
// Constraints: X Layer is last (225,000 confirmations, ~62.5 h, before anything leaves it), and Tempo's out-leg must
// stay small (its fee swap could not cover ~200 USD of frxUSD fees to Ethereum on 2026-11-20). Plume is left out (no
// HopV2 batch call in its wallet); the --via-hop route in the header covers it.
const DEFAULT_ROUTE = [
    'fraxtal', 'katana', 'sei', 'celo', 'hyperevm', 'polygon', 'robinhood', 'stable', 'ink', 'arbitrum', 'unichain',
    'sonic', 'worldchain', 'ethereum', 'avalanche', 'base', 'linea', 'somnia', 'zksync', 'monad', 'optimism', 'bnb',
    'tempo', 'xlayer', 'fraxtal',
] // prettier-ignore

/**
 * The default route keeps its progress in .frax-wallet-smoketest.json and its evidence in SMOKETEST.md. Any other
 * route, --via-hop, or a --tokens subset gets its own pair named after it (e.g.
 * SMOKETEST-fraxtal-plume-xlayer-fraxtal-via-hop-frxUSD.md), so a side run never touches the main ring's progress.
 */
function runFiles(route: number[], viaHop: boolean, assets: string[]) {
    const routeKey = route.map((eid) => CHAIN_INFO[eid]?.[0] ?? String(eid)).join('-')
    const subset = isSubset(assets) ? `-${assets.join('-')}` : ''
    const suffix =
        routeKey === DEFAULT_ROUTE.join('-') && !viaHop && !subset ? '' : routeKey + (viaHop ? '-via-hop' : '') + subset
    return {
        state: `.frax-wallet-smoketest${suffix ? `.${suffix}` : ''}.json`,
        evidence: path.join(EVIDENCE_DIR, `SMOKETEST${suffix ? `-${suffix}` : ''}.md`),
    }
}

const nameOf = (eid: number) => CHAIN_INFO[eid]?.[1] ?? `eid ${eid}`
const symbolOf = (eid: number) => CHAIN_INFO[eid]?.[2] ?? 'native'
const norm = (s: string) =>
    s
        .trim()
        .toLowerCase()
        .replace(/[\s_-]/g, '')

function parseRoute(spec: string): number[] {
    const route = spec.split(',').map((item) => {
        if (/^\d+$/.test(item.trim())) return Number(item)
        const found = Object.entries(CHAIN_INFO).find(
            ([, [key, name]]) => key === norm(item) || norm(name) === norm(item)
        )
        if (!found) throw new Error(`unknown chain "${item}" (use an eid or one of ${DEFAULT_ROUTE.join(', ')})`)
        return Number(found[0])
    })
    if (route.length < 2) throw new Error('--route needs at least two chains')
    return route
}

/** --tokens: some of the active assets, kept in their usual order; every one of them by default. */
function parseTokens(spec?: string): string[] {
    if (!spec) return [...ACTIVE_ASSETS]
    const picked = spec.split(',').map((item) => {
        const symbol = ACTIVE_ASSETS.find((s) => norm(s) === norm(item))
        if (!symbol) {
            throw new Error(
                `unknown asset "${item.trim()}" (use ${ACTIVE_ASSETS.join(', ')}; --amount sets the amount)`
            )
        }
        return symbol
    })
    return ACTIVE_ASSETS.filter((s) => picked.includes(s))
}
const isSubset = (assets: string[]) => assets.length < ACTIVE_ASSETS.length
const assetsText = (assets: string[]) => (assets.length === 1 ? assets[0] : `each of ${assets.join(', ')}`)

/** "0.0001" in OFT shared decimals (6 for every Frax OFT). */
function toSharedDecimals(value: string): BigNumber {
    if (!/^\d+(\.\d{0,6})?$/.test(value.trim())) throw new Error(`--amount ${value}: use up to 6 decimals`)
    return utils.parseUnits(value.trim(), SHARED_DECIMALS)
}

const fmtUnits = (v: BigNumber, decimals = 18, digits = 6) => {
    const [i, f = ''] = utils.formatUnits(v, decimals).split('.')
    const frac = f.slice(0, digits).replace(/0+$/, '')
    return frac ? `${i}.${frac}` : i
}
const fmtDuration = (s: number) => (s >= 3600 ? `${(s / 3600).toFixed(1)} h` : `${Math.max(1, Math.round(s / 60))} min`)
/** Local decimals from a leg amount (shared amount x conversion rate, rate = 10^(decimals - 6)). */
const decimalsOf = (amountLD: BigNumber, amountSD: BigNumber) =>
    SHARED_DECIMALS + amountLD.div(amountSD).toString().length - 1
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))
const firstLine = (e: unknown) => ((e as Error).message ?? String(e)).split('\n')[0].slice(0, 220)

async function mapLimit<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
    const out: R[] = new Array(items.length)
    let next = 0
    const worker = async () => {
        while (next < items.length) {
            const i = next++
            out[i] = await fn(items[i])
        }
    }
    await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker))
    return out
}

// ─── Per-chain facts (memoized) ─────────────────────────────────────────────────────────────

const memo = new Map<string, Promise<unknown>>()
const once = <T>(key: string, fn: () => Promise<T>) => {
    if (!memo.has(key)) memo.set(key, fn())
    return memo.get(key) as Promise<T>
}

const blockTime = (chains: Chains, eid: number) =>
    once(`blocktime:${eid}`, async () => {
        const rpc = chains.provider(eid)
        const latest = await rpc.getBlock('latest')
        const span = Math.min(2000, latest.number)
        const earlier = await rpc.getBlock(latest.number - span)
        return (latest.timestamp - earlier.timestamp) / span
    })

const rateOf = (chains: Chains, oft: string, eid: number) =>
    once(`rate:${eid}:${oft}`, async () => BigNumber.from(await chains.at(oft, eid).decimalConversionRate()))

/** Source confirmations a message from `oft` to `dstEid` waits for (ULN302 send config, type 2). */
async function confirmations(chains: Chains, eid: number, oft: string, dstEid: number) {
    const endpoint = chains.at(await chains.at(oft, eid).endpoint(), eid)
    const lib: string = await endpoint.getSendLibrary(oft, dstEid)
    const raw: string = await endpoint.getConfig(oft, lib, dstEid, 2)
    const [cfg] = utils.defaultAbiCoder.decode(['tuple(uint64,uint8,uint8,uint8,address[],address[])'], raw)
    return Number(cfg[0])
}

// ─── Legs ───────────────────────────────────────────────────────────────────────────────────

export interface LegPlan {
    index: number
    src: number
    dst: number
    issues: string[]
    batch?: Batch
    gasCost: BigNumber
    hubCost: BigNumber
    expectedS: number
    expectedDetail: string
    tempo?: { gasToken: string; need: BigNumber; balance: BigNumber; allowance: BigNumber }
    /** The source wallet has no HopV2 batch call: the owner sends each asset through the RemoteHopV2 itself. */
    ownerSends: boolean
}

const spokeToSpoke = (src: number, dst: number) => src !== FRAXTAL_EID && dst !== FRAXTAL_EID

/** Build (and, for the dry run, simulate) one leg. Problems are collected, never thrown. */
export async function planLeg(
    chains: Chains,
    index: number,
    src: number,
    dst: number,
    amountSD: BigNumber,
    simulate: boolean,
    viaHop: boolean,
    assets: string[] = ACTIVE_ASSETS
) {
    const p: LegPlan = {
        index, src, dst, issues: [],
        gasCost: constants.Zero, hubCost: constants.Zero, expectedS: 0, expectedDetail: '', ownerSends: false,
    } // prettier-ignore
    const { at, codeAt } = chains
    const srcWallet = walletOn(src)
    const to = utils.hexZeroPad(walletOn(dst), 32)
    try {
        if ((await codeAt(srcWallet, src)) === '0x') throw new Error(`no wallet at ${srcWallet} on ${nameOf(src)}`)
        if ((await codeAt(walletOn(dst), dst)) === '0x')
            throw new Error(`no wallet at ${walletOn(dst)} on ${nameOf(dst)}`)
        const owner: string = await at(srcWallet, src).owner()
        if (!eq(owner, OWNER)) p.issues.push(`${nameOf(src)} wallet owner is ${owner}, not ${OWNER}`)

        // Every asset of the run must exist on both ends.
        const legs = []
        const zeroLegs = []
        for (const symbol of assets) {
            const asset = await resolveAsset(chains, symbol, src, dst, srcWallet)
            if (typeof asset === 'string') {
                p.issues.push(asset)
                continue
            }
            const srcRate = await rateOf(chains, asset.srcOft, src)
            legs.push(legFromAsset(asset, amountSD.mul(srcRate)))
            zeroLegs.push(legFromAsset(asset, constants.Zero))
        }
        if (p.issues.length) return p

        const base = { srcEid: src, dstEid: dst, walletAddr: srcWallet, to, valueBps: FEE_BPS }
        p.batch = await planBatch(chains, { ...base, legs, route: viaHop ? 'hop' : 'auto' })
        const route = p.batch.route
        const hopped = route === 'hop' && spokeToSpoke(src, dst)
        p.ownerSends = route === 'hop' && !p.batch.walletCanSend
        if (p.ownerSends && p.batch.tip20)
            p.issues.push(`${nameOf(src)}: owner sends with TIP20 fees are not supported`)

        // Expected wait: the slowest asset's first message, plus the hub's second message for spoke -> spoke hops.
        const firstDst = hopped ? FRAXTAL_EID : dst
        const firstConf = Math.max(
            ...(await Promise.all(legs.map((l) => confirmations(chains, src, l.srcOft, firstDst))))
        )
        p.expectedS = firstConf * (await blockTime(chains, src)) + DELIVERY_OVERHEAD_S
        p.expectedDetail = `${nameOf(src)} ${firstConf} conf`
        if (hopped) {
            const hubConf = Math.max(
                ...(await Promise.all(assets.map((s) => confirmations(chains, FRAXTAL_EID, HUB_LOCKBOX[s], dst))))
            )
            p.expectedS += hubConf * (await blockTime(chains, FRAXTAL_EID)) + DELIVERY_OVERHEAD_S
            p.expectedDetail += ` + Fraxtal ${hubConf} conf`

            // The Fraxtal hub hop pays every second leg from its own FRAX.
            const hub = at(FRAXTAL_HOP, FRAXTAL_EID)
            for (const s of assets) {
                const amount = amountSD.mul(await rateOf(chains, HUB_LOCKBOX[s], FRAXTAL_EID))
                const q = await hub.quote(HUB_LOCKBOX[s], dst, to, amount, 0, '0x', { from: FRAXTAL_HOP })
                p.hubCost = p.hubCost.add(q)
            }
        }

        if (p.batch.tip20) {
            const token = at(p.batch.gasToken, src)
            const [balance, allowance] = await Promise.all([token.balanceOf(OWNER), token.allowance(OWNER, srcWallet)])
            p.tempo = { gasToken: p.batch.gasToken, need: p.batch.totalFee, balance, allowance }
        }
        if (!simulate) return p

        // Zero amounts: the hop skips the token pull, so legs whose tokens have not arrived yet are still checked.
        // Fees and msg.value are real; the owner's native balance (or Tempo fee-token storage) is overridden.
        const zero = await planBatch(chains, {
            ...base,
            legs: zeroLegs,
            route,
            gasToken: p.batch.gasToken || undefined,
        })
        const override = zero.tip20
            ? tip20Override(zero.gasToken, OWNER, srcWallet, utils.parseUnits('1000000', 6))
            : nativeOverride(OWNER, zero.value)
        const gas = p.ownerSends
            ? await simulateOwnerSends(chains, zero, override)
            : ((await simulateBatch(chains, zero, override)) ?? BigNumber.from(FALLBACK_GAS))
        const gasUnits = withBps(gas.add(SKIPPED_TRANSFER_GAS), GAS_BPS)
        const rpc = chains.provider(src)
        // The same fees a real run sends with (the chain's suggested tip, not ethers' 1.5 gwei default). The node checks
        // the owner's balance against the max fee per gas, so that is what the owner must hold.
        const fees = await feeOverrides(rpc)
        if (!zero.tip20) p.gasCost = gasUnits.mul(maxFeePerGas(fees))
        p.issues.push(...(await sendBlockers(chains, src, OWNER, gasUnits, fees)))
    } catch (e) {
        p.issues.push(firstLine(e))
    }
    return p
}

/**
 * The owner path with zero amounts, as the owner (native balance overridden): per asset withdrawOFT from the wallet,
 * approve the hop, and the RemoteHopV2's sendOFT. Throws on a revert; returns the gas of all of them.
 */
async function simulateOwnerSends(chains: Chains, b: Batch, override: StateOverride) {
    const rpc = chains.provider(b.srcEid)
    const abi = chains.at(b.hop, b.srcEid).interface // one ABI for the wallet, the token and the hop
    let gas = constants.Zero
    for (const l of b.legs) {
        const calls: [string, { to: string; data: string; value?: string }][] = [
            [`withdrawOFT ${l.symbol}`, { to: b.walletAddr, data: abi.encodeFunctionData('withdrawOFT', [l.token, OWNER, l.amountLD]) }],
            [`approve ${l.symbol}`, { to: l.token, data: abi.encodeFunctionData('approve', [b.hop, l.amountLD]) }],
            [`sendOFT ${l.symbol}`, {
                to: b.hop,
                data: abi.encodeFunctionData('sendOFT', [l.srcOft, b.dstEid, b.to, l.amountLD]),
                value: utils.hexValue(withBps(l.fee, FEE_BPS)),
            }],
        ] // prettier-ignore
        for (const [label, c] of calls) {
            const call = { from: OWNER, ...c }
            await rpc.send('eth_call', [call, 'latest', override]).catch((e) => {
                throw new Error(`simulated ${label} reverted: ${e.error?.message ?? e.body ?? e.message}`)
            })
            const est = await rpc.send('eth_estimateGas', [call, 'latest', override]).catch(() => undefined)
            gas = gas.add(est ?? OWNER_CALL_FALLBACK_GAS)
        }
    }
    return gas
}

// ─── Report ─────────────────────────────────────────────────────────────────────────────────

async function report(chains: Chains, route: number[], amountSD: BigNumber, plans: LegPlan[], assets: string[]) {
    const what = isSubset(assets) ? assetsText(assets) : 'each asset'
    console.log(`\nRoute (${plans.length} legs, ${fmtUnits(amountSD, SHARED_DECIMALS)} of ${what} per leg):`)
    console.log('  ' + route.map(nameOf).join(' -> '))
    console.log(
        '\nLeg  Source -> Destination              route   fee (source native)       hub 2nd legs  expect    check'
    )
    for (const p of plans) {
        const b = p.batch
        const fee = !b ? '-' : b.tip20 ? `${fmtUnits(b.totalFee, 6)} USD` : `${fmtUnits(b.value)} ${symbolOf(p.src)}`
        console.log(
            `${String(p.index + 1).padStart(3)}  ${`${nameOf(p.src)} -> ${nameOf(p.dst)}`.padEnd(32)} ` +
                `${(!b ? '-' : p.ownerSends ? 'hop*' : b.route).padEnd(7)} ${fee.padEnd(25)} ` +
                `${p.hubCost.isZero() ? '-' : `${fmtUnits(p.hubCost, 18, 2)} FRAX`}`.padEnd(14) +
                fmtDuration(p.expectedS).padEnd(10) +
                (p.issues.length ? 'PROBLEM' : 'ok')
        )
        for (const i of p.issues) console.log(`       ! ${i}`)
    }
    for (const p of plans.filter((x) => x.ownerSends)) {
        console.log(
            `  * leg ${p.index + 1}: the ${nameOf(p.src)} wallet has no HopV2 batch call (older implementation), so the ` +
                `owner takes the tokens out (withdrawOFT) and calls RemoteHopV2.sendOFT itself, one tx per asset`
        )
    }

    const total = plans.reduce((a, p) => a + p.expectedS, 0)
    console.log(`\nExpected relay time ~${fmtDuration(total)} (each OFT's send confirmations + ~2 min per message).`)
    for (const p of plans.filter((x) => x.expectedS > 3600)) {
        const last = p.index === route.length - 2
        console.log(
            `  ${last ? '' : '! '}leg ${p.index + 1} ${nameOf(p.src)} -> ${nameOf(p.dst)} waits ~${fmtDuration(p.expectedS)} ` +
                `(${p.expectedDetail})` +
                (last
                    ? '; it is last, so nothing waits on it'
                    : '; every later leg waits too: move it to the end with --route')
        )
    }

    let deficits = 0
    const need = new Map<number, BigNumber>()
    for (const p of plans) {
        if (!p.batch || p.batch.tip20) continue
        need.set(p.src, (need.get(p.src) ?? constants.Zero).add(p.batch.value).add(p.gasCost))
    }
    console.log(
        `\nOwner ${OWNER}, native per source chain (fee + ${FEE_BPS / 100}% + gas estimate +30% at the max fee per gas):`
    )
    console.log('  Chain           needs                     has                       deficit')
    for (const [eid, n] of need) {
        const has = await chains.provider(eid).getBalance(OWNER)
        const deficit = n.gt(has) ? n.sub(has) : constants.Zero
        if (!deficit.isZero()) deficits++
        const sym = symbolOf(eid)
        console.log(
            `  ${nameOf(eid).padEnd(15)} ${`${fmtUnits(n)} ${sym}`.padEnd(25)} ${`${fmtUnits(has)} ${sym}`.padEnd(25)} ` +
                (deficit.isZero() ? 'ok' : `${fmtUnits(deficit)} ${sym}`)
        )
    }

    for (const p of plans.filter((x) => x.tempo)) {
        const t = p.tempo!
        const needTok = t.need.add(1_000_000) // + ~1 USD for the Tempo transactions' own gas, paid in the fee token
        const deficit = needTok.gt(t.balance) ? needTok.sub(t.balance) : constants.Zero
        if (!deficit.isZero()) deficits++
        console.log(
            `\n${nameOf(p.src)}: the owner pays fees in fee token ${t.gasToken}: needs ~${fmtUnits(needTok, 6)}, ` +
                `has ${fmtUnits(t.balance, 6)}` +
                (deficit.isZero() ? ' (ok)' : `, deficit ${fmtUnits(deficit, 6)}`) +
                `; allowance to the wallet ${fmtUnits(t.allowance, 6)} (--execute approves what it needs)`
        )
    }

    const hubNeed = plans.reduce((a, p) => a.add(p.hubCost), constants.Zero)
    const hubWant = withBps(hubNeed, HUB_PLAN_BPS)
    const hubHas = await chains.provider(FRAXTAL_EID).getBalance(FRAXTAL_HOP)
    const hubDeficit = hubWant.gt(hubHas) ? hubWant.sub(hubHas) : constants.Zero
    if (!hubDeficit.isZero()) deficits++
    console.log(
        `\nFraxtal hub hop ${FRAXTAL_HOP} pays every spoke -> spoke second leg from its own FRAX: ` +
            `needs ${fmtUnits(hubNeed, 18, 2)} (+15% = ${fmtUnits(hubWant, 18, 2)}), has ${fmtUnits(hubHas, 18, 2)}` +
            (hubDeficit.isZero()
                ? ' (ok)'
                : `; top up ${fmtUnits(hubDeficit, 18, 2)} FRAX (it accepts plain transfers)`)
    )

    const first = plans[0]
    if (first?.batch && first.index === 0) {
        const holdings = await Promise.all(
            first.batch.legs.map(
                async (l) => [l, await chains.at(l.token, first.src).balanceOf(walletOn(first.src))] as const
            )
        )
        const lacking = holdings.filter(([l, bal]) => bal.lt(l.amountLD))
        if (lacking.length) deficits++
        console.log(
            `\nStarting wallet on ${nameOf(first.src)} holds: ` +
                holdings
                    .map(([l, bal]) => `${l.symbol} ${fmtUnits(bal, decimalsOf(l.amountLD, amountSD))}`)
                    .join(', ') +
                (lacking.length
                    ? `\n  ! not enough ${lacking.map(([l]) => l.symbol).join(', ')} for ${fmtUnits(amountSD, 6)} each`
                    : ' (ok)')
        )
    }
    const problems = plans.filter((p) => p.issues.length).length
    console.log(
        deficits ? `\n${deficits} funding gap(s) above; fund them, then rerun the dry run.` : '\nNo funding gaps.'
    )
    if (problems) console.log(`${problems} leg(s) have problems (PROBLEM above); fix them before --execute.`)
    return { deficits, problems }
}

// ─── Execute ────────────────────────────────────────────────────────────────────────────────
//
// Progress lives in the route's state file (runFiles). A leg's batch hash and nonce (or each owner sendOFT's) are
// saved the moment the tx is broadcast, so a crash or a dead RPC never sends it twice. On a rerun a recorded tx is
// checked first: mined, it waits for delivery; reverted or dropped (never mined, the owner's nonce unused), nothing
// left the wallet (or the owner), so it is sent again.
// Within a run, a failing leg is retried (RPC trouble, timeouts) unless it needs a person (NeedsAction).

interface SentTx {
    txHash: string
    nonce?: number
}
interface Attempt extends SentTx {
    outcome: string
    at: string
    asset?: string
}
export interface LegState {
    index: number
    src: number
    dst: number
    route?: string
    /** The wallet's batch tx. */
    txHash?: string
    nonce?: number
    /** Instead, when the owner sends (a source wallet without the HopV2 batch call): its sendOFT tx per asset. */
    sender?: 'owner'
    txs?: Record<string, SentTx>
    /** The owner's withdrawOFT and approve txs before those sends, for the evidence. */
    prep?: { label: string; txHash: string }[]
    sentAt?: string
    deliveredAt?: string
    attempts?: Attempt[]
}
interface RelayState {
    route: number[]
    amountSD: string
    viaHop?: boolean
    /** Set when --tokens picks a subset; absent means every active asset. */
    assets?: string[]
    legs: LegState[]
}
const assetsOf = (state: RelayState) => state.assets ?? [...ACTIVE_ASSETS]

/** The txs that carry a leg's LayerZero messages: the wallet's batch, or the owner's sendOFT per asset. */
const legHashes = (ls: LegState) => (ls.txHash ? [ls.txHash] : Object.values(ls.txs ?? {}).map((t) => t.txHash))

interface LzMessage {
    pathway?: { srcEid?: number; dstEid?: number }
    status?: { name?: string }
    destination?: {
        tx?: { txHash?: string; blockTimestamp?: number | string }
        lzCompose?: { status?: string; txs?: { txHash?: string }[] }
    }
    transfers?: { symbol?: string; amount?: string }[]
}

/** The LayerZero messages a tx sent, or why they could not be read. */
async function lzMessages(txHash: string): Promise<LzMessage[] | string> {
    try {
        const res = await fetch(LZ_SCAN_API + txHash, { signal: AbortSignal.timeout(15_000) })
        if (res.status === 404) return []
        if (!res.ok) return `LayerZero Scan HTTP ${res.status}`
        return ((await res.json()) as { data?: LzMessage[] }).data ?? []
    } catch {
        return 'LayerZero Scan unreachable'
    }
}

/** The Fraxtal hub's onward messages for a hop's first message: those of the first lzCompose tx that sent any. */
async function hubSecond(m: LzMessage): Promise<{ hash: string; msgs: LzMessage[] } | string | undefined> {
    for (const t of m.destination?.lzCompose?.txs ?? []) {
        if (!t.txHash) continue
        const msgs = await lzMessages(t.txHash)
        if (typeof msgs === 'string') return msgs
        if (msgs.length) return { hash: t.txHash, msgs }
    }
    return undefined
}

/**
 * A leg is delivered once LayerZero Scan shows every message that ends in the destination wallet DELIVERED: each
 * message the leg's txs sent or, on a spoke -> spoke hop, the message the Fraxtal hub sent onward from each one's
 * lzCompose. Nothing is read from wallet balances, so runs can share wallets. `deliveredAt` is when the last of those
 * messages landed (its destination block time), so a leg confirmed on a later run still records when it was delivered.
 * `summary` counts the messages by pathway and status, for the logs.
 */
export async function lzDelivery(
    ls: LegState,
    assets: number
): Promise<{ done: boolean; summary: string; deliveredAt?: string }> {
    const hopped = ls.route === 'hop' && spokeToSpoke(ls.src, ls.dst)
    const finals: string[] = []
    const landed: (number | undefined)[] = []
    const final = (m: LzMessage) => {
        const at = Number(m.destination?.tx?.blockTimestamp)
        finals.push(`${m.pathway?.srcEid}->${m.pathway?.dstEid} ${m.status?.name ?? '?'}`)
        landed.push(Number.isFinite(at) && at > 0 ? at : undefined)
    }
    for (const hash of legHashes(ls)) {
        const first = await lzMessages(hash)
        if (typeof first === 'string') return { done: false, summary: first }
        for (const m of first) {
            if (!hopped || m.status?.name !== 'DELIVERED') {
                final(m)
                continue
            }
            const second = await hubSecond(m)
            if (typeof second === 'string') return { done: false, summary: second }
            if (second) {
                for (const m2 of second.msgs) final(m2)
            } else {
                const compose = m.destination?.lzCompose?.status
                finals.push(
                    `${FRAXTAL_EID}->${ls.dst} not sent by the hub yet${compose ? ` (compose ${compose})` : ''}`
                )
                landed.push(undefined)
            }
        }
    }
    const counts = new Map<string, number>()
    for (const f of finals) counts.set(f, (counts.get(f) ?? 0) + 1)
    if (finals.length < assets) counts.set('not indexed yet', assets - finals.length)
    const summary = 'LayerZero Scan: ' + [...counts].map(([key, n]) => (n > 1 ? `${key} x${n}` : key)).join(', ')
    const done = finals.length >= assets && finals.every((f) => f.endsWith(' DELIVERED'))
    const times = landed.filter((t): t is number => t !== undefined)
    const deliveredAt =
        done && times.length === finals.length ? new Date(Math.max(...times) * 1000).toISOString() : undefined
    return { done, summary, deliveredAt }
}

const LEG_TRIES = 3
const RETRY_WAIT_MS = 60_000

function loadState(
    root: string,
    route: number[],
    amountSD: BigNumber,
    reset: boolean,
    viaHop: boolean,
    assets: string[]
) {
    const stateFile = runFiles(route, viaHop, assets).state
    const file = path.join(root, stateFile)
    let state: RelayState = {
        route,
        amountSD: amountSD.toString(),
        ...(viaHop ? { viaHop } : {}),
        ...(isSubset(assets) ? { assets } : {}),
        legs: route.slice(1).map((dst, i) => ({ index: i, src: route[i], dst })),
    }
    if (!reset && fs.existsSync(file)) {
        state = JSON.parse(fs.readFileSync(file, 'utf8')) as RelayState
        if (state.route.join(',') !== route.join(',') || state.amountSD !== amountSD.toString()) {
            throw new NeedsAction(`${stateFile} is for another amount; pass the same --amount or --reset`)
        }
    }
    const save = () => fs.writeFileSync(file, JSON.stringify(state, null, 2) + '\n')
    return { state, save, file, root }
}

/**
 * Move a recorded tx into the leg's history so it is sent again: the batch, or one asset's owner send. The leg's send
 * time is dropped once nothing of it is left in flight.
 */
export function forgetTx(ls: LegState, outcome: string, asset?: string) {
    const at = new Date().toISOString()
    if (asset) {
        const txs = ls.txs ?? {}
        const t = txs[asset]
        if (!t) return
        ;(ls.attempts ??= []).push({ ...t, outcome, at, asset })
        delete txs[asset]
        if (Object.keys(txs).length) return
        delete ls.txs
        delete ls.sender
    } else {
        if (!ls.txHash) return
        ;(ls.attempts ??= []).push({ txHash: ls.txHash, nonce: ls.nonce, outcome, at })
        delete ls.txHash
        delete ls.nonce
    }
    delete ls.sentAt
}

/** A recorded tx: mined, reverted, or dropped (never mined, the owner's nonce unused). Waits while it is pending. */
async function settleTx(chains: Chains, ls: LegState, t: SentTx): Promise<'mined' | 'reverted' | 'dropped'> {
    const rpc = chains.provider(ls.src)
    let receipt = await rpc.getTransactionReceipt(t.txHash)
    if (!receipt && (await rpc.getTransaction(t.txHash))) {
        console.log(`   ${t.txHash} is still pending; waiting for it to be mined`)
        receipt = await rpc.waitForTransaction(t.txHash, 1, 15 * 60_000)
    }
    if (receipt) return receipt.status === 1 ? 'mined' : 'reverted'
    const nonceNow = await rpc.getTransactionCount(OWNER, 'latest')
    if (t.nonce !== undefined && nonceNow <= t.nonce) return 'dropped'
    throw new NeedsAction(
        `${t.txHash} is not found on ${nameOf(ls.src)} but the owner's nonce moved past ${t.nonce ?? '?'}. ` +
            `Check the explorer; if it really never went out, rerun with --resend-leg ${ls.index + 1}`
    )
}

/** Settle a leg's recorded txs: keep the mined ones, forget the reverted or dropped ones (sent again after this). */
export async function checkSentTxs(chains: Chains, ls: LegState, save: () => void) {
    const recorded: [string | undefined, SentTx][] = ls.txHash
        ? [[undefined, { txHash: ls.txHash, nonce: ls.nonce }]]
        : Object.entries(ls.txs ?? {})
    for (const [asset, t] of recorded) {
        console.log(`   resuming: already sent ${asset ? `${asset} ` : ''}${t.txHash}`)
        const outcome = await settleTx(chains, ls, t)
        if (outcome === 'mined') continue
        forgetTx(ls, outcome, asset)
        save()
        console.log(
            `   ${t.txHash} ${outcome === 'reverted' ? `reverted on ${nameOf(ls.src)}` : 'was never mined (owner nonce unused)'}; ` +
                `nothing left the ${asset ? 'owner' : 'wallet'}, so it is sent again`
        )
    }
}

/** One leg: send its batch (or the owner's sends) unless recorded, then wait for delivery. */
async function runLeg(
    chains: Chains,
    pk: string,
    ls: LegState,
    relay: ReturnType<typeof loadState>,
    amountSD: BigNumber
): Promise<'delivered' | 'later' | 'timeout'> {
    const { src, dst } = ls
    const { save } = relay
    const p = await planLeg(chains, ls.index, src, dst, amountSD, false, !!relay.state.viaHop, assetsOf(relay.state))
    if (p.issues.length || !p.batch) throw new Error(p.issues.join('; '))

    if (legHashes(ls).length) await checkSentTxs(chains, ls, save)
    // A leg the owner started sending stays with the owner, even if the wallet was upgraded since.
    const byOwner = p.ownerSends || !!ls.txs
    const unsent = byOwner ? p.batch.legs.filter((l) => !ls.txs?.[l.symbol]) : ls.txHash ? [] : p.batch.legs
    if (unsent.length) {
        // The source holds this leg's tokens (the wallet, plus the owner on an owner-sent leg), and the hub can pay
        // its second legs. Read a few times before giving up: right after the previous leg lands, a load-balanced RPC
        // node can still answer an older block.
        let short: string[] = []
        for (let read = 1; read <= 4; read++) {
            short = []
            for (const l of unsent) {
                const token = chains.at(l.token, src)
                let held: BigNumber = await token.balanceOf(walletOn(src))
                if (byOwner) held = held.add(await token.balanceOf(OWNER))
                if (held.lt(l.amountLD)) short.push(l.symbol)
            }
            if (!short.length) break
            if (read < 4) await sleep(15_000)
        }
        if (short.length) throw new NeedsAction(`${nameOf(src)} wallet lacks ${short.join(', ')} for this leg`)
        if (!p.hubCost.isZero()) {
            const hubHas = await chains.provider(FRAXTAL_EID).getBalance(FRAXTAL_HOP)
            if (hubHas.lt(withBps(p.hubCost, HUB_EXECUTE_BPS))) {
                throw new NeedsAction(
                    `Fraxtal hub hop holds ${fmtUnits(hubHas, 18, 2)} FRAX, this leg's second legs need ` +
                        `~${fmtUnits(p.hubCost, 18, 2)}; top it up first`
                )
            }
        }
        const signer = new Wallet(pk, chains.provider(src))
        if (byOwner) {
            await sendFromOwner(chains, signer, p, ls, unsent, save)
        } else {
            try {
                const receipt = await executeBatch(chains, signer, p.batch, (tx) => {
                    ls.route = p.batch?.route
                    ls.txHash = tx.hash
                    ls.nonce = tx.nonce
                    ls.sentAt = new Date().toISOString()
                    save()
                })
                console.log(`   confirmed in block ${receipt.blockNumber}: ${LZ_SCAN}${receipt.transactionHash}`)
            } catch (e) {
                // A mined revert moved nothing: record it, and let a person look before more gas is spent.
                const receipt = ls.txHash ? await chains.provider(src).getTransactionReceipt(ls.txHash) : undefined
                if (receipt?.status === 0) {
                    const hash = ls.txHash
                    forgetTx(ls, 'reverted')
                    save()
                    throw new NeedsAction(
                        `batch ${hash} reverted on ${nameOf(src)}; nothing left the wallet, rerun to send again`
                    )
                }
                throw e
            }
        }
    }

    // Wait until LayerZero Scan shows every message delivered; the timeout follows the leg's confirmation config.
    const hashes = legHashes(ls)
    const assets = p.batch.legs.length
    const sentMs = Date.parse(ls.sentAt ?? new Date().toISOString())
    let lz = await lzDelivery(ls, assets)
    if (!lz.done && p.expectedS > LONG_LEG_S) {
        console.log(
            `   this leg waits ~${fmtDuration(p.expectedS)} (${p.expectedDetail}); expected on ${nameOf(dst)} around ` +
                `${new Date(sentMs + p.expectedS * 1000).toISOString()}. Rerun --execute after that (nothing is resent).`
        )
        return 'later'
    }
    const timeoutMs = Math.max(45 * 60_000, p.expectedS * 1500 + 10 * 60_000)
    // Monotonic clock: the devcontainer VM can pause and jump the wall clock, which would end the wait early.
    const started = performance.now()
    let lastLog = 0
    while (!lz.done) {
        if (performance.now() - lastLog > 60_000) {
            lastLog = performance.now()
            const mins = ((performance.now() - started) / 60_000).toFixed(1)
            console.log(`   ${mins} min: waiting for delivery on ${nameOf(dst)}; ${lz.summary}`)
        }
        if (performance.now() - started > timeoutMs) {
            console.log(
                `   timed out after ${Math.round(timeoutMs / 60_000)} min (expected ~${fmtDuration(p.expectedS)}). ` +
                    `${lz.summary}\n   Check ${hashes.map((h) => LZ_SCAN + h).join(' ')}. On a spoke -> ` +
                    `spoke leg, a stuck compose on Fraxtal usually means the hub hop ran out of FRAX. ` +
                    `Rerun --execute to keep waiting (nothing is resent).`
            )
            return 'timeout'
        }
        await sleep(LZ_POLL_MS)
        lz = await lzDelivery(ls, assets)
    }
    // LayerZero Scan's delivery time rather than now: a long leg is usually confirmed on a later run.
    ls.deliveredAt = lz.deliveredAt ?? new Date().toISOString()
    save()
    const took = fmtDuration((Date.parse(ls.deliveredAt) - sentMs) / 1000)
    console.log(
        `   delivered: LayerZero Scan shows all ${assets} messages to ${nameOf(dst)} delivered (${took} after sending)`
    )
    return 'delivered'
}

/**
 * A leg whose source wallet has no HopV2 batch call (Plume's older implementation). Per asset, the owner takes the
 * tokens out of the wallet (withdrawOFT; only what it doesn't already hold, so a resume never takes twice), approves
 * the RemoteHopV2 and calls its sendOFT, as any user would. Each sendOFT is recorded the moment it is broadcast.
 */
export async function sendFromOwner(
    chains: Chains,
    signer: Signer,
    p: LegPlan,
    ls: LegState,
    unsent: Leg[],
    save: () => void
) {
    const b = p.batch
    if (!b) throw new Error(`leg ${ls.index + 1} has no plan`)
    const { src, dst } = ls
    const rpc = chains.provider(src)
    const wallet = chains.at(b.walletAddr, src).connect(signer)
    const hop = chains.at(b.hop, src).connect(signer)
    // Static call and estimate without fee fields, then the tx with an explicit gas limit (as executeBatch does).
    const ownerTx = async (
        label: string,
        c: Contract,
        fn: string,
        args: unknown[],
        value?: BigNumber,
        onHash?: OnSent
    ) => {
        const v = value ? { value } : {}
        await c.callStatic[fn](...args, v)
        const gasLimit = withBps(await c.estimateGas[fn](...args, v), GAS_BUFFER_BPS)
        const fees = await feeOverrides(rpc)
        const cost = (value ?? constants.Zero).add(gasLimit.mul(maxFeePerGas(fees)))
        const balance = await rpc.getBalance(OWNER)
        if (balance.lt(cost)) {
            throw new NeedsAction(
                `owner holds ${utils.formatEther(balance)} ${symbolOf(src)}, ${label} needs ${utils.formatEther(cost)} with gas`
            )
        }
        const blockers = await sendBlockers(chains, src, OWNER, gasLimit, fees)
        if (blockers.length) throw new NeedsAction(blockers.join('; '))
        return sendTx(chains, src, label, c[fn](...args, { ...v, ...fees, gasLimit }), onHash)
    }
    const prep = (label: string) => (tx: { hash: string }) => {
        ;(ls.prep ??= []).push({ label, txHash: tx.hash })
        save()
    }

    for (const l of unsent) {
        const token = chains.at(l.token, src).connect(signer)
        const held: BigNumber = await token.balanceOf(OWNER)
        if (held.lt(l.amountLD)) {
            const label = `withdrawOFT ${l.symbol}`
            await ownerTx(label, wallet, 'withdrawOFT', [l.token, OWNER, l.amountLD.sub(held)], undefined, prep(label))
        }
        if ((await token.allowance(OWNER, b.hop)).lt(l.amountLD)) {
            const label = `approve ${l.symbol}`
            await ownerTx(label, token, 'approve', [b.hop, l.amountLD], undefined, prep(label))
        }
        // The hop refunds whatever the send doesn't use to the caller (the owner).
        const fee: BigNumber = await hop.quote(l.srcOft, dst, b.to, l.amountLD, 0, '0x', { from: OWNER })
        try {
            const args = [l.srcOft, dst, b.to, l.amountLD]
            await ownerTx(`sendOFT ${l.symbol}`, hop, 'sendOFT', args, withBps(fee, FEE_BPS), (tx) => {
                ls.route = b.route
                ls.sender = 'owner'
                ;(ls.txs ??= {})[l.symbol] = { txHash: tx.hash, nonce: tx.nonce }
                ls.sentAt ??= new Date().toISOString()
                save()
            })
        } catch (e) {
            // A mined revert moved nothing: the tokens are still the owner's. Record it and let a person look.
            const t = ls.txs?.[l.symbol]
            if (t && (await rpc.getTransactionReceipt(t.txHash))?.status === 0) {
                forgetTx(ls, 'reverted', l.symbol)
                save()
                throw new NeedsAction(
                    `sendOFT ${l.symbol} ${t.txHash} reverted on ${nameOf(src)}; the tokens stayed with the owner, ` +
                        'rerun to send again'
                )
            }
            throw e
        }
    }
    console.log(`   all ${unsent.length} sendOFT txs confirmed on ${nameOf(src)}`)
}

async function execute(
    chains: Chains,
    relay: ReturnType<typeof loadState>,
    amountSD: BigNumber,
    opts: { maxLegs: number }
) {
    const pk = process.env.PK_CONFIG_DEPLOYER || process.env.PRIVATE_KEY
    if (!pk) throw new NeedsAction('--execute needs PK_CONFIG_DEPLOYER (or PRIVATE_KEY): the wallets owner key')
    const signerAddress = new Wallet(pk).address
    if (!eq(signerAddress, OWNER)) throw new NeedsAction(`signer ${signerAddress} is not the wallets' owner ${OWNER}`)
    const { state, save, file } = relay

    let ran = 0
    try {
        for (const ls of state.legs) {
            if (ls.deliveredAt) continue
            if (ran >= opts.maxLegs) break
            ran++
            console.log(`\n── Leg ${ls.index + 1}/${state.legs.length}: ${nameOf(ls.src)} -> ${nameOf(ls.dst)}`)
            let result: Awaited<ReturnType<typeof runLeg>> | undefined
            for (let attempt = 1; !result; attempt++) {
                try {
                    result = await runLeg(chains, pk, ls, relay, amountSD)
                } catch (e) {
                    save()
                    if (e instanceof NeedsAction || attempt >= LEG_TRIES) {
                        throw new Error(
                            `leg ${ls.index + 1} stopped: ${firstLine(e)}\n   Fix it and rerun --execute to resume.`
                        )
                    }
                    console.log(`   attempt ${attempt}/${LEG_TRIES} failed: ${firstLine(e)}; retrying in 1 min`)
                    await sleep(RETRY_WAIT_MS)
                }
            }
            if (result === 'later') return
            if (result === 'timeout') {
                process.exitCode = 2
                return
            }
        }
        const done = state.legs.filter((l) => l.deliveredAt).length
        console.log(`\n${done}/${state.legs.length} legs delivered. State: ${file}`)
    } finally {
        if (state.legs.some((l) => legHashes(l).length || l.attempts?.length)) {
            console.log(`Evidence: ${await writeEvidence(relay.root, state)}`)
        }
    }
}

const shortHash = (h: string) => `${h.slice(0, 10)}…${h.slice(-6)}`
const scanLink = (h: string) => `[${shortHash(h)}](${LZ_SCAN}${h})`
const delivery = (m: LzMessage) => (m.destination?.tx?.txHash ? `\`${m.destination.tx.txHash}\`` : '-')
const utc = (iso?: string) => (iso ? iso.slice(0, 16).replace('T', ' ') : '-')
const routeLabel = (ls: LegState) => {
    if (ls.route !== 'hop') return 'direct'
    const how =
        ls.src === FRAXTAL_EID
            ? 'HopV2 from the Fraxtal hub'
            : ls.dst === FRAXTAL_EID
              ? 'HopV2 to Fraxtal'
              : 'HopV2 via Fraxtal'
    return ls.sender === 'owner' ? `${how}, sent by the owner` : how
}

/**
 * A shareable record of the run in the route's evidence file (runFiles): per leg, the source and destination chains
 * and every LayerZero message with its LayerZero Scan link. A spoke -> spoke leg's second messages are sent by the
 * Fraxtal hub hop's lzCompose txs, which LayerZero Scan lists on each first message.
 */
async function writeEvidence(root: string, state: RelayState) {
    const amount = fmtUnits(BigNumber.from(state.amountSD), SHARED_DECIMALS)
    const sent = state.legs.filter((l) => legHashes(l).length)
    const delivered = state.legs.filter((l) => l.deliveredAt).length
    const ownerChains = [...new Set(state.legs.filter((l) => l.sender === 'owner').map((l) => nameOf(l.src)))]
    const out = [
        '## Frax wallet ring smoketest',
        '',
        `Generated by \`frax:wallet:smoketest\` (--execute or --status) at ${utc(new Date().toISOString())} UTC. ` +
            'Do not edit by hand.',
        '',
        `Route: ${state.route.map(nameOf).join(' -> ')}`,
        '',
        `Each leg sends ${amount} of ${assetsText(assetsOf(state))} from the source chain's dev FraxOFTWallet ` +
            `to the destination chain's dev wallet, in one batch tx signed by the owner ${OWNER}. A leg is ` +
            'delivered once LayerZero Scan shows every one of its messages delivered. Legs between two spokes go through ' +
            'HopV2 on Fraxtal, so each asset is two LayerZero messages: source -> Fraxtal, then Fraxtal -> destination.' +
            (state.viaHop
                ? ' This run sends every leg through HopV2 (`--via-hop`): a leg from Fraxtal is sent by the hub hop ' +
                  `${FRAXTAL_HOP} itself, and a leg to Fraxtal by the source RemoteHopV2 ${REMOTE_HOP}, as one ` +
                  'LayerZero message per asset.'
                : '') +
            (ownerChains.length
                ? ` The ${ownerChains.join(', ')} wallet has no HopV2 batch call (older implementation), so there the ` +
                  'owner took the tokens out of the wallet (withdrawOFT) and called the RemoteHopV2 sendOFT itself, ' +
                  'one tx per asset.'
                : ''),
        '',
        `**${delivered} of ${state.legs.length} legs delivered, ${sent.length - delivered} in flight.**`,
        '',
        '| Leg | From | To | Route | Sent (UTC) | Delivered (UTC) | LayerZero Scan |',
        '|---|---|---|---|---|---|---|',
    ]
    for (const ls of state.legs) {
        const hashes = legHashes(ls)
        out.push(
            `| ${ls.index + 1} | ${nameOf(ls.src)} (${ls.src}) | ${nameOf(ls.dst)} (${ls.dst}) | ` +
                `${hashes.length ? routeLabel(ls) : '-'} | ${utc(ls.sentAt)} | ` +
                `${utc(ls.deliveredAt)} | ${hashes.length ? hashes.map(scanLink).join('<br>') : 'not sent'} |`
        )
    }

    // Every message of every sent leg, read from LayerZero Scan.
    const row = (m: LzMessage, hash: string) => {
        const t = m.transfers?.[0]
        const pathway = `${nameOf(m.pathway?.srcEid ?? 0)} -> ${nameOf(m.pathway?.dstEid ?? 0)}`
        return `| ${t ? `${t.symbol} ${t.amount}` : '?'} | ${pathway} | ${m.status?.name ?? '?'} | ${scanLink(hash)} | ${delivery(m)} |`
    }
    const sections = await mapLimit(state.legs, 4, async (ls) => {
        const hashes = legHashes(ls)
        if (!hashes.length && !ls.attempts?.length) return []
        const lines = [
            '',
            `### Leg ${ls.index + 1}: ${nameOf(ls.src)} -> ${nameOf(ls.dst)}` +
                (ls.route === 'hop' ? ` (${routeLabel(ls)})` : ''),
            '',
        ]
        if (ls.txHash) lines.push(`Batch tx on ${nameOf(ls.src)}: ${LZ_SCAN}${ls.txHash}`, '')
        if (ls.txs) {
            lines.push(
                `Sent by the owner through the RemoteHopV2 on ${nameOf(ls.src)}, one sendOFT tx per asset ` +
                    `(the wallet there has no HopV2 batch call).` +
                    (ls.prep?.length
                        ? ` Before that, on ${nameOf(ls.src)}: ` +
                          ls.prep.map((t) => `${t.label} \`${t.txHash}\``).join(', ') +
                          '.'
                        : ''),
                ''
            )
        }
        if (hashes.length) {
            lines.push(
                '| Asset | Message | Status | LayerZero Scan | Delivery tx on destination |',
                '|---|---|---|---|---|'
            )
            for (const hash of hashes) {
                const first = await lzMessages(hash)
                if (typeof first === 'string' || !first.length) {
                    const why = typeof first === 'string' ? first : 'not indexed by LayerZero Scan yet'
                    lines.push(`| | ${nameOf(ls.src)} -> | ${why} | ${scanLink(hash)} | |`)
                    continue
                }
                for (const m of first) {
                    lines.push(row(m, hash))
                    if (m.pathway?.dstEid !== FRAXTAL_EID || ls.dst === FRAXTAL_EID) continue
                    const second = await hubSecond(m)
                    if (!second || typeof second === 'string') {
                        lines.push(`| | Fraxtal -> ${nameOf(ls.dst)} | ${second ?? 'not sent by the hub yet'} | | |`)
                    } else for (const m2 of second.msgs) lines.push(row(m2, second.hash))
                }
            }
        }
        for (const a of ls.attempts ?? []) {
            lines.push(
                '',
                `Earlier tx ${a.asset ? `(${a.asset}) ` : ''}${LZ_SCAN}${a.txHash}: ${a.outcome} (${utc(a.at)} UTC).`
            )
        }
        return lines
    })
    const file = path.join(root, runFiles(state.route, !!state.viaHop, assetsOf(state)).evidence)
    fs.writeFileSync(file, [...out, ...sections.flat(), ''].join('\n'))
    return file
}

async function printStatus(root: string, route: number[], amountSD: BigNumber, viaHop: boolean, assets: string[]) {
    const file = path.join(root, runFiles(route, viaHop, assets).state)
    const saved = fs.existsSync(file)
    const state: RelayState = saved
        ? (JSON.parse(fs.readFileSync(file, 'utf8')) as RelayState)
        : loadState(root, route, amountSD, true, viaHop, assets).state
    if (saved) console.log(`Evidence: ${await writeEvidence(root, state)}`)
    console.log(
        `${file}${saved ? '' : ' (nothing saved yet)'}\n${state.route.map(nameOf).join(' -> ')}, ` +
            `${fmtUnits(BigNumber.from(state.amountSD), 6)} of ${assetsText(assetsOf(state))} per leg`
    )
    for (const ls of state.legs) {
        const hashes = legHashes(ls)
        const what = ls.deliveredAt
            ? `delivered ${ls.deliveredAt}`
            : hashes.length
              ? `sent ${ls.sentAt} ${hashes.map((h) => LZ_SCAN + h).join(' ')}`
              : 'not sent'
        console.log(
            `${String(ls.index + 1).padStart(3)}  ${`${nameOf(ls.src)} -> ${nameOf(ls.dst)}`.padEnd(32)} ${what}`
        )
        for (const a of ls.attempts ?? []) {
            console.log(`       earlier tx ${a.asset ? `(${a.asset}) ` : ''}${a.txHash} ${a.outcome} (${a.at})`)
        }
    }
}

// ─── Task ───────────────────────────────────────────────────────────────────────────────────

task('frax:wallet:smoketest', 'Relay all active assets around a ring of mesh chains through the dev wallets')
    .addOptionalParam(
        'route',
        'Comma-separated eids or names (default: the full ring, X Layer last)',
        undefined,
        types.string
    )
    .addOptionalParam('amount', 'Amount of each asset per leg, up to 6 decimals', '0.0001', types.string)
    .addOptionalParam(
        'tokens',
        `Comma-separated assets to relay (default: all of ${ACTIVE_ASSETS.join(', ')}); a subset keeps its own progress and evidence files`,
        undefined,
        types.string
    )
    .addOptionalParam('maxLegs', 'With --execute: run at most this many legs', undefined, types.int)
    .addOptionalParam(
        'resendLeg',
        "With --execute: forget leg N's recorded tx and send it again (only if it never went out)",
        undefined,
        types.int
    )
    .addFlag(
        'viaHop',
        'Send every leg through HopV2, also legs from and to Fraxtal (own progress and evidence files; see the header)'
    )
    .addFlag('execute', 'Send the legs, resuming from the saved progress (default is a dry run that needs no key)')
    .addFlag('reset', 'With --execute: forget the saved progress and start over')
    .addFlag(
        'status',
        `Print the saved progress, rewrite the evidence file (${EVIDENCE_DIR}/SMOKETEST*.md) from LayerZero Scan, and exit`
    )
    .setAction(
        async (
            args: {
                route?: string
                amount: string
                tokens?: string
                maxLegs?: number
                resendLeg?: number
                viaHop: boolean
                execute: boolean
                reset: boolean
                status: boolean
            },
            hre: HardhatRuntimeEnvironment
        ) => {
            const root = hre.config.paths.root
            const chains = loadChains(root)
            const route = parseRoute(args.route ?? DEFAULT_ROUTE.join(','))
            const amountSD = toSharedDecimals(args.amount)
            if (amountSD.isZero()) throw new Error('--amount must be positive')
            const assets = parseTokens(args.tokens)
            for (const eid of route) chains.configOf(eid)

            const { viaHop } = args
            if (args.status) return await printStatus(root, route, amountSD, viaHop, assets)
            if (args.resendLeg !== undefined && !args.execute) throw new Error('--resend-leg only works with --execute')
            const relay = args.execute ? loadState(root, route, amountSD, args.reset, viaHop, assets) : undefined
            if (relay && args.resendLeg !== undefined) {
                const ls = relay.state.legs[args.resendLeg - 1]
                if (!ls)
                    throw new Error(`--resend-leg ${args.resendLeg}: the route has ${relay.state.legs.length} legs`)
                if (ls.deliveredAt) throw new Error(`leg ${args.resendLeg} was already delivered`)
                // An owner-sent leg keeps the sends that were mined; only the ones with no receipt are forgotten.
                for (const [asset, t] of Object.entries(ls.txs ?? {})) {
                    if (!(await chains.provider(ls.src).getTransactionReceipt(t.txHash))) {
                        forgetTx(ls, 'forgotten with --resend-leg', asset)
                    }
                }
                forgetTx(ls, 'forgotten with --resend-leg')
                relay.save()
                console.log(`Leg ${args.resendLeg}: recorded tx forgotten; it is sent again below.`)
            }

            // On a resume, only the legs still to deliver are planned and checked.
            const legs = route
                .slice(1)
                .map((dst, i) => ({ i, src: route[i], dst }))
                .filter((l) => !relay?.state.legs[l.i].deliveredAt)
            if (!legs.length) return await printStatus(root, route, amountSD, viaHop, assets)
            console.log(`Planning ${legs.length} legs...`)
            const plans = await mapLimit(legs, 4, (l) =>
                planLeg(chains, l.i, l.src, l.dst, amountSD, true, viaHop, assets)
            )
            const { problems } = await report(chains, route, amountSD, plans, assets)

            if (!relay) {
                console.log('\nDry run: nothing sent. Add --execute to send (start with --max-legs 1 as a canary).')
                return
            }
            if (problems) throw new Error('refusing to execute while a remaining leg has problems')
            await execute(chains, relay, amountSD, { maxLegs: args.maxLegs ?? Infinity })
        }
    )
