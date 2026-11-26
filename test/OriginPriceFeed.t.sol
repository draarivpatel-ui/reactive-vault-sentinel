// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {stdError} from "forge-std/StdError.sol";
import {OriginPriceFeed} from "../src/OriginPriceFeed.sol";

contract OriginPriceFeedTest is Test {
    OriginPriceFeed feed;
    address owner = makeAddr("owner");
    address pub = makeAddr("publisher");
    address nobody = makeAddr("nobody");
    address asset = makeAddr("asset");
    address asset2 = makeAddr("asset2");

    event PriceUpdated(address indexed asset, uint256 priceE8, uint256 timestamp, uint256 seq);
    event PublisherUpdated(address indexed publisher, bool allowed);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    function setUp() public {
        vm.prank(owner);
        feed = new OriginPriceFeed();
    }

    function test_ownerIsDeployer() public view {
        assertEq(feed.owner(), owner);
        assertTrue(feed.isPublisher(owner));
    }

    function test_publishEmitsPriceUpdated() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, true);
        emit PriceUpdated(asset, 2500e8, block.timestamp, 1);
        feed.publishPrice(asset, 2500e8);
    }

    function test_seqIncrementsPerAsset() public {
        vm.startPrank(owner);
        assertEq(feed.publishPrice(asset, 100e8), 1);
        assertEq(feed.publishPrice(asset, 90e8), 2);
        assertEq(feed.publishPrice(asset, 80e8), 3);
        vm.stopPrank();
    }

    function test_seqIndependentPerAsset() public {
        vm.startPrank(owner);
        assertEq(feed.publishPrice(asset, 100e8), 1);
        assertEq(feed.publishPrice(asset2, 100e8), 1);
        assertEq(feed.publishPrice(asset, 100e8), 2);
        assertEq(feed.publishPrice(asset2, 100e8), 2);
        vm.stopPrank();
    }

    function test_latestPriceTracked() public {
        vm.startPrank(owner);
        feed.publishPrice(asset, 111e8);
        feed.publishPrice(asset, 222e8);
        vm.stopPrank();
        assertEq(feed.latestPriceE8(asset), 222e8);
        assertEq(feed.latestSeq(asset), 2);
    }

    function test_timestampMatchesBlock() public {
        vm.warp(1_800_000_000);
        vm.recordLogs();
        vm.prank(owner);
        feed.publishPrice(asset, 5e8);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 p, uint256 t, uint256 s) = abi.decode(logs[0].data, (uint256, uint256, uint256));
        assertEq(p, 5e8);
        assertEq(t, 1_800_000_000);
        assertEq(s, 1);
    }

    function test_revertZeroPrice() public {
        vm.prank(owner);
        vm.expectRevert(OriginPriceFeed.ZeroPrice.selector);
        feed.publishPrice(asset, 0);
    }

    function test_revertZeroAsset() public {
        vm.prank(owner);
        vm.expectRevert(OriginPriceFeed.ZeroAddress.selector);
        feed.publishPrice(address(0), 1e8);
    }

    function test_revertNotPublisher() public {
        vm.prank(nobody);
        vm.expectRevert(OriginPriceFeed.NotPublisher.selector);
        feed.publishPrice(asset, 1e8);
    }

    function test_setPublisherGrants() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, true);
        emit PublisherUpdated(pub, true);
        feed.setPublisher(pub, true);
        vm.prank(pub);
        feed.publishPrice(asset, 7e8);
        assertEq(feed.latestPriceE8(asset), 7e8);
    }

    function test_setPublisherRevokes() public {
        vm.prank(owner);
        feed.setPublisher(pub, true);
        vm.prank(owner);
        feed.setPublisher(pub, false);
        vm.prank(pub);
        vm.expectRevert(OriginPriceFeed.NotPublisher.selector);
        feed.publishPrice(asset, 1e8);
    }

    function test_revertSetPublisherNotOwner() public {
        vm.prank(nobody);
        vm.expectRevert(OriginPriceFeed.NotOwner.selector);
        feed.setPublisher(pub, true);
    }

    function test_revertSetPublisherZero() public {
        vm.prank(owner);
        vm.expectRevert(OriginPriceFeed.ZeroAddress.selector);
        feed.setPublisher(address(0), true);
    }

    function test_transferOwnership() public {
        vm.prank(owner);
        vm.expectEmit(true, true, false, false);
        emit OwnershipTransferred(owner, nobody);
        feed.transferOwnership(nobody);
        assertEq(feed.owner(), nobody);
    }

    function test_revertTransferNotOwner() public {
        vm.prank(nobody);
        vm.expectRevert(OriginPriceFeed.NotOwner.selector);
        feed.transferOwnership(nobody);
    }

    function test_revertTransferZero() public {
        vm.prank(owner);
        vm.expectRevert(OriginPriceFeed.ZeroAddress.selector);
        feed.transferOwnership(address(0));
    }

    function testFuzz_publishAnyPositivePrice(uint256 price) public {
        vm.assume(price > 0 && price < type(uint256).max / 2);
        vm.prank(owner);
        uint256 seq = feed.publishPrice(asset, price);
        assertEq(seq, 1);
        assertEq(feed.latestPriceE8(asset), price);
    }

    function testFuzz_seqCounts(uint8 n) public {
        vm.assume(n > 0);
        vm.startPrank(owner);
        for (uint256 i = 0; i < n; i++) {
            assertEq(feed.publishPrice(asset, (i + 1) * 1e8), i + 1);
        }
        vm.stopPrank();
        assertEq(feed.latestSeq(asset), n);
    }
    function test_sequenceOverflowRevertsInsteadOfWrappingToReplayableZero() public {
        bytes32 slot = keccak256(abi.encode(uint256(uint160(asset)), uint256(3)));
        vm.store(address(feed), slot, bytes32(type(uint256).max));
        vm.expectRevert(stdError.arithmeticError);
        vm.prank(owner);
        feed.publishPrice(asset, 1);
    }

}
