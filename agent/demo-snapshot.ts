import {
  decodeAbiParameters, encodeAbiParameters, encodeEventTopics, keccak256, numberToHex, parseAbiParameters, type Hex,
} from 'viem'
import model from '../config/model.json' with { type: 'json' }
import fixtures from '../test/fixtures/reference.json' with { type: 'json' }
import { activated, scored, toJson } from './telemetry.ts'

const sample = parseAbiParameters('uint256[6], uint16[10], int256, bool, int256, int256[10]')
const scoreBody = parseAbiParameters(
  'uint64, uint32, int256, int256, uint16[10], int256[10], int256, bool',
)
const makeHash = (value: number) => numberToHex(value, { size: 32 })

// Reference replay for CLI demos and MCP smoke tests. These are synthetic log locations.
const scores = fixtures.stolen.map((hex, i) => {
  const [fields, features, score, freeze, baseline, contributions] = decodeAbiParameters(sample, hex as Hex)
  return {
    topics: encodeEventTopics({ abi: [scored], eventName: 'Scored', args: {
      chainId: 84532n, originTx: makeHash(i + 1), version: model.version,
    } }),
    data: encodeAbiParameters(scoreBody, [
      fields[1], Number(fields[2]), score, BigInt(model.threshold), features, contributions, baseline, freeze,
    ]),
    transactionHash: makeHash(i + 1001), blockNumber: String(i + 10), logIndex: 0,
  }
})
const firstAlert = fixtures.stolen.findIndex((hex) => decodeAbiParameters(sample, hex as Hex)[3])
const activation = {
  topics: encodeEventTopics({ abi: [activated], eventName: 'ModelActivated', args: { version: model.version } }),
  data: encodeAbiParameters(parseAbiParameters('uint8, int256, bytes32'), [
    model.width, BigInt(model.threshold), keccak256(model.packed as Hex),
  ]),
  transactionHash: makeHash(1000), blockNumber: '9', logIndex: 0,
}
process.stdout.write(toJson({ format: 'reactnet-telemetry-v1', sample: true, logs: [activation, ...scores.slice(0, firstAlert + 1)] }) + '\n')
