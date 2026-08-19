// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseAdapter} from "./BaseAdapter.sol";
import {IMantlePropAmmFactory, IMantlePropAmmPool} from "../interfaces/IPropAMM.sol";

/// @title Mantle Prop AMM swap-source Adapter
/// @notice Quotes and executes exact-input swaps through the Factory's current Active Pool.
/// @dev The Factory is immutable; every quote and execution revalidates the venue against it.
contract PropAMMAdapter is BaseAdapter {
    /// @notice Canonical Mantle Prop AMM Factory used to validate candidate pools.
    address public immutable FACTORY;

    error InvalidFactory(address factory);
    error NonCanonicalPropPool(address venue);
    error PropQuoteFailed(address venue);

    /// @notice Deploys an Adapter bound to one Router and one canonical Prop AMM Factory.
    /// @param router_ Router that is allowed to call `exec` and `rescueAsset`.
    /// @param factory_ Canonical Factory used for pool discovery and identity validation.
    constructor(address router_, address factory_) BaseAdapter(router_) {
        if (factory_ == address(0) || factory_.code.length == 0) revert InvalidFactory(factory_);
        FACTORY = factory_;
    }

    /// @notice Quotes an exact-input swap against the current canonical Active Pool.
    /// @param venue Candidate Prop AMM Pool.
    /// @param tokenIn Token supplied to the Pool.
    /// @param tokenOut Token expected from the Pool.
    /// @param amountIn Exact input amount to quote.
    /// @return amountOut Expected output reported by the Pool.
    function quote(address venue, address tokenIn, address tokenOut, uint256 amountIn)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        _validateCanonicalVenue(venue, tokenIn, tokenOut);
        try IMantlePropAmmPool(venue)
            .quoteExactInput(tokenIn, amountIn) returns (uint256 quotedAmount, uint32, bytes32) {
            return quotedAmount;
        } catch {
            revert PropQuoteFailed(venue);
        }
    }

    /// @notice Executes an exact-input swap against the current canonical Active Pool.
    /// @dev Only the immutable Router may call this function; approval is exact and cleared after success.
    /// @param venue Candidate Prop AMM Pool.
    /// @param tokenIn Token supplied to the Pool.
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
        _validateCanonicalVenue(venue, tokenIn, tokenOut);
        _setExactApproval(tokenIn, venue, amountIn);
        try IMantlePropAmmPool(venue)
            .swapExactInput(tokenIn, amountIn, minAmountOut, deadline, recipient) returns (uint256) {}
        catch {
            revert AdapterExecutionFailed();
        }
        _clearApproval(tokenIn, venue);
    }

    /// @dev Resolves the canonical Active Pool for the unordered token pair and matches it to `venue`.
    /// @param venue Candidate Prop AMM Pool.
    /// @param tokenIn Requested input token.
    /// @param tokenOut Requested output token.
    function _validateCanonicalVenue(address venue, address tokenIn, address tokenOut) internal view {
        if (venue == address(0) || venue.code.length == 0) revert NonCanonicalPropPool(venue);

        (address activePool,) = IMantlePropAmmFactory(FACTORY).resolveActivePool(tokenIn, tokenOut);
        if (activePool != venue) revert NonCanonicalPropPool(venue);
    }
}
