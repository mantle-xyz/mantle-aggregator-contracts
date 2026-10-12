// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @dev Call without automatically copying attacker-controlled returndata.
library BoundedCall {
    error InsufficientQuoteGas();

    // Covers the guard, call setup and a cold target access after the gas check.
    uint256 private constant CALL_OVERHEAD = 5_000;

    /// @dev EIP-150 headroom, retained gas and call overhead. Inputs are bounded by Engine limits.
    function gasRequired(uint256 gasLimit, uint256 reserve) internal pure returns (uint256) {
        return gasLimit + (gasLimit + 62) / 63 + reserve + CALL_OVERHEAD;
    }

    function _requireGas(uint256 gasLimit, uint256 reserve) private view {
        uint256 required = gasRequired(gasLimit, reserve);
        if (gasleft() < required) revert InsufficientQuoteGas();
    }

    function word(address target, bytes memory data, uint256 gasLimit, bool readOnly, uint256 reserve)
        internal
        returns (bool ok, uint256 value)
    {
        // The caller has already paid for ABI encoding and memory expansion.
        _requireGas(gasLimit, reserve);
        assembly ("memory-safe") {
            switch readOnly
            case 1 { ok := staticcall(gasLimit, target, add(data, 32), mload(data), 0, 0) }
            default { ok := call(gasLimit, target, 0, add(data, 32), mload(data), 0, 0) }
            ok := and(ok, eq(returndatasize(), 32))
            if ok {
                returndatacopy(0, 0, 32)
                value := mload(0)
            }
        }
    }

    /// @dev Target must be the trusted Engine sandbox. Quoter reverts are wrapped by that sandbox.
    function sandbox(address target, bytes memory data, uint256 gasLimit, bytes4 selector, uint256 reserve)
        internal
        returns (bool ok, uint256 value)
    {
        bytes4 gasError = InsufficientQuoteGas.selector;
        _requireGas(gasLimit, reserve);
        assembly ("memory-safe") {
            let success := call(gasLimit, target, 0, add(data, 32), mload(data), 0, 0)
            if iszero(success) {
                // An underfunded Engine frame is not an optional candidate failure.
                if eq(returndatasize(), 4) {
                    returndatacopy(0, 0, 4)
                    if eq(and(mload(0), shl(224, 0xffffffff)), gasError) { revert(0, 4) }
                }
                if eq(returndatasize(), 36) {
                    returndatacopy(0, 0, 36)
                    ok := eq(and(mload(0), shl(224, 0xffffffff)), selector)
                    if ok { value := mload(4) }
                }
            }
        }
    }

    function delegate(address target, bytes memory data) internal returns (bool ok) {
        assembly ("memory-safe") { ok := delegatecall(gas(), target, add(data, 32), mload(data), 0, 0) }
    }
}
