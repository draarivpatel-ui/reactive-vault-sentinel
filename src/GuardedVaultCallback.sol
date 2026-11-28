// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IPayer} from "reactive-lib/interfaces/IPayer.sol";
import {IPayable} from "reactive-lib/interfaces/IPayable.sol";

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
///         Base Sepolia / Unichain Sepolia). equityWei is the exposed native
///         balance still held by this vault. protectedWei is the cumulative
///         vault-attributable native balance moved to safeReserve; because the
///         reserve is an external address, this tracks this vault's transfers,
///         not unrelated funds already there. A stop-loss moves all exposed
///         balance to safeReserve. A take-profit moves half of it, rounding in
///         favor of protection. exposureBps is the exposed share of
///         equityWei + protectedWei. Every execution is appended to a
///         deterministic on-chain record log.
///
///         reactive-lib v0.2.0's AbstractPayer payment functions are not
///         virtual, so this vault implements the same callback-payer surface
///         directly instead of inheriting behavior it cannot lock or audit.
///         pay and coverDebt share the vault reentrancy lock and debit every
///         callback fee from equityWei before the ETH transfer. Untracked ETH
///         forced into the contract stays outside equityWei until the owner
///         explicitly syncs it, preserving equityWei <= address(this).balance.
contract GuardedVaultCallback is IPayer {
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
    event ProtectedTransfer(address indexed reserve, uint256 amount, uint8 action, uint256 recordId);
    event CallbackFeePaid(address indexed recipient, uint256 amount, uint256 equity, uint256 cumulativeFees);
    event EquitySynced(address indexed by, uint256 amount, uint256 equity);
    event SafeReserveUpdated(address indexed previousReserve, address indexed newReserve);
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
    error InvalidSafeReserve();

    address public owner;
    bool public paused;
    uint256 public equityWei;
    uint256 public protectedWei;
    uint256 public callbackFeesWei;
    uint256 public exposureBps;
    address public safeReserve;
    mapping(address => uint256) public lastSeq;
    uint256 private locked_;

    IPayable internal vendor;
    mapping(address => bool) internal senders;
    address internal rvm_id;

    GuardConfig public guard;
    ExecRecord[] public executionLog;

    modifier authorizedSenderOnly() {
        require(senders[msg.sender], "Authorized sender only");
        _;
    }

    modifier rvmIdOnly(address _rvm_id) {
        require(rvm_id == address(0) || rvm_id == _rvm_id, "Authorized RVM ID only");
        _;
    }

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
    constructor(address _callbackProxy) payable {
        if (_callbackProxy == address(0)) revert ZeroAddress();
        rvm_id = msg.sender;
        vendor = IPayable(payable(_callbackProxy));
        senders[_callbackProxy] = true;
        owner = msg.sender;
        safeReserve = msg.sender;
        emit SafeReserveUpdated(address(0), msg.sender);
        if (msg.value != 0) {
            equityWei = msg.value;
            exposureBps = BPS_DENOMINATOR;
            emit Deposited(msg.sender, msg.value, equityWei);
        }
    }

    /// @notice Move future protected transfers to a new reserve. Owner only.
    ///         protectedWei remains cumulative across reserves already used;
    ///         rotating the reserve never moves old protected funds by itself.
    function setSafeReserve(address newReserve) external onlyOwner nonReentrant {
        if (newReserve == address(0)) revert ZeroAddress();
        if (newReserve == address(this)) revert InvalidSafeReserve();
        emit SafeReserveUpdated(safeReserve, newReserve);
        safeReserve = newReserve;
    }

    function _syncExposureBps() internal {
        uint256 totalWei = equityWei + protectedWei;
        exposureBps = totalWei == 0 ? 0 : (equityWei * BPS_DENOMINATOR) / totalWei;
    }

    function _payCallbackFee(address payable recipient, uint256 amount) internal {
        if (amount == 0) return;
        if (amount > equityWei || amount > address(this).balance) revert InsufficientEquity();
        equityWei -= amount;
        callbackFeesWei += amount;
        _syncExposureBps();
        emit CallbackFeePaid(recipient, amount, equityWei, callbackFeesWei);
        (bool ok,) = recipient.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Callback-proxy payment entry point, compatible with the
    ///         reactive-lib payer surface but locked and ledgered by this vault.
    function pay(uint256 amount) external override authorizedSenderOnly nonReentrant {
        _payCallbackFee(payable(msg.sender), amount);
    }

    /// @notice Settle outstanding callback debt. Permissionless like the
    ///         reactive-lib payer surface, but locked and ledgered by this vault.
    function coverDebt() external nonReentrant {
        uint256 amount = vendor.debt(address(this));
        _payCallbackFee(payable(address(vendor)), amount);
    }

    /// @notice Credit ETH that arrived outside deposit and receive, such as a
    ///         force-send, as exposed equity. Until the owner syncs it, that
    ///         surplus stays outside equityWei and outside guardrail transfers.
    function syncEquity() external onlyOwner nonReentrant returns (uint256 credited) {
        uint256 balance = address(this).balance;
        if (balance < equityWei) revert InsufficientEquity();
        credited = balance - equityWei;
        if (credited == 0) return 0;
        equityWei += credited;
        _syncExposureBps();
        emit EquitySynced(msg.sender, credited, equityWei);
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
        uint256 exposedBefore = equityWei;
        if (exposedBefore > address(this).balance) revert InsufficientEquity();

        uint256 amountMoved;
        if (action == ACTION_STOP_LOSS) {
            amountMoved = exposedBefore;
        } else {
            // Round in favor of protection when the exposed balance is odd.
            amountMoved = exposedBefore - (exposedBefore / 2);
        }
        if (amountMoved > address(this).balance) revert InsufficientEquity();

        equityWei = exposedBefore - amountMoved;
        protectedWei += amountMoved;
        _syncExposureBps();
        uint256 exposureAfter = exposureBps;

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

        if (amountMoved != 0) {
            (bool ok,) = payable(safeReserve).call{value: amountMoved}("");
            if (!ok) revert TransferFailed();
        }

        if (action == ACTION_STOP_LOSS) {
            emit StopLossExecuted(asset, priceE8, seq, amountMoved, recordId);
        } else {
            emit TakeProfitExecuted(asset, priceE8, seq, amountMoved, recordId);
        }
        if (amountMoved != 0) emit ProtectedTransfer(safeReserve, amountMoved, action, recordId);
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
    function deposit() external payable whenNotPaused nonReentrant {
        if (msg.value == 0) revert ZeroAmount();
        equityWei += msg.value;
        _syncExposureBps();
        emit Deposited(msg.sender, msg.value, equityWei);
    }

    /// @notice Plain native transfers are credited as exposed vault deposits.
    receive() external payable override whenNotPaused nonReentrant {
        if (msg.value != 0) {
            equityWei += msg.value;
            _syncExposureBps();
            emit Deposited(msg.sender, msg.value, equityWei);
        }
    }

    /// @notice Withdraw vault funds (and debit equity accounting). Owner only.
    function withdraw(uint256 amount) external nonReentrant onlyOwner {
        if (amount == 0) revert ZeroAmount();
        if (amount > equityWei || amount > address(this).balance) revert InsufficientEquity();
        equityWei -= amount;
        _syncExposureBps();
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
