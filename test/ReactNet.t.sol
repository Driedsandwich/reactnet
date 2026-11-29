// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {Vm} from "forge-std/Vm.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ReactNetTestBase, MockSystem, MockBilling} from "./Support.sol";
import {WeightSource} from "../src/WeightSource.sol";
import {FixedNet} from "../src/FixedNet.sol";
import {ReactNet} from "../src/ReactNet.sol";
import {Vault} from "../src/Vault.sol";

contract ReactNetTest is ReactNetTestBase {
    struct Point {
        uint64 blockNumber;
        uint32 logIndex;
        int256 score;
        int256 threshold;
        uint16[10] features;
        int256[10] contributions;
        int256 baseline;
        bool freezeRequested;
    }

    function testConfiguredTokenSubscriptionsAndOnlySystem() external {
        assertEq(address(reactor).balance, 1 wei);
        assertEq(system.count(address(reactor)), 7);
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 2; ++j) {
                MockSystem.Filter memory f = system.filter(address(reactor), i * 2 + j);
                assertEq(f.chain, reactor.chainId(i));
                assertEq(f.emitter, reactor.watchedTokens(i, j));
                assertNotEq(f.emitter, address(0));
                assertEq(f.topic0, reactor.TRANSFER_TOPIC());
                assertEq(f.topic1, uint160(WATCHED));
                assertEq(f.topic2, IGNORE);
                assertEq(f.topic3, IGNORE);
            }
        }
        MockSystem.Filter memory update = system.filter(address(reactor), 6);
        assertEq(update.chain, 84532);
        assertEq(update.emitter, address(source));
        assertEq(update.topic0, reactor.WEIGHTS_TOPIC());
        assertEq(update.topic1, IGNORE);
        assertEq(update.topic2, IGNORE);
        assertEq(update.topic3, IGNORE);

        IReactive.LogRecord memory input = simpleTransfer();
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDRESS));
        reactor.react(input);
    }

    function testOnlyOwnerCanWireAllVaultsAndReactionsBeforeWiringStillUpdateState() external {
        ReactNet pending = new ReactNet(WATCHED, address(source), tokenAddresses());
        address[3] memory destinations = vaultAddresses();
        vm.expectRevert(ReactNet.UnauthorizedOwner.selector);
        vm.prank(WATCHED);
        pending.setVaults(destinations);
        destinations[1] = address(0);
        vm.expectRevert(ReactNet.InvalidConfiguration.selector);
        pending.setVaults(destinations);
        assertEq(pending.vaults(0), address(0));

        activate(pending, constantModel(1, 1, -1, 0));
        vm.recordLogs();
        IReactive.LogRecord memory input = simpleTransfer();
        reactAsSystem(pending, input);
        Vm.Log[] memory beforeWiring = vm.getRecordedLogs();
        assertEq(pending.modelVersion(), 1);
        assertEq(beforeWiring.length, 1);
        assertFalse(abi.decode(beforeWiring[0].data, (Point)).freezeRequested);

        pending.setVaults(vaultAddresses());
        ++input.logIndex;
        vm.recordLogs();
        reactAsSystem(pending, input);
        Vm.Log[] memory afterWiring = vm.getRecordedLogs();
        assertEq(afterWiring.length, 4);
        Point memory point = abi.decode(afterWiring[0].data, (Point));
        assertTrue(point.freezeRequested);
        assertEq(point.features[2], 1024);
    }

    function testEmptySlotsSkipSubscriptionsAndInvalidListsRevert() external {
        address[2][3] memory allowed;
        vm.expectRevert(ReactNet.InvalidConfiguration.selector);
        new ReactNet(WATCHED, address(source), allowed);

        allowed[0][0] = address(tokens[0]);
        ReactNet baseOnly = new ReactNet(WATCHED, address(source), allowed);
        assertEq(system.count(address(baseOnly)), 2);
        assertEq(system.filter(address(baseOnly), 0).emitter, address(tokens[0]));
        assertEq(system.filter(address(baseOnly), 1).emitter, address(source));

        allowed[0][1] = allowed[0][0];
        vm.expectRevert(ReactNet.InvalidConfiguration.selector);
        new ReactNet(WATCHED, address(source), allowed);
    }

    function testPublisherAndVersionedUpdateThroughActualEvent() external {
        bytes memory weights = model();
        vm.expectRevert(WeightSource.UnauthorizedPublisher.selector);
        source.publish(weights);

        vm.prank(PUBLISHER);
        vm.recordLogs();
        source.publish(weights);
        Vm.Log[] memory published = vm.getRecordedLogs();
        assertEq(published[0].emitter, address(source));
        assertEq(published[0].topics[0], bytes32(reactor.WEIGHTS_TOPIC()));
        IReactive.LogRecord memory input = weightsLog(published[0].emitter, published[0].data);
        vm.recordLogs();
        system.dispatch(reactor, input);
        Vm.Log[] memory activated = vm.getRecordedLogs();
        assertEq(activated.length, 1);
        assertEq(activated[0].topics[0], ACTIVATED);
        assertEq(activated[0].topics[1], bytes32(uint256(1)));
        (uint8 width, int256 threshold, bytes32 hash) = abi.decode(activated[0].data, (uint8, int256, bytes32));
        assertEq(width, 8);
        assertEq(threshold, reactor.threshold());
        assertEq(hash, keccak256(weights));
        assertEq(reactor.modelVersion(), 1);

        bytes memory update = constantModel(2, 4, 100, 7);
        vm.prank(PUBLISHER);
        source.publish(update);
        activate(reactor, update);
        reactAsSystem(reactor, input);
        activate(reactor, update);
        assertEq(reactor.modelVersion(), 2);
        assertEq(reactor.threshold(), 100);
        vm.prank(PUBLISHER);
        vm.expectRevert(WeightSource.StaleVersion.selector);
        source.publish(weights);
    }

    function testIgnoreForeignWeightEvents() external {
        bytes memory update = abi.encode(constantModel(2, 8, 0, 0));
        reactAsSystem(reactor, weightsLog(WATCHED, update));
        IReactive.LogRecord memory input = weightsLog(address(source), update);
        input.chainId = 1301;
        reactAsSystem(reactor, input);
        input.chainId = 84532;
        input.topic0 = reactor.TRANSFER_TOPIC();
        reactAsSystem(reactor, input);
        assertEq(reactor.modelVersion(), 0);
    }

    function testMalformedWeightsNeverReplaceActiveModel() external {
        activate(reactor, model());
        vm.expectRevert(FixedNet.InvalidModel.selector);
        activate(reactor, hex"010203");
        vm.expectRevert(FixedNet.InvalidModel.selector);
        activate(reactor, constantModel(9, 17, -1, 0));
        vm.expectRevert(FixedNet.InvalidModel.selector);
        activate(reactor, constantModel(9, 1, 0, type(int16).max));
        vm.expectRevert();
        reactAsSystem(reactor, weightsLog(address(source), hex"01"));
        assertEq(reactor.modelVersion(), 1);
    }

    function testNoScoringBeforeModelAndHistorySurvivesUpdates() external {
        IReactive.LogRecord memory input = simpleTransfer();
        vm.recordLogs();
        reactAsSystem(reactor, input);
        assertEq(vm.getRecordedLogs().length, 0);
        activate(reactor, model());
        activate(reactor, constantModel(2, 8, 1, 0));
        ++input.logIndex;
        vm.recordLogs();
        reactAsSystem(reactor, input);
        Vm.Log memory result = vm.getRecordedLogs()[0];
        Point memory point = abi.decode(result.data, (Point));
        assertEq(point.features[2], 1024);
        assertEq(point.features[3], 0);
        assertEq(point.features[6], 256);
        assertEq(result.topics[3], bytes32(uint256(2)));
    }

    function testMalformedTransferAndNftCannotAdvanceHistory() external {
        activate(reactor, constantModel(1, 1, 1, 0));
        IReactive.LogRecord memory original = simpleTransfer();
        vm.recordLogs();
        for (uint256 i; i < 12; ++i) {
            IReactive.LogRecord memory input = simpleTransfer();
            if (i == 0) input.chainId = 1;
            if (i == 1) input.contractAddress = address(0);
            if (i == 2) input.topic0 = 0;
            if (i == 3) input.topic1 = 0;
            if (i == 4) input.topic2 = type(uint256).max;
            if (i == 5) {
                input.opCode = 4;
                // A zero fourth topic still denotes an indexed ERC-721 token ID.
                input.topic3 = 0;
            }
            if (i == 6) input.data = hex"";
            if (i == 7) input.data = abi.encode(0);
            if (i == 8) input.data = abi.encode(1, 2);
            if (i == 9) input.txHash = 0;
            if (i == 10) input.blockNumber = type(uint256).max;
            if (i == 11) input.logIndex = type(uint256).max;
            reactAsSystem(reactor, input);
        }
        reactAsSystem(reactor, original);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(abi.decode(logs[0].data, (Point)).features[2], 0);
    }

    function testDuplicateAndOutOfOrderEventsAreIgnoredPerChain() external {
        activate(reactor, constantModel(1, 1, 1, 0));
        IReactive.LogRecord memory input = simpleTransfer();
        input.logIndex = 20;
        reactAsSystem(reactor, input);
        vm.recordLogs();
        reactAsSystem(reactor, input);
        --input.logIndex;
        reactAsSystem(reactor, input);
        --input.blockNumber;
        reactAsSystem(reactor, input);
        input.chainId = 1301;
        input.contractAddress = reactor.watchedTokens(2, 0);
        reactAsSystem(reactor, input);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(abi.decode(logs[0].data, (Point)).features[9], 256);
    }

    function testUnlistedAndWrongChainEmittersCannotScoreOrAdvanceHistory() external {
        activate(reactor, constantModel(1, 1, -1, 0));
        IReactive.LogRecord memory input = simpleTransfer();
        input.contractAddress = address(0xF00D);
        ++input.logIndex;
        vm.recordLogs();
        reactAsSystem(reactor, input);
        input.contractAddress = reactor.watchedTokens(1, 0);
        reactAsSystem(reactor, input);
        assertEq(vm.getRecordedLogs().length, 0);

        vm.recordLogs();
        reactAsSystem(reactor, simpleTransfer());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 4);
        assertEq(abi.decode(logs[0].data, (Point)).features[6], 0);
    }

    function testThresholdUsesInclusiveComparison() external {
        activate(reactor, constantModel(1, 1, -1, -1));
        vm.recordLogs();
        reactAsSystem(reactor, simpleTransfer());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Point memory point = abi.decode(logs[0].data, (Point));
        assertEq(point.score, point.threshold);
        assertTrue(point.freezeRequested);
        assertEq(logs.length, 4);
    }

    function testBenignSequence() external {
        assertFalse(replay(".benign"));
        for (uint256 i; i < 3; ++i) assertFalse(vaults[i].frozen());
    }

    function testStolenSequenceFansOutAndFreezesAllVaults() external {
        assertTrue(replay(".stolen"));
        for (uint256 i; i < 3; ++i) assertTrue(vaults[i].frozen());
    }

    function testCrossChainSequenceMatchesPythonAndFreezesAllVaults() external {
        assertTrue(replay(".cross"));
        for (uint256 i; i < 3; ++i) assertTrue(vaults[i].frozen());
    }

    function testCoverDebtFundsBothTransportSides() external {
        activate(reactor, constantModel(1, 1, -1, 0));
        IReactive.LogRecord memory input = simpleTransfer();
        address reactive = address(reactor);
        system.setDebt(reactive, 3 wei);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.InsufficientFunds.selector, 3 wei, 1 wei));
        reactor.coverDebt();
        (bool sent,) = reactive.call{value: 4 wei}("");
        assertTrue(sent);
        assertEq(address(reactor).balance, 5 wei);
        assertEq(system.debt(reactive), 3 wei);
        vm.expectRevert(ReactNet.UnauthorizedOwner.selector);
        vm.prank(WATCHED);
        reactor.coverDebt();
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, reactive));
        system.dispatch(reactor, input);
        reactor.coverDebt();
        assertEq(address(reactor).balance, 2 wei);
        assertEq(system.debt(reactive), 0);

        system.setDebt(reactive, 3 wei);
        system.depositTo{value: 5 wei}(reactive);
        assertEq(system.debt(reactive), 0);
        assertEq(system.reserves(reactive), 2 wei);

        vm.recordLogs();
        system.dispatch(reactor, input);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 4);
        (address requester, ISystemContract.CallbackConfiguration_V_1_0 memory request) = readRequest(logs[1]);
        address target = request.recipient;
        proxy.setDebt(target, 2 wei);
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, target));
        proxy.deliver(target, request.gasLimit, request.payload, requester);
        assertFalse(vaults[0].frozen());
        proxy.depositTo{value: 6 wei}(target);
        assertEq(proxy.debt(target), 0);
        assertEq(proxy.reserves(target), 4 wei);
        vm.deal(target, 0);
        proxy.deliver(target, request.gasLimit, request.payload, requester);
        assertTrue(vaults[0].frozen());
        uint256 deliveryDebt = proxy.debt(target);
        assertGt(deliveryDebt, 0);
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, target));
        proxy.deliver(target, request.gasLimit, request.payload, requester);
        vm.deal(target, deliveryDebt);
        vm.prank(OWNER);
        vaults[0].coverDebt();
        assertEq(proxy.debt(target), 0);
    }

    function testActualDemoTransferLogReachesReact() external {
        activate(reactor, constantModel(1, 1, -1, 0));
        vm.recordLogs();
        vm.prank(WATCHED);
        tokens[0].transfer(address(0xD1), 256);
        Vm.Log memory log = vm.getRecordedLogs()[0];
        assertEq(log.topics.length, 3);
        IReactive.LogRecord memory input = simpleTransfer();
        input.blockNumber = block.number;
        input.contractAddress = log.emitter;
        input.topic0 = uint256(log.topics[0]);
        input.topic1 = uint256(log.topics[1]);
        input.topic2 = uint256(log.topics[2]);
        input.opCode = log.topics.length;
        input.data = log.data;
        vm.recordLogs();
        system.dispatch(reactor, input);
        Vm.Log[] memory results = vm.getRecordedLogs();
        assertEq(results.length, 4);
        assertEq(abi.decode(results[0].data, (Point)).features[0], 128);
        relay(results, 0, bytes32(input.txHash));
        for (uint256 i; i < 3; ++i) assertTrue(vaults[i].frozen());
    }

    function testProxyOverheadCanExhaustDeliveryGasAndSuccessfulDeliveryPays() external {
        activate(reactor, constantModel(1, 1, -1, 0));
        vm.recordLogs();
        reactAsSystem(reactor, simpleTransfer());
        (address requester, ISystemContract.CallbackConfiguration_V_1_0 memory request) =
            readRequest(vm.getRecordedLogs()[1]);
        uint64 gasLimit = request.gasLimit;
        assertEq(gasLimit, 1_000_000);
        address target = request.recipient;
        uint256 openingBalance = target.balance;

        proxy.setOverhead(gasLimit - 45_000);
        vm.expectRevert();
        proxy.deliver(target, gasLimit, request.payload, requester);
        assertFalse(vaults[0].frozen());
        assertEq(target.balance, openingBalance);
        assertEq(proxy.debt(target), 0);

        proxy.setOverhead(gasLimit - 100_000);
        proxy.deliver(target, gasLimit, request.payload, requester);
        assertTrue(vaults[0].frozen());
        assertLt(target.balance, openingBalance);
        assertEq(address(proxy).balance, openingBalance - target.balance);
        assertGt(address(proxy).balance, proxy.overhead());
        assertEq(proxy.debt(target), 0);
    }

    function replay(string memory key) private returns (bool froze) {
        activate(reactor, model());
        bytes[] memory steps = vm.parseJsonBytesArray(vm.readFile("test/fixtures/reference.json"), key);
        for (uint256 i; i < steps.length; ++i) {
            (
                uint256[6] memory fields,
                uint16[10] memory x,
                int256 score,
                bool shouldFreeze,
                int256 baseline,
                int256[10] memory contributions
            ) = abi.decode(steps[i], (uint256[6], uint16[10], int256, bool, int256, int256[10]));
            bytes32 originHash = bytes32(i + 1);
            IReactive.LogRecord memory input = transferLog(fields, originHash);
            vm.recordLogs();
            reactAsSystem(reactor, input);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(logs.length, shouldFreeze ? 4 : 1);
            assertEq(logs[0].emitter, address(reactor));
            assertEq(logs[0].topics[0], SCORED);
            assertEq(logs[0].topics[1], bytes32(input.chainId));
            assertEq(logs[0].topics[2], originHash);
            assertEq(logs[0].topics[3], bytes32(uint256(1)));
            Point memory point = abi.decode(logs[0].data, (Point));
            assertEq(point.blockNumber, input.blockNumber);
            assertEq(point.logIndex, input.logIndex);
            assertEq(point.score, score);
            assertEq(point.freezeRequested, shouldFreeze);
            assertEq(point.baseline, baseline);
            assertEq(keccak256(abi.encode(point.contributions)), keccak256(abi.encode(contributions)));
            assertEq(keccak256(abi.encode(point.features)), keccak256(abi.encode(x)));
            if (shouldFreeze) {
                froze = true;
                relay(logs, score, originHash);
            }
        }
    }

    function relay(Vm.Log[] memory logs, int256 score, bytes32 originHash) private {
        for (uint256 j; j < 3; ++j) {
            (address requester, ISystemContract.CallbackConfiguration_V_1_0 memory request) = readRequest(logs[j + 1]);
            assertEq(requester, address(reactor));
            assertEq(request.chainId, reactor.chainId(j));
            assertEq(request.recipient, address(vaults[j]));
            assertEq(request.gasLimit, 1_000_000);
            assertEq(request.payload, abi.encodeCall(Vault.freeze, (address(0), score, originHash)));
            proxy.deliver(request.recipient, request.gasLimit, request.payload, requester);
            assertTrue(vaults[j].processed(originHash));
        }
    }

    function readRequest(Vm.Log memory log)
        private
        pure
        returns (address requester, ISystemContract.CallbackConfiguration_V_1_0 memory request)
    {
        assertEq(log.emitter, SYSTEM_ADDRESS);
        assertEq(log.topics[0], CALLBACK_REQUESTED);
        requester = address(uint160(uint256(log.topics[1])));
        request.chainId = uint256(log.topics[2]);
        request.recipient = address(uint160(uint256(log.topics[3])));
        (request.gasLimit, request.payload) = abi.decode(log.data, (uint64, bytes));
    }
}
