// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";

/// @notice Read-only identity checks for the compiled immutable Engine runtime.
library EngineChecks {
    // JSON object members decode in alphabetical order.
    struct ImmutableReference {
        uint256 length;
        uint256 start;
    }

    /// @dev The artifact is a trusted local build input. Only compiler-declared immutable words
    ///      may differ; all uses of each immutable must agree. Callers check its binding and limit
    ///      getters against the reviewed constructor arguments to establish the immutable values.
    function matchesRuntime(Vm vm, address engine) internal view returns (bool) {
        string memory name = "RouterEngine.sol:RouterEngine";
        bytes memory expected = vm.getDeployedCode(name);
        bytes memory actual = engine.code;
        if (actual.length != expected.length || actual.length < 32) return false;
        string memory artifact = vm.readFile(vm.getArtifactPathByCode(vm.getCode(name)));
        string memory prefix = ".deployedBytecode.immutableReferences";
        string[] memory keys = vm.parseJsonKeys(artifact, prefix);
        if (keys.length != 8) return false;
        bytes32[8] memory words;
        for (uint256 i; i < keys.length; ++i) {
            ImmutableReference[] memory references =
                abi.decode(vm.parseJson(artifact, string.concat(prefix, ".", keys[i])), (ImmutableReference[]));
            if (references.length == 0) return false;
            bytes32 value;
            for (uint256 j; j < references.length; ++j) {
                uint256 offset = references[j].start;
                if (references[j].length != 32 || offset > actual.length - 32) return false;
                bytes32 current;
                assembly ("memory-safe") { current := mload(add(add(actual, 32), offset)) }
                if (j == 0) value = current;
                else if (current != value) return false;
                assembly ("memory-safe") {
                    mstore(add(add(actual, 32), offset), mload(add(add(expected, 32), offset)))
                }
            }
            words[i] = value;
        }
        if (keccak256(actual) != keccak256(expected)) return false;
        RouterEngine deployed = RouterEngine(engine);
        bytes32[8] memory canonical = [
            bytes32(uint256(uint160(deployed.ROUTER()))),
            bytes32(uint256(uint160(address(deployed.REGISTRY())))),
            bytes32(uint256(deployed.MAX_INSTRUCTIONS())),
            bytes32(uint256(deployed.MAX_JIT_CANDIDATES())),
            bytes32(uint256(deployed.MAX_MERGE_INPUTS())),
            bytes32(uint256(deployed.MAX_ROUTE_BYTES())),
            bytes32(uint256(deployed.MAX_QUOTE_GAS())),
            bytes32(uint256(deployed.QUOTE_GAS_RESERVE()))
        ];
        // The compiled getters only narrow their immutable words. Requiring the same multiset
        // of raw and canonical words excludes forged upper bits even when a getter masks them.
        bool[8] memory used;
        for (uint256 i; i < words.length; ++i) {
            bool found;
            for (uint256 j; j < canonical.length; ++j) {
                if (!used[j] && words[i] == canonical[j]) {
                    used[j] = true;
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        return true;
    }
}
