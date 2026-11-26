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

export async function trace(originChain: bigint, originTx: Hash) {
  const originNetwork = networks.find(({ chainId }) => BigInt(chainId) === originChain)
  if (!originNetwork) throw new Error('Origin chain must be Base Sepolia, Ethereum Sepolia or Unichain Sepolia')
  const originClient = await clientFor(originNetwork)
  const receipt = await originClient.getTransactionReceipt({ hash: originTx })
  const originBlock = await originClient.getBlock({ blockNumber: receipt.blockNumber })

  const [reaction, ...destinations] = await Promise.allSettled([
    explainFreeze(originTx, originChain),
    ...networks.map(async (network) => {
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
            blockTimestampDeltaSeconds: block.timestamp - originBlock.timestamp,
          }
        }
      }
      return { chainId: network.chainId, vault: address, transactionHash: null }
    }),
  ])
  return {
    origin: {
      chainId: originChain, transactionHash: originTx, gasUsed: receipt.gasUsed, blockNumber: receipt.blockNumber,
      timestamp: originBlock.timestamp, status: receipt.status,
    },
    reaction: reaction.status === 'fulfilled' ? reaction.value : { error: String(reaction.reason) },
    destinations: destinations.map((result, i) =>
      result.status === 'fulfilled' ? result.value : { chainId: networks[i].chainId, error: String(result.reason) },
    ),
  }
}
