import { readFile } from 'node:fs/promises'
import {
  createPublicClient, decodeEventLog, http, isAddress, parseAbiItem,
  type Address, type Hash, type Hex,
} from 'viem'
import { z } from 'zod'
import config from '../config/chains.json' with { type: 'json' }

export const scored = parseAbiItem(
  'event Scored(uint256 indexed chainId, bytes32 indexed originTx, uint32 indexed version, uint64 originBlock, uint32 logIndex, int256 score, int256 threshold, uint16[10] features, int256[10] contributions, int256 baseline, bool freezeRequested)',
)
export const activated = parseAbiItem(
  'event ModelActivated(uint32 indexed version, uint8 width, int256 threshold, bytes32 modelHash)',
)

const featureNames = [
  'raw_amount_log2', 'same_token_amount_jump', 'same_recipient', 'new_recipient', 'new_token',
  'block_gap_closeness', 'recent_transfer_count', 'token_switch', 'recent_recipient_changes',
  'other_chain_observations',
]

export const hashSchema = z.string().regex(/^0x[0-9a-fA-F]{64}$/).transform((hash) => hash.toLowerCase() as Hash)
const hexSchema = z.string().regex(/^0x(?:[0-9a-fA-F]{2})*$/).transform((hex) => hex as Hex)
const snapshotSchema = z.object({
  format: z.literal('reactnet-telemetry-v1'),
  sample: z.boolean().optional(),
  logs: z.array(z.object({
    blockNumber: z.string().regex(/^\d+$/).transform(BigInt),
    logIndex: z.number().int().nonnegative(),
    transactionHash: hashSchema,
    topics: z.tuple([hexSchema]).rest(hexSchema),
    data: hexSchema,
  })),
})

type RawLog = z.output<typeof snapshotSchema>['logs'][number]
type EventName = 'Scored' | 'ModelActivated'
type Query = { event: EventName, originTx?: Hash, originChain?: bigint, latest?: boolean }

function decode(log: RawLog) {
  return {
    ...decodeEventLog({ abi: [scored, activated], topics: log.topics, data: log.data }),
    position: {
      blockNumber: log.blockNumber,
      logIndex: log.logIndex,
      transactionHash: log.transactionHash,
    },
  }
}

type Telemetry = ReturnType<typeof decode>

function order(events: Telemetry[]) {
  return events.sort((a, b) => {
    if (a.position.blockNumber === b.position.blockNumber) return a.position.logIndex - b.position.logIndex
    return a.position.blockNumber < b.position.blockNumber ? -1 : 1
  })
}

export function requireEnv(name: string) {
  const value = process.env[name]
  if (!value) throw new Error(`Set ${name} in the shell environment`)
  return value
}

export function envAddress(name: string): Address {
  const value = requireEnv(name)
  if (!isAddress(value, { strict: false })) throw new Error(`Invalid address in ${name}`)
  return value
}

export function uintFromEnv(name: string) {
  const value = requireEnv(name)
  if (!/^\d+$/.test(value)) throw new Error(`Expected a decimal number in ${name}`)
  return BigInt(value)
}

export function logPageSize() {
  const size = process.env.REACTNET_LOG_PAGE_SIZE ? uintFromEnv('REACTNET_LOG_PAGE_SIZE') : 2_000n
  if (size === 0n) throw new Error('REACTNET_LOG_PAGE_SIZE must be positive')
  return size
}

/** Says that an answer comes from a snapshot file. Undefined when the live chain is read. */
export async function snapshotNote() {
  const path = process.env.REACTNET_SNAPSHOT
  if (!path) return undefined
  const { sample } = snapshotSchema.parse(JSON.parse(await readFile(path, 'utf8')))
  return sample
    ? 'Sample data: synthetic demo data, not a real transfer or freeze.'
    : 'Read from the REACTNET_SNAPSHOT file, not from the live chain. Treat it as sample data unless it is a real export.'
}

export async function readTelemetry(query: Query): Promise<Telemetry[]> {
  const path = process.env.REACTNET_SNAPSHOT
  if (path) {
    const snapshot = snapshotSchema.parse(JSON.parse(await readFile(path, 'utf8')))
    const matches = order(snapshot.logs.map(decode).filter((record) => {
      if (record.eventName !== query.event) return false
      if (record.eventName === 'ModelActivated') return true
      return (!query.originTx || record.args.originTx.toLowerCase() === query.originTx)
        && (query.originChain === undefined || record.args.chainId === query.originChain)
    }))
    return query.latest ? matches.slice(-1) : matches
  }

  const address = envAddress('REACTIVE_ADDRESS')
  const first = uintFromEnv('REACTIVE_FROM_BLOCK')
  const pageSize = logPageSize()
  const client = createPublicClient({ transport: http(requireEnv('LASNA_RPC_URL')) })
  if (await client.getChainId() !== config.reactive.chainId) throw new Error('Wrong chain ID from LASNA_RPC_URL')
  let end = await client.getBlockNumber()
  const matched: Telemetry[] = []
  while (end >= first) {
    const begin = end - first < pageSize ? first : end - pageSize + 1n
    const range = { address, fromBlock: begin, toBlock: end, strict: true } as const
    const logs = query.event === 'Scored'
      ? await client.getLogs({ ...range, event: scored, args: { originTx: query.originTx, chainId: query.originChain } })
      : await client.getLogs({ ...range, event: activated })
    const page = order(logs.filter((log) => !log.removed).map((log) => {
      if (log.blockNumber === null || log.logIndex === null || log.transactionHash === null) {
        throw new Error('Expected mined Lasna log')
      }
      return {
        args: log.args,
        eventName: log.eventName,
        position: { blockNumber: log.blockNumber, logIndex: log.logIndex, transactionHash: log.transactionHash },
      } as Telemetry
    }))
    if (query.latest && page.length) return page.slice(-1)
    matched.push(...page)
    end = begin - 1n
  }
  return order(matched)
}

function present(record: Extract<Telemetry, { eventName: 'Scored' }>) {
  const args = record.args
  const features = featureNames.map((feature, i) => ({
    feature, input: args.features[i], contribution: args.contributions[i],
  }))
  return {
    origin: {
      chainId: args.chainId, transactionHash: args.originTx, blockNumber: args.originBlock, logIndex: args.logIndex,
    },
    reaction: record.position,
    version: args.version,
    scale: 1024,
    score: args.score,
    threshold: args.threshold,
    freezeRequested: args.freezeRequested,
    baseline: args.baseline,
    features: features.sort((a, b) => {
      const left = a.contribution < 0n ? -a.contribution : a.contribution
      const right = b.contribution < 0n ? -b.contribution : b.contribution
      return left > right ? -1 : left === right ? 0 : 1
    }),
  }
}

export async function currentScore() {
  const [record] = await readTelemetry({ event: 'Scored', latest: true })
  return { currentScore: record?.eventName === 'Scored' ? present(record) : null }
}

export async function explainFreeze(originTx: Hash, originChain?: bigint) {
  const matches = await readTelemetry({ event: 'Scored', originTx, originChain })
  return {
    originTx,
    decisions: matches.flatMap((record) =>
      record.eventName === 'Scored' && record.args.freezeRequested ? [present(record)] : [],
    ),
  }
}

export async function modelVersion() {
  const [record] = await readTelemetry({ event: 'ModelActivated', latest: true })
  return {
    activeModel: record?.eventName === 'ModelActivated'
      ? { ...record.args, activation: record.position, scale: 1024 }
      : null,
  }
}

export function toJson(value: unknown) {
  return JSON.stringify(value, (_, item) => typeof item === 'bigint' ? item.toString() : item, 2)
}
