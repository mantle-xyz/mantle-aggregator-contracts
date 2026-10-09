// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AdapterRegistry} from "../../src/adapter/AdapterRegistry.sol";

/// @dev A compatible test implementation with separate extension storage and a migration.
contract RegistryV2Fixture is AdapterRegistry {
    bytes32 private constant V2_SLOT = keccak256("test.adapter.registry.v2");
    error MigrationFailed();

    function version() external pure returns (uint256) {
        return 2;
    }

    function initializeV2(uint256 value) external reinitializer(2) {
        _requireGovernance();
        if (value == 0) revert MigrationFailed();
        bytes32 slot = V2_SLOT;
        assembly ("memory-safe") { sstore(slot, value) }
    }

    function migrationMarker() external view returns (uint256 value) {
        bytes32 slot = V2_SLOT;
        assembly ("memory-safe") { value := sload(slot) }
    }
}

contract WrongRegistryUUIDFixture {
    function proxiableUUID() external pure returns (bytes32) {
        return bytes32(uint256(1));
    }
}

contract RegistryImplementationWithoutUUPSFixture {}
