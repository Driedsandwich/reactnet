#!/usr/bin/env node
import { currentScore, explainFreeze, hashSchema, modelVersion, toJson } from './telemetry.ts'
import { trace } from './trace.ts'

const usage = 'Usage: reactnet score | model-version | explain-freeze <origin-tx> [chain-id] | trace <chain-id> <origin-tx>'

function chain(value: string) {
  if (!/^\d+$/.test(value)) throw new Error('Expected a decimal chain ID')
  return BigInt(value)
}

async function main(args: string[]) {
  const [command, first, second] = args
  if (command === 'score' && args.length === 1) return currentScore()
  if (command === 'model-version' && args.length === 1) return modelVersion()
  if (command === 'explain-freeze' && first && args.length <= 3) {
    return explainFreeze(hashSchema.parse(first), second === undefined ? undefined : chain(second))
  }
  if (command === 'trace' && first && second && args.length === 3) return trace(chain(first), hashSchema.parse(second))
  if (command === '--help' || command === '-h') return null
  throw new Error(usage)
}

try {
  const result = await main(process.argv.slice(2))
  process.stdout.write(result === null ? `${usage}\n` : `${toJson(result)}\n`)
} catch (error) {
  console.error(error instanceof Error ? error.message : error)
  process.exitCode = 1
}
