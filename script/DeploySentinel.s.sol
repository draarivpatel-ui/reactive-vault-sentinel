// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {OriginPriceFeed} from "../src/OriginPriceFeed.sol";
import {ReactiveVaultSentinel} from "../src/ReactiveVaultSentinel.sol";
import {GuardedVaultCallback} from "../src/GuardedVaultCallback.sol";

/// @title DeploySentinel
/// @notice One-purpose-per-run deploy scripts for the three contract roles.
///         Run each against its own chain with --rpc-url, for example:
///
///   forge script script/DeploySentinel.s.sol:DeploySentinel \
///       --sig "deployOrigin()" --rpc-url base_sepolia --broadcast
///
///   forge script script/DeploySentinel.s.sol:DeploySentinel \
///       --sig "deployDestination()" --rpc-url base_sepolia --broadcast
///
///   forge script script/DeploySentinel.s.sol:DeploySentinel \
///       --sig "deployReactive()" --rpc-url lasna --broadcast
///
///         Environment variables consumed (see .env.example):
///           PRIVATE_KEY            deployer key (testnet only, never mainnet)
///           WATCHED_ASSET          asset address the feed prices
///           STOP_LOSS_E8           stop-loss trigger price x 1e8
///           TAKE_PROFIT_E8         take-profit trigger price x 1e8
///           COOLDOWN_SEC           minimum seconds between callbacks
///           ORIGIN_FEED            deployed OriginPriceFeed (reactive step)
///           VAULT_CALLBACK         deployed GuardedVaultCallback (reactive step)
///           DESTINATION_CHAIN_ID   84532 (Base Sepolia) or 1301 (Unichain Sepolia)
///           CALLBACK_PROXY         callback proxy on the destination chain
///           FUND_WEI               optional native funding sent with deploys
contract DeploySentinel is Script {
    // Live-verified 2026-11-23 against docs.reactive.network/origins-and-destinations
    uint256 public constant BASE_SEPOLIA_CHAIN_ID = 84532;
    uint256 public constant UNICHAIN_SEPOLIA_CHAIN_ID = 1301;
    uint256 public constant LASNA_CHAIN_ID = 5_318_007;
    address public constant BASE_SEPOLIA_CALLBACK_PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;
    address public constant UNICHAIN_SEPOLIA_CALLBACK_PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;

    error UnknownDestinationChain(uint256 chainId);
    error DestinationChainMismatch(uint256 configuredChainId, uint256 actualChainId);

    /// @notice Resolve the callback proxy from the destination chain unless an
    ///         explicit non-zero override was supplied. Unknown chains fail
    ///         closed instead of silently binding Base Sepolia's proxy.
    function callbackProxyForChain(uint256 chainId, address explicitProxy) public pure returns (address) {
        if (explicitProxy != address(0)) return explicitProxy;
        if (chainId == BASE_SEPOLIA_CHAIN_ID) return BASE_SEPOLIA_CALLBACK_PROXY;
        if (chainId == UNICHAIN_SEPOLIA_CHAIN_ID) return UNICHAIN_SEPOLIA_CALLBACK_PROXY;
        revert UnknownDestinationChain(chainId);
    }

    function deployOrigin() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(pk);
        OriginPriceFeed feed = new OriginPriceFeed();
        vm.stopBroadcast();
        console2.log("OriginPriceFeed:", address(feed));
    }

    function deployDestination() external {
        uint256 destinationChainId = vm.envOr("DESTINATION_CHAIN_ID", BASE_SEPOLIA_CHAIN_ID);
        if (block.chainid != destinationChainId) {
            revert DestinationChainMismatch(destinationChainId, block.chainid);
        }
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address explicitProxy = vm.envOr("CALLBACK_PROXY", address(0));
        address proxy = callbackProxyForChain(block.chainid, explicitProxy);
        uint256 fundWei = vm.envOr("FUND_WEI", uint256(0));
        vm.startBroadcast(pk);
        GuardedVaultCallback vault = new GuardedVaultCallback{value: fundWei}(proxy);
        vm.stopBroadcast();
        console2.log("GuardedVaultCallback:", address(vault));
        console2.log("Callback proxy:", proxy);
        console2.log("Destination chain:", destinationChainId);
    }

    function deployReactive() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        uint256 destinationChainId = vm.envOr("DESTINATION_CHAIN_ID", BASE_SEPOLIA_CHAIN_ID);
        uint256 originChainId = vm.envOr("ORIGIN_CHAIN_ID", destinationChainId);
        address originFeed = vm.envAddress("ORIGIN_FEED");
        address vaultCallback = vm.envAddress("VAULT_CALLBACK");
        address watchedAsset = vm.envOr("WATCHED_ASSET", address(0));
        uint256 stopLossE8 = vm.envUint("STOP_LOSS_E8");
        uint256 takeProfitE8 = vm.envUint("TAKE_PROFIT_E8");
        uint256 cooldownSec = vm.envOr("COOLDOWN_SEC", uint256(60));
        uint256 fundWei = vm.envOr("FUND_WEI", uint256(0));

        vm.startBroadcast(pk);
        ReactiveVaultSentinel sentinel = new ReactiveVaultSentinel{value: fundWei}(
            deployer,
            originChainId,
            destinationChainId,
            originFeed,
            vaultCallback,
            watchedAsset,
            stopLossE8,
            takeProfitE8,
            cooldownSec
        );
        vm.stopBroadcast();
        console2.log("ReactiveVaultSentinel:", address(sentinel));
        console2.log("Subscribed origin chain:", originChainId);
        console2.log("Callback destination chain:", destinationChainId);
    }

    /// @notice Convenience: after the reactive deploy, arm the vault-side
    ///         guardrails on the destination chain. Run with destination RPC.
    function armDestination() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address vaultAddr = vm.envAddress("VAULT_CALLBACK");
        uint256 stopLossE8 = vm.envUint("STOP_LOSS_E8");
        uint256 takeProfitE8 = vm.envUint("TAKE_PROFIT_E8");
        vm.startBroadcast(pk);
        GuardedVaultCallback(payable(vaultAddr)).armGuardrail(stopLossE8, takeProfitE8);
        vm.stopBroadcast();
        console2.log("Guardrails armed on:", vaultAddr);
    }

    /// @notice Convenience: fire a test price tick on the origin feed.
    ///         Run with origin RPC, ORIGIN_FEED and TICK_PRICE_E8 set.
    function publishTick() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address feedAddr = vm.envAddress("ORIGIN_FEED");
        address asset = vm.envAddress("WATCHED_ASSET");
        uint256 priceE8 = vm.envUint("TICK_PRICE_E8");
        vm.startBroadcast(pk);
        uint256 seq = OriginPriceFeed(feedAddr).publishPrice(asset, priceE8);
        vm.stopBroadcast();
        console2.log("Published tick seq:", seq);
    }
}
