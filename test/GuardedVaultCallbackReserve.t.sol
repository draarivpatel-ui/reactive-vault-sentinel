// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {GuardedVaultCallback} from "../src/GuardedVaultCallback.sol";

contract RevertingReserve {
    receive() external payable {
        revert("reserve rejected transfer");
    }
}

contract ReentrantReserve {
    GuardedVaultCallback public vault;
    bool public depositAttempted;
    bool public depositSucceeded;

    constructor(GuardedVaultCallback _vault) {
        vault = _vault;
    }

    receive() external payable {
        depositAttempted = true;
        try vault.deposit{value: 1}() {
            depositSucceeded = true;
        } catch {
            depositSucceeded = false;
        }
    }
}

contract GuardedVaultCallbackReserveTest is Test {
    address deployer = makeAddr("deployer");
    address proxy = makeAddr("callbackProxy");
    address asset = makeAddr("asset");
    address stranger = makeAddr("stranger");
    uint256 constant SL = 1800e8;
    uint256 constant TP = 3200e8;

    GuardedVaultCallback vault;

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

    function _setReserveAsOwner(address reserve) internal returns (bool ok) {
        vm.prank(deployer);
        (ok,) = address(vault).call(abi.encodeWithSignature("setSafeReserve(address)", reserve));
    }

    function _safeReserve() internal view returns (bool ok, address reserve) {
        bytes memory out;
        (ok, out) = address(vault).staticcall(abi.encodeWithSignature("safeReserve()"));
        if (ok) reserve = abi.decode(out, (address));
    }

    function _protectedWei() internal view returns (bool ok, uint256 amount) {
        bytes memory out;
        (ok, out) = address(vault).staticcall(abi.encodeWithSignature("protectedWei()"));
        if (ok) amount = abi.decode(out, (uint256));
    }

    function test_safeReserveGetterExistsAndDefaultsToDeployer() public view {
        (bool ok, address reserve) = _safeReserve();
        assertTrue(ok, "safeReserve getter missing");
        assertEq(reserve, deployer);
    }

    function test_stopLossMovesExactExposedEthToDefaultReserve() public {
        uint256 vaultBefore = address(vault).balance;
        uint256 reserveBefore = deployer.balance;
        _call(1, 1700e8, 1);
        assertEq(address(vault).balance, vaultBefore - 1 ether);
        assertEq(deployer.balance, reserveBefore + 1 ether);
        assertEq(vault.equityWei(), 0);
        assertEq(address(vault).balance, vault.equityWei());
        (bool ok, uint256 protectedAmount) = _protectedWei();
        assertTrue(ok, "protectedWei getter missing");
        assertEq(protectedAmount, 1 ether);
    }

    function test_takeProfitMovesExactHalfOfExposedEthToDefaultReserve() public {
        uint256 vaultBefore = address(vault).balance;
        uint256 reserveBefore = deployer.balance;
        _call(2, 3300e8, 1);
        assertEq(address(vault).balance, vaultBefore - 0.5 ether);
        assertEq(deployer.balance, reserveBefore + 0.5 ether);
        assertEq(vault.equityWei(), 0.5 ether);
        assertEq(address(vault).balance, vault.equityWei());
        assertEq(vault.exposureBps(), 5_000);
        (bool ok, uint256 protectedAmount) = _protectedWei();
        assertTrue(ok, "protectedWei getter missing");
        assertEq(protectedAmount, 0.5 ether);
    }

    function test_secondTakeProfitMovesHalfOfRemainingExposedEth() public {
        uint256 reserveBefore = deployer.balance;
        _call(2, 3300e8, 1);
        _call(2, 3400e8, 2);
        assertEq(address(vault).balance, 0.25 ether);
        assertEq(deployer.balance, reserveBefore + 0.75 ether);
        assertEq(vault.equityWei(), 0.25 ether);
        (bool ok, uint256 protectedAmount) = _protectedWei();
        assertTrue(ok, "protectedWei getter missing");
        assertEq(protectedAmount, 0.75 ether);
        assertEq(vault.exposureBps(), 2_500);
    }

    function test_ownerCanSetSafeReserve() public {
        address reserve = makeAddr("reserve");
        assertTrue(_setReserveAsOwner(reserve), "setSafeReserve call missing or reverted");
        (bool ok, address actual) = _safeReserve();
        assertTrue(ok, "safeReserve getter missing");
        assertEq(actual, reserve);
    }

    function test_safeReserveRejectsZeroSelfAndNonOwner() public {
        address reserve = makeAddr("reserve");
        assertTrue(_setReserveAsOwner(reserve), "setSafeReserve call missing or reverted");
        assertFalse(_setReserveAsOwner(address(0)), "zero reserve accepted");
        assertFalse(_setReserveAsOwner(address(vault)), "vault itself accepted as reserve");
        vm.prank(stranger);
        (bool ok,) = address(vault).call(abi.encodeWithSignature("setSafeReserve(address)", stranger));
        assertFalse(ok, "non-owner reserve update accepted");
    }

    function test_executionRevertsWhenReserveRejectsTransfer() public {
        RevertingReserve badReserve = new RevertingReserve();
        assertTrue(_setReserveAsOwner(address(badReserve)), "setSafeReserve call missing or reverted");
        vm.prank(proxy);
        vm.expectRevert(GuardedVaultCallback.TransferFailed.selector);
        vault.executeGuardrail(deployer, 1, asset, 1700e8, 1);
        assertEq(vault.recordCount(), 0);
        assertEq(address(vault).balance, 1 ether);
    }

    function test_reentrantReserveCannotDepositDuringExecution() public {
        ReentrantReserve reserve = new ReentrantReserve(vault);
        assertTrue(_setReserveAsOwner(address(reserve)), "setSafeReserve call missing or reverted");
        _call(2, 3300e8, 1);
        assertTrue(reserve.depositAttempted());
        assertFalse(reserve.depositSucceeded(), "reentrant deposit changed vault accounting");
        assertEq(address(reserve).balance, 0.5 ether);
        assertEq(address(vault).balance, 0.5 ether);
        assertEq(vault.equityWei(), 0.5 ether);
    }

    function test_proxyPaymentIsReconciledBeforeExecution() public {
        vm.prank(proxy);
        vault.pay(0.2 ether);
        assertEq(vault.equityWei(), 0.8 ether);
        _call(1, 1700e8, 1);
        assertEq(vault.recordCount(), 1);
        assertEq(vault.recordAt(0).amountMoved, 0.8 ether);
        assertEq(vault.equityWei(), 0);
        assertLe(vault.equityWei(), address(vault).balance);
    }

    function test_depositAfterProtectionRaisesActualExposureAndStopLossMovesOnlyExposedEth() public {
        vm.deal(stranger, 1 ether);
        _call(2, 3300e8, 1);
        vm.prank(stranger);
        vault.deposit{value: 0.5 ether}();
        assertEq(vault.equityWei(), 1 ether);
        assertEq(vault.exposureBps(), 6_666);
        uint256 reserveBefore = deployer.balance;
        _call(1, 1700e8, 2);
        assertEq(address(vault).balance, 0);
        assertEq(deployer.balance, reserveBefore + 1 ether);
        assertEq(vault.equityWei(), 0);
        (bool ok, uint256 protectedAmount) = _protectedWei();
        assertTrue(ok, "protectedWei getter missing");
        assertEq(protectedAmount, 1.5 ether);
    }
}
