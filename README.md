# ReactNet

ReactNet watches outbound ERC-20 transfers from one wallet at configured token contracts on Base Sepolia, Ethereum Sepolia and Unichain Sepolia. A small neural network scores each transfer in the context of the preceding transfers. When the score reaches the model's threshold, ReactNet requests a freeze of the owner's vault on all three chains. The vaults hold native currency or ERC-20 tokens. The demo uses a watched wallet distinct from the vault owner, so control of the watched key alone gives no vault withdrawal or recovery authority.

## Why Reactive

The origin log is the input to `react()`. The ReactVM updates the transfer history, runs the integer neural network, and records its features, score, model version and callback requests in the same reaction transaction. The callback carries the triggering origin transaction hash and score. An observer with access to the reaction receipt can tie the decision to that transaction and inspect the model used. A cron job, keeper or external model would add an operator that must observe the log, run the scorer and submit the result. Reactive provides event-triggered execution and cross-chain callback routing for this design.

```mermaid
flowchart LR
    P["Base Sepolia WeightSource<br/>WeightsUpdated(bytes)"] --> S["Lasna subscriber<br/>configured token Transfer filters and one weight filter"]
    B["Base Sepolia Transfer"] --> S
    E["Ethereum Sepolia Transfer"] --> S
    U["Unichain Sepolia Transfer"] --> S
    S --> R["ReactVM react()<br/>versioned weights, transfer history, integer inference"]
    R --> L["ModelActivated and Scored logs<br/>CLI and MCP read these"]
    R -->|"score ≥ threshold"| C["Three Callback requests<br/>freeze(score, originTx)"]
    C --> VB["Base Sepolia proxy → vault"]
    C --> VE["Ethereum Sepolia proxy → vault"]
    C --> VU["Unichain Sepolia proxy → vault"]
```

## Run locally

Install Foundry, Solidity 0.8.28, Node.js 22.18 or newer, and Python with NumPy. The pinned Reactive library installs its own `forge-std` submodule. Local verification used Forge 1.10.0, Solidity 0.8.28, Node.js 26.13.0 and NumPy 2.5.5.

```sh
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge test --color never -vv
forge build
npm ci
npm run typecheck
npm test
OPENBLAS_NUM_THREADS=1 python3 model/train.py
```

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

`WeightsUpdated(bytes)` carries a big-endian `uint32` version, `uint8` width, `int16` threshold, and `int16` output bias, followed by one row per hidden unit. Each row contains a signed 16-bit bias, ten input weights and an output weight. Widths 1–16 and parameter magnitudes up to 16,384 are accepted. The ReactVM activates only newer versions, preserves transfer history across updates and emits the packed weight hash. Transfers can warm the history before activation.

### Local verification and gas

The Solidity tests check 40 Python reference vectors for exact integer scores and attributions. Each vector's logit must also be within 16 fixed-point units of the rounded float reference. The trainer measured a maximum float-to-fixed difference of 8.85 fixed-point units rounded up to two decimal places across 10,856 comparisons. Forge also replays normal, stolen-key and mixed-chain sequences, passes a recorded demo token log to `react()`, checks authorization and unlisted or malformed logs, exercises the simulated debt lifecycle, and checks a vault state invariant.

| Hidden width | First transfer and 3 callback requests | Full ring and 3 callback requests |
| ---: | ---: | ---: |
| 4 | 225,503 | 169,612 |
| 8 | 280,550 | 224,660 |
| 16 | 390,646 | 334,756 |

| Other local measurement | Gas |
| --- | ---: |
| First model activation, width 16 | 429,179 |
| Fresh `Vault.freeze`, direct proxy-authorized call | 78,681 |
| Mock proxy relay, fresh `Vault.freeze` and `pay()` | 119,085 |

Run `forge test --match-contract GasTest -vv` to reproduce these local `gasleft()` deltas with the configured optimizer and Paris EVM target. The test weights activate every hidden unit and force all three callback requests. The table measures the external `react()` call and its test call overhead. The suite asserts a 900,000 gas ceiling with 25,000 headroom for scored transfers. Network execution and transaction envelope costs require testnet receipts.

Each callback requests up to 1,000,000 gas. The Reactive economy documentation describes fees in terms of gas consumed during execution. The destination call receives the gas remaining after overhead is deducted. The mock subtracts a configurable overhead from the budget, relays the call with the remainder, and calls `pay()` after successful delivery. Its synthetic charge uses 1 wei per measured gas unit including the configured overhead. The local test observes a failed fresh freeze with 45,000 gas forwarded and a successful freeze and payment with 100,000 gas forwarded.

## Testnet deployment

The supplied Reactive network table lists Base Sepolia (84532), Ethereum Sepolia (11155111), Unichain Sepolia (1301) and Lasna (5318007) as both origins and destinations. ReactNet uses the first three for transfer subscriptions and vaults, and Lasna for its subscriber. [Reactive origins and destinations](https://dev.reactive.network/origins-and-destinations)

`config/chains.json` records chain IDs, the Lasna RPC, destination callback proxies and lREACT faucet addresses for Ethereum Sepolia and Base Sepolia. The sample environment file lists variable names. Export values in your shell. Keep the watched wallet, publisher key and vault owner under distinct authority. Use the same `DEPLOYER_PRIVATE_KEY` to deploy the vaults and the Lasna subscriber so the expected RVM ID matches. Use a dedicated Reactive deployer because destinations authorize its RVM ID.

### Lasna service check

The pinned library's `AbstractReactive.detectVm()` checks for code at `0x0000000000000000000000000000000000fffFfF`, which the library uses for subscription and debt calls. The supplied config lists `0x8888888888888888888888888888888888888888` separately. The supplied preflight reports code at both addresses on Lasna. Live subscription and billing compatibility remain unverified. The deployment script uses the library detection and checks that the Lasna deployment is in Reactive Network mode. The vault script checks for code at the configured callback proxy. The faucet addresses in the config are supplied reference data and remain unverified on-chain.

On the Lasna subscriber, `modelVersion()` and `threshold()` stay at zero. The ReactVM instance stores and updates those values.

```sh
cast chain-id --rpc-url "$LASNA_RPC_URL"
cast code 0x0000000000000000000000000000000000fffFfF --rpc-url "$LASNA_RPC_URL"
cast code 0x8888888888888888888888888888888888888888 --rpc-url "$LASNA_RPC_URL"
```

1. Fund the deployer with testnet native currency on all destination chains and lREACT on Lasna. Fund the Base publisher and the watched demo wallet for their respective transactions. Export the four RPC URLs, `WATCHED_ADDRESS`, `VAULT_OWNER`, `PUBLISHER_ADDRESS`, `UNFREEZE_DELAY_SECONDS` and the named signing keys for the scripts you will run.
2. Set `VAULT_BILLING_RESERVE_WEI` to a positive native billing reserve. Each vault's payable constructor receives `VAULT_INITIAL_FUNDING_WEI`, which defaults to the reserve. Choose funding appropriate to each chain. Deploy the vaults and set `BASE_VAULT_ADDRESS`, `ETH_VAULT_ADDRESS` and `UNI_VAULT_ADDRESS` from the results.

   ```sh
   forge script script/Deploy.s.sol:DeployVault --rpc-url base_sepolia --broadcast
   forge script script/Deploy.s.sol:DeployVault --rpc-url ethereum_sepolia --broadcast
   forge script script/Deploy.s.sol:DeployVault --rpc-url unichain_sepolia --broadcast
   ```

3. Deploy the Base Sepolia weight source and demo tokens. Set `WEIGHT_SOURCE_ADDRESS`, then set `DEMO_TOKEN_ADDRESS` and `DEMO_TOKEN_B_ADDRESS` to the two Base tokens minted to `WATCHED_ADDRESS`. These addresses become the default demo subscription. To watch transfers on the other two chains, set `ETH_WATCHED_TOKEN_A`, `ETH_WATCHED_TOKEN_B`, `UNI_WATCHED_TOKEN_A` or `UNI_WATCHED_TOKEN_B` to token contracts on the corresponding chain. Empty slots are skipped. The deployment needs at least one token. Set `REACTIVE_INITIAL_FUNDING_WEI` to fund the subscriber in the same transaction. Deploy it and set `REACTIVE_ADDRESS`.

   ```sh
   forge script script/Deploy.s.sol:DeployWeightSource --rpc-url base_sepolia --broadcast
   forge script script/Deploy.s.sol:DeployDemoTokens --rpc-url base_sepolia --broadcast
   forge script script/Deploy.s.sol:DeployReactive --rpc-url lasna --broadcast
   ```

4. For the subscriber and each vault, set `BILLING_TARGET` to the contract on the selected chain and `BILLING_TOPUP_WEI` to the funding amount in wei. Run `FundAndCover` with the corresponding RPC alias. The script transfers native funds into the contract and calls inherited `coverDebt()` in a separate transaction. The library reads the vendor's `debt(address)` and pays the reported amount from the contract balance. Any balance left there is available for future payments. The mock suite exercises blocked delivery and recovery. Live billing amounts and behavior remain unverified.

   ```sh
   forge script script/Deploy.s.sol:FundAndCover --rpc-url lasna --broadcast
   ```

5. Publish version 1 after the subscription is active. Confirm `ModelActivated` from a ReactVM receipt or export if available. If ReactVM telemetry is unavailable, a later `Frozen` event can establish delivery of a scored alert. If an update is published before delivery is ready, publish a higher version after delivery is restored. To export a version bump without changing the release fixtures, run `OPENBLAS_NUM_THREADS=1 python3 model/train.py --version 2 --output config/model-v2.json`, then set `MODEL_PATH` to that file for the publisher. That command intentionally retrains with the original seeds.

   ```sh
   forge script script/Deploy.s.sol:PublishWeights --rpc-url base_sepolia --broadcast
   ```

6. For the Base Sepolia warm-up, set `DEMO_TOKEN_ADDRESS`, `DEMO_RECIPIENT` and `DEMO_AMOUNT` and run `SendDemoTransfer` four times, alternating the two configured tokens and two recipients with raw values 128, 256, 64 and 128. The reference warm-up uses gaps of 16, 15 and 15 blocks. Then restore `DEMO_TOKEN_ADDRESS` and `DEMO_TOKEN_B_ADDRESS` to the two tokens and run `SendDemoBurst` as one script invocation. It submits six sequenced transfer transactions to new recipients, alternating tokens. The reference burst uses one-block gaps. Check actual inclusion and ReactVM ordering when repeating the experiment.

   ```sh
   forge script script/Deploy.s.sol:SendDemoTransfer --rpc-url base_sepolia --broadcast
   forge script script/Deploy.s.sol:SendDemoBurst --rpc-url base_sepolia --broadcast
   ```

The first callback that freezes an unfrozen vault sets `unlockAt` to the destination timestamp plus the configured delay. While frozen, the vault records new origin hashes and emits their scores with the same `unlockAt`. The owner can call `unfreeze()` at or after that time. Processed hashes stay consumed after recovery. A later alert with a fresh hash can start another freeze. The delay uses destination `block.timestamp` in seconds.

### Direct deployment if script simulation fails

Check for an existing successful creation receipt before retrying. If `forge script` simulation fails, `script/deploy-create.sh` uses `forge create --broadcast` with the same constructor arguments and value. The wrapper requires Bash and `jq`, checks the target chain, and accepts the same environment variables as the Solidity scripts.

```sh
script/deploy-create.sh vault base_sepolia
script/deploy-create.sh vault ethereum_sepolia
script/deploy-create.sh vault unichain_sepolia
script/deploy-create.sh weight-source base_sepolia
```

Set the vault and weight-source addresses from the creation results and set the token environment variables from step 3. Create the Lasna subscriber, then set `REACTIVE_ADDRESS` to the resulting address before calling `isReactVm()`.

```sh
script/deploy-create.sh reactive lasna
cast call "$REACTIVE_ADDRESS" 'isReactVm()(bool)' --rpc-url lasna
```

Use the address from the creation result and confirm the Lasna call returns `false`. `forge create` still relies on the RPC for transaction gas estimation and submission. If the Solidity script runs successfully and only its later on-chain simulation fails, Foundry also accepts `forge script ... --broadcast --skip-simulation`.

## CLI, MCP and measurement

The read-only CLI and MCP server use viem. To read reaction logs, set `REACTVM_RPC_URL` to an HTTP endpoint that exposes ReactVM receipts and logs through Ethereum JSON-RPC, `REACTVM_CONTRACT_ADDRESS` to the ReactVM contract as seen by that endpoint, and `REACTVM_FROM_BLOCK` to the first relevant block there. Set `REACTVM_LOG_PAGE_SIZE` if the endpoint needs shorter ranges. Live ReactVM log access through standard `eth_getLogs` and WebSocket subscriptions is unverified. When using a local export, set `REACTNET_SNAPSHOT` to a JSON file with format `reactnet-telemetry-v1` and a `logs` array. Each log has `topics`, `data`, `transactionHash`, `blockNumber` as a decimal string, and `logIndex` as a number. Snapshot authenticity depends on the export's provenance.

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

The trace reads the origin receipt and correlates available ReactVM decisions and vault `Frozen` events by origin hash. It records destination callback hashes, receipt gas, block timestamps and the differences between destination and origin block timestamps. Chain clocks and second-resolution block timestamps affect those differences. A null callback hash reports no match in the stated search range. An RPC or configuration failure is reported per destination. For ReactVM gas, read `gasUsed` from the receipt of the reported reaction hash on the ReactVM endpoint if available.

If ReactVM logs are unavailable or yield no matching decision, `explain-freeze` falls back to destination events and `measure` still includes the destination results. Add `--destinations-only` to skip the ReactVM read entirely.

```sh
npm run --silent reactnet -- explain-freeze "$ORIGIN_TX_HASH" 84532 --destinations-only
npm run --silent measure -- 84532 "$ORIGIN_TX_HASH" --destinations-only > trace.json
```

Use the origin receipt and each vault's `Frozen` event to show where the alert reached a vault, its score and the vault's unlock time. `Frozen` carries the origin hash, score and unlock time. The source chain comes from the origin receipt for `measure`. Showing the model version, threshold, feature contributions, reaction transaction or reaction gas requires ReactVM telemetry. The CLI keeps those fields absent when only destination evidence is available.

## Limits and submission evidence

The released model is calibrated to a synthetic generator. It has no personal transaction history. The held-out data contains 900 new sequences from the same generator. The normal-sequence false-positive rate is **6/500 (1.2%)**. The stolen-sequence miss rate is **173/400 (43.25%)**. An ordinary sequence is a false positive if any transfer alerts. A stolen sequence is missed if no transfer at or after the labelled attack start alerts. One attack sequence also alerted during warm-up.

| Held-out attack type | Detected |
| --- | ---: |
| Burst | 100/100 |
| Mixed-chain | 90/100 |
| Slow | 0/100 |
| Sparse or ambiguous | 37/100 |

Raw token units vary with token decimals and value. The model uses raw order, a same-token comparison, bounded history and per-chain block differences. Out-of-order and duplicate positions on the same chain are dropped. Reorg reconciliation is unimplemented. Only outgoing events from the watched wallet on the configured tokens are subscribed and scored. The deployer sets up to two contracts per chain at deployment. Adding or rotating contracts requires redeployment. Choose token contracts you trust to emit accurate events. An approved spender on a configured token may make a real transfer from the watched wallet. For the demo, the two Base tokens debit the transaction sender and have no public mint or delegated transfer, and publishing weights requires the publisher key. The watched key can still generate repeated real observations. Each scored alert can request three callbacks. `vmOnly` enforces execution context, and record authenticity and ReactVM access depend on the runtime. Live delivery and access remain unverified.

The immutable publisher can replace weights and threshold for every vault by publishing a higher version from the trusted Base source. A compromised publisher can make all scores trigger or suppress future alerts. Vaults trust the configured proxy for RVM-ID substitution and the library's vendor for native billing. Owner withdrawals leave the native billing reserve, and the vendor can spend that reserve on fees. Anyone can call the library's `coverDebt()` to pay the vendor-reported debt from the contract balance. Fund the contracts for the demo before generating events. The per-vault replay map grows with unique freeze hashes. A freeze protects funds held by the vault when its callback arrives. Transfers already sent by the watched wallet have already taken effect. Cross-chain delivery is asynchronous and can stop or arrive on different chains at different times, including when debt is outstanding.

The test suite, local gas probes, CLI, MCP stdio and simulated RPC reader were exercised locally. Both deployment paths were exercised on Anvil with the configured chain IDs and a mock Lasna service. Live subscription registration, activation, callback delivery, funding, recovery, network gas and latency remain unverified. Slither was not run. For the hackathon submission, publish the repository after review and record the three vault addresses, the Lasna subscriber address, the Base weight source address, and a real transfer with its destination callback receipts. Include the model activation and reaction hashes when available. A demo recording under three minutes can use 30 seconds for the architecture, 45 for the normal and burst transfers, 60 for the receipts, and 30 for the CLI explanation and limitations. Deployment evidence and the recording are pending.
