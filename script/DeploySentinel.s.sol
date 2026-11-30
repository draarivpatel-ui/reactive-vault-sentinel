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
///           FUND_WEI               positive native funding sent with deploys;
///                                  deployReactive requires at least 0.2 lREACT
contract DeploySentinel is Script {
    // Live-verified 2026-11-23 against docs.reactive.network/origins-and-destinations
    uint256 public constant BASE_SEPOLIA_CHAIN_ID = 84532;
    uint256 public constant UNICHAIN_SEPOLIA_CHAIN_ID = 1301;
    uint256 public constant LASNA_CHAIN_ID = 5_318_007;
    uint256 public constant LASNA_SENTINEL_MIN_FUND_WEI = 200_000_000_000_000_000;
    address public constant BASE_SEPOLIA_CALLBACK_PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;
    address public constant UNICHAIN_SEPOLIA_CALLBACK_PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
    address public constant LEGACY_SYSTEM_CONTRACT = 0x0000000000000000000000000000000000fffFfF;

    error UnknownDestinationChain(uint256 chainId);
    error DestinationChainMismatch(uint256 configuredChainId, uint256 actualChainId);
    error OriginChainMismatch(uint256 configuredChainId, uint256 actualChainId);
    error ReactiveChainMismatch(uint256 configuredChainId, uint256 actualChainId);
    error NonPositiveFundWei();
    error InsufficientSentinelFunding(uint256 fundWei, uint256 minimumWei);
    error LegacySystemContractMissingCode(address systemContract);
    error SentinelSubscriptionInactive(address sentinel);
    error CallbackProxyMissingCode(address proxy);
    error VaultFundingCheckFailed(uint256 expectedWei, uint256 balanceWei, uint256 equityWei);
    error SentinelFundingCheckFailed(uint256 expectedWei, uint256 balanceWei);

    /// @notice Resolve the callback proxy from the destination chain unless an
    ///         explicit non-zero override was supplied. Unknown chains fail
    ///         closed instead of silently binding Base Sepolia's proxy.
    function callbackProxyForChain(uint256 chainId, address explicitProxy) public pure returns (address) {
        if (explicitProxy != address(0)) return explicitProxy;
        if (chainId == BASE_SEPOLIA_CHAIN_ID) return BASE_SEPOLIA_CALLBACK_PROXY;
        if (chainId == UNICHAIN_SEPOLIA_CHAIN_ID) return UNICHAIN_SEPOLIA_CALLBACK_PROXY;
        revert UnknownDestinationChain(chainId);
    }

    function configuredDestinationChainId() internal view returns (uint256) {
        return vm.envOr("DESTINATION_CHAIN_ID", BASE_SEPOLIA_CHAIN_ID);
    }

    function configuredOriginChainId() internal view returns (uint256) {
        return vm.envOr("ORIGIN_CHAIN_ID", configuredDestinationChainId());
    }

    function requiredPositiveFundWei() internal view returns (uint256 fundWei) {
        fundWei = vm.envOr("FUND_WEI", uint256(0));
        if (fundWei == 0) revert NonPositiveFundWei();
    }

    function assertLasnaEnvironment() public view {
        if (block.chainid != LASNA_CHAIN_ID) {
            revert ReactiveChainMismatch(LASNA_CHAIN_ID, block.chainid);
        }
        if (LEGACY_SYSTEM_CONTRACT.code.length == 0) {
            revert LegacySystemContractMissingCode(LEGACY_SYSTEM_CONTRACT);
        }
    }

    function assertSentinelReady(ReactiveVaultSentinel sentinel) public view {
        if (!sentinel.subscriptionActive()) {
            revert SentinelSubscriptionInactive(address(sentinel));
        }
    }

    function deployOrigin() external {
        uint256 originChainId = configuredOriginChainId();
        if (block.chainid != originChainId) {
            revert OriginChainMismatch(originChainId, block.chainid);
        }
        uint256 pk = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(pk);
        OriginPriceFeed feed = new OriginPriceFeed();
        vm.stopBroadcast();
        console2.log("OriginPriceFeed:", address(feed));
    }

    function deployDestination() external {
        uint256 destinationChainId = configuredDestinationChainId();
        if (block.chainid != destinationChainId) {
            revert DestinationChainMismatch(destinationChainId, block.chainid);
        }
        address explicitProxy = vm.envOr("CALLBACK_PROXY", address(0));
        address proxy = callbackProxyForChain(block.chainid, explicitProxy);
        if (proxy.code.length == 0) revert CallbackProxyMissingCode(proxy);
        uint256 fundWei = requiredPositiveFundWei();
        uint256 pk = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(pk);
        GuardedVaultCallback vault = new GuardedVaultCallback{value: fundWei}(proxy);
        vm.stopBroadcast();
        if (address(vault).balance < fundWei || vault.equityWei() < fundWei) {
            revert VaultFundingCheckFailed(fundWei, address(vault).balance, vault.equityWei());
        }
        console2.log("GuardedVaultCallback:", address(vault));
        console2.log("Callback proxy:", proxy);
        console2.log("Destination chain:", destinationChainId);
        console2.log("Vault funding wei:", fundWei);
    }

    function deployReactive() external {
        assertLasnaEnvironment();
        uint256 fundWei = requiredPositiveFundWei();
        if (fundWei < LASNA_SENTINEL_MIN_FUND_WEI) {
            revert InsufficientSentinelFunding(fundWei, LASNA_SENTINEL_MIN_FUND_WEI);
        }
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        uint256 destinationChainId = configuredDestinationChainId();
        uint256 originChainId = configuredOriginChainId();
        address originFeed = vm.envAddress("ORIGIN_FEED");
        address vaultCallback = vm.envAddress("VAULT_CALLBACK");
        address watchedAsset = vm.envOr("WATCHED_ASSET", address(0));
        uint256 stopLossE8 = vm.envUint("STOP_LOSS_E8");
        uint256 takeProfitE8 = vm.envUint("TAKE_PROFIT_E8");
        uint256 cooldownSec = vm.envOr("COOLDOWN_SEC", uint256(60));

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
        assertSentinelReady(sentinel);
        if (address(sentinel).balance < fundWei) {
            revert SentinelFundingCheckFailed(fundWei, address(sentinel).balance);
        }
        console2.log("ReactiveVaultSentinel:", address(sentinel));
        console2.log("Subscribed origin chain:", originChainId);
        console2.log("Callback destination chain:", destinationChainId);
        console2.log("Sentinel funding wei:", fundWei);
    }

    /// @notice Convenience: after the reactive deploy, arm the vault-side
    ///         guardrails on the destination chain. Run with destination RPC.
    function armDestination() external {
        uint256 destinationChainId = configuredDestinationChainId();
        if (block.chainid != destinationChainId) {
            revert DestinationChainMismatch(destinationChainId, block.chainid);
        }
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
        uint256 originChainId = configuredOriginChainId();
        if (block.chainid != originChainId) {
            revert OriginChainMismatch(originChainId, block.chainid);
        }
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
