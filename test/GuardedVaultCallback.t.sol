// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {GuardedVaultCallback} from "../src/GuardedVaultCallback.sol";

contract GuardedVaultCallbackTest is Test {
    address deployer = makeAddr("deployer"); // becomes bound rvm_id
    address proxy = makeAddr("callbackProxy");
    address asset = makeAddr("asset");
    address stranger = makeAddr("stranger");
    uint256 constant SL = 1800e8;
    uint256 constant TP = 3200e8;

    GuardedVaultCallback vault;

    event StopLossExecuted(address indexed asset, uint256 priceE8, uint256 seq, uint256 amountMoved, uint256 recordId);
    event TakeProfitExecuted(address indexed asset, uint256 priceE8, uint256 seq, uint256 amountMoved, uint256 recordId);
    event EmergencyPaused(address indexed by, uint256 timestamp);
    event GuardArmed(uint256 stopLossE8, uint256 takeProfitE8);
    event Deposited(address indexed from, uint256 amount, uint256 equity);
    event Withdrawn(address indexed to, uint256 amount, uint256 equity);

    function setUp() public {
        vm.deal(deployer, 100 ether);
        vm.prank(deployer);
        vault = new GuardedVaultCallback{value: 1 ether}(proxy);
        vm.prank(deployer);
        vault.armGuardrail(SL, TP);
    }

    function _call(uint8 action, uint256 price, uint256 seq) internal {
        vm.prank(proxy);
        vault.executeGuardrail(deployer, action, asset, price, seq);
    }

    // ---------- construction ----------

    function test_constructorState() public view {
        assertEq(vault.owner(), deployer);
        assertEq(vault.equityWei(), 1 ether);
        assertEq(vault.exposureBps(), 10_000);
        assertFalse(vault.paused());
        assertEq(vault.recordCount(), 0);
    }

    function test_armedFromSetUp() public view {
        (uint256 sl, uint256 tp, bool armed, bool isPaused) = vault.status();
        assertEq(sl, SL);
        assertEq(tp, TP);
        assertTrue(armed);
        assertFalse(isPaused);
    }

    // ---------- happy path execution ----------

    function test_stopLossExecutes() public {
        vm.expectEmit(true, false, false, true);
        emit StopLossExecuted(asset, 1700e8, 1, 1 ether, 0);
        _call(1, 1700e8, 1);
        assertEq(vault.exposureBps(), 0);
        assertEq(vault.lastSeq(asset), 1);
        assertEq(vault.recordCount(), 1);
    }

    function test_stopLossRecordContents() public {
        _call(1, 1700e8, 7);
        GuardedVaultCallback.ExecRecord memory r = vault.recordAt(0);
        assertEq(r.action, 1);
        assertEq(r.asset, asset);
        assertEq(r.priceE8, 1700e8);
        assertEq(r.seq, 7);
        assertEq(r.exposureBeforeBps, 10_000);
        assertEq(r.exposureAfterBps, 0);
        assertEq(r.amountMoved, 1 ether);
        assertEq(r.timestamp, block.timestamp);
    }

    function test_takeProfitHalvesExposure() public {
        vm.expectEmit(true, false, false, true);
        emit TakeProfitExecuted(asset, 3300e8, 1, 0.5 ether, 0);
        _call(2, 3300e8, 1);
        assertEq(vault.exposureBps(), 5_000);
        GuardedVaultCallback.ExecRecord memory r = vault.recordAt(0);
        assertEq(r.amountMoved, 0.5 ether);
    }

    function test_twoSequentialExecutions() public {
        _call(2, 3300e8, 1); // exposure 10000 -> 5000
        _call(2, 3400e8, 2); // 5000 -> 2500
        assertEq(vault.exposureBps(), 2_500);
        assertEq(vault.recordCount(), 2);
    }

    function test_amountMovedZeroEquityOk() public {
        vm.prank(deployer);
        GuardedVaultCallback v2 = new GuardedVaultCallback(proxy);
        vm.prank(deployer);
        v2.armGuardrail(SL, TP);
        vm.prank(proxy);
        v2.executeGuardrail(deployer, 1, asset, 100e8, 1);
        assertEq(v2.exposureBps(), 0);
        assertEq(v2.recordAt(0).amountMoved, 0);
    }

    // ---------- authentication ----------

    function test_rejectNonProxySender() public {
        vm.prank(stranger);
        vm.expectRevert("Authorized sender only");
        vault.executeGuardrail(deployer, 1, asset, 100e8, 1);
    }

    function test_rejectWrongRvmId() public {
        vm.prank(proxy);
        vm.expectRevert("Authorized RVM ID only");
        vault.executeGuardrail(stranger, 1, asset, 100e8, 1);
    }

    function test_rejectBadAction0() public {
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(GuardedVaultCallback.BadAction.selector, 0));
        vault.executeGuardrail(deployer, 0, asset, 100e8, 1);
    }

    function test_rejectBadAction3() public {
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(GuardedVaultCallback.BadAction.selector, 3));
        vault.executeGuardrail(deployer, 3, asset, 100e8, 1);
    }

    // ---------- guardrail state ----------

    function test_rejectWhenDisarmed() public {
        vm.prank(deployer);
        vault.disarmGuardrail();
        vm.prank(proxy);
        vm.expectRevert(GuardedVaultCallback.NotArmed.selector);
        vault.executeGuardrail(deployer, 1, asset, 100e8, 1);
    }

    function test_rejectWhenPaused() public {
        vm.prank(deployer);
        vault.pause();
        vm.prank(proxy);
        vm.expectRevert(GuardedVaultCallback.VaultPaused.selector);
        vault.executeGuardrail(deployer, 1, asset, 100e8, 1);
    }

    function test_pauseEmitsEmergencyPaused() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit EmergencyPaused(deployer, block.timestamp);
        vault.pause();
        assertTrue(vault.paused());
    }

    function test_unpauseResumes() public {
        vm.startPrank(deployer);
        vault.pause();
        vault.unpause();
        vm.stopPrank();
        _call(1, 100e8, 1);
        assertEq(vault.exposureBps(), 0);
    }

    function test_rejectNonOwnerPause() public {
        vm.prank(stranger);
        vm.expectRevert(GuardedVaultCallback.NotOwner.selector);
        vault.pause();
    }

    // ---------- destination-side re-verification ----------

    function test_rejectStopLossPriceNotBreached() public {
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(GuardedVaultCallback.PriceNotBreached.selector, 2000e8));
        vault.executeGuardrail(deployer, 1, asset, 2000e8, 1);
    }

    function test_rejectTakeProfitPriceNotBreached() public {
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(GuardedVaultCallback.PriceNotBreached.selector, 3000e8));
        vault.executeGuardrail(deployer, 2, asset, 3000e8, 1);
    }

    function test_rejectDuplicateSeq() public {
        _call(1, 100e8, 5);
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(GuardedVaultCallback.DuplicateExecution.selector, 5));
        vault.executeGuardrail(deployer, 2, asset, 4000e8, 5);
    }

    function test_rejectOlderSeq() public {
        _call(1, 100e8, 9);
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(GuardedVaultCallback.DuplicateExecution.selector, 4));
        vault.executeGuardrail(deployer, 1, asset, 90e8, 4);
    }

    function test_sameSeqDifferentAssetExecutes() public {
        _call(1, 100e8, 1);
        address other = makeAddr("asset2");
        // Replay defense is per asset: another asset's own seq=1 is fresh.
        vm.prank(proxy);
        vault.executeGuardrail(deployer, 1, other, 100e8, 1);
        assertEq(vault.recordCount(), 2);
        assertEq(vault.lastSeq(asset), 1);
        assertEq(vault.lastSeq(other), 1);
    }

    // ---------- arm/disarm ----------

    function test_armGuardrailEmits() public {
        vm.prank(deployer);
        vault.disarmGuardrail();
        vm.prank(deployer);
        vm.expectEmit(false, false, false, true);
        emit GuardArmed(1500e8, 3500e8);
        vault.armGuardrail(1500e8, 3500e8);
    }

    function test_rejectArmBothZero() public {
        vm.prank(deployer);
        vm.expectRevert(GuardedVaultCallback.BadThresholds.selector);
        vault.armGuardrail(0, 0);
    }

    function test_rejectArmNotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(GuardedVaultCallback.NotOwner.selector);
        vault.armGuardrail(1, 2);
    }

    function test_rejectDisarmNotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(GuardedVaultCallback.NotOwner.selector);
        vault.disarmGuardrail();
    }

    function test_rearmAfterDisarm() public {
        vm.startPrank(deployer);
        vault.disarmGuardrail();
        vault.armGuardrail(SL, TP);
        vm.stopPrank();
        _call(1, 100e8, 1);
        assertEq(vault.exposureBps(), 0);
    }

    // ---------- funds ----------

    function test_depositCreditsEquity() public {
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        vm.expectEmit(true, false, false, true);
        emit Deposited(stranger, 0.5 ether, 1.5 ether);
        vault.deposit{value: 0.5 ether}();
        assertEq(vault.equityWei(), 1.5 ether);
    }

    function test_receiveCreditsEquity() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(vault).call{value: 0.25 ether}("");
        assertTrue(ok);
        assertEq(vault.equityWei(), 1.25 ether);
    }

    function test_rejectZeroDeposit() public {
        vm.expectRevert(GuardedVaultCallback.ZeroAmount.selector);
        vault.deposit{value: 0}();
    }

    function test_rejectDepositWhenPaused() public {
        vm.prank(deployer);
        vault.pause();
        vm.expectRevert(GuardedVaultCallback.VaultPaused.selector);
        vault.deposit{value: 0.1 ether}();
    }

    function test_withdrawByOwner() public {
        uint256 balBefore = deployer.balance;
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit Withdrawn(deployer, 0.4 ether, 0.6 ether);
        vault.withdraw(0.4 ether);
        assertEq(vault.equityWei(), 0.6 ether);
        assertEq(deployer.balance, balBefore + 0.4 ether);
    }

    function test_rejectWithdrawNotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(GuardedVaultCallback.NotOwner.selector);
        vault.withdraw(0.1 ether);
    }

    function test_rejectWithdrawTooMuch() public {
        vm.prank(deployer);
        vm.expectRevert(GuardedVaultCallback.InsufficientEquity.selector);
        vault.withdraw(2 ether);
    }

    function test_rejectZeroWithdraw() public {
        vm.prank(deployer);
        vm.expectRevert(GuardedVaultCallback.ZeroAmount.selector);
        vault.withdraw(0);
    }

    function test_withdrawAllEquity() public {
        vm.prank(deployer);
        vault.withdraw(1 ether);
        assertEq(vault.equityWei(), 0);
    }

    function test_transferOwnership() public {
        vm.prank(deployer);
        vault.transferOwnership(stranger);
        assertEq(vault.owner(), stranger);
    }

    function test_rejectTransferZero() public {
        vm.prank(deployer);
        vm.expectRevert(GuardedVaultCallback.ZeroAddress.selector);
        vault.transferOwnership(address(0));
    }

    function test_rejectTransferNotOwner() public {
        vm.prank(stranger);
        vm.expectRevert(GuardedVaultCallback.NotOwner.selector);
        vault.transferOwnership(stranger);
    }

    // ---------- fuzz ----------

    function testFuzz_stopLossAnyBreachingPrice(uint256 price) public {
        price = bound(price, 1, SL);
        _call(1, price, 1);
        assertEq(vault.exposureBps(), 0);
    }

    function testFuzz_stopLossNonBreachingReverts(uint256 price) public {
        price = bound(price, SL + 1, type(uint128).max);
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(GuardedVaultCallback.PriceNotBreached.selector, price));
        vault.executeGuardrail(deployer, 1, asset, price, 1);
    }

    function testFuzz_takeProfitAnyBreachingPrice(uint256 price) public {
        price = bound(price, TP, type(uint128).max);
        _call(2, price, 1);
        assertEq(vault.exposureBps(), 5_000);
    }

    function testFuzz_depositAnyAmount(uint256 amount) public {
        amount = bound(amount, 1, 1e24);
        vm.deal(stranger, amount);
        vm.prank(stranger);
        vault.deposit{value: amount}();
        assertEq(vault.equityWei(), 1 ether + amount);
    }

    function test_rejectArmInvertedThresholds() public {
        vm.prank(deployer);
        vm.expectRevert(GuardedVaultCallback.BadThresholds.selector);
        vault.armGuardrail(3200e8, 1800e8);
    }

    function test_rejectArmEqualThresholds() public {
        vm.prank(deployer);
        vm.expectRevert(GuardedVaultCallback.BadThresholds.selector);
        vault.armGuardrail(1800e8, 1800e8);
    }

    function test_receiveRejectsPlainTransferWhenPaused() public {
        vm.prank(deployer);
        vault.pause();
        vm.deal(stranger, 0.1 ether);
        vm.prank(stranger);
        (bool ok, bytes memory data) = address(vault).call{value: 0.1 ether}("");
        assertFalse(ok);
        assertEq(bytes4(data), GuardedVaultCallback.VaultPaused.selector);
        assertEq(vault.equityWei(), 1 ether);
    }

}
