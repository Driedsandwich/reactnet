// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DemoToken} from "../src/DemoAsset.sol";
import {Vault} from "../src/Vault.sol";
import {ReactNetTestBase} from "./Support.sol";

contract VaultTest is ReactNetTestBase {
    bytes32 private constant ORIGIN = bytes32(uint256(1));

    function testProxyAndRvmIdAreBothRequired() external {
        vm.expectRevert(bytes("Authorized sender only"));
        vaults[0].freeze(RVM_ID, 123, ORIGIN);
        vm.expectRevert(bytes("Authorized RVM ID only"));
        vm.prank(address(proxy));
        vaults[0].freeze(OWNER, 123, ORIGIN);
        assertFalse(vaults[0].frozen());
        vm.prank(address(proxy));
        vaults[0].freeze(RVM_ID, 123, ORIGIN);
        assertTrue(vaults[0].frozen());
    }

    function testTimestampDelayOwnerAndWithdrawalPaths() external {
        Vault vault = vaults[0];
        DemoToken token = new DemoToken(address(vault));
        vm.deal(address(vault), 1 ether);
        vm.warp(2000);
        vm.prank(address(proxy));
        vault.freeze(RVM_ID, 250, ORIGIN);
        assertEq(vault.unlockAt(), 5600);

        vm.expectRevert(Vault.UnauthorizedOwner.selector);
        vault.unfreeze();
        vm.expectRevert(Vault.UnauthorizedOwner.selector);
        vault.withdraw(address(0), payable(OWNER), 1 wei);
        vm.expectRevert(Vault.VaultFrozen.selector);
        vm.prank(OWNER);
        vault.withdraw(address(0), payable(OWNER), 1 wei);
        vm.expectRevert(Vault.VaultFrozen.selector);
        vm.prank(OWNER);
        vault.withdraw(address(token), payable(OWNER), 1);

        vm.warp(5599);
        vm.roll(1_000_000);
        vm.expectRevert(abi.encodeWithSelector(Vault.TooEarly.selector, 5600));
        vm.prank(OWNER);
        vault.unfreeze();
        vm.warp(5600);
        vm.startPrank(OWNER);
        vault.unfreeze();
        vault.withdraw(address(0), payable(OWNER), 1 wei);
        vault.withdraw(address(token), payable(OWNER), 50);
        vm.expectRevert(Vault.WithdrawalFailed.selector);
        vault.withdraw(OWNER, payable(OWNER), 1);
        vm.stopPrank();
        assertFalse(vault.frozen());
        assertEq(address(vault).balance, 1 ether - 1 wei);
        assertEq(token.balanceOf(OWNER), 50);
    }

    function testUniqueSignalsExtendDelayAndReplayNeverRelocks() external {
        Vault vault = vaults[0];
        vm.warp(2000);
        vm.prank(address(proxy));
        vault.freeze(RVM_ID, 123, ORIGIN);
        vm.warp(2100);
        vm.prank(address(proxy));
        vault.freeze(RVM_ID, 456, ORIGIN);
        assertEq(vault.unlockAt(), 5600);
        vm.prank(address(proxy));
        vault.freeze(RVM_ID, 123, bytes32(uint256(2)));
        assertEq(vault.unlockAt(), 5700);
        vm.warp(5700);
        vm.prank(OWNER);
        vault.unfreeze();
        vm.prank(address(proxy));
        vault.freeze(RVM_ID, 123, ORIGIN);
        assertFalse(vault.frozen());
    }

    function testVendorPaymentRejectsOutsideCaller() external {
        vm.expectRevert(bytes("Authorized sender only"));
        vaults[0].pay(0);
        vm.expectRevert(bytes("Authorized sender only"));
        subscriber.pay(0);
    }
}

contract VaultHandler is Test {
    Vault public immutable vault;
    address private immutable proxy;
    address private immutable rvmId;
    address private immutable owner;
    uint256 private immutable delay;
    mapping(bytes32 => bool) public seen;
    uint256 public expectedUnlock;
    bool public expectedFrozen;

    constructor(Vault vault_, address proxy_, address rvmId_, address owner_) {
        vault = vault_;
        proxy = proxy_;
        rvmId = rvmId_;
        owner = owner_;
        delay = vault_.delaySeconds();
    }

    function signal(uint256 id, int256 score) external {
        bytes32 origin = bytes32(1 + id % 32);
        vm.prank(proxy);
        vault.freeze(rvmId, score, origin);
        if (!seen[origin]) {
            seen[origin] = true;
            expectedFrozen = true;
            expectedUnlock = block.timestamp + delay;
        }
    }

    function advance(uint256 seconds_) external {
        vm.warp(block.timestamp + (seconds_ % 7201));
    }

    function unlock() external {
        vm.prank(owner);
        (bool success,) = address(vault).call(abi.encodeCall(Vault.unfreeze, ()));
        assertEq(success, !expectedFrozen || block.timestamp >= expectedUnlock);
        if (success) expectedFrozen = false;
    }

    function attack(uint256 id) external {
        bytes memory payload = abi.encodeCall(Vault.freeze, (rvmId, 0, bytes32(id)));
        (bool succeeded,) = address(vault).call(payload);
        assertFalse(succeeded);
        (succeeded,) = address(vault).call(abi.encodeCall(Vault.unfreeze, ()));
        assertFalse(succeeded);
    }
}

contract VaultInvariant is ReactNetTestBase {
    VaultHandler private handler;

    function setUp() public override {
        super.setUp();
        handler = new VaultHandler(vaults[0], address(proxy), RVM_ID, OWNER);
        targetContract(address(handler));
    }

    function invariant_OnlyNewAuthorizedSignalsAndMatureOwnerUnlockChangeState() external view {
        assertEq(vaults[0].frozen(), handler.expectedFrozen());
        assertEq(vaults[0].unlockAt(), handler.expectedUnlock());
        for (uint256 i = 1; i <= 32; ++i) {
            assertEq(vaults[0].processed(bytes32(i)), handler.seen(bytes32(i)));
        }
    }
}
