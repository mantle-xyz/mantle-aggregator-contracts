// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";

/// @dev The transient slot keys are precomputed constants; this pins them to the documented formula so
///      a change to ROOT or to a constant cannot silently move a field.
contract StepContextKeysTest is Test {
    function testPrecomputedKeysMatchFormula() public pure {
        for (uint256 field; field < 8; ++field) {
            assertEq(StepContext.key(field), keccak256(abi.encode(StepContext.ROOT, field)));
        }
    }

    function testKeysAreDistinct() public pure {
        for (uint256 i; i < 8; ++i) {
            for (uint256 j; j < i; ++j) {
                assertNotEq(StepContext.key(i), StepContext.key(j));
            }
        }
    }
}
