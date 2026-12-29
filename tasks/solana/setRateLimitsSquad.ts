import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import path from 'node:path'

import { fetchMint, mplToolbox } from '@metaplex-foundation/mpl-toolbox'
import {
    Option,
    createNoopSigner,
    publicKey,
    signerIdentity,
    transactionBuilder,
    unwrapOption,
} from '@metaplex-foundation/umi'
import { createUmi } from '@metaplex-foundation/umi-bundle-defaults'
import { PublicKey, VersionedMessage, VersionedTransaction } from '@solana/web3.js'
import bs58 from 'bs58'
import { BigNumber, Contract, providers, utils } from 'ethers'
import { task } from 'hardhat/config'

import { types as devtoolsTypes } from '@layerzerolabs/devtools-evm-hardhat'
import { EndpointId } from '@layerzerolabs/lz-definitions'
import { OftPDA, oft } from '@layerzerolabs/oft-v2-solana-sdk'

import { createSolanaConnectionFactory } from '../common/utils'

/**
 * Squads transactions that set Solana's side of the Solana <> Fraxtal lane the way every EVM spoke is set:
 * outbound gets the lane limit, inbound 10% more, on the same window. The lane limit is what Fraxtal enforces
 * for the Solana eid, so Fraxtal's outbound limit to Solana has to be live first (round 1 of the rollout in
 * scripts/ops/RateLimits/README.md).
 *
 * Solana's buckets differ from the EVM limiter in two ways (programs/oft/src): a send refills the inbound
 * bucket and a delivery refills the outbound bucket, so they measure net flow; and setting a bucket fills it.
 */

interface Args {
    tokens?: string
    remove: boolean
    squadsAuthority?: string
    fraxtalRpc?: string
    outDir?: string
    dryRun: boolean
}

interface Bucket {
    capacity: bigint
    refillPerSecond: bigint
}

type Direction = 'OutboundRateLimit' | 'InboundRateLimit'

const SOLANA_EID = EndpointId.SOLANA_V2_MAINNET
const FRAXTAL_EID = EndpointId.FRAXTAL_V2_MAINNET
const SOLANA_CHAIN_ID = 111111111
const FRAXTAL_CHAIN_ID = 252
/** RateLimitTable.INBOUND_HEADROOM_BPS: a chain admits 10% more than its peer lets out. */
const INBOUND_HEADROOM_BPS = 1_000n
const TOKENS = ['WFRAX', 'sfrxUSD', 'sfrxETH', 'frxUSD', 'frxETH']
const DIRECTIONS: { kind: Direction; label: string; field: 'outboundRateLimiter' | 'inboundRateLimiter' }[] = [
    { kind: 'OutboundRateLimit', label: 'outbound', field: 'outboundRateLimiter' },
    { kind: 'InboundRateLimit', label: 'inbound', field: 'inboundRateLimiter' },
]
const FRAXTAL_OFT_ABI = [
    'function peers(uint32 eid) view returns (bytes32)',
    'function sharedDecimals() view returns (uint8)',
    'function decimalConversionRate() view returns (uint256)',
    'function rateLimitGlobalConfig() view returns (tuple(bool isGloballyDisabled))',
    'function rateLimitConfig(uint32 eid) view returns (tuple(bool overrideDefaultConfig, bool outboundEnabled, bool inboundEnabled, uint32 outboundWindow, uint32 inboundWindow, uint112 outboundLimit, uint112 inboundLimit))',
]

function selectedTokens(tokens?: string): string[] {
    if (!tokens) return TOKENS
    return tokens
        .split(',')
        .map((token) => token.trim())
        .filter(Boolean)
        .map((token) => {
            const known = TOKENS.find((candidate) => candidate.toLowerCase() === token.toLowerCase())
            if (!known) throw new Error(`Unknown token '${token}'. Known tokens: ${TOKENS.join(', ')}`)
            return known
        })
}

function fraxtalRpcFromConfig(): string {
    const config = JSON.parse(readFileSync(path.join('scripts', 'L0Config.json'), 'utf8')) as {
        Proxy: { chainid: number; RPC: string }[]
    }
    const entry = config.Proxy.find((candidate) => Number(candidate.chainid) === FRAXTAL_CHAIN_ID)
    if (!entry) throw new Error('Fraxtal is missing from scripts/L0Config.json')
    return entry.RPC
}

function amount(value: bigint, decimals: number): string {
    const [whole, fraction = ''] = utils.formatUnits(BigNumber.from(value.toString()), decimals).split('.')
    const grouped = whole.replace(/\B(?=(\d{3})+(?!\d))/g, ',')
    const trimmed = fraction.replace(/0+$/, '')
    return trimmed ? `${grouped}.${trimmed}` : grouped
}

function describe(bucket: Bucket | null, decimals: number): string {
    if (!bucket) return 'none'
    if (bucket.refillPerSecond === 0n) return `${amount(bucket.capacity, decimals)}, never refills`
    const hours = Number(bucket.capacity / bucket.refillPerSecond) / 3600
    return `${amount(bucket.capacity, decimals)} per ${+hours.toFixed(2)}h`
}

function sameBucket(a: Bucket | null, b: Bucket | null): boolean {
    if (!a || !b) return a === b
    return a.capacity === b.capacity && a.refillPerSecond === b.refillPerSecond
}

function bucketOf(limiter: Option<{ capacity: bigint; refillPerSecond: bigint }>): Bucket | null {
    const value = unwrapOption(limiter)
    return value ? { capacity: BigInt(value.capacity), refillPerSecond: BigInt(value.refillPerSecond) } : null
}

/** A bucket of `capacity` that refills in `windowSeconds`, rounding the refill down. */
function bucket(capacity: bigint, windowSeconds: bigint): Bucket {
    const refillPerSecond = capacity / windowSeconds
    if (refillPerSecond === 0n) throw new Error(`A capacity of ${capacity} cannot refill over ${windowSeconds}s`)
    return { capacity, refillPerSecond }
}

function log10(value: bigint): number {
    const digits = value.toString()
    if (!/^10*$/.test(digits)) throw new Error(`${digits} is not a power of 10`)
    return digits.length - 1
}

task(
    'lz:oft:solana:rate-limits:squads',
    "Build Squads transactions that set the Solana OFTs' rate limits for the Fraxtal lane to match Fraxtal"
)
    .addOptionalParam('tokens', `Comma-separated tokens, default ${TOKENS.join(',')}`, undefined, devtoolsTypes.string)
    .addFlag('remove', 'Remove both buckets instead (emergency)')
    .addOptionalParam(
        'squadsAuthority',
        'Expected OFT admin (the Squads vault); refuses if the live admin differs',
        undefined,
        devtoolsTypes.string
    )
    .addOptionalParam('fraxtalRpc', 'Fraxtal RPC, in place of the one in scripts/L0Config.json', undefined, devtoolsTypes.string)
    .addOptionalParam('outDir', 'Output directory, default scripts/ops/RateLimits/txs', undefined, devtoolsTypes.string)
    .addFlag('dryRun', 'Plan and simulate without writing files')
    .setAction(async (args: Args) => {
        const mode = args.remove ? 'remove' : 'apply'
        const outDir = args.outDir ?? path.join('scripts', 'ops', 'RateLimits', 'txs')
        const connection = await createSolanaConnectionFactory()(SOLANA_EID)
        const umi = createUmi(connection.rpcEndpoint).use(mplToolbox())
        const fraxtalRpc = args.fraxtalRpc ?? fraxtalRpcFromConfig()
        const fraxtal = new providers.StaticJsonRpcProvider(fraxtalRpc)
        const network = await fraxtal.getNetwork()
        if (network.chainId !== FRAXTAL_CHAIN_ID) {
            throw new Error(`${fraxtalRpc} is chain ${network.chainId}, not Fraxtal (${FRAXTAL_CHAIN_ID})`)
        }
        console.log(`== Solana (eid ${SOLANA_EID}), lane to Fraxtal (eid ${FRAXTAL_EID}): ${mode}`)

        const written: string[] = []
        for (const token of selectedTokens(args.tokens)) {
            const deployment = JSON.parse(
                readFileSync(path.join('deployments', 'solana-mainnet', `${token}OFT.json`), 'utf8')
            ) as { programId: string; mint: string; oftStore: string }
            const programId = publicKey(deployment.programId)
            const oftStore = publicKey(deployment.oftStore)
            const store = await oft.accounts.fetchOFTStore({ rpc: umi.rpc }, oftStore)
            const admin = store.admin.toString()
            if (args.squadsAuthority && publicKey(args.squadsAuthority).toString() !== admin) {
                throw new Error(`${token}: the live admin is ${admin}, not ${args.squadsAuthority}`)
            }
            const signer = createNoopSigner(publicKey(admin))
            umi.use(signerIdentity(signer))
            const decimals = (await fetchMint(umi, publicKey(deployment.mint))).decimals
            const solanaRate = BigInt(store.ld2sdRate)

            const [peerPda] = new OftPDA(programId).peer(oftStore, FRAXTAL_EID)
            const peer = await oft.accounts.safeFetchPeerConfig({ rpc: umi.rpc }, peerPda)
            if (!peer || peer.peerAddress.every((byte) => byte === 0)) {
                throw new Error(`${token}: the Solana OFT has no Fraxtal peer`)
            }
            const fraxtalOft = new Contract(
                utils.getAddress(utils.hexlify(peer.peerAddress.slice(12))),
                FRAXTAL_OFT_ABI,
                fraxtal
            )
            const backPeer: string = await fraxtalOft.peers(SOLANA_EID)
            if (backPeer.toLowerCase() !== utils.hexlify(new PublicKey(deployment.oftStore).toBytes()).toLowerCase()) {
                throw new Error(`${token}: Fraxtal ${fraxtalOft.address} does not peer the OFT store ${deployment.oftStore}`)
            }
            console.log(`${token}: OFT store ${deployment.oftStore}, admin ${admin}, ${decimals} decimals`)

            const want: Record<Direction, Bucket | null> = { OutboundRateLimit: null, InboundRateLimit: null }
            if (!args.remove) {
                const [lane, global, sharedDecimals, fraxtalRate] = await Promise.all([
                    fraxtalOft.rateLimitConfig(SOLANA_EID),
                    fraxtalOft.rateLimitGlobalConfig(),
                    fraxtalOft.sharedDecimals(),
                    fraxtalOft.decimalConversionRate(),
                ])
                if (decimals - log10(solanaRate) !== sharedDecimals) {
                    throw new Error(`${token}: Solana and Fraxtal disagree on shared decimals`)
                }
                const fraxtalDecimals = sharedDecimals + log10(BigInt(fraxtalRate.toString()))
                const fraxtalBucket = (enabled: boolean, limit: BigNumber, window: number) =>
                    enabled ? `${amount(BigInt(limit.toString()), fraxtalDecimals)} per ${window / 3600}h` : 'off'
                console.log(
                    `  Fraxtal ${fraxtalOft.address} for Solana: out ${fraxtalBucket(lane.outboundEnabled, lane.outboundLimit, lane.outboundWindow)}, in ${fraxtalBucket(lane.inboundEnabled, lane.inboundLimit, lane.inboundWindow)}${global.isGloballyDisabled ? ', globally disabled' : ''}`
                )
                if (!lane.outboundEnabled) {
                    throw new Error(
                        `${token}: Fraxtal's outbound limit to Solana is off. Execute round 1 on Fraxtal first (scripts/ops/RateLimits/README.md), or pass --remove`
                    )
                }
                const fraxtalLimit = BigInt(lane.outboundLimit.toString())
                const shared = fraxtalLimit / BigInt(fraxtalRate.toString())
                if (shared * BigInt(fraxtalRate.toString()) !== fraxtalLimit) {
                    throw new Error(`${token}: Fraxtal's limit is not a whole number of shared units`)
                }
                const window = BigInt(lane.outboundWindow)
                const outbound = shared * solanaRate
                want.OutboundRateLimit = bucket(outbound, window)
                want.InboundRateLimit = bucket((outbound * (10_000n + INBOUND_HEADROOM_BPS)) / 10_000n, window)
            }

            const instructions = []
            for (const { kind, label, field } of DIRECTIONS) {
                const current = bucketOf(peer[field])
                if (sameBucket(current, want[kind])) {
                    console.log(`  ${label}: ${describe(current, decimals)} (unchanged)`)
                    continue
                }
                const refilled = current && want[kind] ? '; the bucket starts full again' : ''
                console.log(`  ${label}: ${describe(current, decimals)} -> ${describe(want[kind], decimals)}${refilled}`)
                instructions.push(
                    oft.setPeerConfig(
                        { admin: signer, oftStore },
                        { __kind: kind, rateLimit: want[kind] ?? undefined, remote: FRAXTAL_EID },
                        programId
                    )
                )
            }

            const file = path.join(outDir, `RateLimits-${SOLANA_CHAIN_ID}-${mode}-${token}.txt`)
            if (instructions.length === 0) {
                console.log('  matches')
                if (!args.dryRun && existsSync(file)) {
                    rmSync(file)
                    console.log(`  removed the stale ${file}`)
                }
                continue
            }

            const built = await transactionBuilder().add(instructions).setFeePayer(signer).buildWithLatestBlockhash(umi)
            const transaction = new VersionedTransaction(VersionedMessage.deserialize(built.serializedMessage))
            const simulation = await connection.simulateTransaction(transaction, {
                sigVerify: false,
                replaceRecentBlockhash: true,
                commitment: 'confirmed',
                accounts: { encoding: 'base64', addresses: [peerPda.toString()] },
            })
            if (simulation.value.err) {
                console.log((simulation.value.logs ?? []).join('\n'))
                throw new Error(`${token}: the transaction fails as ${admin}: ${JSON.stringify(simulation.value.err)}`)
            }
            const after = simulation.value.accounts?.[0]
            if (!after) throw new Error(`${token}: the simulation returned no peer config`)
            const [afterPeer] = oft.accounts
                .getPeerConfigAccountDataSerializer()
                .deserialize(new Uint8Array(Buffer.from(after.data[0], 'base64')))
            for (const { kind, label, field } of DIRECTIONS) {
                const got = bucketOf(afterPeer[field])
                if (!sameBucket(got, want[kind])) {
                    throw new Error(
                        `${token}: after the simulated transaction the ${label} bucket is ${describe(got, decimals)}, not ${describe(want[kind], decimals)}`
                    )
                }
            }
            console.log(`  simulated as ${admin}: the peer config then matches`)

            const base58 = bs58.encode(transaction.serialize())
            if (!args.dryRun) {
                mkdirSync(outDir, { recursive: true })
                writeFileSync(file, base58, 'utf8')
                written.push(file)
            }
            console.log(`  ${args.dryRun ? 'PLAN' : 'WRITE'} ${instructions.length} instruction(s) -> ${file}`)
            console.log(`  BASE64 (for an explorer's transaction inspector): ${Buffer.from(transaction.serialize()).toString('base64')}`)
        }
        if (written.length !== 0) {
            console.log('Import each file into Squads as a base58 transaction. The tokens are independent, so any order works.')
        }
    })
