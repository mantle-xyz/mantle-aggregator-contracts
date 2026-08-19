// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseAdapter} from "./BaseAdapter.sol";
import {
    IUniswapV3Factory,
    IUniswapV3Pool,
    IUniswapV3PeripheryImmutableState,
    IQuoterV2,
    ISwapRouter
} from "../interfaces/IUniswapV3.sol";

/// @title Uniswap V3 swap-source adapter
/// @notice Quotes and executes exact-input swaps through canonical Uniswap V3 pools.
/// @dev The factory, QuoterV2, and SwapRouter are immutable and must share the same factory.
contract UniswapV3Adapter is BaseAdapter {
    /// @notice Canonical Uniswap V3 factory used to validate candidate pools.
    address public immutable V3_FACTORY;
    /// @notice QuoterV2 used to simulate exact-input swaps.
    address public immutable QUOTER_V2;
    /// @notice SwapRouter authorized to execute exact-input swaps.
    address public immutable SWAP_ROUTER;

    error InvalidV3Dependency(address dependency);
    error V3FactoryMismatch(address dependency, address expectedFactory, address actualFactory);
    error NonCanonicalV3Pool(address venue);
    error V3QuoteFailed(address venue);

    /// @notice Deploys an adapter bound to one Router and one canonical V3 deployment.
    /// @dev Reverts unless QuoterV2 and SwapRouter expose the configured factory through `factory()`.
    /// @param router_ Router that is allowed to call `exec`.
    /// @param factory_ Canonical Uniswap V3 factory used for pool validation.
    /// @param quoterV2_ QuoterV2 used for execution-time quotes.
    /// @param swapRouter_ SwapRouter used to execute winning swaps.
    constructor(address router_, address factory_, address quoterV2_, address swapRouter_) BaseAdapter(router_) {
        if (factory_ == address(0) || factory_.code.length == 0) {
            revert InvalidV3Dependency(factory_);
        }
        if (quoterV2_ == address(0) || quoterV2_.code.length == 0) {
            revert InvalidV3Dependency(quoterV2_);
        }
        if (swapRouter_ == address(0) || swapRouter_.code.length == 0) {
            revert InvalidV3Dependency(swapRouter_);
        }
        _validatePeripheryFactory(quoterV2_, factory_);
        _validatePeripheryFactory(swapRouter_, factory_);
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
    /// @param deadline Latest timestamp at which the swap may execute.
    /// @param recipient Address receiving tokenOut.
    function exec(
        address venue,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 deadline,
        address recipient
    ) external onlyRouter nonReentrant {
        uint24 poolFee = _validateCanonicalPool(venue, tokenIn, tokenOut);
        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter.ExactInputSingleParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            fee: poolFee,
            recipient: recipient,
            deadline: deadline,
            amountIn: amountIn,
            amountOutMinimum: minAmountOut,
            sqrtPriceLimitX96: 0
        });
        _setExactApproval(tokenIn, SWAP_ROUTER, amountIn);
        try ISwapRouter(SWAP_ROUTER).exactInputSingle(params) returns (uint256) {}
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

    /// @dev Validates that a V3 periphery dependency uses the configured canonical factory.
    /// @param dependency QuoterV2 or SwapRouter deployment to validate.
    /// @param expectedFactory Factory configured for this adapter.
    function _validatePeripheryFactory(address dependency, address expectedFactory) private view {
        address actualFactory;
        try IUniswapV3PeripheryImmutableState(dependency).factory() returns (address value) {
            actualFactory = value;
        } catch {
            revert InvalidV3Dependency(dependency);
        }
        if (actualFactory != expectedFactory) {
            revert V3FactoryMismatch(dependency, expectedFactory, actualFactory);
        }
    }
}
