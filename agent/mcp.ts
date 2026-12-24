import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js'
import { z } from 'zod/v4'
import { currentScore, explainFreeze, hashSchema, modelVersion, snapshotNote, toJson } from './telemetry.ts'

const server = new McpServer({ name: 'reactnet', version: '0.1.0' })
const annotations = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true }

/** Refuse unknown argument names. When a name is unknown or a required one is missing, list the usable names. */
function strictInput<S extends z.ZodRawShape>(shape: S) {
  const names = Object.entries(shape).map(([name, field]) => `${name} (${(field as z.ZodType).safeParse(undefined).success ? 'optional' : 'required'})`)
  return z.strictObject(shape).refine(() => false, {
    error: names.length ? `This tool takes only: ${names.join(', ')}.` : 'This tool takes no arguments. Call it with {}.',
    when: ({ issues }) => issues.some(issue => issue.code === 'unrecognized_keys' || issue.input === undefined),
  })
}

async function read(task: () => Promise<object>) {
  try {
    const note = await snapshotNote()
    return { content: [{ type: 'text' as const, text: toJson({ ...(note && { sample: note }), ...await task() }) }] }
  } catch (error) {
    return { isError: true, content: [{ type: 'text' as const, text: error instanceof Error ? error.message : String(error) }] }
  }
}

server.registerTool('current_score', {
  description: 'Read the most recent Lasna transfer score, feature values, signed contributions and decision.',
  inputSchema: strictInput({}),
  annotations,
}, () => read(currentScore))

server.registerTool('model_version', {
  description: 'Read the model version activated on Lasna, its width, threshold and packed model hash.',
  inputSchema: strictInput({}),
  annotations,
}, () => read(modelVersion))

server.registerTool('explain_freeze', {
  description: 'Find evaluations requesting freezes for a given origin transaction. An empty decisions list means that no recorded evaluation requested a freeze for this hash and chain; check both before you conclude. Delivery status is separate.',
  inputSchema: strictInput({
    originTx: z.string().regex(/^0x[0-9a-fA-F]{64}$/, 'Use a full transaction hash: 0x and 64 hex digits.').describe('Origin Transfer transaction hash'),
    chainId: z.number().int().positive().max(Number.MAX_SAFE_INTEGER).optional().describe('Origin chain ID as a number, for example 84532 for Base Sepolia. Omit to search every chain.'),
  }),
  annotations,
}, ({ originTx, chainId }) => read(() => explainFreeze(
  hashSchema.parse(originTx), chainId === undefined ? undefined : BigInt(chainId),
)))

await server.connect(new StdioServerTransport())
