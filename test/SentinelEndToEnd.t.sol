// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {OriginPriceFeed} from "../src/OriginPriceFeed.sol";
import {ReactiveVaultSentinel} from "../src/ReactiveVaultSentinel.sol";
import {GuardedVaultCallback} from "../src/GuardedVaultCallback.sol";

/// @notice Full simulated cross-chain loop in one EVM: origin feed emits
///         PriceUpdated -> the captured log is replayed into react() exactly
///         as Reactive Network would -> the emitted Callback payload is
///         decoded and delivered to the vault via the callback proxy, exactly
///         as the destination chain would receive it.
contract SentinelEndToEndTest is Test {
    bytes32 constant CALLBACK_SIG = keccak256("Callback(uint256,address,uint64,bytes)");
    bytes32 constant PRICE_UPDATED_SIG = keccak256("PriceUpdated(address,uint256,uint256,uint256)");

    address deployer = makeAddr("deployer");
    address proxy = makeAddr("callbackProxy");
    address asset = makeAddr("asset");
    uint256 constant CHAIN = 84532;
    uint256 constant SL = 1800e8;
    uint256 constant TP = 3200e8;
    uint256 constant CD = 60;

    OriginPriceFeed feed;
    ReactiveVaultSentinel sentinel;
    GuardedVaultCallback vault;

    function setUp() public {
        vm.deal(deployer, 100 ether);
        vm.startPrank(deployer);
        feed = new OriginPriceFeed();
        vault = new GuardedVaultCallback{value: 2 ether}(proxy);
        vault.armGuardrail(SL, TP);
        sentinel = new ReactiveVaultSentinel(deployer, CHAIN, CHAIN, address(feed), address(vault), asset, SL, TP, CD);
        vm.stopPrank();
    }

    /// @dev Publish a tick on the feed, turn the real emitted log into a
    ///      LogRecord (the shape Reactive Network hands to react()), run
    ///      react(), and deliver any emitted Callback to the vault through
    ///      the proxy. Returns true if a vault execution happened.
    function _drive(uint256 priceE8) internal returns (bool executed) {
        uint256 recsBefore = vault.recordCount();
        vm.recordLogs();
        vm.prank(deployer);
        feed.publishPrice(asset, priceE8);
        Vm.Log[] memory emitted = vm.getRecordedLogs();
        IReactive.LogRecord memory rec;
        for (uint256 i = 0; i < emitted.length; i++) {
            if (emitted[i].topics[0] != PRICE_UPDATED_SIG) continue;
            rec = IReactive.LogRecord({
                chain_id: CHAIN,
                _contract: emitted[i].emitter,
                topic_0: uint256(emitted[i].topics[0]),
                topic_1: uint256(emitted[i].topics[1]),
                topic_2: 0,
                topic_3: 0,
                data: emitted[i].data,
                block_number: block.number,
                op_code: 0,
                block_hash: 0,
                tx_hash: 0,
                log_index: 0
            });
        }
        vm.recordLogs();
        sentinel.react(rec);
        Vm.Log[] memory rlogs = vm.getRecordedLogs();
        for (uint256 i = 0; i < rlogs.length; i++) {
            if (rlogs[i].topics[0] != CALLBACK_SIG) continue;
            // chain_id, _contract and gas_limit are indexed topics; only the
            // payload bytes sit in log data.
            uint256 chainId = uint256(rlogs[i].topics[1]);
            address target = address(uint160(uint256(rlogs[i].topics[2])));
            uint64 gas = uint64(uint256(rlogs[i].topics[3]));
            bytes memory payload = abi.decode(rlogs[i].data, (bytes));
            assertEq(chainId, CHAIN);
            assertEq(target, address(vault));
            assertGt(gas, 0);
            bytes memory args = _slice4(payload);
            (address placeholder, uint8 action, address a, uint256 p, uint256 s) =
                abi.decode(args, (address, uint8, address, uint256, uint256));
            assertEq(placeholder, address(0)); // proxy overwrites this slot on delivery
            // Destination delivery: proxy calls the vault as msg.sender with
            // the sentinel deployer's RVM ID injected into argument one.
            vm.prank(proxy);
            (bool ok,) = address(vault).call(
                abi.encodeWithSelector(
                    GuardedVaultCallback.executeGuardrail.selector, deployer, action, a, p, s
                )
            );
            ok;
        }
        executed = vault.recordCount() > recsBefore;
    }

    function _slice4(bytes memory b) internal pure returns (bytes memory out) {
        out = new bytes(b.length - 4);
        for (uint256 i = 4; i < b.length; i++) out[i - 4] = b[i];
    }

    function test_e2eStopLossFlow() public {
        // Start above, drift down through the guardrail.
        _drive(2500e8);
        assertEq(vault.recordCount(), 0);
        bool hit = _drive(1700e8);
        assertTrue(hit);
        assertEq(vault.exposureBps(), 0);
        assertEq(vault.recordCount(), 1);
        GuardedVaultCallback.ExecRecord memory r = vault.recordAt(0);
        assertEq(r.action, 1);
        assertEq(r.priceE8, 1700e8);
        assertEq(r.seq, 2);
    }

    function test_e2eTakeProfitFlow() public {
        bool hit = _drive(3300e8);
        assertTrue(hit);
        assertEq(vault.exposureBps(), 5_000);
    }

    function test_e2eReplayTickSuppressedBySentinel() public {
        _drive(1700e8); // consumed seq 1
        // Replay the same seq as a fresh log - sentinel rejects before callback.
        vm.recordLogs();
        IReactive.LogRecord memory replay = IReactive.LogRecord({
            chain_id: CHAIN,
            _contract: address(feed),
            topic_0: uint256(PRICE_UPDATED_SIG),
            topic_1: uint256(uint160(asset)),
            topic_2: 0,
            topic_3: 0,
            data: abi.encode(uint256(1600e8), block.timestamp, uint256(1)),
            block_number: 1,
            op_code: 0,
            block_hash: 0,
            tx_hash: 0,
            log_index: 0
        });
        sentinel.react(replay);
        Vm.Log[] memory l = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i = 0; i < l.length; i++) if (l[i].topics[0] == CALLBACK_SIG) n++;
        assertEq(n, 0);
        assertEq(vault.recordCount(), 1);
    }

    function test_e2eCooldownBlocksSecondFire() public {
        _drive(1700e8);
        _drive(1600e8); // still in cooldown window
        assertEq(vault.recordCount(), 1);
        vm.warp(block.timestamp + CD + 1);
        _drive(1500e8);
        assertEq(vault.recordCount(), 2);
    }

    function test_e2eForgedCallbackRejected() public {
        _drive(1700e8);
        // Attacker calls the vault directly without the proxy.
        vm.expectRevert("Authorized sender only");
        vault.executeGuardrail(deployer, 1, asset, 100e8, 42);
        // Attacker goes through the proxy path but spoofs the RVM ID.
        vm.prank(proxy);
        vm.expectRevert("Authorized RVM ID only");
        vault.executeGuardrail(makeAddr("attacker"), 1, asset, 100e8, 42);
        assertEq(vault.recordCount(), 1);
    }

    function test_e2ePausedVaultRejectsAuthenticCallback() public {
        vm.prank(deployer);
        vault.pause();
        _drive(1700e8);
        // The sentinel fired a real callback; the paused vault refused it.
        assertEq(vault.recordCount(), 0);
        assertEq(vault.exposureBps(), 10_000);
    }

    function test_e2eDisarmedVaultRejectsAuthenticCallback() public {
        vm.prank(deployer);
        vault.disarmGuardrail();
        _drive(1700e8);
        assertEq(vault.recordCount(), 0);
    }

    function test_e2eStopLossThenTakeProfitAfterRecovery() public {
        _drive(1700e8); // stop-loss, exposure -> 0
        vm.warp(block.timestamp + CD + 1);
        _drive(3300e8); // take-profit fires on recovery
        assertEq(vault.recordCount(), 2);
        GuardedVaultCallback.ExecRecord memory r = vault.recordAt(1);
        assertEq(r.action, 2);
    }

    function test_e2eVaultReverifiesWrongAction() public {
        // Sentinel fires SL at 1700; if a payload claimed TP at the same price
        // the vault's own threshold check rejects it.
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(GuardedVaultCallback.PriceNotBreached.selector, 1700e8));
        vault.executeGuardrail(deployer, 2, asset, 1700e8, 1);
    }
}
