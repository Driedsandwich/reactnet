// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {ReactNetTestBase} from "./Support.sol";
import {ReactNet} from "../src/ReactNet.sol";
import {Vault} from "../src/Vault.sol";

contract GasTest is ReactNetTestBase {
    ReactNet[3] private empty;
    ReactNet[3] private full;

    function setUp() public override {
        super.setUp();
        for (uint256 i; i < 3; ++i) {
            bytes memory packed = constantModel(1, uint8(4 << i), -16384, 16384);
            empty[i] = newVm();
            full[i] = newVm();
            activate(empty[i], packed);
            activate(full[i], packed);
            for (uint256 j; j < 4; ++j) {
                full[i].react(transferLog([uint256(0), 100 + j, j, 101 + j, 201 + j % 2, 128], bytes32(j + 1)));
            }
        }
    }

    function testGasWidth4() external {
        measure(0);
    }

    function testGasWidth8() external {
        measure(1);
    }

    function testGasWidth16() external {
        measure(2);
    }

    function testGasModelActivationWidth16() external {
        IReactive.LogRecord memory input = weightsLog(address(source), abi.encode(constantModel(1, 16, -16384, 16384)));
        ReactNet target = reactor;
        uint256 before = gasleft();
        target.react(input);
        uint256 used = before - gasleft();
        emit log_named_uint("ReactVM activation gas (16 hidden)", used);
        assertLt(used, 900_000);
    }

    function testGasDestinationFreeze() external {
        Vault target = vaults[0];
        bytes memory payload = abi.encodeCall(Vault.freeze, (address(0), int256(5000), bytes32(uint256(55))));
        uint64 budget = reactor.CALLBACK_GAS();
        uint256 before = gasleft();
        proxy.deliver(address(target), budget, payload, RVM_ID);
        uint256 used = before - gasleft();
        emit log_named_uint("Mock proxy relay, fresh Vault.freeze and pay gas", used);
        assertTrue(target.frozen());
        assertLt(used, budget);

        Vault direct = vaults[1];
        vm.prank(address(proxy));
        before = gasleft();
        direct.freeze(RVM_ID, 5000, bytes32(uint256(55)));
        uint256 body = before - gasleft();
        emit log_named_uint("Fresh Vault.freeze direct call gas", body);
        assertLt(body, budget);
    }

    function measure(uint256 index) private {
        IReactive.LogRecord memory input = transferLog([uint256(0), 104, 4, 909, 201, 1 << 63], bytes32(uint256(17)));
        ReactNet target = empty[index];
        uint256 before = gasleft();
        target.react(input);
        uint256 first = before - gasleft();
        target = full[index];
        before = gasleft();
        target.react(input);
        uint256 rolling = before - gasleft();
        emit log_named_uint("ReactVM first transfer plus three Callback events", first);
        emit log_named_uint("ReactVM full history plus three Callback events", rolling);
        assertLt(first + 25_000, 900_000);
        assertLt(rolling + 25_000, 900_000);
    }
}
