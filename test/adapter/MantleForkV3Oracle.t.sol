// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {VmSafe} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MantleForkOracleBase, IAdapterRegistry} from "./MantleForkOracleBase.sol";
import {V3Executor, V3Quoter} from "../../src/adapter/V3Adapter.sol";
import {AdapterBase} from "../../src/adapter/AdapterBase.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {BoundedCall} from "../../src/engine/libraries/BoundedCall.sol";
import {SwapRequest} from "../../src/interfaces/RouterTypes.sol";

/// @dev Uniswap v3-periphery QuoterV2 ABI, shared by the PancakeSwap-v3 style forks.
interface IV3OracleQuoterV2 {
    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactInputSingle(QuoteExactInputSingleParams memory params)
        external
        returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);
}

/// @dev Original v3-periphery SwapRouter ABI (deadline inside the struct).
interface IV3OracleSwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @dev Uniswap SwapRouter02 ABI (no deadline field).
interface IV3OracleSwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

interface IV3OraclePeriphery {
    function factory() external view returns (address);
    function deployer() external view returns (address);
}

interface IV3OracleFactory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
    function poolDeployer() external view returns (address);
}

interface IV3OracleLmPool {
    function lmPool() external view returns (address);
}

/// @dev PancakeSwap-v3 LM pool hooks the pool calls during swaps.
interface IV3OracleLmHook {
    function crossLmTick(int24 tick, bool zeroForOne) external;
    function accumulateReward(uint32 currTimestamp) external;
}

/// @dev Compares V3Quoter/V3Executor with each deployment's official QuoterV2 and SwapRouter on the pinned fork.
contract AdapterMantleForkV3OracleTest is MantleForkOracleBase {
    uint160 private constant MIN_LIMIT = 4295128740;
    uint256 private constant OKU_MAX_FILL = 238400755;
    uint256 private constant OKU_MAX_FILL_OUT = 338080672551163473345;

    struct Venue {
        address factory;
        bytes4 callback;
        address quoterV2;
        address swapRouter;
        bool router02;
        bool pancake;
    }

    Venue private venue;
    V3Quoter private quoter;
    V3Executor private executor;
    uint16 private id;

    function _agni() private pure returns (Venue memory) {
        return Venue(
            0x25780dc8Fc3cfBD75F33bFDAB65e969b603b2035,
            bytes4(keccak256("agniSwapCallback(int256,int256,bytes)")),
            0xc4aaDc921E1cdb66c5300Bc158a313292923C0cb,
            0x319B69888b0d11cEC22caA5034e25FfFBDc88421,
            false,
            true
        );
    }

    function _fluxion() private pure returns (Venue memory) {
        return Venue(
            0xF883162Ed9c7E8EF604214c964c678E40c9B737C,
            bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)")),
            0x3E4eE18Ac7280813236a1EB850679Da5322E14CE,
            0x5628a59dF0ECAC3f3171f877A94bEb26BA6DFAa0,
            false,
            false
        );
    }

    function _oku() private pure returns (Venue memory) {
        return Venue(
            0x0d922Fb1Bc191F64970ac40376643808b4B74Df9,
            bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)")),
            0xdD489C75be1039ec7d843A6aC2Fd658350B067Cf,
            0x738fD6d10bCc05c230388B4027CAd37f82fe2AF2,
            true,
            false
        );
    }

    function _fusionX() private pure returns (Venue memory) {
        return Venue(
            0x530d2766D1988CC1c000C8b7d00334c14B69AD71,
            bytes4(keccak256("fusionXV3SwapCallback(int256,int256,bytes)")),
            0x90f72244294E7c5028aFd6a96E18CC2c1E913995,
            0x5989FB161568b9F133eDf5Cf6787f5597762797F,
            false,
            true
        );
    }

    function _setup(Venue memory v) private {
        _fork();
        _assertBindings(v);
        venue = v;
        quoter = new V3Quoter(v.factory, v.callback);
        executor = new V3Executor(v.factory, v.callback);
        id = _register(address(executor), address(quoter), IAdapterRegistry.QuoteMode.SANDBOX_CALL);
    }

    function testForkV3ReferenceBindings() public {
        _fork();
        Venue[4] memory venues = [_agni(), _fluxion(), _oku(), _fusionX()];
        for (uint256 i; i < venues.length; ++i) {
            _assertBindings(venues[i]);
        }
    }

    /// @dev The official QuoterV2 and SwapRouter are trusted as references only when bound to the adapter's factory.
    function _assertBindings(Venue memory v) private view {
        assertEq(IV3OraclePeriphery(v.quoterV2).factory(), v.factory);
        assertEq(IV3OraclePeriphery(v.swapRouter).factory(), v.factory);
        if (v.pancake) {
            address deployer = IV3OracleFactory(v.factory).poolDeployer();
            assertEq(IV3OraclePeriphery(v.quoterV2).deployer(), deployer);
            assertEq(IV3OraclePeriphery(v.swapRouter).deployer(), deployer);
        }
    }

    /// @dev Agni USDC/WMNT 500; for 1e8 USDC QuoterV2 reports 45 initialized ticks crossed.
    function testForkV3OracleAgni() public {
        _setup(_agni());
        _case(USDC, WMNT, 500, 1e6);
        _case(USDC, WMNT, 500, 1e7);
        _pinned(USDC, WMNT, 500, 1e8, 176164894330712159606, 45);
        _case(WMNT, USDC, 500, 1e17);
        _case(WMNT, USDC, 500, 1e19);
        _pinned(WMNT, USDC, 500, 1e21, 547112270, 18);
    }

    /// @dev Fluxion USDC/WMNT 3000.
    function testForkV3OracleFluxion() public {
        _setup(_fluxion());
        _case(USDC, WMNT, 3000, 1e6);
        _case(USDC, WMNT, 3000, 1e8);
        _pinned(USDC, WMNT, 3000, 1e9, 486509224951292314899, 3);
        _case(WMNT, USDC, 3000, 1e18);
        _case(WMNT, USDC, 3000, 1e20);
        _pinned(WMNT, USDC, 3000, 1e22, 341363712, 1);
    }

    /// @dev Oku USDC/WMNT 3000; the WMNT->USDC side holds less than 0.18 WMNT of depth at this block.
    function testForkV3OracleOku() public {
        _setup(_oku());
        _case(USDC, WMNT, 3000, 1e6);
        _pinned(USDC, WMNT, 3000, 1e8, 165119570397243725885, 1);
        _pinned(USDC, WMNT, 3000, OKU_MAX_FILL, OKU_MAX_FILL_OUT, 3);
        _case(WMNT, USDC, 3000, 1e14);
        _case(WMNT, USDC, 3000, 1e16);
        _pinned(WMNT, USDC, 3000, 17e16, 92609, 0);
        vm.expectRevert(AdapterBase.IncompleteInput.selector);
        quoter.quoteExactIn(WMNT, USDC, 18e16, abi.encodePacked(uint24(3000)));
    }

    /// @dev FusionX USDC/WMNT 500.
    function testForkV3OracleFusionX() public {
        _setup(_fusionX());
        _case(USDC, WMNT, 500, 1e6);
        _case(USDC, WMNT, 500, 1e7);
        _pinned(USDC, WMNT, 500, 1e8, 175511335383128876863, 52);
        _case(WMNT, USDC, 500, 1e17);
        _case(WMNT, USDC, 500, 1e19);
        _case(WMNT, USDC, 500, 1e20);
    }

    /// @dev FusionX USDT/WMNT 500 calls its live LM hook on every crossed tick; QuoterV2 reports 157 and 13
    ///      initialized ticks crossed for the pinned amounts, while our Router leg drives 156 and 13 crossLmTick calls.
    function testForkV3OracleFusionXLmHook() public {
        _setup(_fusionX());
        address pool = IV3OracleFactory(venue.factory).getPool(USDT, WMNT, 500);
        address lm = IV3OracleLmPool(pool).lmPool();
        assertTrue(lm != address(0));
        _case(USDT, WMNT, 500, 1e6);
        _case(USDT, WMNT, 500, 1e8);
        _pinned(USDT, WMNT, 500, 1e9, 1646204889507068020820, 157);
        _lmHookCalls(USDT, WMNT, 1e9, lm, 1646204889507068020820, 156);
        _case(WMNT, USDT, 500, 1e18);
        _pinned(WMNT, USDT, 500, 1e20, 55018567, 13);
        _lmHookCalls(WMNT, USDT, 1e20, lm, 55018567, 13);
        _case(WMNT, USDT, 500, 1e21);
    }

    /// @dev One unit above the pool's fillable depth the adapter rejects, while the official QuoterV2 under-fills.
    ///      The fill at OKU_MAX_FILL itself is pinned by testForkV3OracleOku.
    function testForkV3OracleOkuPartialFillBoundary() public {
        _setup(_oku());
        uint256 amount = OKU_MAX_FILL + 1;
        bytes memory data = abi.encodePacked(uint24(3000));
        vm.expectRevert(AdapterBase.IncompleteInput.selector);
        quoter.quoteExactIn(USDC, WMNT, amount, data);

        uint256 snap = vm.snapshotState();
        _expectSwapRevert(
            USDC,
            WMNT,
            amount,
            _route(USDC, WMNT, id, data, false),
            abi.encodeWithSelector(RouterEngine.InexactInput.selector)
        );
        vm.revertToState(snap);
        _expectSwapRevert(
            USDC,
            WMNT,
            amount,
            _route(USDC, WMNT, id, data, true),
            abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, 0, id)
        );
        vm.revertToStateAndDelete(snap);

        (uint256 refOut, uint160 sqrtAfter,,) = IV3OracleQuoterV2(venue.quoterV2)
            .quoteExactInputSingle(IV3OracleQuoterV2.QuoteExactInputSingleParams(USDC, WMNT, amount, 3000, 0));
        assertEq(refOut, OKU_MAX_FILL_OUT);
        assertEq(sqrtAfter, MIN_LIMIT);
    }

    /// @dev V3Quoter writes transient state, so a STATIC registration makes the JIT quote fail closed. The
    ///      SANDBOX_CALL registration of the same pair first pays the official quote on the same JIT route.
    ///      The write halts the STATICCALL, which consumes the whole uncapped baseline forward, so the
    ///      failure reports as InsufficientQuoteGas rather than QuoteFailed.
    function testForkV3StaticRegistrationFailsClosed() public {
        _setup(_agni());
        bytes memory data = abi.encodePacked(uint24(500));
        uint256 snap = vm.snapshotState();
        (uint256 refQuote,,,) = IV3OracleQuoterV2(venue.quoterV2)
            .quoteExactInputSingle(IV3OracleQuoterV2.QuoteExactInputSingleParams(USDC, WMNT, 1e6, 500, 0));
        vm.revertToState(snap);
        assertEq(_routerSwap(USDC, WMNT, 1e6, id, data, true), refQuote);
        vm.revertToStateAndDelete(snap);

        uint16 staticId =
            _registerWithGas(address(executor), address(quoter), IAdapterRegistry.QuoteMode.STATIC, 1_000_000);
        _expectSwapRevert(
            USDC,
            WMNT,
            1e6,
            _route(USDC, WMNT, staticId, data, true),
            abi.encodeWithSelector(BoundedCall.InsufficientQuoteGas.selector)
        );
    }

    /// @dev Our quote equals QuoterV2; from one snapshot, our fixed route and the official router both pay out the
    ///      quote and move exactly `amount` of input into the pool.
    function _case(address input, address output, uint24 fee, uint256 amount)
        private
        returns (uint256 quoted, uint32 ticks)
    {
        bytes memory data = abi.encodePacked(fee);
        address pool = IV3OracleFactory(venue.factory).getPool(input, output, fee);
        uint256 snap = vm.snapshotState();

        uint256 refQuote;
        (refQuote,, ticks,) = IV3OracleQuoterV2(venue.quoterV2)
            .quoteExactInputSingle(IV3OracleQuoterV2.QuoteExactInputSingleParams(input, output, amount, fee, 0));
        vm.revertToState(snap);
        quoted = quoter.quoteExactIn(input, output, amount, data);
        assertEq(quoted, refQuote);
        assertGt(quoted, 0);
        vm.revertToState(snap);

        uint256 poolBefore = IERC20(input).balanceOf(pool);
        assertEq(_routerSwap(input, output, amount, id, data, false), quoted);
        assertEq(IERC20(input).balanceOf(pool) - poolBefore, amount);
        vm.revertToState(snap);

        deal(input, REF_USER, amount);
        uint256 outBefore = IERC20(output).balanceOf(REF_RECIPIENT);
        vm.startPrank(REF_USER);
        IERC20(input).approve(venue.swapRouter, amount);
        uint256 refOut = venue.router02
            ? IV3OracleSwapRouter02(venue.swapRouter)
                .exactInputSingle(
                    IV3OracleSwapRouter02.ExactInputSingleParams(input, output, fee, REF_RECIPIENT, amount, 0, 0)
                )
            : IV3OracleSwapRouter(venue.swapRouter)
                .exactInputSingle(
                    IV3OracleSwapRouter.ExactInputSingleParams(
                        input, output, fee, REF_RECIPIENT, block.timestamp + 60, amount, 0, 0
                    )
                );
        vm.stopPrank();
        assertEq(refOut, quoted);
        assertEq(IERC20(output).balanceOf(REF_RECIPIENT) - outBefore, quoted);
        assertEq(IERC20(input).balanceOf(pool) - poolBefore, amount);
        vm.revertToStateAndDelete(snap);
    }

    function _pinned(address input, address output, uint24 fee, uint256 amount, uint256 out, uint32 ticks) private {
        (uint256 quoted, uint32 crossed) = _case(input, output, fee, amount);
        assertEq(quoted, out);
        assertEq(crossed, ticks);
    }

    /// @dev Records our fixed Router leg and counts the LM hook calls it drives; every call into the LM pool must be
    ///      one of the two PancakeV3 hook selectors.
    function _lmHookCalls(address input, address output, uint256 amount, address lm, uint256 out, uint256 crosses)
        private
    {
        bytes memory data = abi.encodePacked(uint24(500));
        uint256 snap = vm.snapshotState();
        deal(input, USER, amount);
        uint256 before = IERC20(output).balanceOf(RECIPIENT);
        vm.startStateDiffRecording();
        _swap(input, output, amount, 1, _route(input, output, id, data, false));
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertEq(IERC20(output).balanceOf(RECIPIENT) - before, out);
        vm.revertToStateAndDelete(snap);

        uint256 calls;
        uint256 crossed;
        uint256 accumulated;
        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.AccountAccess memory a = accesses[i];
            if (a.account != lm || a.kind != VmSafe.AccountAccessKind.Call) continue;
            ++calls;
            bytes4 selector = bytes4(a.data);
            if (selector == IV3OracleLmHook.crossLmTick.selector) ++crossed;
            else if (selector == IV3OracleLmHook.accumulateReward.selector) ++accumulated;
        }
        assertEq(crossed, crosses);
        assertEq(accumulated, 1);
        assertEq(calls, crossed + accumulated);
    }

    function _expectSwapRevert(address input, address output, uint256 amount, bytes memory route, bytes memory reason)
        private
    {
        deal(input, USER, amount);
        bytes32 version = router.executionVersion();
        vm.startPrank(USER);
        IERC20(input).approve(address(router), amount);
        vm.expectRevert(reason);
        router.swap(SwapRequest(input, output, amount, 1, RECIPIENT, block.timestamp + 60, spot, version), route);
        vm.stopPrank();
    }
}
