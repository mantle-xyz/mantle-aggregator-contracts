// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {MantleAggregator} from "../src/MantleAggregator.sol";
import {ScriptBroadcast} from "./libraries/ScriptBroadcast.sol";

/// @notice Read-only check that the profile's MANTLE_AGGREGATOR holds the reviewed MantleAggregator runtime.
/// @dev This script never starts a broadcast. MantleAggregator has no immutables and the compiler emits
///      neither a metadata hash nor a CBOR tail, so its runtime is fully determined by the reviewed
///      source and compiler settings; an exact code-hash match is therefore the complete identity check.
contract VerifyAggregator is Script {
    error ZeroAggregator();
    error MissingRuntimeCode(address aggregator);
    error RuntimeCodeMismatch(address aggregator, bytes32 expected, bytes32 observed);

    function run() external view {
        ScriptBroadcast.requireReadOnly(vm);
        address aggregator = vm.envAddress("MANTLE_AGGREGATOR");
        verify(aggregator);
        console2.log("MantleAggregator verified", aggregator);
    }

    /// @notice Reverts unless `aggregator` holds exactly the compiled MantleAggregator runtime.
    /// @dev An EOA, an EIP-7702 delegation designator or any other contract fails closed here.
    function verify(address aggregator) public view {
        if (aggregator == address(0)) revert ZeroAggregator();
        if (aggregator.code.length == 0) revert MissingRuntimeCode(aggregator);
        bytes32 expected = keccak256(type(MantleAggregator).runtimeCode);
        bytes32 observed = aggregator.codehash;
        if (observed != expected) revert RuntimeCodeMismatch(aggregator, expected, observed);
    }
}
