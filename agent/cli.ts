#!/usr/bin/env node
import { currentScore, hashSchema, modelVersion, toJson } from './telemetry.ts'
import { explainFreezeWithDestinations, trace } from './trace.ts'

const usage = 'Usage: reactnet score | model-version | explain-freeze <origin-tx> [chain-id] [--destinations-only] | trace <chain-id> <origin-tx> [--destinations-only]'

function chain(value: string) {
  if (!/^\d+$/.test(value)) throw new Error('Expected a decimal chain ID')
  return BigInt(value)
}

async function main(args: string[]) {
  const destinationsOnly = args.at(-1) === '--destinations-only'
  const positional = destinationsOnly ? args.slice(0, -1) : args
  const [command, first, second] = positional
  if (command === 'score' && args.length === 1) return currentScore()
  if (command === 'model-version' && args.length === 1) return modelVersion()
  if (command === 'explain-freeze' && first && positional.length <= 3) {
    return explainFreezeWithDestinations(hashSchema.parse(first), second === undefined ? undefined : chain(second), destinationsOnly)
  }
  if (command === 'trace' && first && second && positional.length === 3) {
    return trace(chain(first), hashSchema.parse(second), destinationsOnly)
  }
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
