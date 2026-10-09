// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @dev Call without automatically copying attacker-controlled returndata.
library BoundedCall {
    function word(address target, bytes memory data, uint256 gasLimit, bool readOnly)
        internal
        returns (bool ok, uint256 value)
    {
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

    function sandbox(address target, bytes memory data, uint256 gasLimit, bytes4 selector)
        internal
        returns (bool ok, uint256 value)
    {
        assembly ("memory-safe") {
            let success := call(gasLimit, target, 0, add(data, 32), mload(data), 0, 0)
            if and(iszero(success), eq(returndatasize(), 36)) {
                returndatacopy(0, 0, 36)
                ok := eq(and(mload(0), shl(224, 0xffffffff)), selector)
                if ok { value := mload(4) }
            }
        }
    }

    function delegate(address target, bytes memory data) internal returns (bool ok) {
        assembly ("memory-safe") { ok := delegatecall(gas(), target, add(data, 32), mload(data), 0, 0) }
    }
}
