// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {ReactNet} from "../src/ReactNet.sol";
import {Vault} from "../src/Vault.sol";
import {WeightSource} from "../src/WeightSource.sol";
import {DemoToken} from "../src/DemoAsset.sol";

abstract contract TestnetScript is Script {
    error UnknownDestination(uint256 chain);
    error WrongChain(uint256 expected, uint256 actual);
    error WatchedKeyIsAuthority();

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

contract DeployVault is TestnetScript {
    function run() external returns (Vault vault) {
        string memory config = chains();
        address proxy = vm.parseJsonAddress(config, string.concat(destination(config), ".callbackProxy"));
        require(proxy.code.length != 0, "Configured callback proxy has no code");
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address owner = vm.envAddress("VAULT_OWNER");
        address deployer = vm.addr(key);
        address watched = vm.envAddress("WATCHED_ADDRESS");
        if (owner == watched || deployer == watched) revert WatchedKeyIsAuthority();
        uint256 delay = vm.envUint("UNFREEZE_DELAY_SECONDS");
        uint256 reserve = vm.envUint("VAULT_BILLING_RESERVE_WEI");
        uint256 funding = vm.envOr("VAULT_INITIAL_FUNDING_WEI", reserve);

        vm.broadcast(key);
        vault = new Vault{value: funding}(proxy, deployer, owner, delay, reserve);
    }
}

contract DeployWeightSource is TestnetScript {
    function run() external returns (WeightSource source) {
        requireChain(vm.parseJsonUint(chains(), ".destinations.baseSepolia.chainId"));
        address publisher = vm.envAddress("PUBLISHER_ADDRESS");
        if (publisher == vm.envAddress("WATCHED_ADDRESS")) revert WatchedKeyIsAuthority();

        vm.broadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        source = new WeightSource(publisher);
    }
}

contract DeployReactive is TestnetScript {
    function run() external returns (ReactNet reactive) {
        requireChain(vm.parseJsonUint(chains(), ".reactive.chainId"));
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address watched = vm.envAddress("WATCHED_ADDRESS");
        if (watched == vm.addr(key)) revert WatchedKeyIsAuthority();
        address source = vm.envAddress("WEIGHT_SOURCE_ADDRESS");
        address[3] memory vaults = [
            vm.envAddress("BASE_VAULT_ADDRESS"), vm.envAddress("ETH_VAULT_ADDRESS"), vm.envAddress("UNI_VAULT_ADDRESS")
        ];
        address[2][3] memory tokens = [
            [vm.envOr("DEMO_TOKEN_ADDRESS", address(0)), vm.envOr("DEMO_TOKEN_B_ADDRESS", address(0))],
            [vm.envOr("ETH_WATCHED_TOKEN_A", address(0)), vm.envOr("ETH_WATCHED_TOKEN_B", address(0))],
            [vm.envOr("UNI_WATCHED_TOKEN_A", address(0)), vm.envOr("UNI_WATCHED_TOKEN_B", address(0))]
        ];
        uint256 funding = vm.envOr("REACTIVE_INITIAL_FUNDING_WEI", uint256(0));

        vm.broadcast(key);
        reactive = new ReactNet{value: funding}(watched, source, vaults, tokens);
        require(!reactive.isReactVm(), "Pinned library could not detect the Reactive system service");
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

contract DeployDemoTokens is TestnetScript {
    function run() external returns (DemoToken tokenA, DemoToken tokenB) {
        destination(chains());
        address watched = vm.envAddress("WATCHED_ADDRESS");
        require(watched != address(0), "Zero watched address");

        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        tokenA = new DemoToken(watched);
        tokenB = new DemoToken(watched);
        vm.stopBroadcast();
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

contract FundAndCover is TestnetScript {
    function run() external {
        string memory config = chains();
        if (block.chainid != vm.parseJsonUint(config, ".reactive.chainId")) destination(config);
        address payable target = payable(vm.envAddress("BILLING_TARGET"));
        uint256 topUp = vm.envUint("BILLING_TOPUP_WEI");
        require(target.code.length != 0, "Billing target has no code");
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        if (topUp != 0) {
            (bool sent,) = target.call{value: topUp}("");
            require(sent, "Funding failed");
        }
        (bool covered, bytes memory reason) = target.call(abi.encodeWithSignature("coverDebt()"));
        if (!covered) {
            assembly ("memory-safe") {
                revert(add(reason, 0x20), mload(reason))
            }
        }
        vm.stopBroadcast();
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
