import { strict as assert } from 'node:assert'
import { execFile, execFileSync } from 'node:child_process'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { after, before, test } from 'node:test'
import { promisify } from 'node:util'
import { Client } from '@modelcontextprotocol/sdk/client/index.js'
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js'
import { encodeAbiParameters, encodeEventTopics, numberToHex, parseAbiItem, parseAbiParameters } from 'viem'

const execAsync = promisify(execFile)
const origin = numberToHex(6, { size: 32 })
const reaction = numberToHex(1006, { size: 32 })
let directory: string
let snapshot: string
const data = execFileSync(process.execPath, ['agent/demo-snapshot.ts'], { encoding: 'utf8' })

before(async () => {
  directory = await mkdtemp(join(tmpdir(), 'reactnet-'))
  snapshot = join(directory, 'telemetry.json')
  await writeFile(snapshot, data)
})

after(async () => rm(directory, { recursive: true, force: true }))

test('CLI ranks explanations and sums to the exact score', async () => {
  const env = { ...process.env, REACTNET_SNAPSHOT: snapshot }
  const read = async (...args: string[]) => JSON.parse(
    (await execAsync(process.execPath, ['agent/cli.ts', ...args], { env })).stdout,
  )

  const { currentScore } = await read('score')
  assert.equal(currentScore.origin.transactionHash, origin)
  assert.equal(currentScore.reaction.transactionHash, reaction)
  assert.equal(currentScore.score, '4805')
  assert.equal(currentScore.freezeRequested, true)
  assert.equal(currentScore.features.length, 10)
  assert.equal(
    currentScore.features.reduce((sum: bigint, feature: { contribution: string }) => sum + BigInt(feature.contribution),
      BigInt(currentScore.baseline)),
    BigInt(currentScore.score),
  )
  assert.deepEqual((await read('explain-freeze', origin, '84532')).decisions, [currentScore])
  assert.deepEqual((await read('explain-freeze', origin, '1301')).decisions, [])
  assert.deepEqual((await read('explain-freeze', numberToHex(1, { size: 32 }))).decisions, [])
  assert.equal((await read('model-version')).activeModel.version, 1)
  await assert.rejects(execAsync(process.execPath, ['agent/cli.ts', 'explain-freeze', '0x01'], { env }))
})

test('MCP stdio exposes and runs all three read tools', async () => {
  const client = new Client({ name: 'reactnet-smoke', version: '1.0.0' })
  const transport = new StdioClientTransport({
    command: process.execPath, args: ['agent/mcp.ts'], env: { REACTNET_SNAPSHOT: snapshot }, stderr: 'inherit',
  })
  try {
    await client.connect(transport)
    const { tools } = await client.listTools()
    assert.deepEqual(tools.map(({ name }) => name).sort(), ['current_score', 'explain_freeze', 'model_version'])
    assert.ok(tools.every((tool) => tool.annotations?.readOnlyHint === true))
    for (const [name, input, key] of [
      ['current_score', {}, 'currentScore'],
      ['explain_freeze', { originTx: origin, chainId: 84532 }, 'decisions'],
      ['model_version', {}, 'activeModel'],
    ] as const) {
      const result = await client.callTool({ name, arguments: input })
      assert.equal(result.isError, undefined)
      const content = result.content
      assert.ok(Array.isArray(content) && content[0]?.type === 'text')
      assert.ok(JSON.parse(content[0].text)[key])
      assert.match(JSON.parse(content[0].text).sample, /Sample data/)
    }
    const misspelled = await client.callTool({ name: 'explain_freeze', arguments: { originTx: origin, chain: 84532 } })
    assert.equal(misspelled.isError, true)
    assert.match(JSON.stringify(misspelled.content), /chain/)
    for (const [name, input, message] of [
      ['explain_freeze', { originTx: origin, chain_id: 1 }, /"chain_id"[^]*chainId \(optional\)/],
      ['explain_freeze', {}, /originTx \(required\)/],
      ['current_score', { chainId: 1 }, /takes no arguments/],
    ] as const) {
      const refused = await client.callTool({ name, arguments: input })
      assert.equal(refused.isError, true)
      assert.match((refused.content as { text: string }[])[0].text, message)
    }
  } finally {
    await client.close()
  }
})

test('viem reads paginated Lasna logs with indexed origin filters', async () => {
  const reactAddress = '0x0000000000000000000000000000000000000042'
  const blockHash = numberToHex(501, { size: 32 })
  const calls: string[] = []
  const encoded = JSON.parse(data).logs as {
    blockNumber: string, logIndex: number, transactionHash: string, topics: string[], data: string,
  }[]
  const server = createServer(async (request, response) => {
    const chunks: Buffer[] = []
    for await (const chunk of request) chunks.push(chunk)
    const json = JSON.parse(Buffer.concat(chunks).toString())
    let result
    if (json.method === 'eth_chainId') result = numberToHex(5318007)
    if (json.method === 'eth_blockNumber') result = '0x12'
    if (json.method === 'eth_getLogs') {
      const { fromBlock, toBlock, topics, address } = json.params[0]
      calls.push(fromBlock)
      assert.equal(address, reactAddress)
      assert.equal(topics[2], origin)
      assert.equal(BigInt(topics[1]), 84532n)
      result = encoded.filter((log) =>
        BigInt(log.blockNumber) >= BigInt(fromBlock) && BigInt(log.blockNumber) <= BigInt(toBlock)
        && topics.every((value: string | null, index: number) => value === null || value === log.topics[index]),
      ).map((log) => ({
        ...log, address, blockHash, removed: false, transactionIndex: '0x0',
        blockNumber: numberToHex(BigInt(log.blockNumber)), logIndex: numberToHex(log.logIndex),
      }))
    }
    response.writeHead(200, { 'content-type': 'application/json' })
    response.end(JSON.stringify({ jsonrpc: '2.0', id: json.id, result }))
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  try {
    const address = server.address()
    assert.ok(address && typeof address === 'object')
    const env = {
      ...process.env, REACTNET_SNAPSHOT: '', LASNA_RPC_URL: `http://127.0.0.1:${address.port}`,
      REACTIVE_ADDRESS: reactAddress, REACTIVE_FROM_BLOCK: '9', REACTNET_LOG_PAGE_SIZE: '3',
    }
    const { stdout } = await execAsync(process.execPath, ['agent/cli.ts', 'explain-freeze', origin, '84532'], { env })
    const { decisions } = JSON.parse(stdout)
    assert.deepEqual(calls, ['0x10', '0xd', '0xa', '0x9'])
    assert.equal(decisions.length, 1)
    assert.equal(decisions[0].reaction.transactionHash, reaction)
  } finally {
    server.close()
  }
})

test('trace and explain-freeze report destination receipts with or without Lasna telemetry', async () => {
  const blockHash = numberToHex(800, { size: 32 })
  const callback = numberToHex(900, { size: 32 })
  const vault = '0x0000000000000000000000000000000000000051'
  const freeze = parseAbiItem('event Frozen(bytes32 indexed originTx, int256 score, uint256 unlockAt)')
  const topics = encodeEventTopics({ abi: [freeze], eventName: 'Frozen', args: { originTx: origin } })
  const event = encodeAbiParameters(parseAbiParameters('int256, uint256'), [4805n, 3705n])
  let unsupportedLasnaCalls = 0
  const server = createServer(async (request, response) => {
    const chunks: Buffer[] = []
    for await (const chunk of request) chunks.push(chunk)
    const json = JSON.parse(Buffer.concat(chunks).toString())
    if (request.url === '/lasna') {
      response.writeHead(200, { 'content-type': 'application/json' })
      if (json.method === 'eth_chainId') {
        response.end(JSON.stringify({ jsonrpc: '2.0', id: json.id, result: numberToHex(5318007) }))
      } else if (json.method === 'eth_blockNumber') {
        response.end(JSON.stringify({ jsonrpc: '2.0', id: json.id, result: '0x10' }))
      } else {
        ++unsupportedLasnaCalls
        response.end(JSON.stringify({ jsonrpc: '2.0', id: json.id, error: { code: -32601, message: 'Method not found' } }))
      }
      return
    }
    const chain = Number(request.url?.slice(1))
    let result
    switch (json.method) {
      case 'eth_chainId':
        result = numberToHex(chain)
        break
      case 'eth_blockNumber':
        result = '0x10'
        break
      case 'eth_getBlockByNumber':
        result = { number: json.params[0], hash: blockHash, timestamp: json.params[0] === '0x5' ? '0x64' : '0x69' }
        break
      case 'eth_getTransactionReceipt':
        result = {
          transactionHash: json.params[0], status: '0x1', gasUsed: '0x1234', logs: [], blockHash,
          blockNumber: json.params[0] === origin ? '0x5' : '0x10',
        }
        break
      case 'eth_getLogs':
        assert.equal(json.params[0].topics[1], origin)
        result = chain === 1301 ? [] : [{
          address: vault, topics, data: event, blockHash, blockNumber: '0x10', logIndex: '0x0',
          transactionHash: callback, transactionIndex: '0x0', removed: false,
        }]
        break
    }
    response.writeHead(200, { 'content-type': 'application/json' })
    response.end(JSON.stringify({ jsonrpc: '2.0', id: json.id, result }))
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  try {
    const address = server.address()
    assert.ok(address && typeof address === 'object')
    const rpc = `http://127.0.0.1:${address.port}`
    const env = {
      ...process.env, REACTNET_SNAPSHOT: snapshot, REACTNET_LOG_PAGE_SIZE: '32',
      BASE_SEPOLIA_RPC_URL: `${rpc}/84532`, ETHEREUM_SEPOLIA_RPC_URL: `${rpc}/11155111`,
      UNICHAIN_SEPOLIA_RPC_URL: `${rpc}/1301`,
      BASE_VAULT_ADDRESS: vault, ETH_VAULT_ADDRESS: vault, UNI_VAULT_ADDRESS: vault,
      BASE_VAULT_FROM_BLOCK: '9', ETH_VAULT_FROM_BLOCK: '9', UNI_VAULT_FROM_BLOCK: '9',
    }
    const read = async (settings: NodeJS.ProcessEnv, ...args: string[]) => JSON.parse(
      (await execAsync(process.execPath, ['agent/cli.ts', ...args], { env: settings })).stdout,
    )
    const output = await read(env, 'trace', '84532', origin)
    assert.equal(output.origin.transactionHash, origin)
    assert.equal(output.reaction.decisions[0].reaction.transactionHash, reaction)
    assert.deepEqual(output.destinations.map((item: { transactionHash: string }) => item.transactionHash),
      [callback, callback, null])
    assert.equal(output.destinations[0].gasUsed, '4660')
    assert.equal(output.destinations[0].blockTimestampDeltaSeconds, '5')

    const unavailableEnv = {
      ...env, REACTNET_SNAPSHOT: '', LASNA_RPC_URL: `${rpc}/lasna`, REACTIVE_ADDRESS: vault,
      REACTIVE_FROM_BLOCK: '9',
    }
    const fallback = await read(unavailableEnv, 'trace', '84532', origin)
    assert.equal(fallback.reaction.status, 'unavailable')
    assert.deepEqual(fallback.reaction.decisions, [])
    assert.deepEqual(fallback.destinations, output.destinations)
    assert.ok(unsupportedLasnaCalls > 0)

    const callsAfterFallback = unsupportedLasnaCalls
    const explanation = await read(unavailableEnv, 'explain-freeze', origin, '84532', '--destinations-only')
    assert.equal(explanation.status, 'skipped')
    assert.deepEqual(explanation.decisions, [])
    assert.equal(explanation.destinations[0].transactionHash, callback)
    assert.equal(explanation.destinations[0].score, '4805')
    assert.equal(explanation.destinations[0].unlockAt, '3705')
    assert.equal(explanation.destinations[2].transactionHash, null)
    assert.equal(unsupportedLasnaCalls, callsAfterFallback)
  } finally {
    server.close()
  }
})
