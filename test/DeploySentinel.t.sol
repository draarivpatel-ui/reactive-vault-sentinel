// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {DeploySentinel} from "../script/DeploySentinel.s.sol";
import {ReactiveVaultSentinel} from "../src/ReactiveVaultSentinel.sol";
import {MockSystemContract} from "./helpers/MockSystemContract.sol";

contract DeploySentinelTest is Test {
    DeploySentinel deployScript;

    function setUp() public {
        deployScript = new DeploySentinel();
    }

    function _resolveProxy(uint256 chainId, address explicitProxy)
        internal
        view
        returns (bool ok, address proxy)
    {
        bytes memory out;
        (ok, out) = address(deployScript).staticcall(
            abi.encodeWithSignature("callbackProxyForChain(uint256,address)", chainId, explicitProxy)
        );
        if (ok) proxy = abi.decode(out, (address));
    }

    function test_baseSepoliaChainSelectsBaseProxy() public view {
        (bool ok, address proxy) = _resolveProxy(84532, address(0));
        assertTrue(ok, "callbackProxyForChain missing or reverted");
        assertEq(proxy, 0x476F44b11F5C942c58f4c8E3d0300E5710743585);
    }

    function test_unichainSepoliaChainSelectsUnichainProxy() public view {
        (bool ok, address proxy) = _resolveProxy(1301, address(0));
        assertTrue(ok, "callbackProxyForChain missing or reverted");
        assertEq(proxy, 0x775c9B990ADe401060B78D0e98684eEf8d2466C1);
    }

    function test_unknownChainWithoutOverrideIsRejected() public view {
        (bool ok,) = _resolveProxy(999999, address(0));
        assertFalse(ok, "unknown chain silently resolved");
    }

    function test_unknownChainAcceptsExplicitOverride() public {
        address explicitProxy = makeAddr("explicitProxy");
        (bool ok, address proxy) = _resolveProxy(999999, explicitProxy);
        assertTrue(ok, "explicit override rejected");
        assertEq(proxy, explicitProxy);
    }

    function _revertSelector(bytes memory data) internal pure returns (bytes4 selector) {
        if (data.length >= 4) {
            assembly {
                selector := mload(add(data, 32))
            }
        }
    }

    function test_deployDestinationRejectsConfiguredChainMismatchBeforeBroadcast() public {
        vm.chainId(1301);
        vm.setEnv("PRIVATE_KEY", "1");
        vm.setEnv("DESTINATION_CHAIN_ID", "84532");
        vm.setEnv("FUND_WEI", "0");
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("deployDestination()"));
        assertFalse(ok, "stale destination chain config was not rejected");
        assertEq(
            _revertSelector(data),
            bytes4(keccak256("DestinationChainMismatch(uint256,uint256)")),
            "mismatch must revert with the loud chain binding error"
        );
    }

    function test_deployOriginRejectsConfiguredChainMismatchBeforeBroadcast() public {
        vm.chainId(1301);
        vm.setEnv("DESTINATION_CHAIN_ID", "84532");
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("deployOrigin()"));
        assertFalse(ok, "wrong origin RPC was not rejected");
        assertEq(_revertSelector(data), bytes4(keccak256("OriginChainMismatch(uint256,uint256)")));
    }

    function test_deployReactiveRejectsNonLasnaChainBeforeBroadcast() public {
        vm.chainId(84532);
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("deployReactive()"));
        assertFalse(ok, "non-Lasna reactive RPC was not rejected");
        assertEq(_revertSelector(data), bytes4(keccak256("ReactiveChainMismatch(uint256,uint256)")));
    }

    function test_armDestinationRejectsConfiguredChainMismatchBeforeBroadcast() public {
        vm.chainId(1301);
        vm.setEnv("DESTINATION_CHAIN_ID", "84532");
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("armDestination()"));
        assertFalse(ok, "wrong arming RPC was not rejected");
        assertEq(_revertSelector(data), bytes4(keccak256("DestinationChainMismatch(uint256,uint256)")));
    }

    function test_publishTickRejectsConfiguredChainMismatchBeforeBroadcast() public {
        vm.chainId(1301);
        vm.setEnv("DESTINATION_CHAIN_ID", "84532");
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("publishTick()"));
        assertFalse(ok, "wrong tick RPC was not rejected");
        assertEq(_revertSelector(data), bytes4(keccak256("OriginChainMismatch(uint256,uint256)")));
    }

    function test_deployReactiveRejectsMissingLegacySystemContractCode() public {
        vm.chainId(5318007);
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("deployReactive()"));
        assertFalse(ok, "missing legacy system contract silently entered ReactVM mode");
        assertEq(_revertSelector(data), bytes4(keccak256("LegacySystemContractMissingCode(address)")));
    }

    function test_deployDestinationRejectsMissingCallbackProxyCodeBeforeFunding() public {
        vm.chainId(84532);
        vm.setEnv("DESTINATION_CHAIN_ID", "84532");
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("deployDestination()"));
        assertFalse(ok, "missing destination proxy code was not rejected");
        assertEq(_revertSelector(data), bytes4(keccak256("CallbackProxyMissingCode(address)")));
    }

    function test_deployDestinationRejectsZeroFundWei() public {
        vm.chainId(84532);
        vm.setEnv("DESTINATION_CHAIN_ID", "84532");
        vm.setEnv("FUND_WEI", "0");
        vm.etch(0x476F44b11F5C942c58f4c8E3d0300E5710743585, hex"00");
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("deployDestination()"));
        assertFalse(ok, "zero FUND_WEI was not rejected");
        assertEq(_revertSelector(data), bytes4(keccak256("NonPositiveFundWei()")));
    }

    function test_deployDestinationAcceptsPositiveFundAndPassesPostdeployFundingCheck() public {
        vm.chainId(84532);
        vm.setEnv("PRIVATE_KEY", "1");
        vm.setEnv("DESTINATION_CHAIN_ID", "84532");
        vm.setEnv("FUND_WEI", "1000000000000000");
        vm.etch(0x476F44b11F5C942c58f4c8E3d0300E5710743585, hex"00");
        vm.deal(vm.addr(1), 1 ether);
        (bool ok,) = address(deployScript).call(abi.encodeWithSignature("deployDestination()"));
        assertTrue(ok, "positive funded destination deploy should pass its postdeploy checks");
    }

    function test_deployReactiveRejectsBelowMinimumSentinelFunding() public {
        vm.chainId(5318007);
        vm.etch(0x0000000000000000000000000000000000fffFfF, hex"00");
        vm.setEnv("FUND_WEI", "1000000000000000");
        (bool ok, bytes memory data) = address(deployScript).call(abi.encodeWithSignature("deployReactive()"));
        assertFalse(ok, "0.001 lREACT sentinel funding was not rejected");
        assertEq(_revertSelector(data), bytes4(keccak256("InsufficientSentinelFunding(uint256,uint256)")));
    }

    function test_deployReactiveAcceptsPointTwoLreactAndPassesSubscriptionCheck() public {
        address service = 0x0000000000000000000000000000000000fffFfF;
        MockSystemContract impl = new MockSystemContract();
        vm.chainId(5318007);
        vm.etch(service, address(impl).code);
        vm.setEnv("PRIVATE_KEY", "1");
        vm.setEnv("DESTINATION_CHAIN_ID", "84532");
        vm.setEnv("ORIGIN_CHAIN_ID", "84532");
        vm.setEnv("ORIGIN_FEED", vm.toString(makeAddr("origin-feed")));
        vm.setEnv("VAULT_CALLBACK", vm.toString(makeAddr("vault-callback")));
        vm.setEnv("WATCHED_ASSET", vm.toString(makeAddr("watched-asset")));
        vm.setEnv("STOP_LOSS_E8", "180000000000");
        vm.setEnv("TAKE_PROFIT_E8", "320000000000");
        vm.setEnv("COOLDOWN_SEC", "60");
        vm.setEnv("FUND_WEI", "200000000000000000");
        vm.deal(vm.addr(1), 1 ether);
        (bool ok,) = address(deployScript).call(abi.encodeWithSignature("deployReactive()"));
        assertTrue(ok, "0.2 lREACT Lasna deploy should pass subscription and funding checks");
    }

    function test_assertSentinelReadyRejectsInactiveReactVmCopy() public {
        ReactiveVaultSentinel inactive = new ReactiveVaultSentinel(
            makeAddr("owner"),
            84532,
            84532,
            makeAddr("feed"),
            makeAddr("vault"),
            makeAddr("asset"),
            1800e8,
            3200e8,
            60
        );
        assertFalse(inactive.subscriptionActive(), "test fixture did not produce a ReactVM copy");
        (bool ok, bytes memory data) = address(deployScript).call(
            abi.encodeWithSignature("assertSentinelReady(address)", address(inactive))
        );
        assertFalse(ok, "inactive subscription was accepted");
        assertEq(_revertSelector(data), bytes4(keccak256("SentinelSubscriptionInactive(address)")));
    }
}
