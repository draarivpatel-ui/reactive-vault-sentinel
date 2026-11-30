// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {ISystemContract} from "reactive-lib/interfaces/ISystemContract.sol";
import {AbstractReactive} from "reactive-lib/abstract-base/AbstractReactive.sol";

/// @title ReactiveVaultSentinel
/// @notice Autonomous cross-chain guard for GuardedVaultCallback, built on the
///         Reactive Network pattern (reactive-lib AbstractReactive).
///
///         One instance of this contract exists in two places:
///           - the Reactive Network (Lasna) copy subscribes to the origin feed
///             and holds owner-facing controls (rnOnly),
///           - the ReactVM copy executes react() on every matching event
///             (vmOnly) and fires the on-chain Callback event.
///
///         Guardrails are baked in at construction, so both copies agree on the
///         rules from block zero. That is the point of the design: the sentinel
///         you deploy is the sentinel that guards the vault, and nobody can
///         quietly edit its risk rules afterward. To change thresholds, deploy
///         a fresh sentinel (the destination vault independently re-verifies
///         every payload against its own owner-editable armed thresholds).
///
///         No bots, no cron, no keepers: once subscribed, the network itself
///         delivers every origin log to react() and delivers the emitted
///         Callback to the destination chain callback proxy.
contract ReactiveVaultSentinel is IReactive, AbstractReactive {
    /// @notice topic_0 of OriginPriceFeed.PriceUpdated.
    uint256 public constant PRICE_UPDATED_TOPIC_0 =
        uint256(keccak256("PriceUpdated(address,uint256,uint256,uint256)"));

    /// @notice Gas limit requested for the destination callback transaction.
    uint64 public constant CALLBACK_GAS_LIMIT = 700_000;

    /// @notice Action kinds shared byte-for-byte with GuardedVaultCallback.
    uint8 public constant ACTION_STOP_LOSS = 1;
    uint8 public constant ACTION_TAKE_PROFIT = 2;

    /// @notice Fired inside ReactVM every time a callback payload is emitted.
    event GuardrailFired(
        address indexed asset, uint8 indexed action, uint256 priceE8, uint256 seq, uint64 gasLimit
    );
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error ZeroAddress();
    error ZeroChainId();
    error BadThresholds();

    address public owner;

    uint256 public originChainId;
    uint256 public destinationChainId;
    address public originFeed;
    address public vaultCallback;
    address public watchedAsset;

    uint256 public stopLossE8;
    uint256 public takeProfitE8;
    uint256 public cooldownSec;

    /// @notice ReactVM-side replay and cooldown state (per deployment copy).
    ///         Sequence space is per asset on the origin feed, so replay
    ///         tracking keys on the emitting asset: a wildcard sentinel
    ///         watching several assets must not let one asset's seq shadow
    ///         another's.
    mapping(address => uint256) public lastSeq;
    mapping(address => uint256) public lastFiredAt;
    mapping(address => uint256) public lastStopLossAt;

    /// @notice RN-side bookkeeping for the current rule set.
    bool public subscriptionActive;

    /// @notice Narrow the network subscription to the watched asset when one
    ///         is configured. Zero remains wildcard mode. This pushes the same
    ///         filter into the Reactive subscription itself instead of paying
    ///         delivery and ReactVM cost for every unrelated asset first.
    function assetTopic() public view returns (uint256) {
        return watchedAsset == address(0) ? REACTIVE_IGNORE : uint256(uint160(watchedAsset));
    }

    constructor(
        address _owner,
        uint256 _originChainId,
        uint256 _destinationChainId,
        address _originFeed,
        address _vaultCallback,
        address _watchedAsset,
        uint256 _stopLossE8,
        uint256 _takeProfitE8,
        uint256 _cooldownSec
    ) payable {
        if (_owner == address(0) || _originFeed == address(0) || _vaultCallback == address(0)) {
            revert ZeroAddress();
        }
        if (_originChainId == 0 || _destinationChainId == 0) revert ZeroChainId();
        if (_stopLossE8 == 0 && _takeProfitE8 == 0) revert BadThresholds();
        if (_stopLossE8 != 0 && _takeProfitE8 != 0 && _stopLossE8 >= _takeProfitE8) revert BadThresholds();

        owner = _owner;
        originChainId = _originChainId;
        destinationChainId = _destinationChainId;
        originFeed = _originFeed;
        vaultCallback = _vaultCallback;
        watchedAsset = _watchedAsset;
        stopLossE8 = _stopLossE8;
        takeProfitE8 = _takeProfitE8;
        cooldownSec = _cooldownSec;

        if (!vm) {
            service.subscribe(
                _originChainId,
                _originFeed,
                PRICE_UPDATED_TOPIC_0,
                assetTopic(),
                REACTIVE_IGNORE,
                REACTIVE_IGNORE
            );
            subscriptionActive = true;
        }
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice ReactVM entry point invoked by Reactive Network for every log
    ///         matching the subscription. Decodes the tick, applies replay,
    ///         armed-rule and cooldown filters, then emits Callback.
    /// @param log The intercepted origin chain log record.
    function react(LogRecord calldata log) external vmOnly {
        if (log.topic_0 != PRICE_UPDATED_TOPIC_0) return;
        if (log.chain_id != originChainId) return;
        if (log._contract != originFeed) return;

        address asset = address(uint160(log.topic_1));
        if (watchedAsset != address(0) && asset != watchedAsset) return;

        (uint256 priceE8,, uint256 seq) = abi.decode(log.data, (uint256, uint256, uint256));

        // Anti-replay: sequence numbers must strictly increase per asset.
        if (seq <= lastSeq[asset]) return;
        lastSeq[asset] = seq;

        uint8 action;
        if (stopLossE8 != 0 && priceE8 <= stopLossE8) {
            action = ACTION_STOP_LOSS;
        } else if (takeProfitE8 != 0 && priceE8 >= takeProfitE8) {
            action = ACTION_TAKE_PROFIT;
        } else {
            return;
        }

        // Cooldown is measured on ReactVM time per asset: a timestamp, never a
        // block count (Base Sepolia produces 200ms blocks). Stop-loss is the
        // safety action, so a take-profit timestamp never suppresses it. A
        // stop-loss still rate-limits repeated stop-loss callbacks, while any
        // prior callback rate-limits another take-profit. Before the first
        // relevant fire for an asset there is no cooldown to enforce.
        uint256 lastForAction = action == ACTION_STOP_LOSS ? lastStopLossAt[asset] : lastFiredAt[asset];
        if (lastForAction != 0) {
            // Compare by subtraction rather than addition: a huge configured
            // cooldown must suppress callbacks, not overflow the addition and
            // make the whole react() call revert. A backwards clock fails closed.
            if (block.timestamp < lastForAction) return;
            if (block.timestamp - lastForAction < cooldownSec) return;
        }
        if (action == ACTION_STOP_LOSS) lastStopLossAt[asset] = block.timestamp;
        lastFiredAt[asset] = block.timestamp;

        // The first address argument is a placeholder: the destination
        // callback proxy overwrites it with the RVM ID of the deployer, which
        // GuardedVaultCallback binds via rvmIdOnly.
        bytes memory payload = abi.encodeWithSignature(
            "executeGuardrail(address,uint8,address,uint256,uint256)",
            address(0),
            action,
            asset,
            priceE8,
            seq
        );
        emit Callback(destinationChainId, vaultCallback, CALLBACK_GAS_LIMIT, payload);
        emit GuardrailFired(asset, action, priceE8, seq, CALLBACK_GAS_LIMIT);
    }

    /// @notice Halt the sentinel at the network level: unsubscribing stops the
    ///         delivery of origin logs to this contract entirely. Owner only,
    ///         callable on the Reactive Network copy.
    function pause() external rnOnly onlyOwner {
        service.unsubscribe(
            originChainId,
            originFeed,
            PRICE_UPDATED_TOPIC_0,
            assetTopic(),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
        subscriptionActive = false;
    }

    /// @notice Resume event delivery after a pause. Owner only.
    function resume() external rnOnly onlyOwner {
        service.subscribe(
            originChainId,
            originFeed,
            PRICE_UPDATED_TOPIC_0,
            assetTopic(),
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
        subscriptionActive = true;
    }

    /// @notice Transfer sentinel ownership. Owner only, RN copy.
    function transferOwnership(address newOwner) external rnOnly onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }
}
