import { createPublicClient, http, parseAbiItem, type Hash } from 'viem'
import config from '../config/chains.json' with { type: 'json' }
import { envAddress, explainFreeze, logPageSize, requireEnv, uintFromEnv } from './telemetry.ts'

const frozen = parseAbiItem('event Frozen(bytes32 indexed originTx, int256 score, uint256 unlockAt)')
const networks = [
  { ...config.destinations.baseSepolia, rpc: 'BASE_SEPOLIA_RPC_URL', vault: 'BASE_VAULT_ADDRESS', start: 'BASE_VAULT_FROM_BLOCK' },
  { ...config.destinations.ethereumSepolia, rpc: 'ETHEREUM_SEPOLIA_RPC_URL', vault: 'ETH_VAULT_ADDRESS', start: 'ETH_VAULT_FROM_BLOCK' },
  { ...config.destinations.unichainSepolia, rpc: 'UNICHAIN_SEPOLIA_RPC_URL', vault: 'UNI_VAULT_ADDRESS', start: 'UNI_VAULT_FROM_BLOCK' },
]

async function clientFor(network: typeof networks[number]) {
  const client = createPublicClient({ transport: http(requireEnv(network.rpc)) })
  if (await client.getChainId() !== network.chainId) throw new Error(`Wrong chain ID from ${network.rpc}`)
  return client
}

async function reactionEvidence(originTx: Hash, originChain: bigint | undefined, destinationsOnly: boolean) {
  if (destinationsOnly) return { originTx, decisions: [], status: 'skipped' } as const
  try {
    const result = await explainFreeze(originTx, originChain)
    return { ...result, status: result.decisions.length ? 'available' : 'no-match' } as const
  } catch (error) {
    return { originTx, decisions: [], status: 'unavailable', error: String(error) } as const
  }
}

async function destinationEvidence(originTx: Hash, originTimestamp?: bigint) {
  const results = await Promise.allSettled(networks.map(async (network) => {
    const client = await clientFor(network)
    const address = envAddress(network.vault)
    const first = uintFromEnv(network.start)
    const end = await client.getBlockNumber()
    const size = logPageSize()
    for (let from = first; from <= end; from += size) {
      const to = from + size - 1n < end ? from + size - 1n : end
      const logs = await client.getLogs({
        address, fromBlock: from, toBlock: to, event: frozen, args: { originTx }, strict: true,
      })
      const firstMatch = logs.filter((log) => !log.removed).sort((a, b) => {
        if (a.blockNumber === b.blockNumber) return a.logIndex - b.logIndex
        return a.blockNumber < b.blockNumber ? -1 : 1
      })[0]
      if (firstMatch) {
        const [callback, block] = await Promise.all([
          client.getTransactionReceipt({ hash: firstMatch.transactionHash }),
          client.getBlock({ blockNumber: firstMatch.blockNumber }),
        ])
        return {
          chainId: network.chainId, vault: address, transactionHash: callback.transactionHash,
          blockNumber: callback.blockNumber, timestamp: block.timestamp, gasUsed: callback.gasUsed,
          score: firstMatch.args.score, unlockAt: firstMatch.args.unlockAt,
          blockTimestampDeltaSeconds: originTimestamp === undefined ? undefined : block.timestamp - originTimestamp,
        }
      }
    }
    return { chainId: network.chainId, vault: address, transactionHash: null, fromBlock: first, toBlock: end }
  }))
  return results.map((result, i) =>
    result.status === 'fulfilled' ? result.value : { chainId: networks[i].chainId, error: String(result.reason) },
  )
}

export async function explainFreezeWithDestinations(originTx: Hash, originChain: bigint | undefined, destinationsOnly: boolean) {
  const reaction = await reactionEvidence(originTx, originChain, destinationsOnly)
  if (reaction.status === 'available') return { originTx, decisions: reaction.decisions }
  return {
    ...reaction,
    destinations: await destinationEvidence(originTx),
  }
}

export async function trace(originChain: bigint, originTx: Hash, destinationsOnly = false) {
  const originNetwork = networks.find(({ chainId }) => BigInt(chainId) === originChain)
  if (!originNetwork) throw new Error('Origin chain must be Base Sepolia, Ethereum Sepolia or Unichain Sepolia')
  const originClient = await clientFor(originNetwork)
  const receipt = await originClient.getTransactionReceipt({ hash: originTx })
  const originBlock = await originClient.getBlock({ blockNumber: receipt.blockNumber })

  const [reaction, destinations] = await Promise.all([
    reactionEvidence(originTx, originChain, destinationsOnly),
    destinationEvidence(originTx, originBlock.timestamp),
  ])
  return {
    origin: {
      chainId: originChain, transactionHash: originTx, gasUsed: receipt.gasUsed, blockNumber: receipt.blockNumber,
      timestamp: originBlock.timestamp, status: receipt.status,
    },
    reaction,
    destinations,
  }
}
