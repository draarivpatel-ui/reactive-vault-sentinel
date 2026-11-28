// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {DeploySentinel} from "../script/DeploySentinel.s.sol";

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
}
