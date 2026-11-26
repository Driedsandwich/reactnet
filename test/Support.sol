// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IPayer} from "reactive-lib/interfaces/IPayer.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {DemoToken} from "../src/DemoAsset.sol";
import {ReactNet} from "../src/ReactNet.sol";
import {Vault} from "../src/Vault.sol";
import {WeightSource} from "../src/WeightSource.sol";

contract MockBilling {
    error OutstandingDebt(address beneficiary);

    mapping(address => uint256) public debt;

    function setDebt(address beneficiary, uint256 amount) external {
        debt[beneficiary] = amount;
    }

    receive() external payable {
        require(msg.value <= debt[msg.sender], "Unexpected payment");
        debt[msg.sender] -= msg.value;
    }

    function requirePaid(address beneficiary) internal view {
        if (debt[beneficiary] != 0) revert OutstandingDebt(beneficiary);
    }
}

contract MockSystem is MockBilling {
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

    function count(address subscriber) external view returns (uint256) {
        return filters[subscriber].length;
    }

    function filter(address subscriber, uint256 index) external view returns (Filter memory) {
        return filters[subscriber][index];
    }

    function dispatch(address subscriber, IReactive target, IReactive.LogRecord calldata input) external {
        requirePaid(subscriber);
        target.react(input);
    }
}

contract MockProxy is MockBilling {
    uint64 public overhead = 10_000;

    function setOverhead(uint64 amount) external {
        overhead = amount;
    }

    function deliver(address target, uint64 gasLimit, bytes memory payload, address rvmId) external {
        requirePaid(target);
        require(payload.length >= 36, "Missing RVM argument");
        uint64 relayOverhead = overhead;
        require(gasLimit > relayOverhead, "Callback gas limit exhausted");
        assembly ("memory-safe") {
            mstore(add(payload, 36), rvmId)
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
    address internal constant SERVICE = 0x0000000000000000000000000000000000fffFfF;
    address internal constant WATCHED = address(0xA11CE);
    address internal constant RVM_ID = address(0xBEEF);
    address internal constant OWNER = address(0xC01D);
    address internal constant PUBLISHER = address(0xBABE);
    uint256 internal constant BILLING_RESERVE = 1 ether;
    uint256 internal constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    bytes32 internal constant CALLBACK = keccak256("Callback(uint256,address,uint64,bytes)");
    bytes32 internal constant SCORED =
        keccak256("Scored(uint256,bytes32,uint32,uint64,uint32,int256,int256,uint16[10],int256[10],int256,bool)");
    bytes32 internal constant ACTIVATED = keccak256("ModelActivated(uint32,uint8,int256,bytes32)");

    MockProxy internal proxy;
    MockSystem internal system;
    Vault[3] internal vaults;
    WeightSource internal source;
    DemoToken[2] internal tokens;
    ReactNet internal reactor;
    ReactNet internal subscriber;

    function setUp() public virtual {
        proxy = new MockProxy();
        source = new WeightSource(PUBLISHER);
        tokens = [new DemoToken(WATCHED), new DemoToken(WATCHED)];
        for (uint256 i; i < 3; ++i) {
            vaults[i] = new Vault{value: BILLING_RESERVE}(address(proxy), RVM_ID, OWNER, 3600, BILLING_RESERVE);
        }
        reactor = newVm();
        vm.etch(SERVICE, address(new MockSystem()).code);
        system = MockSystem(payable(SERVICE));
        subscriber = new ReactNet{value: 1 wei}(WATCHED, address(source), vaultAddresses(), tokenAddresses());
    }

    function vaultAddresses() internal view returns (address[3] memory) {
        return [address(vaults[0]), address(vaults[1]), address(vaults[2])];
    }

    function tokenAddresses() internal view returns (address[2][3] memory) {
        return [[address(tokens[0]), address(tokens[1])], [address(201), address(202)], [address(201), address(202)]];
    }

    function newVm() internal returns (ReactNet result) {
        bytes memory serviceCode = SERVICE.code;
        if (serviceCode.length != 0) vm.etch(SERVICE, "");
        result = new ReactNet(WATCHED, address(source), vaultAddresses(), tokenAddresses());
        if (serviceCode.length != 0) vm.etch(SERVICE, serviceCode);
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
        input.chain_id = 84532;
        input._contract = emitter;
        input.topic_0 = uint256(keccak256("WeightsUpdated(bytes)"));
        input.data = payload;
    }

    function activate(ReactNet target, bytes memory packed) internal {
        target.react(weightsLog(address(source), abi.encode(packed)));
    }

    function transferLog(uint256[6] memory step, bytes32 txHash)
        internal
        view
        returns (IReactive.LogRecord memory input)
    {
        input.chain_id = reactor.chainId(step[0]);
        input.block_number = step[1];
        input.log_index = step[2];
        input.topic_0 = reactor.TRANSFER_TOPIC();
        input.topic_1 = uint160(WATCHED);
        input.topic_2 = step[3];
        input._contract = reactor.watchedTokens(step[0], step[4] - 201);
        input.data = abi.encode(step[5]);
        input.tx_hash = uint256(txHash);
    }

    function simpleTransfer() internal view returns (IReactive.LogRecord memory) {
        return transferLog([uint256(0), 100, 0, 101, 201, 128], bytes32(uint256(17)));
    }
}
