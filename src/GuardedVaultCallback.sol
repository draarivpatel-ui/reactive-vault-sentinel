// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {AbstractCallback} from "reactive-lib/abstract-base/AbstractCallback.sol";

/// @title GuardedVaultCallback
/// @notice Destination-chain guarded vault for ReactiveVault Sentinel.
///
///         The only path into executeGuardrail is a Reactive Network callback:
///         the chain's callback proxy must be msg.sender (authorizedSenderOnly)
///         and the proxy-injected first argument must equal the RVM ID that
///         deployed this contract (rvmIdOnly). Both checks together prove the
///         call traveled origin event -> Reactive Network -> callback proxy.
///
///         The vault keeps its own armed thresholds and re-verifies every
///         payload against them. Even a perfectly authentic callback is
///         rejected if the price no longer breaches the armed guardrail: the
///         sentinel proposes, the vault disposes.
///
///         Equity accounting is in the chain's native token (testnet ETH on
///         Base Sepolia / Unichain Sepolia). A stop-loss de-risks exposure to
///         0%, a take-profit locks half the current exposure. Every execution
///         is appended to a deterministic on-chain record log.
contract GuardedVaultCallback is AbstractCallback {
    uint8 public constant ACTION_STOP_LOSS = 1;
    uint8 public constant ACTION_TAKE_PROFIT = 2;
    uint256 public constant BPS_DENOMINATOR = 10_000;

    struct GuardConfig {
        uint256 stopLossE8;
        uint256 takeProfitE8;
        bool armed;
    }

    struct ExecRecord {
        uint8 action;
        address asset;
        uint256 priceE8;
        uint256 seq;
        uint256 timestamp;
        uint256 exposureBeforeBps;
        uint256 exposureAfterBps;
        uint256 amountMoved;
    }

    event StopLossExecuted(
        address indexed asset, uint256 priceE8, uint256 seq, uint256 amountMoved, uint256 recordId
    );
    event TakeProfitExecuted(
        address indexed asset, uint256 priceE8, uint256 seq, uint256 amountMoved, uint256 recordId
    );
    event EmergencyPaused(address indexed by, uint256 timestamp);
    event Unpaused(address indexed by, uint256 timestamp);
    event GuardArmed(uint256 stopLossE8, uint256 takeProfitE8);
    event GuardDisarmed();
    event Deposited(address indexed from, uint256 amount, uint256 equity);
    event Withdrawn(address indexed to, uint256 amount, uint256 equity);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error ZeroAddress();
    error ZeroAmount();
    error BadAction(uint8 action);
    error BadThresholds();
    error NotArmed();
    error PriceNotBreached(uint256 priceE8);
    error DuplicateExecution(uint256 seq);
    error VaultPaused();
    error InsufficientEquity();
    error Reentrancy();
    error TransferFailed();

    address public owner;
    bool public paused;
    uint256 public equityWei;
    uint256 public exposureBps;
    mapping(address => uint256) public lastSeq;
    uint256 private locked_;

    GuardConfig public guard;
    ExecRecord[] public executionLog;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        if (locked_ != 0) revert Reentrancy();
        locked_ = 1;
        _;
        locked_ = 0;
    }

    modifier whenNotPaused() {
        if (paused) revert VaultPaused();
        _;
    }

    /// @param _callbackProxy The callback proxy on THIS chain (Base Sepolia:
    ///        0x476F44b11F5C942c58f4c8E3d0300E5710743585, Unichain Sepolia:
    ///        0x775c9B990ADe401060B78D0e98684eEf8d2466C1). Deployer becomes the
    ///        bound RVM ID: the same key must deploy the Lasna sentinel.
    constructor(address _callbackProxy) payable AbstractCallback(_callbackProxy) {
        if (_callbackProxy == address(0)) revert ZeroAddress();
        owner = msg.sender;
        exposureBps = BPS_DENOMINATOR;
        if (msg.value != 0) {
            equityWei = msg.value;
            emit Deposited(msg.sender, msg.value, equityWei);
        }
    }

    /// @notice Reactive Network entry point. Called only by the callback proxy;
    ///         `rvmId` is injected by the proxy (the supplied placeholder is
    ///         overwritten) and checked against the bound deployer ID.
    /// @param rvmId Proxy-injected RVM ID of the sentinel deployer.
    /// @param action 1 = stop-loss, 2 = take-profit.
    /// @param asset Asset the guardrail fired on.
    /// @param priceE8 Breaching price scaled by 1e8.
    /// @param seq Origin feed sequence number (replay defense).
    function executeGuardrail(
        address rvmId,
        uint8 action,
        address asset,
        uint256 priceE8,
        uint256 seq
    ) external nonReentrant whenNotPaused authorizedSenderOnly rvmIdOnly(rvmId) {
        if (action != ACTION_STOP_LOSS && action != ACTION_TAKE_PROFIT) {
            revert BadAction(action);
        }
        if (!guard.armed) revert NotArmed();
        if (seq <= lastSeq[asset]) revert DuplicateExecution(seq);

        // Destination-side re-verification: the callback is authentic, but the
        // vault still insists the price actually breaches the armed threshold.
        if (action == ACTION_STOP_LOSS) {
            if (guard.stopLossE8 == 0 || priceE8 > guard.stopLossE8) {
                revert PriceNotBreached(priceE8);
            }
        } else {
            if (guard.takeProfitE8 == 0 || priceE8 < guard.takeProfitE8) {
                revert PriceNotBreached(priceE8);
            }
        }
        lastSeq[asset] = seq;

        uint256 exposureBefore = exposureBps;
        uint256 exposureAfter;
        if (action == ACTION_STOP_LOSS) {
            exposureAfter = 0;
        } else {
            exposureAfter = exposureBefore / 2;
        }
        uint256 amountMoved = (equityWei * (exposureBefore - exposureAfter)) / BPS_DENOMINATOR;
        exposureBps = exposureAfter;

        uint256 recordId = executionLog.length;
        executionLog.push(
            ExecRecord({
                action: action,
                asset: asset,
                priceE8: priceE8,
                seq: seq,
                timestamp: block.timestamp,
                exposureBeforeBps: exposureBefore,
                exposureAfterBps: exposureAfter,
                amountMoved: amountMoved
            })
        );

        if (action == ACTION_STOP_LOSS) {
            emit StopLossExecuted(asset, priceE8, seq, amountMoved, recordId);
        } else {
            emit TakeProfitExecuted(asset, priceE8, seq, amountMoved, recordId);
        }
    }

    /// @notice Arm or update the vault-side guardrails. Owner only; editable on
    ///         the destination chain at any time, which is what makes the
    ///         whole setup adjustable without touching the Lasna sentinel.
    function armGuardrail(uint256 stopLossE8, uint256 takeProfitE8) external onlyOwner {
        if (stopLossE8 == 0 && takeProfitE8 == 0) revert BadThresholds();
        if (stopLossE8 != 0 && takeProfitE8 != 0 && stopLossE8 >= takeProfitE8) revert BadThresholds();
        guard = GuardConfig({stopLossE8: stopLossE8, takeProfitE8: takeProfitE8, armed: true});
        emit GuardArmed(stopLossE8, takeProfitE8);
    }

    /// @notice Disarm the vault-side guardrails. Owner only.
    function disarmGuardrail() external onlyOwner {
        guard.armed = false;
        emit GuardDisarmed();
    }

    /// @notice Emergency pause: blocks guardrail execution and deposits. Owner only.
    function pause() external onlyOwner {
        paused = true;
        emit EmergencyPaused(msg.sender, block.timestamp);
    }

    /// @notice Resume guardrail execution. Owner only.
    function unpause() external onlyOwner {
        paused = false;
        emit Unpaused(msg.sender, block.timestamp);
    }

    /// @notice Fund the vault and credit equity accounting.
    function deposit() external payable whenNotPaused {
        if (msg.value == 0) revert ZeroAmount();
        equityWei += msg.value;
        emit Deposited(msg.sender, msg.value, equityWei);
    }

    /// @notice Plain native transfers are credited as vault deposits too, so
    ///         equity accounting can never drift from the real balance.
    receive() external payable override whenNotPaused {
        if (msg.value != 0) {
            equityWei += msg.value;
            emit Deposited(msg.sender, msg.value, equityWei);
        }
    }

    /// @notice Withdraw vault funds (and debit equity accounting). Owner only.
    function withdraw(uint256 amount) external nonReentrant onlyOwner {
        if (amount == 0) revert ZeroAmount();
        if (amount > equityWei || amount > address(this).balance) revert InsufficientEquity();
        equityWei -= amount;
        emit Withdrawn(owner, amount, equityWei);
        (bool ok,) = payable(owner).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Number of deterministic execution records logged so far.
    function recordCount() external view returns (uint256) {
        return executionLog.length;
    }

    /// @notice Fetch a single execution record by index.
    function recordAt(uint256 index) external view returns (ExecRecord memory) {
        return executionLog[index];
    }

    /// @notice Current armed thresholds plus pause state, in one call.
    function status()
        external
        view
        returns (uint256 stopLossE8, uint256 takeProfitE8, bool armed, bool isPaused)
    {
        return (guard.stopLossE8, guard.takeProfitE8, guard.armed, paused);
    }

    /// @notice Transfer vault ownership. Owner only.
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }
}
