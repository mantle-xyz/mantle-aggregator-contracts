// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {E2EFailureControl} from "./FailureExecutor.sol";

interface IE2ERealQuoter {
    function quoteExactIn(address input, address output, uint256 amount, bytes calldata data)
        external
        view
        returns (uint256);
}

/// @notice Test-only quoter: forwards healthy reads to a real production quoter,
/// or exhausts its complete child-call budget. Never registered for production.
contract E2EGasQuoter {
    E2EFailureControl public immutable CONTROL;
    IE2ERealQuoter public immutable REAL;

    constructor(E2EFailureControl control, IE2ERealQuoter real) {
        CONTROL = control;
        REAL = real;
    }

    function quoteExactIn(address input, address output, uint256 amount, bytes calldata data)
        external
        view
        returns (uint256)
    {
        if (CONTROL.armed()) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        return REAL.quoteExactIn(input, output, amount, data);
    }
}
