// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AdapterBase, ExecutorBase} from "./AdapterBase.sol";
import {IMantlePropAmmVenue} from "./interfaces/IMantlePropAmm.sol";
import {IProtocolQuoter, IProtocolExecutor} from "../interfaces/IProtocolAdapter.sol";
import {StepContext} from "../engine/libraries/StepContext.sol";

/// @notice Binds one fixed, non-proxy MantlePropAmmVenue: the only quote source, spender and swap target.
/// @dev The Venue resolves a market's single active pool through its immutable Factory, so payloads are empty.
abstract contract MantlePropAmmBinding is AdapterBase {
    address public immutable VENUE;

    constructor(address venue) {
        if (venue.code.length == 0) revert InvalidConfiguration();
        VENUE = venue;
    }

    function _validate(address input, address output, uint256 amount, bytes calldata data) internal pure {
        _validateInput(input, output, amount);
        if (data.length != 0) revert InvalidPayload();
    }
}

/// @notice STATIC quote: the Venue's read-only quote for the active pool at the current publication.
/// @dev A stale or missing publication, a paused or inactive pool, or insufficient depth reverts, so a JIT
///      candidate drops out and a failing baseline reverts the route (QuoteFailed). Register with quote mode STATIC.
contract MantlePropAmmQuoter is MantlePropAmmBinding, IProtocolQuoter {
    constructor(address venue) MantlePropAmmBinding(venue) {}

    function quoteExactIn(address input, address output, uint256 amount, bytes calldata data)
        external
        view
        returns (uint256 amountOut)
    {
        _validate(input, output, amount, data);
        amountOut = IMantlePropAmmVenue(VENUE).quote(input, output, amount);
        // The pool already rejects zero output; kept so a quote never admits a swap the pool refuses.
        if (amountOut == 0) revert InvalidAmount();
    }
}

/// @notice Allowance/pull execution through the Venue, with the output returning to the Engine.
/// @dev The Router enforces the user's deadline and net minimum, so the Venue receives minAmountOut 0 and
///      deadline block.timestamp. StepContext clears and verifies the exact allowance when the step closes.
///      The Venue never calls back; a forwarded callback finds no function here and reverts.
contract MantlePropAmmExecutor is MantlePropAmmBinding, ExecutorBase, IProtocolExecutor {
    constructor(address venue) MantlePropAmmBinding(venue) {}

    function swap(address input, address output, uint256 amount, bytes calldata data) external {
        _requireExecution(input, output, amount);
        if (data.length != 0) revert InvalidPayload();
        StepContext.bindVenue(VENUE);
        StepContext.approveExact(input, VENUE, amount);
        IMantlePropAmmVenue(VENUE).swap(input, output, amount, 0, address(this), block.timestamp);
    }
}
