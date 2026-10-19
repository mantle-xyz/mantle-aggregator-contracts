// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";

/// @notice Test-only compatible extension; not a proposed production release.
contract E2ERouterV2 is AggregatorRouter {
    bytes32 private constant EXTENSION = keccak256("e2e.router.v2.extension");
    error E2EInitializationRejected();

    function initializeV2(uint256 value, bool reject) external reinitializer(2) {
        _requireGovernance();
        bytes32 slot = EXTENSION;
        assembly ("memory-safe") { sstore(slot, value) }
        if (reject) revert E2EInitializationRejected();
    }

    function e2eVersion() external pure returns (uint256) {
        return 2;
    }
}

/// @notice Test-only Registry extension with independent persistent storage.
contract E2ERegistryV2 is AdapterRegistry {
    bytes32 private constant EXTENSION = keccak256("e2e.registry.v2.extension");
    error E2EInitializationRejected();

    function initializeV2(uint256 value, bool reject) external reinitializer(2) {
        _requireGovernance();
        bytes32 slot = EXTENSION;
        assembly ("memory-safe") { sstore(slot, value) }
        if (reject) revert E2EInitializationRejected();
    }

    function e2eVersion() external pure returns (uint256) {
        return 2;
    }
}
