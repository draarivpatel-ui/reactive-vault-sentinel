// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {GuardedVaultCallback} from "../src/GuardedVaultCallback.sol";

contract Round2RevertingReserve {
    receive() external payable {
        revert("reserve rejected transfer");
    }
}

contract Round2DebtProxy {
    uint256 public debtAmount;
    GuardedVaultCallback public paybackVault;
    uint256 public paybackAmount;
    bool public paybackArmed;
    bool public paybackAttempted;
    bool public paybackSucceeded;

    function setDebt(uint256 amount) external {
        debtAmount = amount;
    }

    function debt(address) external view returns (uint256) {
        return debtAmount;
    }

    function execute(
        GuardedVaultCallback vault,
        address rvmId,
        uint8 action,
        address asset,
        uint256 priceE8,
        uint256 seq
    ) external {
        vault.executeGuardrail(rvmId, action, asset, priceE8, seq);
    }

    function armPayback(GuardedVaultCallback vault, uint256 amount) external {
        paybackVault = vault;
        paybackAmount = amount;
        paybackArmed = true;
    }

    receive() external payable {
        if (!paybackArmed) return;
        paybackAttempted = true;
        try paybackVault.pay(paybackAmount) {
            paybackSucceeded = true;
        } catch {
            paybackSucceeded = false;
        }
    }
}

contract Round2CoverDebtReserve {
    GuardedVaultCallback public vault;
    bool public coverDebtAttempted;
    bool public coverDebtSucceeded;

    constructor(GuardedVaultCallback _vault) {
        vault = _vault;
    }

    receive() external payable {
        coverDebtAttempted = true;
        try vault.coverDebt() {
            coverDebtSucceeded = true;
        } catch {
            coverDebtSucceeded = false;
        }
    }
}

contract GuardedVaultCallbackPaymentReconciliationTest is Test {
    address deployer = makeAddr("deployer");
    address proxy = makeAddr("callbackProxy");
    address asset = makeAddr("asset");
    address reserve = makeAddr("reserve");
    uint256 constant SL = 1800e8;
    uint256 constant TP = 3200e8;

    GuardedVaultCallback vault;

    function setUp() public {
        vm.deal(deployer, 100 ether);
        vm.prank(deployer);
        vault = new GuardedVaultCallback{value: 1 ether}(proxy);
        vm.prank(deployer);
        vault.armGuardrail(SL, TP);
        vm.prank(deployer);
        vault.setSafeReserve(reserve);
    }

    function _call(uint8 action, uint256 price, uint256 seq) internal {
        vm.prank(proxy);
        vault.executeGuardrail(deployer, action, asset, price, seq);
    }

    function _deployDebtVault(uint256 debtWei)
        internal
        returns (GuardedVaultCallback debtVault, Round2DebtProxy debtProxy)
    {
        debtProxy = new Round2DebtProxy();
        debtProxy.setDebt(debtWei);
        vm.prank(deployer);
        debtVault = new GuardedVaultCallback{value: 1 ether}(address(debtProxy));
        vm.prank(deployer);
        debtVault.armGuardrail(SL, TP);
        vm.prank(deployer);
        debtVault.setSafeReserve(reserve);
    }

    function _callbackFeesWei(address target) internal view returns (bool ok, uint256 amount) {
        bytes memory out;
        (ok, out) = target.staticcall(abi.encodeWithSignature("callbackFeesWei()"));
        if (ok) amount = abi.decode(out, (uint256));
    }

    function test_stopLossAfterProxyPayMovesExactRemainingEquity() public {
        vm.prank(proxy);
        vault.pay(0.2 ether);
        uint256 reserveBefore = reserve.balance;
        _call(1, 1700e8, 1);
        assertEq(reserve.balance, reserveBefore + 0.8 ether);
        assertEq(vault.recordAt(0).amountMoved, 0.8 ether);
        assertEq(vault.equityWei(), 0);
        assertEq(address(vault).balance, 0);
        assertLe(vault.equityWei(), address(vault).balance);
        (bool feeOk, uint256 fees) = _callbackFeesWei(address(vault));
        assertTrue(feeOk, "callbackFeesWei getter missing");
        assertEq(fees, 0.2 ether);
    }

    function test_takeProfitAfterProxyPayMovesHalfOfRemainingEquity() public {
        vm.prank(proxy);
        vault.pay(0.2 ether);
        uint256 reserveBefore = reserve.balance;
        _call(2, 3300e8, 1);
        assertEq(reserve.balance, reserveBefore + 0.4 ether);
        assertEq(vault.recordAt(0).amountMoved, 0.4 ether);
        assertEq(vault.equityWei(), 0.4 ether);
        assertEq(address(vault).balance, 0.4 ether);
        assertEq(vault.exposureBps(), 5_000);
        assertLe(vault.equityWei(), address(vault).balance);
    }

    function test_stopLossAfterCoverDebtMovesExactRemainingEquity() public {
        (GuardedVaultCallback debtVault, Round2DebtProxy debtProxy) = _deployDebtVault(0.2 ether);
        debtVault.coverDebt();
        assertEq(address(debtProxy).balance, 0.2 ether);
        uint256 reserveBefore = reserve.balance;
        debtProxy.execute(debtVault, deployer, 1, asset, 1700e8, 1);
        assertEq(reserve.balance, reserveBefore + 0.8 ether);
        assertEq(debtVault.recordAt(0).amountMoved, 0.8 ether);
        assertEq(debtVault.equityWei(), 0);
        assertEq(address(debtVault).balance, 0);
        assertLe(debtVault.equityWei(), address(debtVault).balance);
    }

    function test_takeProfitAfterCoverDebtMovesHalfOfRemainingEquity() public {
        (GuardedVaultCallback debtVault, Round2DebtProxy debtProxy) = _deployDebtVault(0.2 ether);
        debtVault.coverDebt();
        assertEq(address(debtProxy).balance, 0.2 ether);
        uint256 reserveBefore = reserve.balance;
        debtProxy.execute(debtVault, deployer, 2, asset, 3300e8, 1);
        assertEq(reserve.balance, reserveBefore + 0.4 ether);
        assertEq(debtVault.recordAt(0).amountMoved, 0.4 ether);
        assertEq(debtVault.equityWei(), 0.4 ether);
        assertEq(address(debtVault).balance, 0.4 ether);
        assertEq(debtVault.exposureBps(), 5_000);
        assertLe(debtVault.equityWei(), address(debtVault).balance);
    }

    function test_oddWeiTakeProfitRoundsTowardProtection() public {
        vm.prank(deployer);
        GuardedVaultCallback oddVault = new GuardedVaultCallback{value: 101}(proxy);
        vm.prank(deployer);
        oddVault.armGuardrail(SL, TP);
        vm.prank(deployer);
        oddVault.setSafeReserve(reserve);
        uint256 reserveBefore = reserve.balance;
        vm.prank(proxy);
        oddVault.executeGuardrail(deployer, 2, asset, 3300e8, 1);
        assertEq(oddVault.recordAt(0).amountMoved, 51);
        assertEq(oddVault.equityWei(), 50);
        assertEq(oddVault.protectedWei(), 51);
        assertEq(reserve.balance, reserveBefore + 51);
        assertEq(address(oddVault).balance, 50);
    }

    function test_revertingReserveRollsBackEveryExecutionMutation() public {
        Round2RevertingReserve badReserve = new Round2RevertingReserve();
        vm.prank(deployer);
        vault.setSafeReserve(address(badReserve));
        uint256 equityBefore = vault.equityWei();
        uint256 protectedBefore = vault.protectedWei();
        uint256 exposureBefore = vault.exposureBps();
        uint256 recordsBefore = vault.recordCount();
        uint256 seqBefore = vault.lastSeq(asset);
        vm.prank(proxy);
        vm.expectRevert(GuardedVaultCallback.TransferFailed.selector);
        vault.executeGuardrail(deployer, 2, asset, 3300e8, 1);
        assertEq(vault.equityWei(), equityBefore);
        assertEq(vault.protectedWei(), protectedBefore);
        assertEq(vault.exposureBps(), exposureBefore);
        assertEq(vault.recordCount(), recordsBefore);
        assertEq(vault.lastSeq(asset), seqBefore);
        assertEq(address(vault).balance, 1 ether);
    }

    function test_reentrantCoverDebtDuringReserveCallbackIsBlocked() public {
        (GuardedVaultCallback debtVault, Round2DebtProxy debtProxy) = _deployDebtVault(0.2 ether);
        Round2CoverDebtReserve reentrantReserve = new Round2CoverDebtReserve(debtVault);
        vm.prank(deployer);
        debtVault.setSafeReserve(address(reentrantReserve));
        debtProxy.execute(debtVault, deployer, 2, asset, 3300e8, 1);
        assertTrue(reentrantReserve.coverDebtAttempted());
        assertFalse(reentrantReserve.coverDebtSucceeded(), "reentrant coverDebt bypassed the vault lock");
        assertEq(address(debtProxy).balance, 0, "debt was paid during the reserve callback");
        assertEq(address(debtVault).balance, 0.5 ether);
        assertEq(debtVault.equityWei(), 0.5 ether);
        assertLe(debtVault.equityWei(), address(debtVault).balance);
    }

    function test_reentrantProxyPayDuringReserveCallbackIsBlocked() public {
        Round2DebtProxy reentrantProxy = new Round2DebtProxy();
        vm.prank(deployer);
        GuardedVaultCallback reentryVault = new GuardedVaultCallback{value: 1 ether}(address(reentrantProxy));
        vm.prank(deployer);
        reentryVault.armGuardrail(SL, TP);
        vm.prank(deployer);
        reentryVault.setSafeReserve(address(reentrantProxy));
        reentrantProxy.armPayback(reentryVault, 0.1 ether);
        reentrantProxy.execute(reentryVault, deployer, 2, asset, 3300e8, 1);
        assertTrue(reentrantProxy.paybackAttempted());
        assertFalse(reentrantProxy.paybackSucceeded(), "reentrant pay bypassed the vault lock");
        assertEq(address(reentrantProxy).balance, 0.5 ether);
        assertEq(address(reentryVault).balance, 0.5 ether);
        assertEq(reentryVault.equityWei(), 0.5 ether);
        assertLe(reentryVault.equityWei(), address(reentryVault).balance);
    }

    function test_untrackedRawEthStaysOutsideEquityUntilOwnerSyncs() public {
        vm.deal(address(vault), 1.3 ether);
        assertEq(vault.equityWei(), 1 ether);
        assertLe(vault.equityWei(), address(vault).balance);
        vm.prank(deployer);
        (bool ok, bytes memory out) = address(vault).call(abi.encodeWithSignature("syncEquity()"));
        assertTrue(ok, "owner equity reconciliation helper missing");
        uint256 credited = out.length == 32 ? abi.decode(out, (uint256)) : 0;
        assertEq(credited, 0.3 ether);
        assertEq(vault.equityWei(), 1.3 ether);
        assertEq(vault.exposureBps(), 10_000);
        assertLe(vault.equityWei(), address(vault).balance);
    }
}
