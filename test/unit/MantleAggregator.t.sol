// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {MantleAggregator} from "../../src/MantleAggregator.sol";

contract MantleAggregatorTest is Test {
    function test_deploysWithRuntimeCode() public {
        MantleAggregator aggregator = new MantleAggregator();

        assertGt(address(aggregator).code.length, 0);
    }
}
