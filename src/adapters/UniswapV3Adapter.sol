// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseAdapter} from "./BaseAdapter.sol";
import {IUniswapV3Factory, IUniswapV3Pool, IQuoterV2, IV3SwapRouter} from "../interfaces/IUniswapV3.sol";

/// @title Uniswap V3 Adapter
/// @notice Quotes and executes exact-input swaps through canonical Uniswap V3 pools.
/// @dev One immutable Factory, QuoterV2, and SwapRouter02 suite serves every canonical Pool Candidate.
/// @dev `SWAP_ROUTER` must be a SwapRouter02; see `IV3SwapRouter`.
contract UniswapV3Adapter is BaseAdapter {
    /// @notice Canonical Uniswap V3 factory used to validate candidate pools.
    address public immutable V3_FACTORY;
    /// @notice QuoterV2 used to simulate exact-input swaps.
    address public immutable QUOTER_V2;
    /// @notice SwapRouter02 authorized to execute exact-input swaps.
    address public immutable SWAP_ROUTER;

    error InvalidV3Dependency(address dependency);
    error NonCanonicalV3Pool(address venue);
    error V3QuoteFailed(address venue);

    /// @notice Deploys an adapter bound to one Router and one canonical V3 deployment.
    /// @dev Nonzero dependencies are trusted as deployment invariants.
    /// @param router_ Router allowed to call `exec` and `rescueAsset`.
    /// @param factory_ Canonical Uniswap V3 factory used for pool validation.
    /// @param quoterV2_ QuoterV2 used for execution-time quotes.
    /// @param swapRouter_ SwapRouter02 used to execute winning swaps.
    constructor(address router_, address factory_, address quoterV2_, address swapRouter_) BaseAdapter(router_) {
        if (factory_ == address(0)) revert InvalidV3Dependency(factory_);
        if (quoterV2_ == address(0)) revert InvalidV3Dependency(quoterV2_);
        if (swapRouter_ == address(0)) revert InvalidV3Dependency(swapRouter_);
        V3_FACTORY = factory_;
        QUOTER_V2 = quoterV2_;
        SWAP_ROUTER = swapRouter_;
    }

    /// @notice Quotes an exact-input swap against a canonical V3 pool.
    /// @dev Uses a normal CALL because the canonical QuoterV2 implementation is not view.
    /// @param venue Candidate V3 pool to quote.
    /// @param tokenIn Token supplied to the pool.
    /// @param tokenOut Token expected from the pool.
    /// @param amountIn Exact input amount to quote.
    /// @return amountOut Expected output amount returned by QuoterV2.
    function quote(address venue, address tokenIn, address tokenOut, uint256 amountIn)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        uint24 poolFee = _validateCanonicalPool(venue, tokenIn, tokenOut);
        IQuoterV2.QuoteExactInputSingleParams memory params = IQuoterV2.QuoteExactInputSingleParams({
            tokenIn: tokenIn, tokenOut: tokenOut, amountIn: amountIn, fee: poolFee, sqrtPriceLimitX96: 0
        });
        try IQuoterV2(QUOTER_V2)
            .quoteExactInputSingle(params) returns (uint256 quotedAmount, uint160, uint32, uint256) {
            return quotedAmount;
        } catch {
            revert V3QuoteFailed(venue);
        }
    }

    /// @notice Executes an exact-input swap against a canonical V3 pool.
    /// @dev Only the immutable Router may call this function; token approval is exact and cleared afterward.
    /// @param venue Candidate V3 pool to execute against.
    /// @param tokenIn Token supplied to the pool.
    /// @param tokenOut Token sent to the recipient.
    /// @param amountIn Exact input amount to swap.
    /// @param minAmountOut Minimum acceptable output amount.
    /// @param recipient Address receiving tokenOut.
    function exec(
        address venue,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256, /* deadline */
        address recipient
    ) external onlyRouter nonReentrant {
        // `deadline` is unused: SwapRouter02 has no such field, and the Router already checked it.
        uint24 poolFee = _validateCanonicalPool(venue, tokenIn, tokenOut);
        IV3SwapRouter.ExactInputSingleParams memory params = IV3SwapRouter.ExactInputSingleParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            fee: poolFee,
            recipient: recipient,
            amountIn: amountIn,
            amountOutMinimum: minAmountOut,
            sqrtPriceLimitX96: 0
        });
        _setExactApproval(tokenIn, SWAP_ROUTER, amountIn);
        try IV3SwapRouter(SWAP_ROUTER).exactInputSingle(params) returns (uint256) {}
        catch {
            revert AdapterExecutionFailed();
        }
        _clearApproval(tokenIn, SWAP_ROUTER);
    }

    /// @dev Validates that a candidate is the canonical pool for the requested pair and fee.
    /// @param venue Candidate V3 pool.
    /// @param tokenIn Requested input token.
    /// @param tokenOut Requested output token.
    /// @return poolFee Canonical pool fee tier in hundredths of a basis point.
    function _validateCanonicalPool(address venue, address tokenIn, address tokenOut)
        internal
        view
        returns (uint24 poolFee)
    {
        if (venue == address(0) || venue.code.length == 0) revert NonCanonicalV3Pool(venue);

        try IUniswapV3Pool(venue).fee() returns (uint24 value) {
            poolFee = value;
        } catch {
            revert NonCanonicalV3Pool(venue);
        }

        if (IUniswapV3Factory(V3_FACTORY).getPool(tokenIn, tokenOut, poolFee) != venue) {
            revert NonCanonicalV3Pool(venue);
        }
    }
}
