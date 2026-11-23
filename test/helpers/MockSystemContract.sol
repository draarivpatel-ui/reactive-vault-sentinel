// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Minimal stand-in for the Reactive Network system contract, etched
///         at 0x0000000000000000000000000000000000fffFfF in tests so the
///         RN-side (non-ReactVM) code paths can be exercised.
contract MockSystemContract {
    uint256 public subscribes;
    uint256 public unsubscribes;
    uint256 public lastChainId;
    address public lastContract;
    uint256 public lastTopic0;
    uint256 public lastTopic1;
    uint256 public lastTopic2;
    uint256 public lastTopic3;

    function subscribe(
        uint256 chain_id,
        address _contract,
        uint256 topic_0,
        uint256 topic_1,
        uint256 topic_2,
        uint256 topic_3
    ) external {
        subscribes++;
        lastChainId = chain_id;
        lastContract = _contract;
        lastTopic0 = topic_0;
        lastTopic1 = topic_1;
        lastTopic2 = topic_2;
        lastTopic3 = topic_3;
    }

    function unsubscribe(
        uint256 chain_id,
        address _contract,
        uint256 topic_0,
        uint256 topic_1,
        uint256 topic_2,
        uint256 topic_3
    ) external {
        unsubscribes++;
        lastChainId = chain_id;
        lastContract = _contract;
        lastTopic0 = topic_0;
        lastTopic1 = topic_1;
        lastTopic2 = topic_2;
        lastTopic3 = topic_3;
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    receive() external payable {}
}
