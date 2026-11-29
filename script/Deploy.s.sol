// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script} from "forge-std/Script.sol";
import {WeightSource} from "../src/WeightSource.sol";
import {DemoToken} from "../src/DemoAsset.sol";

abstract contract TestnetScript is Script {
    error UnknownDestination(uint256 chain);
    error WrongChain(uint256 expected, uint256 actual);

    function chains() internal view returns (string memory) {
        return vm.readFile("config/chains.json");
    }

    function requireChain(uint256 expected) internal view {
        if (block.chainid != expected) revert WrongChain(expected, block.chainid);
    }

    function destination(string memory config) internal view returns (string memory) {
        if (block.chainid == vm.parseJsonUint(config, ".destinations.baseSepolia.chainId")) {
            return ".destinations.baseSepolia";
        }
        if (block.chainid == vm.parseJsonUint(config, ".destinations.ethereumSepolia.chainId")) {
            return ".destinations.ethereumSepolia";
        }
        if (block.chainid == vm.parseJsonUint(config, ".destinations.unichainSepolia.chainId")) {
            return ".destinations.unichainSepolia";
        }
        revert UnknownDestination(block.chainid);
    }
}

contract PublishWeights is TestnetScript {
    function run() external {
        requireChain(vm.parseJsonUint(chains(), ".destinations.baseSepolia.chainId"));
        WeightSource source = WeightSource(vm.envAddress("WEIGHT_SOURCE_ADDRESS"));
        bytes memory packed =
            vm.parseJsonBytes(vm.readFile(vm.envOr("MODEL_PATH", string("config/model.json"))), ".packed");
        uint256 key = vm.envUint("PUBLISHER_PRIVATE_KEY");
        require(vm.addr(key) == source.publisher(), "Key does not match publisher");
        vm.broadcast(key);
        source.publish(packed);
    }
}

contract SendDemoTransfer is TestnetScript {
    function run() external {
        destination(chains());
        DemoToken token = DemoToken(vm.envAddress("DEMO_TOKEN_ADDRESS"));
        address recipient = vm.envAddress("DEMO_RECIPIENT");
        uint256 amount = vm.envUint("DEMO_AMOUNT");
        uint256 key = vm.envUint("DEMO_PRIVATE_KEY");
        require(vm.addr(key) == vm.envAddress("WATCHED_ADDRESS"), "Key does not match watched wallet");
        require(amount != 0, "Zero amount");

        vm.broadcast(key);
        token.transfer(recipient, amount);
    }
}

contract SendDemoBurst is TestnetScript {
    function run() external {
        destination(chains());
        DemoToken[2] memory tokens =
            [DemoToken(vm.envAddress("DEMO_TOKEN_ADDRESS")), DemoToken(vm.envAddress("DEMO_TOKEN_B_ADDRESS"))];
        require(address(tokens[0]) != address(tokens[1]), "The demo needs two tokens");
        uint256 key = vm.envUint("DEMO_PRIVATE_KEY");
        require(vm.addr(key) == vm.envAddress("WATCHED_ADDRESS"), "Key does not match watched wallet");

        vm.startBroadcast(key);
        for (uint256 i; i < 6; ++i) {
            tokens[i % 2].transfer(address(uint160(1001 + i)), uint256(1) << (32 + i % 4));
        }
        vm.stopBroadcast();
    }
}
