#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# != 2 ]]; then
    echo 'Usage: script/deploy-create.sh <vault|weight-source|reactive> <rpc-alias-or-url>' >&2
    exit 1
fi

rpc=$2
chain_id=$(cast chain-id --rpc-url "$rpc")
key=${DEPLOYER_PRIVATE_KEY:?}
deployer=$(cast wallet address --private-key "$key")
watched=${WATCHED_ADDRESS:?}
zero=0x0000000000000000000000000000000000000000
value=0

check_watched_authority() {
    if [[ ${watched,,} == "${1,,}" ]]; then
        echo 'The watched wallet must be separate from the deployment authorities' >&2
        exit 1
    fi
}

case $1 in
    vault)
        proxy=$(jq -er --argjson chain "$chain_id" \
            '.destinations[] | select(.chainId == $chain) | .callbackProxy' config/chains.json)
        [[ $(cast code "$proxy" --rpc-url "$rpc") != 0x ]] || { echo 'Callback proxy has no code' >&2; exit 1; }
        owner=${VAULT_OWNER:?}
        check_watched_authority "$deployer"
        check_watched_authority "$owner"
        reserve=${VAULT_BILLING_RESERVE_WEI:?}
        value=${VAULT_INITIAL_FUNDING_WEI:-$reserve}
        contract=src/Vault.sol:Vault
        args=("$proxy" "$deployer" "$owner" "${UNFREEZE_DELAY_SECONDS:?}" "$reserve")
        ;;
    weight-source)
        [[ $chain_id == 84532 ]] || { echo 'The weight source requires Base Sepolia' >&2; exit 1; }
        publisher=${PUBLISHER_ADDRESS:?}
        check_watched_authority "$publisher"
        contract=src/WeightSource.sol:WeightSource
        args=("$publisher")
        ;;
    reactive)
        [[ $chain_id == 5318007 ]] || { echo 'The subscriber requires Lasna' >&2; exit 1; }
        check_watched_authority "$deployer"
        service=0x0000000000000000000000000000000000fffFfF
        [[ $(cast code "$service" --rpc-url "$rpc") != 0x ]] || { echo 'Library service has no code' >&2; exit 1; }
        value=${REACTIVE_INITIAL_FUNDING_WEI:-0}
        contract=src/ReactNet.sol:ReactNet
        vaults="[${BASE_VAULT_ADDRESS:?},${ETH_VAULT_ADDRESS:?},${UNI_VAULT_ADDRESS:?}]"
        base="[${DEMO_TOKEN_ADDRESS:-$zero},${DEMO_TOKEN_B_ADDRESS:-$zero}]"
        eth="[${ETH_WATCHED_TOKEN_A:-$zero},${ETH_WATCHED_TOKEN_B:-$zero}]"
        uni="[${UNI_WATCHED_TOKEN_A:-$zero},${UNI_WATCHED_TOKEN_B:-$zero}]"
        args=("$watched" "${WEIGHT_SOURCE_ADDRESS:?}" "$vaults" "[$base,$eth,$uni]")
        ;;
    *)
        echo "Unknown contract: $1" >&2
        exit 1
        ;;
esac

exec forge create "$contract" --rpc-url "$rpc" --private-key "$key" --broadcast --value "$value" \
    --constructor-args "${args[@]}"
