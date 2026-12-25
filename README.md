# ReactNet

ReactNet watches outbound ERC-20 transfers from one wallet at configured token contracts on Base Sepolia, Ethereum Sepolia and Unichain Sepolia. A small neural network scores each transfer in the context of the preceding transfers. When the score reaches the model's threshold, ReactNet requests a freeze of the owner's vault on all three chains. The vaults hold native currency or ERC-20 tokens. The demo uses a watched wallet distinct from the vault owner, so control of the watched key alone gives no vault withdrawal or recovery authority.

## Testnet run

One run on 2026-11-29 UTC on Base Sepolia, Ethereum Sepolia, Unichain Sepolia and Reactive Lasna. After a warm-up of four transfers and the version 1 model activation on Lasna, a burst of six transfers from the watched wallet to new recipients (Base Sepolia block 65233842) was scored by six `react()` executions on Lasna (block 9547972). Four scored above the threshold and each requested three freeze callbacks, and the record lists four `Frozen` callback transactions on each of the three vaults. The first burst after warm-up hit outstanding reactive debt and did not execute; the contract was topped up with `depositTo` and the burst was sent again, which is the run recorded here.

| Step | Chain | Transaction (first listed in the record) |
| --- | --- | --- |
| Origin transfer, first of six | Base Sepolia | `0xb456648b…9993` |
| `react()` execution, first of four above threshold (3 callbacks) | Lasna | `0x22c45e6b…2f33` |
| `Frozen` callback | Base Sepolia | `0xafb08b11…fc43` |
| `Frozen` callback | Unichain Sepolia | `0x6e37b11c…c213` |
| `Frozen` callback | Ethereum Sepolia | `0x1a69a8c0…0ad8` |

The record lists the six origin, six reaction and twelve callback transactions in separate groups and does not pair each one with the next step. Block timestamps put the first Base callback (block 65233847) one second after the origin block, from one run only.

Records: [`deployments/DEMO_RUN_2026-11-30.md`](deployments/DEMO_RUN_2026-11-30.md) (full hashes, contract addresses, model activation and warm-up) and [`deployments/lasna-omni.json`](deployments/lasna-omni.json) (deployment stages).

Demo video: https://youtu.be/4fj5d9FMoVU

## Why Reactive

The origin log is the input to `react()`. ReactNet on Lasna updates the transfer history, runs the integer neural network, and emits the features, score and model version and sends any callback requests in the same reaction transaction. The callback carries the triggering origin transaction hash and score. An observer with access to the reaction receipt can tie the decision to that transaction and inspect the model used. A cron job, keeper or external model would add an operator that must observe the log, run the scorer and submit the result. Reactive provides event-triggered execution and cross-chain callback routing for this design.

```mermaid
flowchart LR
    P["Base Sepolia WeightSource<br/>WeightsUpdated(bytes)"] --> S["Lasna subscriber<br/>configured token Transfer filters and one weight filter"]
    B["Base Sepolia Transfer"] --> S
    E["Ethereum Sepolia Transfer"] --> S
    U["Unichain Sepolia Transfer"] --> S
    S --> R["Lasna system → ReactNet.react()<br/>versioned weights, transfer history, integer inference"]
    R --> L["ModelActivated and Scored logs<br/>CLI and MCP read these"]
    R -->|"score ≥ threshold"| C["Three system callback requests<br/>freeze(reactive, score, originTx)"]
    C --> VB["Base Sepolia proxy → vault"]
    C --> VE["Ethereum Sepolia proxy → vault"]
    C --> VU["Unichain Sepolia proxy → vault"]
```

## Run locally

Install Foundry, Solidity 0.8.29, Node.js 22.18 or newer, and Python with NumPy. The pinned Reactive library installs its own `forge-std` submodule. Local verification used Forge 1.10.0, Solidity 0.8.29 and Node.js 26.13.0.

```sh
forge install Reactive-Network/reactive-lib-omni@v0.1.0 --no-git
forge test --color never -vv
forge build
npm ci
npm run typecheck
npm test
OPENBLAS_NUM_THREADS=1 python3 model/train.py
```

With a read-only home, create `.tmp` in the repo root and export `TMPDIR="$PWD/.tmp"`. If the Solidity 0.8.29 binary is in `.tools`, run `forge test --use "$PWD/.tools/solc-0.8.29" --color never -vv`. Export `FOUNDRY_SOLC="$PWD/.tools/solc-0.8.29"` to use that binary for Forge commands in the deployment script.

Run training from the repo root to regenerate `config/model.json`, `model/evaluation.json` and `test/fixtures/reference.json`. The release trains 10 inputs, eight ReLU hidden units and one linear logit on 1,260 seeded sequences with NumPy. Synthetic normal sequences include usual payments, rapid transfers to known recipients, large legitimate payments, occasional new recipients and legitimate multi-chain activity. Synthetic stolen-key sequences include bursts to new recipients, mixed-chain drains, slow drains and sparse ambiguous drains. Labels come from the generator and its attack start marker. Threshold selection uses 540 separately seeded validation sequences with a 2% normal-sequence false-positive budget. The resulting integer threshold is 3,040 at scale 1,024.

### Feature and score format

All features are derived from the `Transfer` stream. Per-chain history contains four prior accepted transfers. Transfer ordering uses origin block number and log index within each chain. Cross-chain ordering uses delivery order.

| Input | Computation before scaling by 1,024 |
| --- | --- |
| Raw amount order | `min(floor(log2(rawAmount)), 64) / 64` |
| Same-token amount jump | Positive increase in raw amount order since the most recent occurrence of that token in the ring, capped at 16 and divided by 16. Zero when absent. |
| Same recipient | Matches the immediately preceding recipient on the chain |
| New recipient | Recipient is absent from the chain's ring |
| New token | Token is absent from the chain's ring |
| Block-gap closeness | `max(12 - gap, 0) / 12` from the previous same-chain transfer |
| Recent transfer count | Number in the chain's ring at most 12 blocks old, divided by four |
| Token switch | Token differs from the preceding token on the chain |
| Recent recipient changes | Changes between consecutive entries at most 12 blocks old, divided by three |
| Other-chain observations | Number of transfers from other chains in the last four deliveries, divided by four |

Solidity computes a signed integer logit, using truncation toward zero in the two affine layers with ReLU between them. In the explanation, each feature contribution is its input multiplied by the sum of the products of its input and output weights through active hidden units, scaled back to logit units and truncated. The baseline includes active biases and the integer residual. The contributions and baseline sum exactly to the emitted score. These are local attributions at the observed activation pattern.

`WeightsUpdated(bytes)` carries a big-endian `uint32` version, `uint8` width, `int16` threshold, and `int16` output bias, followed by one row per hidden unit. Each row contains a signed 16-bit bias, ten input weights and an output weight. Widths 1–16 and parameter magnitudes up to 16,384 are accepted. ReactNet activates only newer versions, preserves transfer history across updates and emits the packed weight hash. Transfers can warm the history before activation.

### Local verification and gas

The Solidity tests check 40 Python reference vectors for exact integer scores and attributions. Each vector's logit must also be within 16 fixed-point units of the rounded float reference. The trainer measured a maximum float-to-fixed difference of 8.85 fixed-point units rounded up to two decimal places across 10,856 comparisons. Forge also replays normal, stolen-key and mixed-chain sequences, passes a recorded demo token log to `react()`, checks authorization and unlisted or malformed logs, exercises the simulated debt lifecycle, and checks a vault state invariant.

| Hidden width | First transfer and 3 callback requests | Full ring and 3 callback requests |
| ---: | ---: | ---: |
| 4 | 229,482 | 173,597 |
| 8 | 284,530 | 228,645 |
| 16 | 394,626 | 338,742 |

| Other local measurement | Gas |
| --- | ---: |
| First model activation, width 16 | 427,159 |
| Fresh `Vault.freeze`, direct proxy-authorized call | 95,850 |
| Mock proxy relay, fresh `Vault.freeze` and `pay()` | 134,029 |

Run `forge test --match-contract GasTest -vv` to reproduce these local `gasleft()` deltas with the configured optimizer and Paris EVM target. The test weights activate every hidden unit and force all three callback requests. The transfer rows include the external `react()` call, test call overhead and the three calls into the mock system. The mock records callback requests in logs. The suite asserts a 900,000 gas ceiling with 25,000 headroom for scored transfers. Network execution and transaction envelope costs require testnet receipts.

Each callback requests up to 1,000,000 gas. The Reactive economy documentation describes fees in terms of gas consumed during execution. The destination call receives the gas remaining after overhead is deducted. The mock subtracts a configurable overhead from the budget, relays the call with the remainder, and calls `pay()` after successful delivery. Its synthetic charge uses 1 wei per measured gas unit including the configured overhead. The local test observes a failed fresh freeze with 45,000 gas forwarded and a successful freeze and payment with 100,000 gas forwarded.

## Testnet deployment

ReactNet subscribes to transfers on Base Sepolia (84532), Ethereum Sepolia (11155111) and Unichain Sepolia (1301), with the demo tokens and weight publisher on Base Sepolia. Its single Reactive contract runs on Lasna (5318007). The Lasna system at `0x8888888888888888888888888888888888888888` invokes `react()`. The deployed ReactNet address holds the model, threshold and history and emits the reaction logs. The callback proxy injects that same ReactNet address as the first argument to `Vault.freeze`. [Reactive origins and destinations](https://dev.reactive.network/origins-and-destinations)

1. Install the pinned library and Foundry, plus Bash and `jq`. Export `BASE_SEPOLIA_RPC_URL`, `ETHEREUM_SEPOLIA_RPC_URL`, `UNICHAIN_SEPOLIA_RPC_URL` and `LASNA_RPC_URL`. Fund `DEPLOYER_PRIVATE_KEY` on all four chains, using lREACT on Lasna. Export `WATCHED_ADDRESS`, `VAULT_OWNER`, `PUBLISHER_ADDRESS` and `UNFREEZE_DELAY_SECONDS`. Keep the watched wallet, publisher, deployer and vault owner under distinct authority. The publisher and watched wallet also need funds on Base Sepolia for their separate demo transactions.
2. Set `VAULT_BILLING_RESERVE_WEI` to the native balance that owner withdrawals must leave in each Vault. `VAULT_INITIAL_FUNDING_WEI` funds each Vault's contract balance at creation and defaults to that reserve. Set `VAULT_DEPOSIT_WEI` for all three callback proxy deposits or set `BASE_VAULT_DEPOSIT_WEI`, `ETH_VAULT_DEPOSIT_WEI` and `UNI_VAULT_DEPOSIT_WEI` per chain. All these deposit values are in wei. `REACTIVE_DEPOSIT_WEI` defaults to 0.1 lREACT and `LASNA_GAS_PRICE` to 100 gwei. The two demo tokens on Base are always subscribed. To also watch tokens on the other chains, export `ETH_WATCHED_TOKEN_A`, `ETH_WATCHED_TOKEN_B`, `UNI_WATCHED_TOKEN_A` or `UNI_WATCHED_TOKEN_B`. Empty slots are skipped. See `config/env.sample` and the proxy and faucet addresses recorded in `config/chains.json`.
3. The committed `deployments/lasna-omni.json` records the author's testnet deployment, and the script stops if your settings differ from it. Before your first deployment only, move it aside (`mv -n deployments/lasna-omni.json deployments/lasna-omni.demo.json`). Then run the deployment from the repo root.

   ```sh
   bash script/deploy-omni.sh
   ```

   The script checks chain IDs and provider code, deploys the Base weight source and tokens, creates ReactNet on Lasna, deploys the three Vaults with the ReactNet address, wires them with the owner's `setVaults` and funds the system and proxies through `depositTo(address)`. Deployment uses `forge create --broadcast`, including on Lasna, and submits the setter and deposits with `cast send`. Each successful stage records its transaction hash and block number in `deployments/lasna-omni.json`, with addresses on creation stages. A rerun with the same settings on the same networks resumes from the saved stages. If submission or receipt retrieval was interrupted, check the last transaction on its chain before rerunning. The completed file has `"complete": true`.
4. Export addresses and starting blocks from the deployment file for the demo scripts and log reader.

   ```sh
   manifest=deployments/lasna-omni.json
   export WEIGHT_SOURCE_ADDRESS=$(jq -er '.origins.weightSource.address' "$manifest")
   export DEMO_TOKEN_ADDRESS=$(jq -er '.origins.demoTokenA.address' "$manifest")
   export DEMO_TOKEN_B_ADDRESS=$(jq -er '.origins.demoTokenB.address' "$manifest")
   export REACTIVE_ADDRESS=$(jq -er '.reactive.address' "$manifest")
   export REACTIVE_FROM_BLOCK=$(jq -er '.reactive.blockNumber' "$manifest")
   export BASE_VAULT_ADDRESS=$(jq -er '.vaults.baseSepolia.address' "$manifest")
   export ETH_VAULT_ADDRESS=$(jq -er '.vaults.ethereumSepolia.address' "$manifest")
   export UNI_VAULT_ADDRESS=$(jq -er '.vaults.unichainSepolia.address' "$manifest")
   export BASE_VAULT_FROM_BLOCK=$(jq -er '.vaults.baseSepolia.blockNumber' "$manifest")
   export ETH_VAULT_FROM_BLOCK=$(jq -er '.vaults.ethereumSepolia.blockNumber' "$manifest")
   export UNI_VAULT_FROM_BLOCK=$(jq -er '.vaults.unichainSepolia.blockNumber' "$manifest")
   ```
5. With `PUBLISHER_PRIVATE_KEY` set, publish version 1 after wiring and funding. Confirm `ModelActivated` in the Lasna logs with `model-version`. The Lasna contract's `modelVersion()` and `threshold()` reflect the activation. If an update was published before delivery was ready, publish a higher version once delivery is restored. To export a version bump without changing the release fixtures, run `OPENBLAS_NUM_THREADS=1 python3 model/train.py --version 2 --output config/model-v2.json` and set `MODEL_PATH` to that file. That command retrains with the original seeds.

   ```sh
   forge script script/Deploy.s.sol:PublishWeights --rpc-url base_sepolia --broadcast
   npm run --silent reactnet -- model-version
   cast call "$REACTIVE_ADDRESS" 'modelVersion()(uint32)' --rpc-url "$LASNA_RPC_URL"
   cast call "$REACTIVE_ADDRESS" 'threshold()(int256)' --rpc-url "$LASNA_RPC_URL"
   ```
6. With `DEMO_PRIVATE_KEY` set, use `DEMO_TOKEN_ADDRESS`, `DEMO_RECIPIENT` and `DEMO_AMOUNT` to run the Base Sepolia warm-up four times. Alternate the two configured tokens and two recipients with raw values 128, 256, 64 and 128. The reference warm-up uses gaps of 16, 15 and 15 blocks. Then restore `DEMO_TOKEN_ADDRESS` and `DEMO_TOKEN_B_ADDRESS` to the original token order and run `SendDemoBurst` once. It submits six sequenced transfer transactions to new recipients, alternating tokens. The reference burst uses one-block gaps. Check actual origin inclusion and Lasna reaction order when repeating the experiment.

   ```sh
   forge script script/Deploy.s.sol:SendDemoTransfer --rpc-url base_sepolia --broadcast
   forge script script/Deploy.s.sol:SendDemoBurst --rpc-url base_sepolia --broadcast
   ```

The first callback that freezes an unfrozen vault sets `unlockAt` to the destination timestamp plus the configured delay. While frozen, the vault records new origin hashes and emits their scores with the same `unlockAt`. The owner can call `unfreeze()` at or after that time. Processed hashes stay consumed after recovery. A later alert with a fresh hash can start another freeze. The delay uses destination `block.timestamp` in seconds.

### Billing and recovery

Check `debt(address)(uint256)` on the Lasna system for ReactNet and on each destination proxy for its Vault. A `depositTo(address)` pays outstanding debt first and credits the remainder to the target's service reserves. Use lREACT for Lasna and the corresponding native currency on the destination. Direct transfers into ReactNet or a Vault add to its contract balance. The ReactNet owner or respective Vault owner can call `coverDebt()` to pay that contract's outstanding debt from its balance. Outstanding debt can block processing.

```sh
system=$(jq -er '.reactive.systemContract' config/chains.json)
cast call "$system" 'debt(address)(uint256)' "$REACTIVE_ADDRESS" --rpc-url "$LASNA_RPC_URL"
cast send "$system" 'depositTo(address)' "$REACTIVE_ADDRESS" --value 0.1ether --gas-price "${LASNA_GAS_PRICE:-100gwei}" \
  --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
base_proxy=$(jq -er '.destinations.baseSepolia.callbackProxy' config/chains.json)
cast call "$base_proxy" 'debt(address)(uint256)' "$BASE_VAULT_ADDRESS" --rpc-url "$BASE_SEPOLIA_RPC_URL"
cast send "$base_proxy" 'depositTo(address)' "$BASE_VAULT_ADDRESS" --value "${BASE_VAULT_DEPOSIT_WEI:-$VAULT_DEPOSIT_WEI}" \
  --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
```

## CLI, MCP and measurement

The read-only CLI and MCP server use viem. Set `LASNA_RPC_URL`, `REACTIVE_ADDRESS` and `REACTIVE_FROM_BLOCK` to read `Scored` and `ModelActivated` from the deployed contract through Lasna's `eth_getLogs`. The reader filters by contract address and scans from the specified start block. Set `REACTNET_LOG_PAGE_SIZE` to change the page size (2,000 blocks by default). When using a local export, set `REACTNET_SNAPSHOT` to a JSON file with format `reactnet-telemetry-v1` and a `logs` array. Each log has `topics`, `data`, `transactionHash`, `blockNumber` as a decimal string, and `logIndex` as a number. Snapshot authenticity depends on the export's provenance.

```sh
npm run --silent snapshot > /tmp/reactnet-demo.json
REACTNET_SNAPSHOT=/tmp/reactnet-demo.json npm run --silent reactnet -- score
REACTNET_SNAPSHOT=/tmp/reactnet-demo.json npm run --silent reactnet -- model-version
REACTNET_SNAPSHOT=/tmp/reactnet-demo.json npm run --silent reactnet -- explain-freeze 0x0000000000000000000000000000000000000000000000000000000000000006
```

The demo snapshot serializes the synthetic replay fixture with synthetic receipt positions and hashes. In a live session, clear `REACTNET_SNAPSHOT` or provide a real export. `reactnet score` returns the most recent evaluated transfer, including its model version, threshold, scale and signed contributions ranked by absolute size. `model-version` returns the currently activated version. When a model update arrives between transfers, these two results can refer to different versions. `explain-freeze` accepts the origin transaction hash and optional source chain ID and returns every matching score that requested a freeze. Each result identifies the origin log and reaction transaction, even when several origin logs share a transaction.

Start the MCP server with `node /absolute/path/to/reactnet/agent/mcp.ts` using stdio. Pass the log reader or snapshot environment variables through the MCP client configuration.

| MCP tool | Arguments | Result |
| --- | --- | --- |
| `current_score` | None | Latest recorded features, score, model version and contributions |
| `explain_freeze` | `originTx`, optional numeric `chainId` | Matching decisions that requested a freeze |
| `model_version` | None | Active version, width, threshold, hash and activation position |

For testnet measurements, choose the origin hash of a demo transfer expected to trigger a freeze. Export the three destination RPC URLs and vault addresses and set `BASE_VAULT_FROM_BLOCK`, `ETH_VAULT_FROM_BLOCK` and `UNI_VAULT_FROM_BLOCK` to their respective deployment blocks. Use the actual chain ID of the origin transfer.

```sh
npm run --silent measure -- 84532 "$ORIGIN_TX_HASH" > trace.json
```

The trace reads the origin receipt and correlates available Lasna decisions and vault `Frozen` events by origin hash. It records destination callback hashes, receipt gas, block timestamps and the differences between destination and origin block timestamps. Chain clocks and second-resolution block timestamps affect those differences. A null callback hash reports no match in the stated search range. An RPC or configuration failure is reported per destination. For reaction gas, read `gasUsed` from the receipt of the reported reaction hash on Lasna.

If Lasna logs are unavailable or yield no matching decision, `explain-freeze` falls back to destination events and `measure` still includes the destination results. Add `--destinations-only` to skip the Lasna read entirely.

```sh
npm run --silent reactnet -- explain-freeze "$ORIGIN_TX_HASH" 84532 --destinations-only
npm run --silent measure -- 84532 "$ORIGIN_TX_HASH" --destinations-only > trace.json
```

Use the origin receipt and each vault's `Frozen` event to show where the alert reached a vault, its score and the vault's unlock time. `Frozen` carries the origin hash, score and unlock time. The source chain comes from the origin receipt for `measure`. Showing the model version, threshold, feature contributions, reaction transaction or reaction gas requires Lasna telemetry. The CLI keeps those fields absent when only destination evidence is available.

## Limits and submission evidence

The released model is calibrated to a synthetic generator. It has no personal transaction history. The held-out data contains 900 new sequences from the same generator. The normal-sequence false-positive rate is **6/500 (1.2%)**. The stolen-sequence miss rate is **173/400 (43.25%)**. An ordinary sequence is a false positive if any transfer alerts. A stolen sequence is missed if no transfer at or after the labelled attack start alerts. One attack sequence also alerted during warm-up.

| Held-out attack type | Detected |
| --- | ---: |
| Burst | 100/100 |
| Mixed-chain | 90/100 |
| Slow | 0/100 |
| Sparse or ambiguous | 37/100 |

Raw token units vary with token decimals and value. The model uses raw order, a same-token comparison, bounded history and per-chain block differences. Out-of-order and duplicate positions on the same chain are dropped. Reorg reconciliation is unimplemented. Only outgoing events from the watched wallet on the configured tokens are subscribed and scored. The deployer sets up to two contracts per chain at deployment. Adding or rotating contracts requires redeployment. Choose token contracts you trust to emit accurate events. An approved spender on a configured token may make a real transfer from the watched wallet. For the demo, the two Base tokens debit the transaction sender and have no public mint or delegated transfer, and publishing weights requires the publisher key. The watched key can still generate repeated real observations. Each scored alert can request three callbacks. `onlySystem` restricts reaction entry to the Lasna system contract. The score can request a freeze after the owner wires the three Vaults.

The immutable publisher can replace weights and threshold for every vault by publishing a higher version from the trusted Base source. A compromised publisher can make all scores trigger or suppress future alerts. Vaults require both the configured proxy caller and the immutable ReactNet address injected by that proxy. Owner withdrawals leave the native billing reserve. The configured service provider can charge the contract balance for fees, and the owner can clear outstanding debt with `coverDebt()`. Fund the contracts for the demo before generating events. The per-vault replay map grows with unique freeze hashes. A freeze protects funds held by the vault when its callback arrives. Transfers already sent by the watched wallet have already taken effect. Cross-chain delivery is asynchronous and can stop or arrive on different chains at different times, including when debt is outstanding.

The test suite, local gas probes, CLI, MCP stdio and simulated RPC reader were exercised locally. The deployment script was exercised on four Anvil chains using the configured chain IDs, a mock Lasna system and mock destination proxies. The CLI also read `ModelActivated` and `Scored` from the deployed ReactNet on the Anvil Lasna instance through `eth_getLogs`. A testnet run on 2026-11-29 UTC (see Testnet run above and `deployments/DEMO_RUN_2026-11-30.md`) recorded the deployment and funding, the version 1 model activation on Lasna, six `react()` executions for one burst, and `Frozen` callbacks on all three vaults. Vault recovery with `unfreeze()`, network gas and a latency distribution are not recorded; timing is from one run. Slither was not run.
