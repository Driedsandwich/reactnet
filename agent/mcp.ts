import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js'
import { z } from 'zod'
import { currentScore, explainFreeze, hashSchema, modelVersion, toJson } from './telemetry.ts'

const server = new McpServer({ name: 'reactnet', version: '0.1.0' })
const annotations = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true }

async function read(task: () => Promise<unknown>) {
  try {
    return { content: [{ type: 'text' as const, text: toJson(await task()) }] }
  } catch (error) {
    return { isError: true, content: [{ type: 'text' as const, text: error instanceof Error ? error.message : String(error) }] }
  }
}

server.registerTool('current_score', {
  description: 'Read the most recent Lasna transfer score, feature values, signed contributions and decision.',
  inputSchema: {},
  annotations,
}, () => read(currentScore))

server.registerTool('model_version', {
  description: 'Read the model version activated on Lasna, its width, threshold and packed model hash.',
  inputSchema: {},
  annotations,
}, () => read(modelVersion))

server.registerTool('explain_freeze', {
  description: 'Find evaluations requesting freezes for a given origin transaction. An empty decisions list means that no recorded evaluation requested a freeze for this hash and chain; check both before you conclude. Delivery status is separate.',
  inputSchema: z.object({
    originTx: z.string().regex(/^0x[0-9a-fA-F]{64}$/, 'Use a full transaction hash: 0x and 64 hex digits.').describe('Origin Transfer transaction hash'),
    chainId: z.number().int().positive().max(Number.MAX_SAFE_INTEGER).optional().describe('Origin chain ID as a number, for example 84532 for Base Sepolia. Omit to search every chain.'),
  }).strict(),
  annotations,
}, ({ originTx, chainId }) => read(() => explainFreeze(
  hashSchema.parse(originTx), chainId === undefined ? undefined : BigInt(chainId),
)))

await server.connect(new StdioServerTransport())
