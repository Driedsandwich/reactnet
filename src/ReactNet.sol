// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AbstractReactive} from "reactive-lib/abstract-base/AbstractReactive.sol";
import {FixedNet} from "./FixedNet.sol";
import {TransferHistory} from "./TransferHistory.sol";
import {Vault} from "./Vault.sol";

contract ReactNet is AbstractReactive {
    using TransferHistory for TransferHistory.History;

    uint256 public constant WEIGHT_CHAIN = 84532;
    uint256 public constant TRANSFER_TOPIC = uint256(keccak256("Transfer(address,address,uint256)"));
    uint256 public constant WEIGHTS_TOPIC = uint256(keccak256("WeightsUpdated(bytes)"));
    uint64 public constant CALLBACK_GAS = 1_000_000;

    error InvalidConfiguration();

    event ModelActivated(uint32 indexed version, uint8 width, int256 threshold, bytes32 modelHash);
    event Scored(
        uint256 indexed chainId,
        bytes32 indexed originTx,
        uint32 indexed version,
        uint64 originBlock,
        uint32 logIndex,
        int256 score,
        int256 threshold,
        uint16[10] features,
        int256[10] contributions,
        int256 baseline,
        bool freezeRequested
    );

    address public immutable watched;
    address public immutable weightSource;
    address[3] public vaults;
    address[2][3] public watchedTokens;
    uint32 public modelVersion;
    int256 public threshold;
    bytes private model;
    TransferHistory.History private history;

    constructor(address watched_, address weightSource_, address[3] memory vaults_, address[2][3] memory tokens_)
        payable {
        if (watched_ == address(0) || weightSource_ == address(0)) revert InvalidConfiguration();
        watched = watched_;
        weightSource = weightSource_;
        vaults = vaults_;
        watchedTokens = tokens_;
        bool hasToken = false;
        for (uint256 i; i < 3; ++i) {
            if (vaults_[i] == address(0)) revert InvalidConfiguration();
            (address first, address second) = (tokens_[i][0], tokens_[i][1]);
            if (first != address(0) && first == second) revert InvalidConfiguration();
            for (uint256 j; j < 2; ++j) {
                address token = tokens_[i][j];
                if (token == address(0)) continue;
                hasToken = true;
                if (!vm) {
                    service.subscribe(
                        chainId(i), token, TRANSFER_TOPIC, uint160(watched_), REACTIVE_IGNORE, REACTIVE_IGNORE
                    );
                }
            }
        }
        if (!hasToken) revert InvalidConfiguration();
        if (!vm) {
            service.subscribe(
                WEIGHT_CHAIN, weightSource_, WEIGHTS_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        }
    }

    function react(LogRecord calldata log) external override vmOnly {
        if (log.topic_0 == WEIGHTS_TOPIC && log.chain_id == WEIGHT_CHAIN && log._contract == weightSource) {
            update(log.data);
            return;
        }
        uint256 chain = chainIndex(log.chain_id);
        if (
            chain == 3 || log.topic_0 != TRANSFER_TOPIC || log._contract == address(0)
                || (log._contract != watchedTokens[chain][0] && log._contract != watchedTokens[chain][1])
                || log.topic_1 != uint160(watched) || log.topic_2 > type(uint160).max
                || (log.topic_3 != 0 && log.topic_3 != REACTIVE_IGNORE) || log.data.length != 32
                || log.block_number > type(uint64).max || log.log_index > type(uint32).max || log.tx_hash == 0
        ) return;

        uint256 amount = abi.decode(log.data, (uint256));
        if (amount == 0) return;
        (bool accepted, uint16[10] memory inputs) = history.observe(
            chain, uint64(log.block_number), uint32(log.log_index), address(uint160(log.topic_2)), log._contract, amount
        );
        uint32 version = modelVersion;
        if (!accepted || version == 0) return;

        (int256 score, int256 baseline, int256[10] memory contribution) = FixedNet.infer(model, inputs);
        bool freezeRequested = score >= threshold;
        bytes32 originTx = bytes32(log.tx_hash);
        emit Scored(
            log.chain_id,
            originTx,
            version,
            uint64(log.block_number),
            uint32(log.log_index),
            score,
            threshold,
            inputs,
            contribution,
            baseline,
            freezeRequested
        );
        if (freezeRequested) {
            bytes memory payload = abi.encodeCall(Vault.freeze, (address(0), score, originTx));
            for (uint256 i; i < 3; ++i) emit Callback(chainId(i), vaults[i], CALLBACK_GAS, payload);
        }
    }

    function update(bytes calldata data) private {
        bytes memory candidate = abi.decode(data, (bytes));
        (uint32 version, uint256 width, int256 cut) = FixedNet.inspect(candidate);
        if (version <= modelVersion) return;
        model = candidate;
        modelVersion = version;
        threshold = cut;
        emit ModelActivated(version, uint8(width), cut, keccak256(candidate));
    }

    function isReactVm() external view returns (bool) {
        return vm;
    }

    function chainId(uint256 index) public pure returns (uint256) {
        if (index == 0) return 84532;
        if (index == 1) return 11155111;
        if (index == 2) return 1301;
        revert InvalidConfiguration();
    }

    function chainIndex(uint256 id) private pure returns (uint256) {
        if (id == 84532) return 0;
        if (id == 11155111) return 1;
        if (id == 1301) return 2;
        return 3;
    }
}
