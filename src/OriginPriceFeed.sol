// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title OriginPriceFeed
/// @notice Lightweight testnet price-tick emitter for ReactiveVault Sentinel.
///         Deployed on the origin chain (Base Sepolia or Unichain Sepolia).
///         Every publish emits PriceUpdated, which the Lasna reactive contract
///         is subscribed to. This exists so a live threshold breach can be
///         triggered on testnet on demand, with zero off-chain infrastructure.
contract OriginPriceFeed {
    /// @notice Emitted once per published tick. topic_1 carries the asset.
    /// @param asset Asset identifier the price refers to (indexed).
    /// @param priceE8 Price scaled by 1e8 (for example 2_500e8 = $2,500).
    /// @param timestamp Origin chain block timestamp of the tick.
    /// @param seq Monotonic per-asset sequence number used for replay defense.
    event PriceUpdated(address indexed asset, uint256 priceE8, uint256 timestamp, uint256 seq);

    event PublisherUpdated(address indexed publisher, bool allowed);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error ZeroAddress();
    error ZeroPrice();
    error NotOwner();
    error NotPublisher();

    address public owner;
    mapping(address => bool) public isPublisher;
    mapping(address => uint256) public latestPriceE8;
    mapping(address => uint256) public latestSeq;

    constructor() {
        owner = msg.sender;
        isPublisher[msg.sender] = true;
        emit PublisherUpdated(msg.sender, true);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyPublisher() {
        if (!isPublisher[msg.sender]) revert NotPublisher();
        _;
    }

    /// @notice Publish a new price tick for an asset. Emits PriceUpdated,
    ///         which is the exact event the Lasna sentinel subscribes to.
    /// @param asset Asset address being priced.
    /// @param priceE8 New price scaled by 1e8. Must be non-zero.
    /// @return seq The sequence number assigned to this tick.
    function publishPrice(address asset, uint256 priceE8) external onlyPublisher returns (uint256 seq) {
        if (asset == address(0)) revert ZeroAddress();
        if (priceE8 == 0) revert ZeroPrice();
        seq = latestSeq[asset] + 1;
        latestSeq[asset] = seq;
        latestPriceE8[asset] = priceE8;
        emit PriceUpdated(asset, priceE8, block.timestamp, seq);
    }

    /// @notice Grant or revoke publish rights. Owner only.
    function setPublisher(address publisher, bool allowed) external onlyOwner {
        if (publisher == address(0)) revert ZeroAddress();
        isPublisher[publisher] = allowed;
        emit PublisherUpdated(publisher, allowed);
    }

    /// @notice Transfer feed ownership. Owner only.
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }
}
