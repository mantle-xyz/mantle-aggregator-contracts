// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseAdapter} from "./BaseAdapter.sol";
import {IMantlePropAmmVenue} from "../interfaces/IPropAMM.sol";

/// @title Mantle Prop AMM Venue Adapter
/// @notice Quotes and executes exact-input swaps through one immutable Prop AMM Venue.
/// @dev The Venue resolves the current Active Pool for every quote and swap.
contract PropAMMAdapter is BaseAdapter {
    /// @notice Canonical Mantle Prop AMM Venue used for quotes and swaps.
    address public immutable PROP_VENUE;

    error InvalidPropVenue(address venue);
    error NonCanonicalPropVenue(address venue);
    error PropQuoteFailed(address venue);

    /// @notice Deploys an Adapter bound to one Router and one canonical Prop AMM Venue.
    /// @dev The nonzero Venue is trusted as a deployment invariant.
    /// @param router_ Router allowed to call `exec` and `rescueAsset`.
    /// @param propVenue_ Canonical Venue used for Active Pool discovery and execution.
    constructor(address router_, address propVenue_) BaseAdapter(router_) {
        if (propVenue_ == address(0)) revert InvalidPropVenue(propVenue_);
        PROP_VENUE = propVenue_;
    }

    /// @notice Quotes an exact-input swap through the configured Prop AMM Venue.
    /// @param venue Candidate Venue, which must equal `PROP_VENUE`.
    /// @param tokenIn Token supplied to the Venue.
    /// @param tokenOut Token expected from the Venue.
    /// @param amountIn Exact input amount to quote.
    /// @return amountOut Expected output reported by the Venue.
    function quote(address venue, address tokenIn, address tokenOut, uint256 amountIn)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        _validateVenue(venue);
        try IMantlePropAmmVenue(PROP_VENUE).quote(tokenIn, tokenOut, amountIn) returns (uint256 quotedAmount) {
            return quotedAmount;
        } catch {
            revert PropQuoteFailed(venue);
        }
    }

    /// @notice Executes an exact-input swap through the configured Prop AMM Venue.
    /// @dev Only the immutable Router may call this function; approval is exact and cleared after success.
    /// @param venue Candidate Venue, which must equal `PROP_VENUE`.
    /// @param tokenIn Token supplied to the Venue.
    /// @param tokenOut Token sent to the recipient.
    /// @param amountIn Exact input amount to swap.
    /// @param minAmountOut Minimum acceptable output amount.
    /// @param deadline Latest timestamp at which the swap may execute.
    /// @param recipient Address receiving `tokenOut`.
    function exec(
        address venue,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 deadline,
        address recipient
    ) external onlyRouter nonReentrant {
        _validateVenue(venue);
        _setExactApproval(tokenIn, PROP_VENUE, amountIn);
        try IMantlePropAmmVenue(PROP_VENUE)
            .swap(tokenIn, tokenOut, amountIn, minAmountOut, recipient, deadline) returns (uint256) {}
        catch {
            revert AdapterExecutionFailed();
        }
        _clearApproval(tokenIn, PROP_VENUE);
    }

    /// @dev Reverts unless the Candidate uses the immutable Prop AMM Venue.
    /// @param venue Candidate Venue to validate.
    function _validateVenue(address venue) private view {
        if (venue != PROP_VENUE) revert NonCanonicalPropVenue(venue);
    }
}
