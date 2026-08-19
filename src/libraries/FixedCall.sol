// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Fixed-returndata helper for the Router's isolated attempt self-call.
library FixedCall {
    /// @dev Copies at most one word. Failed calls are classified only by the call boundary.
    /// @param target Contract receiving the call.
    /// @param data ABI-encoded calldata.
    /// @return success Whether the EVM call succeeded.
    /// @return returnDataSize Full returndata size reported by the EVM.
    /// @return word0 First raw 32-byte returndata word.
    function rawCallWord(address target, bytes memory data)
        internal
        returns (bool success, uint256 returnDataSize, bytes32 word0)
    {
        assembly ("memory-safe") {
            let out := mload(0x40)
            mstore(out, 0)
            success := call(gas(), target, 0, add(data, 0x20), mload(data), out, 0x20)
            returnDataSize := returndatasize()
            word0 := mload(out)
        }
    }
}
