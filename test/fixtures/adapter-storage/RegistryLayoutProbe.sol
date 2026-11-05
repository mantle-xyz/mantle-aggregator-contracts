// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {AdapterRegistry} from "../../../src/adapter/AdapterRegistry.sol";

/// @dev solc does not include ERC-7201 structs in ordinary contract storage-layout output.
/// This test-only probe materializes the registry's namespaced struct for a compiler-checked fixture.
/// It must never be deployed. The namespace address is checked separately in RegistryUpgrade.t.sol.
contract RegistryLayoutProbe is AdapterRegistry {
    RegistryStorage private registryLayout;
}
