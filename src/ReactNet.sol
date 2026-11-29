// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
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
    error UnauthorizedOwner();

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

    address public immutable owner;
    address public immutable watched;
    address public immutable weightSource;
    address[3] public vaults;
    address[2][3] public watchedTokens;
    uint32 public modelVersion;
    int256 public threshold;
    bytes private model;
    TransferHistory.History private history;

    constructor(address watched_, address weightSource_, address[2][3] memory tokens_) payable {
        if (watched_ == address(0) || weightSource_ == address(0)) revert InvalidConfiguration();
        owner = msg.sender;
        watched = watched_;
        weightSource = weightSource_;
        watchedTokens = tokens_;
        bool hasToken = false;
        for (uint256 i; i < 3; ++i) {
            (address first, address second) = (tokens_[i][0], tokens_[i][1]);
            if (first != address(0) && first == second) revert InvalidConfiguration();
            for (uint256 j; j < 2; ++j) {
                address token = tokens_[i][j];
                if (token == address(0)) continue;
                hasToken = true;
                SYSTEM.subscribe(chainId(i), token, TRANSFER_TOPIC, uint160(watched_), REACTIVE_IGNORE, REACTIVE_IGNORE);
            }
        }
        if (!hasToken) revert InvalidConfiguration();
        SYSTEM.subscribe(WEIGHT_CHAIN, weightSource_, WEIGHTS_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert UnauthorizedOwner();
        _;
    }

    function setVaults(address[3] calldata vaults_) external onlyOwner {
        for (uint256 i; i < 3; ++i) {
            if (vaults_[i] == address(0)) revert InvalidConfiguration();
        }
        vaults = vaults_;
    }

    function coverDebt() external onlyOwner {
        _coverDebt();
    }

    function react(LogRecord calldata log_) external override onlySystem {
        if (
            log_.opCode == 1 && log_.topic0 == WEIGHTS_TOPIC && log_.chainId == WEIGHT_CHAIN
                && log_.contractAddress == weightSource
        ) {
            update(log_.data);
            return;
        }
        uint256 chain = chainIndex(log_.chainId);
        if (
            chain == 3 || log_.opCode != 3 || log_.topic0 != TRANSFER_TOPIC || log_.contractAddress == address(0)
                || (log_.contractAddress != watchedTokens[chain][0] && log_.contractAddress != watchedTokens[chain][1])
                || log_.topic1 != uint160(watched) || log_.topic2 > type(uint160).max
                || (log_.topic3 != 0 && log_.topic3 != REACTIVE_IGNORE) || log_.data.length != 32
                || log_.blockNumber > type(uint64).max || log_.logIndex > type(uint32).max || log_.txHash == 0
        ) return;

        uint256 amount = abi.decode(log_.data, (uint256));
        if (amount == 0) return;
        (bool accepted, uint16[10] memory inputs) = history.observe(
            chain,
            uint64(log_.blockNumber),
            uint32(log_.logIndex),
            address(uint160(log_.topic2)),
            log_.contractAddress,
            amount
        );
        uint32 version = modelVersion;
        if (!accepted || version == 0) return;

        (int256 score, int256 baseline, int256[10] memory contribution) = FixedNet.infer(model, inputs);
        bool freezeRequested = score >= threshold && vaults[0] != address(0);
        bytes32 originTx = bytes32(log_.txHash);
        emit Scored(
            log_.chainId,
            originTx,
            version,
            uint64(log_.blockNumber),
            uint32(log_.logIndex),
            score,
            threshold,
            inputs,
            contribution,
            baseline,
            freezeRequested
        );
        if (freezeRequested) {
            bytes memory payload = abi.encodeCall(Vault.freeze, (address(0), score, originTx));
            for (uint256 i; i < 3; ++i) {
                SYSTEM.requestCallbackV_1_0(
                    ISystemContract.CallbackConfiguration_V_1_0({
                        chainId: chainId(i), recipient: vaults[i], gasLimit: CALLBACK_GAS, payload: payload
                    })
                );
            }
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
