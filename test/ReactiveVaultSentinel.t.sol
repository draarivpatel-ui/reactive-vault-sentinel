// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {ReactiveVaultSentinel} from "../src/ReactiveVaultSentinel.sol";
import {MockSystemContract} from "./helpers/MockSystemContract.sol";

contract ReactiveVaultSentinelTest is Test {
    address constant SERVICE = 0x0000000000000000000000000000000000fffFfF;
    uint256 constant REACTIVE_IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    bytes32 constant CALLBACK_SIG = keccak256("Callback(uint256,address,uint64,bytes)");

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    address owner = makeAddr("owner");
    address feed = makeAddr("feed");
    address vault = makeAddr("vault");
    address asset = makeAddr("asset");
    address asset2 = makeAddr("asset2");
    uint256 constant ORIGIN = 84532;
    uint256 constant DEST = 84532;
    uint256 constant SL = 1800e8;
    uint256 constant TP = 3200e8;
    uint256 constant CD = 60;
    uint256 constant TOPIC0 = uint256(keccak256("PriceUpdated(address,uint256,uint256,uint256)"));

    ReactiveVaultSentinel sentinel; // ReactVM copy (vm=true in foundry)

    function setUp() public {
        sentinel = _deploy(asset, SL, TP, CD);
    }

    function _deploy(address watched, uint256 sl, uint256 tp, uint256 cd) internal returns (ReactiveVaultSentinel) {
        return new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, watched, sl, tp, cd);
    }

    function _log(uint256 price, uint256 seq) internal view returns (IReactive.LogRecord memory) {
        return _logAsset(asset, price, seq, ORIGIN, feed);
    }

    function _logAsset(address a, uint256 price, uint256 seq, uint256 chainId, address emitter)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chain_id: chainId,
            _contract: emitter,
            topic_0: TOPIC0,
            topic_1: uint256(uint160(a)),
            topic_2: 0,
            topic_3: 0,
            data: abi.encode(price, block.timestamp, seq),
            block_number: 100,
            op_code: 0,
            block_hash: 0,
            tx_hash: 0,
            log_index: 0
        });
    }

    function _callbackCount() internal returns (uint256 n) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == CALLBACK_SIG) n++;
        }
    }

    function _callbackActions() internal returns (uint8[] memory actions) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == CALLBACK_SIG) count++;
        }
        actions = new uint8[](count);
        uint256 out;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != CALLBACK_SIG) continue;
            (bytes memory payload) = abi.decode(logs[i].data, (bytes));
            (, uint8 action,,,) = abi.decode(_slice4(payload), (address, uint8, address, uint256, uint256));
            actions[out] = action;
            out++;
        }
    }

    // ---------- construction ----------

    function test_configStored() public view {
        assertEq(sentinel.owner(), owner);
        assertEq(sentinel.originChainId(), ORIGIN);
        assertEq(sentinel.destinationChainId(), DEST);
        assertEq(sentinel.originFeed(), feed);
        assertEq(sentinel.vaultCallback(), vault);
        assertEq(sentinel.watchedAsset(), asset);
        assertEq(sentinel.stopLossE8(), SL);
        assertEq(sentinel.takeProfitE8(), TP);
        assertEq(sentinel.cooldownSec(), CD);
    }

    function test_vmModeDoesNotSubscribe() public view {
        // ReactVM copy: subscription state stays false, subscribe runs on RN copy only.
        assertFalse(sentinel.subscriptionActive());
    }

    function test_revertZeroOwner() public {
        vm.expectRevert(ReactiveVaultSentinel.ZeroAddress.selector);
        new ReactiveVaultSentinel(address(0), ORIGIN, DEST, feed, vault, asset, SL, TP, CD);
    }

    function test_revertZeroFeed() public {
        vm.expectRevert(ReactiveVaultSentinel.ZeroAddress.selector);
        new ReactiveVaultSentinel(owner, ORIGIN, DEST, address(0), vault, asset, SL, TP, CD);
    }

    function test_revertZeroVault() public {
        vm.expectRevert(ReactiveVaultSentinel.ZeroAddress.selector);
        new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, address(0), asset, SL, TP, CD);
    }

    function test_revertZeroOriginChain() public {
        vm.expectRevert(ReactiveVaultSentinel.ZeroChainId.selector);
        new ReactiveVaultSentinel(owner, 0, DEST, feed, vault, asset, SL, TP, CD);
    }

    function test_revertZeroDestChain() public {
        vm.expectRevert(ReactiveVaultSentinel.ZeroChainId.selector);
        new ReactiveVaultSentinel(owner, ORIGIN, 0, feed, vault, asset, SL, TP, CD);
    }

    function test_revertBothThresholdsZero() public {
        vm.expectRevert(ReactiveVaultSentinel.BadThresholds.selector);
        new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, asset, 0, 0, CD);
    }

    function test_singleThresholdOk() public {
        ReactiveVaultSentinel s = _deploy(asset, SL, 0, CD);
        assertEq(s.stopLossE8(), SL);
        assertEq(s.takeProfitE8(), 0);
    }

    // ---------- react(): breach detection ----------

    function test_reactStopLossEmitsCallback() public {
        bytes memory expected = abi.encodeWithSignature(
            "executeGuardrail(address,uint8,address,uint256,uint256)", address(0), uint8(1), asset, uint256(1700e8), uint256(1)
        );
        vm.expectEmit(true, true, true, true);
        emit IReactive.Callback(DEST, vault, 700_000, expected);
        sentinel.react(_log(1700e8, 1));
    }

    function test_reactTakeProfitEmitsCallback() public {
        bytes memory expected = abi.encodeWithSignature(
            "executeGuardrail(address,uint8,address,uint256,uint256)", address(0), uint8(2), asset, uint256(3300e8), uint256(1)
        );
        vm.expectEmit(true, true, true, true);
        emit IReactive.Callback(DEST, vault, 700_000, expected);
        sentinel.react(_log(3300e8, 1));
    }

    function test_reactAtStopLossBoundary() public {
        vm.recordLogs();
        sentinel.react(_log(SL, 1));
        assertEq(_callbackCount(), 1);
    }

    function test_reactAtTakeProfitBoundary() public {
        vm.recordLogs();
        sentinel.react(_log(TP, 1));
        assertEq(_callbackCount(), 1);
    }

    function test_reactBetweenThresholdsSilent() public {
        vm.recordLogs();
        sentinel.react(_log(2500e8, 1));
        assertEq(_callbackCount(), 0);
        assertEq(sentinel.lastSeq(asset), 1); // seq still consumed (ordering bookkeeping)
    }

    function test_reactOneAboveStopLossSilent() public {
        vm.recordLogs();
        sentinel.react(_log(SL + 1, 1));
        assertEq(_callbackCount(), 0);
    }

    function test_reactOneBelowTakeProfitSilent() public {
        vm.recordLogs();
        sentinel.react(_log(TP - 1, 1));
        assertEq(_callbackCount(), 0);
    }

    function test_reactWrongTopicIgnored() public {
        IReactive.LogRecord memory l = _log(1, 1);
        l.topic_0 = 0xdead;
        vm.recordLogs();
        sentinel.react(l);
        assertEq(_callbackCount(), 0);
        assertEq(sentinel.lastSeq(asset), 0);
    }

    function test_reactWrongChainIgnored() public {
        vm.recordLogs();
        sentinel.react(_logAsset(asset, 1, 1, 1301, feed));
        assertEq(_callbackCount(), 0);
    }

    function test_reactWrongEmitterIgnored() public {
        vm.recordLogs();
        sentinel.react(_logAsset(asset, 1, 1, ORIGIN, makeAddr("other")));
        assertEq(_callbackCount(), 0);
    }

    function test_reactUnwatchedAssetIgnored() public {
        vm.recordLogs();
        sentinel.react(_logAsset(asset2, 1, 1, ORIGIN, feed));
        assertEq(_callbackCount(), 0);
        assertEq(sentinel.lastSeq(asset2), 0);
    }

    function test_reactWildcardAssetAccepted() public {
        ReactiveVaultSentinel s = _deploy(address(0), SL, TP, CD);
        vm.recordLogs();
        s.react(_logAsset(asset2, 1, 1, ORIGIN, feed));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i = 0; i < logs.length; i++) if (logs[i].topics[0] == CALLBACK_SIG) n++;
        assertEq(n, 1);
    }

    function test_reactWildcardSeqIsPerAsset() public {
        ReactiveVaultSentinel s = _deploy(address(0), SL, TP, CD);
        vm.recordLogs();
        s.react(_logAsset(asset, 1700e8, 1, ORIGIN, feed));
        vm.warp(block.timestamp + CD + 1);
        // The second asset's own seq=1 must not be shadowed by the first
        // asset's seq=1: replay tracking is per asset.
        s.react(_logAsset(asset2, 1700e8, 1, ORIGIN, feed));
        assertEq(_callbackCount(), 2);
        assertEq(s.lastSeq(asset), 1);
        assertEq(s.lastSeq(asset2), 1);
    }

    // ---------- replay + cooldown ----------

    function test_replaySameSeqRejected() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 1));
        sentinel.react(_log(900e8, 1));
        assertEq(_callbackCount(), 1);
    }

    function test_oldSeqRejected() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 5));
        sentinel.react(_log(900e8, 4));
        assertEq(_callbackCount(), 1);
    }

    function test_cooldownSuppressesSecondBreach() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 1));
        sentinel.react(_log(900e8, 2));
        assertEq(_callbackCount(), 1);
    }

    function test_cooldownEndsAndFiresAgain() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 1));
        vm.warp(block.timestamp + CD + 1);
        sentinel.react(_log(900e8, 2));
        assertEq(_callbackCount(), 2);
    }

    function test_cooldownBoundaryStillSuppressed() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 1));
        vm.warp(block.timestamp + CD - 1);
        sentinel.react(_log(900e8, 2));
        assertEq(_callbackCount(), 1);
    }

    function test_cooldownExactBoundaryFires() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 1));
        vm.warp(block.timestamp + CD);
        sentinel.react(_log(900e8, 2));
        assertEq(_callbackCount(), 2);
    }

    function test_takeProfitCooldownDoesNotSuppressStopLoss() public {
        vm.recordLogs();
        sentinel.react(_log(4000e8, 1)); // take-profit starts the shared timestamp
        sentinel.react(_log(1000e8, 2)); // stop-loss remains immediate and protected
        uint8[] memory actions = _callbackActions();
        assertEq(actions.length, 2);
        assertEq(actions[0], 2);
        assertEq(actions[1], 1);
        assertEq(sentinel.lastStopLossAt(asset), block.timestamp);
    }

    function test_stopLossStillSuppressesRepeatedStopLossInsideCooldown() public {
        vm.recordLogs();
        sentinel.react(_log(4000e8, 1)); // take-profit must not count as a stop-loss fire
        sentinel.react(_log(1000e8, 2)); // first stop-loss fires
        sentinel.react(_log(900e8, 3)); // repeated stop-loss is rate-limited
        uint8[] memory actions = _callbackActions();
        assertEq(actions.length, 2);
        assertEq(actions[0], 2);
        assertEq(actions[1], 1);
    }

    function test_priorStopLossStillSuppressesTakeProfitInsideCooldown() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 1));
        sentinel.react(_log(4000e8, 2));
        uint8[] memory actions = _callbackActions();
        assertEq(actions.length, 1);
        assertEq(actions[0], 1);
    }

    function test_zeroCooldownAlwaysFires() public {
        ReactiveVaultSentinel s = _deploy(asset, SL, TP, 0);
        vm.recordLogs();
        s.react(_log(1000e8, 1));
        s.react(_log(900e8, 2));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i = 0; i < logs.length; i++) if (logs[i].topics[0] == CALLBACK_SIG) n++;
        assertEq(n, 2);
    }

    function test_stopLossThenTakeProfitBothFire() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 1)); // stop-loss
        vm.warp(block.timestamp + CD + 1);
        sentinel.react(_log(4000e8, 2)); // take-profit
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 sl; uint256 tp;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != CALLBACK_SIG) continue;
            (bytes memory payload) = abi.decode(logs[i].data, (bytes));
            (, uint8 action,,,) = abi.decode(_slice4(payload), (address, uint8, address, uint256, uint256));
            if (action == 1) sl++;
            if (action == 2) tp++;
        }
        assertEq(sl, 1);
        assertEq(tp, 1);
    }

    function test_callbackGasLimitConstant() public view {
        assertEq(sentinel.CALLBACK_GAS_LIMIT(), 700_000);
    }

    function test_payloadEncodesCorrectSignature() public {
        vm.recordLogs();
        sentinel.react(_log(1000e8, 9));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != CALLBACK_SIG) continue;
            (bytes memory payload) = abi.decode(logs[i].data, (bytes));
            bytes4 sel = bytes4(payload);
            assertEq(sel, bytes4(keccak256("executeGuardrail(address,uint8,address,uint256,uint256)")));
            (address rvm, uint8 action, address a, uint256 price, uint256 seq) =
                abi.decode(_slice4(payload), (address, uint8, address, uint256, uint256));
            assertEq(rvm, address(0)); // placeholder; proxy overwrites on destination
            assertEq(action, 1);
            assertEq(a, asset);
            assertEq(price, 1000e8);
            assertEq(seq, 9);
        }
    }

    function _slice4(bytes memory b) internal pure returns (bytes memory out) {
        out = new bytes(b.length - 4);
        for (uint256 i = 4; i < b.length; i++) out[i - 4] = b[i];
    }

    // ---------- fuzz ----------

    function testFuzz_anyPriceBelowStopLossFires(uint256 price) public {
        price = bound(price, 1, SL);
        vm.recordLogs();
        sentinel.react(_log(price, 1));
        assertEq(_callbackCount(), 1);
    }

    function testFuzz_anyPriceBetweenThresholdsSilent(uint256 price) public {
        price = bound(price, SL + 1, TP - 1);
        vm.recordLogs();
        sentinel.react(_log(price, 1));
        assertEq(_callbackCount(), 0);
    }

    function testFuzz_anyPriceAboveTakeProfitFires(uint256 price) public {
        price = bound(price, TP, type(uint128).max);
        vm.recordLogs();
        sentinel.react(_log(price, 1));
        assertEq(_callbackCount(), 1);
    }

    function testFuzz_seqOrdering(uint256 a, uint256 b) public {
        a = bound(a, 1, type(uint64).max);
        b = bound(b, 1, type(uint64).max);
        vm.assume(a != b);
        uint256 first = a > b ? a : b;
        uint256 second = a > b ? b : a;
        vm.recordLogs();
        sentinel.react(_log(1000e8, first));
        sentinel.react(_log(900e8, second));
        assertEq(_callbackCount(), 1); // only the newer seq fires
    }

    // ---------- RN-side paths (mock system contract etched) ----------

    function _deployRnMode() internal returns (ReactiveVaultSentinel s, MockSystemContract svc) {
        MockSystemContract impl = new MockSystemContract();
        vm.etch(SERVICE, address(impl).code);
        svc = MockSystemContract(payable(SERVICE));
        s = new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, asset, SL, TP, CD);
    }

    function test_rnModeSubscribesOnDeploy() public {
        (ReactiveVaultSentinel s, MockSystemContract svc) = _deployRnMode();
        assertEq(svc.subscribes(), 1);
        assertEq(svc.lastChainId(), ORIGIN);
        assertEq(svc.lastContract(), feed);
        assertEq(svc.lastTopic0(), s.PRICE_UPDATED_TOPIC_0());
        assertEq(svc.lastTopic1(), uint256(uint160(asset)));
        assertEq(svc.lastTopic2(), REACTIVE_IGNORE);
        assertEq(svc.lastTopic3(), REACTIVE_IGNORE);
        assertTrue(s.subscriptionActive());
    }

    function test_rnModePauseUnsubscribes() public {
        (ReactiveVaultSentinel s, MockSystemContract svc) = _deployRnMode();
        vm.prank(owner);
        s.pause();
        assertEq(svc.unsubscribes(), 1);
        assertFalse(s.subscriptionActive());
    }

    function test_rnModeResumeResubscribes() public {
        (ReactiveVaultSentinel s, MockSystemContract svc) = _deployRnMode();
        vm.prank(owner);
        s.pause();
        vm.prank(owner);
        s.resume();
        assertEq(svc.subscribes(), 2);
        assertTrue(s.subscriptionActive());
    }

    function test_rnModePauseRevertsForNonOwner() public {
        (ReactiveVaultSentinel s,) = _deployRnMode();
        vm.prank(makeAddr("eve"));
        vm.expectRevert(ReactiveVaultSentinel.NotOwner.selector);
        s.pause();
    }

    function test_rnModeTransferOwnership() public {
        (ReactiveVaultSentinel s,) = _deployRnMode();
        address n = makeAddr("new");
        vm.prank(owner);
        s.transferOwnership(n);
        assertEq(s.owner(), n);
    }

    function test_rnModeTransferRevertsZero() public {
        (ReactiveVaultSentinel s,) = _deployRnMode();
        vm.prank(owner);
        vm.expectRevert(ReactiveVaultSentinel.ZeroAddress.selector);
        s.transferOwnership(address(0));
    }

    function test_rnModeReactReverts() public {
        (ReactiveVaultSentinel s,) = _deployRnMode();
        vm.expectRevert("VM only");
        s.react(_log(1000e8, 1));
    }

    function test_rnModeCoverDebt() public {
        (ReactiveVaultSentinel s,) = _deployRnMode();
        s.coverDebt(); // mock debt() = 0, must not revert
    }

    // ---------- vm-mode owner ops must revert ----------

    function test_pauseRevertsInVmMode() public {
        vm.prank(owner);
        vm.expectRevert("Reactive Network only");
        sentinel.pause();
    }

    function test_resumeRevertsInVmMode() public {
        vm.prank(owner);
        vm.expectRevert("Reactive Network only");
        sentinel.resume();
    }

    function test_transferOwnershipRevertsInVmMode() public {
        vm.prank(owner);
        vm.expectRevert("Reactive Network only");
        sentinel.transferOwnership(makeAddr("x"));
    }

    // ---------- hardening: threshold shape, filtered subscriptions, per-asset cooldown ----------

    function test_revertInvertedThresholds() public {
        vm.expectRevert(ReactiveVaultSentinel.BadThresholds.selector);
        new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, asset, TP, SL, CD);
    }

    function test_revertEqualThresholds() public {
        vm.expectRevert(ReactiveVaultSentinel.BadThresholds.selector);
        new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, asset, SL, SL, CD);
    }

    function test_assetTopicIsFixedAssetOrWildcardIgnore() public {
        assertEq(sentinel.assetTopic(), uint256(uint160(asset)));
        ReactiveVaultSentinel wild = new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, address(0), SL, TP, CD);
        assertEq(wild.assetTopic(), REACTIVE_IGNORE);
    }

    function test_rnModeFixedAssetSubscriptionUsesAssetTopic() public {
        (ReactiveVaultSentinel s, MockSystemContract svc) = _deployRnMode();
        assertEq(svc.lastTopic1(), uint256(uint160(asset)));
        assertEq(s.assetTopic(), uint256(uint160(asset)));
    }

    function test_rnModeWildcardSubscriptionUsesIgnore() public {
        MockSystemContract impl = new MockSystemContract();
        vm.etch(SERVICE, address(impl).code);
        MockSystemContract svc = MockSystemContract(payable(SERVICE));
        new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, address(0), SL, TP, CD);
        assertEq(svc.lastTopic1(), REACTIVE_IGNORE);
    }

    function test_cooldownIsIndependentPerAssetInWildcardMode() public {
        ReactiveVaultSentinel wild = new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, address(0), SL, TP, CD);
        vm.recordLogs();
        wild.react(_logAsset(asset, 1000e8, 1, ORIGIN, feed));
        wild.react(_logAsset(asset2, 1000e8, 1, ORIGIN, feed));
        assertEq(_callbackCount(), 2);
        assertTrue(wild.lastFiredAt(asset) != 0);
        assertTrue(wild.lastFiredAt(asset2) != 0);
    }

    function test_sameAssetCooldownStillSuppresses() public {
        ReactiveVaultSentinel wild = new ReactiveVaultSentinel(owner, ORIGIN, DEST, feed, vault, address(0), SL, TP, CD);
        vm.recordLogs();
        wild.react(_logAsset(asset, 1000e8, 1, ORIGIN, feed));
        wild.react(_logAsset(asset, 900e8, 2, ORIGIN, feed));
        assertEq(_callbackCount(), 1);
    }

    function test_rnModePauseAndResumeKeepFixedAssetTopic() public {
        (ReactiveVaultSentinel s, MockSystemContract svc) = _deployRnMode();
        vm.prank(owner);
        s.pause();
        assertEq(svc.lastTopic1(), uint256(uint160(asset)));
        vm.prank(owner);
        s.resume();
        assertEq(svc.lastTopic1(), uint256(uint160(asset)));
    }

    function test_transferOwnershipEmitsEvent() public {
        (ReactiveVaultSentinel s,) = _deployRnMode();
        address n = makeAddr("evented-owner");
        vm.prank(owner);
        vm.expectEmit(true, true, false, true, address(s));
        emit OwnershipTransferred(owner, n);
        s.transferOwnership(n);
    }

    function test_maxCooldownSuppressesWithoutArithmeticOverflow() public {
        ReactiveVaultSentinel maxCool = _deploy(asset, SL, TP, type(uint256).max);
        vm.recordLogs();
        maxCool.react(_log(1000e8, 1));
        assertEq(_callbackCount(), 1);
        vm.recordLogs();
        maxCool.react(_log(900e8, 2));
        assertEq(_callbackCount(), 0);
    }

}
