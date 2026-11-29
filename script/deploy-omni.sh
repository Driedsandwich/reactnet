#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .tmp
export TMPDIR="$PWD/.tmp"

fail() {
    echo "$*" >&2
    exit 1
}

for tool in forge cast jq; do
    command -v "$tool" >/dev/null || fail "$tool is required"
done

config=config/chains.json
manifest=deployments/lasna-omni.json
zero=0x0000000000000000000000000000000000000000
key=${DEPLOYER_PRIVATE_KEY:?}
base_rpc=${BASE_SEPOLIA_RPC_URL:?}
eth_rpc=${ETHEREUM_SEPOLIA_RPC_URL:?}
uni_rpc=${UNICHAIN_SEPOLIA_RPC_URL:?}
lasna_rpc=${LASNA_RPC_URL:?}
watched=${WATCHED_ADDRESS:?}
owner=${VAULT_OWNER:?}
publisher=${PUBLISHER_ADDRESS:?}
delay=${UNFREEZE_DELAY_SECONDS:?}
reserve=${VAULT_BILLING_RESERVE_WEI:?}
funding=${VAULT_INITIAL_FUNDING_WEI:-$reserve}
reactive_deposit=${REACTIVE_DEPOSIT_WEI:-100000000000000000}
base_deposit=${BASE_VAULT_DEPOSIT_WEI:-${VAULT_DEPOSIT_WEI:-}}
eth_deposit=${ETH_VAULT_DEPOSIT_WEI:-${VAULT_DEPOSIT_WEI:-}}
uni_deposit=${UNI_VAULT_DEPOSIT_WEI:-${VAULT_DEPOSIT_WEI:-}}
eth_a=${ETH_WATCHED_TOKEN_A:-$zero}
eth_b=${ETH_WATCHED_TOKEN_B:-$zero}
uni_a=${UNI_WATCHED_TOKEN_A:-$zero}
uni_b=${UNI_WATCHED_TOKEN_B:-$zero}
lasna_gas=(--gas-price "${LASNA_GAS_PRICE:-100gwei}")
system=$(jq -er '.reactive.systemContract' "$config")
base_proxy=$(jq -er '.destinations.baseSepolia.callbackProxy' "$config")
eth_proxy=$(jq -er '.destinations.ethereumSepolia.callbackProxy' "$config")
uni_proxy=$(jq -er '.destinations.unichainSepolia.callbackProxy' "$config")
deployer=$(cast wallet address --private-key "$key")

lower() { tr '[:upper:]' '[:lower:]' <<< "$1"; }
for address in "$watched" "$owner" "$publisher" "$eth_a" "$eth_b" "$uni_a" "$uni_b"; do
    [[ $address =~ ^0x[[:xdigit:]]{40}$ ]] || fail "Invalid address: $address"
done
for authority in "$deployer" "$owner" "$publisher"; do
    [[ $authority != "$zero" && $(lower "$authority") != "$(lower "$watched")" ]] ||
        fail "The watched wallet must be separate from the deployment authorities"
done
[[ $watched != "$zero" ]] || fail "WATCHED_ADDRESS must be nonzero"
[[ $delay =~ ^[1-9][0-9]{0,7}$ && $delay -le 31536000 ]] || fail "Invalid UNFREEZE_DELAY_SECONDS"
for amount in "$reserve" "$reactive_deposit" "$base_deposit" "$eth_deposit" "$uni_deposit"; do
    [[ $amount =~ ^[1-9][0-9]*$ ]] || fail "Set the billing reserve and all deposit amounts to positive wei values"
done
[[ $funding =~ ^(0|[1-9][0-9]*)$ ]] || fail "Invalid VAULT_INITIAL_FUNDING_WEI"
if [[ $eth_a != "$zero" && $(lower "$eth_a") == "$(lower "$eth_b")" ]] ||
    [[ $uni_a != "$zero" && $(lower "$uni_a") == "$(lower "$uni_b")" ]]; then
    fail "Watched tokens must be distinct on each chain"
fi

check_chain() {
    local rpc=$1 config_path=$2 provider=$3 chain actual code
    chain=$(jq -er "$config_path.chainId" "$config")
    actual=$(cast chain-id --rpc-url "$rpc")
    [[ $actual == "$chain" ]] || fail "Expected chain $chain for $config_path, got $actual"
    code=$(cast code "$provider" --rpc-url "$rpc")
    [[ $code =~ ^0x[[:xdigit:]]+$ ]] || fail "$provider has no code on chain $chain"
}

check_chain "$base_rpc" .destinations.baseSepolia "$base_proxy"
check_chain "$eth_rpc" .destinations.ethereumSepolia "$eth_proxy"
check_chain "$uni_rpc" .destinations.unichainSepolia "$uni_proxy"
check_chain "$lasna_rpc" .reactive "$system"

mkdir -p deployments
lock=.tmp/deploy-omni.lock
mkdir "$lock" || fail "Another deployment may be running. Check $lock."
trap 'rm -f "$lock/manifest.json"; rmdir "$lock"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

settings=$(jq -n \
    --arg deployer "$deployer" --arg watched "$watched" --arg owner "$owner" --arg publisher "$publisher" \
    --arg delay "$delay" --arg reserve "$reserve" --arg funding "$funding" \
    --arg ethA "$eth_a" --arg ethB "$eth_b" --arg uniA "$uni_a" --arg uniB "$uni_b" \
    --arg reactiveDeposit "$reactive_deposit" --arg baseDeposit "$base_deposit" \
    --arg ethDeposit "$eth_deposit" --arg uniDeposit "$uni_deposit" \
    --arg system "$system" --arg baseProxy "$base_proxy" --arg ethProxy "$eth_proxy" --arg uniProxy "$uni_proxy" \
    '{deployer:$deployer, watched:$watched, vaultOwner:$owner, publisher:$publisher,
      unfreezeDelaySeconds:$delay, vaultBillingReserveWei:$reserve, vaultInitialFundingWei:$funding,
      watchedTokens:{ethereumSepolia:[$ethA,$ethB], unichainSepolia:[$uniA,$uniB]},
      depositsWei:{lasna:$reactiveDeposit, baseSepolia:$baseDeposit, ethereumSepolia:$ethDeposit, unichainSepolia:$uniDeposit},
      providers:{lasna:$system, baseSepolia:$baseProxy, ethereumSepolia:$ethProxy, unichainSepolia:$uniProxy}}')
if [[ -e $manifest ]]; then
    jq -e --argjson settings "$settings" \
        '.format == "reactnet-omni-v1" and .configuration == $settings' "$manifest" >/dev/null ||
        fail "Deployment settings differ from $manifest"
else
    jq -n --argjson configuration "$settings" \
        '{format:"reactnet-omni-v1", complete:false, configuration:$configuration}' > "$lock/manifest.json"
    mv "$lock/manifest.json" "$manifest"
fi

record() {
    local stage=$1 receipt=$2 address=${3:-} details block
    jq -e '(.status == "0x1" or .status == 1) and (.transactionHash | test("^0x[[:xdigit:]]{64}$"))' \
        <<< "$receipt" >/dev/null || fail "$stage did not return a successful receipt"
    block=$(cast to-dec "$(jq -er '.blockNumber' <<< "$receipt")")
    details=$(jq -c --arg block "$block" --arg address "$address" \
        '{transactionHash, blockNumber:$block} + (if $address == "" then {} else {address:$address} end)' \
        <<< "$receipt")
    jq --arg stage "$stage" --argjson details "$details" \
        'setpath($stage | split("."); $details)' "$manifest" > "$lock/manifest.json"
    mv "$lock/manifest.json" "$manifest"
    printf '%s %s\n' "$stage" "$(jq -r '.transactionHash' <<< "$receipt")"
}

deploy() {
    local stage=$1 rpc=$2 contract=$3 value=$4 result address hash receipt
    shift 4
    if jq -e ".$stage" "$manifest" >/dev/null; then return; fi
    local options=(--broadcast --json --rpc-url "$rpc" --private-key "$key" --value "$value")
    if [[ $stage == reactive ]]; then options+=("${lasna_gas[@]}"); fi
    result=$(forge create "$contract" "${options[@]}" --constructor-args "$@") ||
        fail "Creation failed at $stage. Check the last transaction before rerunning."
    hash=$(jq -er '.transactionHash' <<< "$result")
    address=$(jq -er '.deployedTo' <<< "$result")
    printf '%s creation %s at %s\n' "$stage" "$hash" "$address" >&2
    receipt=$(cast receipt --json --rpc-url "$rpc" "$hash")
    record "$stage" "$receipt" "$address"
}

send() {
    local stage=$1 rpc=$2 value=$3 receipt
    shift 3
    if jq -e ".$stage" "$manifest" >/dev/null; then return; fi
    local options=(--json --rpc-url "$rpc" --private-key "$key" --value "$value")
    if [[ $stage == wiring || $stage == deposits.lasna ]]; then options+=("${lasna_gas[@]}"); fi
    receipt=$(cast send "${options[@]}" "$@") ||
        fail "Transaction failed at $stage. Check the last transaction before rerunning."
    record "$stage" "$receipt"
}

deploy origins.weightSource "$base_rpc" src/WeightSource.sol:WeightSource 0 "$publisher"
deploy origins.demoTokenA "$base_rpc" src/DemoAsset.sol:DemoToken 0 "$watched"
deploy origins.demoTokenB "$base_rpc" src/DemoAsset.sol:DemoToken 0 "$watched"
source=$(jq -er '.origins.weightSource.address' "$manifest")
token_a=$(jq -er '.origins.demoTokenA.address' "$manifest")
token_b=$(jq -er '.origins.demoTokenB.address' "$manifest")
deploy reactive "$lasna_rpc" src/ReactNet.sol:ReactNet 0 "$watched" "$source" \
    "[[$token_a,$token_b],[$eth_a,$eth_b],[$uni_a,$uni_b]]"
reactive=$(jq -er '.reactive.address' "$manifest")

deploy vaults.baseSepolia "$base_rpc" src/Vault.sol:Vault "$funding" "$base_proxy" "$reactive" "$owner" "$delay" "$reserve"
deploy vaults.ethereumSepolia "$eth_rpc" src/Vault.sol:Vault "$funding" "$eth_proxy" "$reactive" "$owner" "$delay" "$reserve"
deploy vaults.unichainSepolia "$uni_rpc" src/Vault.sol:Vault "$funding" "$uni_proxy" "$reactive" "$owner" "$delay" "$reserve"
base=$(jq -er '.vaults.baseSepolia.address' "$manifest")
eth=$(jq -er '.vaults.ethereumSepolia.address' "$manifest")
uni=$(jq -er '.vaults.unichainSepolia.address' "$manifest")
send wiring "$lasna_rpc" 0 "$reactive" 'setVaults(address[3])' "[$base,$eth,$uni]"
send deposits.lasna "$lasna_rpc" "$reactive_deposit" "$system" 'depositTo(address)' "$reactive"
send deposits.baseSepolia "$base_rpc" "$base_deposit" "$base_proxy" 'depositTo(address)' "$base"
send deposits.ethereumSepolia "$eth_rpc" "$eth_deposit" "$eth_proxy" 'depositTo(address)' "$eth"
send deposits.unichainSepolia "$uni_rpc" "$uni_deposit" "$uni_proxy" 'depositTo(address)' "$uni"

jq '.complete = true' "$manifest" > "$lock/manifest.json"
mv "$lock/manifest.json" "$manifest"
echo "Deployment saved in $manifest"
