// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {DemoToken} from "../src/DemoAsset.sol";
import {ReactNet} from "../src/ReactNet.sol";
import {Vault} from "../src/Vault.sol";
import {WeightSource} from "../src/WeightSource.sol";

contract MockBilling {
    error OutstandingDebt(address beneficiary);

    mapping(address => uint256) public debt;
    mapping(address => uint256) public reserves;

    function setDebt(address beneficiary, uint256 amount) external {
        debt[beneficiary] = amount;
    }

    receive() external payable {
        deposit(msg.sender);
    }

    function depositTo(address beneficiary) external payable {
        deposit(beneficiary);
    }

    function deposit(address beneficiary) private {
        uint256 owed = debt[beneficiary];
        uint256 payment = msg.value < owed ? msg.value : owed;
        debt[beneficiary] = owed - payment;
        if (msg.value > payment) reserves[beneficiary] += msg.value - payment;
    }

    function requirePaid(address beneficiary) internal view {
        if (debt[beneficiary] != 0) revert OutstandingDebt(beneficiary);
    }
}

contract MockSystem is MockBilling {
    uint256 private constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    event CallbackRequested(
        address indexed reactive, uint256 indexed chainId, address indexed recipient, uint64 gasLimit, bytes payload
    );

    struct Filter {
        uint256 chain;
        address emitter;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    mapping(address => Filter[]) private filters;

    function subscribe(uint256 chain, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        filters[msg.sender].push(Filter(chain, emitter, topic0, topic1, topic2, topic3));
    }

    function unsubscribe(uint256 chain, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        Filter[] storage list = filters[msg.sender];
        bytes32 requested = keccak256(abi.encode(Filter(chain, emitter, topic0, topic1, topic2, topic3)));
        for (uint256 i; i < list.length; ++i) {
            if (keccak256(abi.encode(list[i])) == requested) {
                list[i] = list[list.length - 1];
                list.pop();
                return;
            }
        }
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 calldata request) external {
        require(request.recipient != address(0) && request.gasLimit >= 100_000, "Invalid callback configuration");
        emit CallbackRequested(msg.sender, request.chainId, request.recipient, request.gasLimit, request.payload);
    }

    function count(address subscriber) external view returns (uint256) {
        return filters[subscriber].length;
    }

    function filter(address subscriber, uint256 index) external view returns (Filter memory) {
        return filters[subscriber][index];
    }

    function dispatch(IReactive target, IReactive.LogRecord calldata input) external {
        requirePaid(address(target));
        Filter[] storage list = filters[address(target)];
        for (uint256 i; i < list.length; ++i) {
            Filter storage f = list[i];
            if (
                f.chain == input.chainId && (f.emitter == address(0) || f.emitter == input.contractAddress)
                    && (f.topic0 == IGNORE || f.topic0 == input.topic0)
                    && (f.topic1 == IGNORE || f.topic1 == input.topic1)
                    && (f.topic2 == IGNORE || f.topic2 == input.topic2)
                    && (f.topic3 == IGNORE || f.topic3 == input.topic3)
            ) {
                target.react(input);
                return;
            }
        }
        revert("No matching subscription");
    }
}

contract MockProxy is MockBilling {
    uint64 public overhead = 10_000;

    function setOverhead(uint64 amount) external {
        overhead = amount;
    }

    function deliver(address target, uint64 gasLimit, bytes memory payload, address reactive) external {
        requirePaid(target);
        require(payload.length >= 36, "Missing callback sender argument");
        uint64 relayOverhead = overhead;
        require(gasLimit > relayOverhead, "Callback gas limit exhausted");
        assembly ("memory-safe") {
            mstore(add(payload, 36), reactive)
        }
        uint256 before = gasleft();
        (bool sent, bytes memory result) = target.call{gas: gasLimit - relayOverhead}(payload);
        uint256 consumed = before - gasleft() + relayOverhead;
        if (!sent) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
        // Use 1 wei per measured gas unit. A failed payment leaves debt for coverDebt().
        debt[target] = consumed;
        try IPayer(payable(target)).pay(consumed) {} catch {}
    }
}

abstract contract ReactNetTestBase is Test {
    address internal constant SYSTEM_ADDRESS = 0x8888888888888888888888888888888888888888;
    address internal constant WATCHED = address(0xA11CE);
    address internal constant OWNER = address(0xC01D);
    address internal constant PUBLISHER = address(0xBABE);
    uint256 internal constant BILLING_RESERVE = 1 ether;
    uint256 internal constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    bytes32 internal constant CALLBACK_REQUESTED = keccak256("CallbackRequested(address,uint256,address,uint64,bytes)");
    bytes32 internal constant SCORED =
        keccak256("Scored(uint256,bytes32,uint32,uint64,uint32,int256,int256,uint16[10],int256[10],int256,bool)");
    bytes32 internal constant ACTIVATED = keccak256("ModelActivated(uint32,uint8,int256,bytes32)");

    MockProxy internal proxy;
    MockSystem internal system;
    Vault[3] internal vaults;
    WeightSource internal source;
    DemoToken[2] internal tokens;
    ReactNet internal reactor;

    function setUp() public virtual {
        proxy = new MockProxy();
        source = new WeightSource(PUBLISHER);
        tokens = [new DemoToken(WATCHED), new DemoToken(WATCHED)];
        vm.etch(SYSTEM_ADDRESS, address(new MockSystem()).code);
        system = MockSystem(payable(SYSTEM_ADDRESS));
        reactor = new ReactNet{value: 1 wei}(WATCHED, address(source), tokenAddresses());
        for (uint256 i; i < 3; ++i) {
            vaults[i] = new Vault{value: BILLING_RESERVE}(
                IPayable(payable(address(proxy))), address(reactor), OWNER, 3600, BILLING_RESERVE
            );
        }
        reactor.setVaults(vaultAddresses());
    }

    function vaultAddresses() internal view returns (address[3] memory) {
        return [address(vaults[0]), address(vaults[1]), address(vaults[2])];
    }

    function tokenAddresses() internal view returns (address[2][3] memory) {
        return [[address(tokens[0]), address(tokens[1])], [address(201), address(202)], [address(201), address(202)]];
    }

    function model() internal view returns (bytes memory) {
        return vm.parseJsonBytes(vm.readFile("config/model.json"), ".packed");
    }

    function constantModel(uint32 version, uint8 width, int16 cut, int16 value)
        internal
        pure
        returns (bytes memory result)
    {
        result = abi.encodePacked(version, width, cut, value);
        for (uint256 i; i < width; ++i) {
            for (uint256 j; j < 12; ++j) {
                result = bytes.concat(result, bytes2(uint16(value)));
            }
        }
    }

    function weightsLog(address emitter, bytes memory payload)
        internal
        pure
        returns (IReactive.LogRecord memory input)
    {
        input.chainId = 84532;
        input.contractAddress = emitter;
        input.topic0 = uint256(keccak256("WeightsUpdated(bytes)"));
        input.opCode = 1;
        input.data = payload;
    }

    function activate(ReactNet target, bytes memory packed) internal {
        reactAsSystem(target, weightsLog(address(source), abi.encode(packed)));
    }

    function reactAsSystem(ReactNet target, IReactive.LogRecord memory input) internal {
        vm.prank(SYSTEM_ADDRESS);
        target.react(input);
    }

    function transferLog(uint256[6] memory step, bytes32 txHash)
        internal
        view
        returns (IReactive.LogRecord memory input)
    {
        input.chainId = reactor.chainId(step[0]);
        input.blockNumber = step[1];
        input.logIndex = step[2];
        input.topic0 = reactor.TRANSFER_TOPIC();
        input.topic1 = uint160(WATCHED);
        input.topic2 = step[3];
        input.opCode = 3;
        input.contractAddress = reactor.watchedTokens(step[0], step[4] - 201);
        input.data = abi.encode(step[5]);
        input.txHash = uint256(txHash);
    }

    function simpleTransfer() internal view returns (IReactive.LogRecord memory) {
        return transferLog([uint256(0), 100, 0, 101, 201, 128], bytes32(uint256(17)));
    }
}
