// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MantleForkOracleBase, IAdapterRegistry} from "./MantleForkOracleBase.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MoeLBExecutor, MoeLBQuoter} from "../../src/adapter/MoeLBAdapter.sol";
import {AdapterBase} from "../../src/adapter/AdapterBase.sol";
import {RouterEngine} from "../../src/engine/RouterEngine.sol";
import {SwapRequest} from "../../src/interfaces/RouterTypes.sol";
import {AdapterHarness} from "./AdapterFixtures.sol";

/// @dev Official Merchant Moe classic router, used as an independent reference.
interface IMoeRouterRef {
    function factory() external view returns (address);
    function getAmountsOut(uint256 amountIn, address[] calldata path) external view returns (uint256[] memory);
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory);
}

interface IMoeFactoryRef {
    function getPair(address, address) external view returns (address);
}

interface IMoePairRef {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function swap(uint256, uint256, address, bytes calldata) external;
}

interface ILBFactoryRef {
    struct LBPairInformation {
        uint16 binStep;
        address LBPair;
        bool createdByOwner;
        bool ignoredForRouting;
    }

    function getLBPairInformation(address, address, uint256) external view returns (LBPairInformation memory);
}

interface ILBPairRef {
    function getTokenX() external view returns (address);
    function getReserves() external view returns (uint128 reserveX, uint128 reserveY);
    function getActiveId() external view returns (uint24);
    function getBin(uint24 id) external view returns (uint128 binReserveX, uint128 binReserveY);
    function getSwapOut(uint128 amountIn, bool swapForY)
        external
        view
        returns (uint128 amountInLeft, uint128 amountOut, uint128 fee);
    function getSwapIn(uint128 amountOut, bool swapForY)
        external
        view
        returns (uint128 amountIn, uint128 amountOutLeft, uint128 fee);
}

/// @dev Official LB 2.2 router, used as an independent reference.
interface ILBRouterRef {
    enum Version {
        V1,
        V2,
        V2_1,
        V2_2
    }

    struct Path {
        uint256[] pairBinSteps;
        Version[] versions;
        address[] tokenPath;
    }

    function getFactory() external view returns (address);
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        Path memory path,
        address to,
        uint256 deadline
    ) external returns (uint256 amountOut);
}

/// @dev Compares the Moe classic and LB 2.2 adapters with Merchant Moe's official periphery on the pinned fork.
///      Every comparison leg starts from the same snapshot.
contract AdapterMantleForkMoeOracleTest is MantleForkOracleBase {
    address internal constant CLASSIC_FACTORY = 0x5bEf015CA9424A7C07B68490616a4C1F094BEdEc;
    address internal constant LB_FACTORY = 0xa6630671775c4EA2743840F9A5016dCf2A104054;
    address internal constant MOE_ROUTER = 0xeaEE7EE68874218c3558b40063c42B82D3E7232a;
    address internal constant LB_ROUTER = 0x013e138EF6008ae5FDFDE29700e3f2Bc61d21E3a;

    MoeClassicQuoter internal cq;
    uint16 internal cid;
    MoeLBQuoter internal lq;
    MoeLBExecutor internal lx;
    uint16 internal lid;

    function _setup() internal {
        _fork();
        assertEq(IMoeRouterRef(MOE_ROUTER).factory(), CLASSIC_FACTORY);
        assertEq(ILBRouterRef(LB_ROUTER).getFactory(), LB_FACTORY);
        cq = new MoeClassicQuoter(CLASSIC_FACTORY);
        cid = _registerWithGas(
            address(new MoeClassicExecutor(CLASSIC_FACTORY)), address(cq), IAdapterRegistry.QuoteMode.STATIC, 200_000
        );
        lq = new MoeLBQuoter(LB_FACTORY);
        lx = new MoeLBExecutor(LB_FACTORY);
        lid = _registerWithGas(address(lx), address(lq), IAdapterRegistry.QuoteMode.STATIC, 1_000_000);
    }

    /// @dev The factories resolve every pair this suite uses: classic pairs with sorted tokens, LB pairs with the
    ///      requested bin step and open for routing.
    function testForkReferenceBindings() public {
        _setup();
        _classicBinding(WMNT, USDC);
        _classicBinding(USDT, WMNT);
        _classicBinding(WMNT, METH);
        _lbBinding(WMNT, USDT, 15);
        _lbBinding(WMNT, WETH, 10);
        _lbBinding(USDC, USDT, 1);
    }

    function _classicBinding(address a, address b) internal view {
        address pair = IMoeFactoryRef(CLASSIC_FACTORY).getPair(a, b);
        assertTrue(pair != address(0));
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        assertEq(IMoePairRef(pair).token0(), t0);
        assertEq(IMoePairRef(pair).token1(), t1);
    }

    function _lbBinding(address a, address b, uint16 binStep) internal view {
        ILBFactoryRef.LBPairInformation memory info = ILBFactoryRef(LB_FACTORY).getLBPairInformation(a, b, binStep);
        assertTrue(info.LBPair != address(0));
        assertEq(info.binStep, binStep);
        assertFalse(info.ignoredForRouting);
    }

    // ------------------------------------------------------------------ classic

    function testForkClassicWmntUsdc() public {
        _setup();
        assertEq(_classicDirection(WMNT, USDC, 1e18), 551885);
        assertEq(_classicDirection(USDC, WMNT, 1e6), 1786775011072819078);
    }

    function testForkClassicUsdtWmnt() public {
        _setup();
        assertEq(_classicDirection(USDT, WMNT, 1e6), 1798542003822056126);
        assertEq(_classicDirection(WMNT, USDT, 1e18), 549305);
    }

    function testForkClassicWmntMeth() public {
        _setup();
        assertEq(_classicDirection(WMNT, METH, 1e18), 202678326654257);
        assertEq(_classicDirection(METH, WMNT, 1e15), 4872483054616907968);
    }

    /// @dev Scope: with one candidate the Engine picks it whatever it quotes, so this does not test selection. It
    ///      proves the STATIC classic quote succeeds within the registered quote gas and JIT execution pays it.
    function testForkClassicJitSingleCandidate() public {
        _setup();
        uint256 q = cq.quoteExactIn(WMNT, USDC, 1e18, "");
        assertEq(q, IMoeRouterRef(MOE_ROUTER).getAmountsOut(1e18, _path(WMNT, USDC))[1]);
        assertEq(_routerSwap(WMNT, USDC, 1e18, cid, "", true), q);
    }

    /// @dev Moe pairs store uint112 reserves: type(uint112).max - reserveIn is the largest admissible input.
    function testForkClassicUint112Boundary() public {
        _setup();
        address pair = IMoeFactoryRef(CLASSIC_FACTORY).getPair(WMNT, USDC);
        (uint256 rIn,, bool zeroForOne) = _classicReserves(pair, WMNT);
        uint256 maxIn = type(uint112).max - rIn;
        uint256 q = cq.quoteExactIn(WMNT, USDC, maxIn, "");
        assertEq(q, IMoeRouterRef(MOE_ROUTER).getAmountsOut(maxIn, _path(WMNT, USDC))[1]);
        uint256 s = vm.snapshotState();
        _payPair(pair, WMNT, maxIn);
        IMoePairRef(pair).swap(zeroForOne ? 0 : q, zeroForOne ? q : 0, REF_RECIPIENT, "");
        vm.revertToStateAndDelete(s);

        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        cq.quoteExactIn(WMNT, USDC, maxIn + 1, "");
        uint256 ref = IMoeRouterRef(MOE_ROUTER).getAmountsOut(maxIn + 1, _path(WMNT, USDC))[1];
        _payPair(pair, WMNT, maxIn + 1);
        vm.expectRevert(bytes("Moe: OVERFLOW"));
        IMoePairRef(pair).swap(zeroForOne ? 0 : ref, zeroForOne ? ref : 0, REF_RECIPIENT, "");
    }

    /// @dev Checks a small size and about 1%, 10% and 50% of the input reserve; returns the small-size quote.
    function _classicDirection(address input, address output, uint256 small) internal returns (uint256 qSmall) {
        address pair = IMoeFactoryRef(CLASSIC_FACTORY).getPair(input, output);
        (uint256 rIn,, bool zeroForOne) = _classicReserves(pair, input);
        qSmall = _classicCase(pair, input, output, small, zeroForOne);
        _classicCase(pair, input, output, rIn / 100, zeroForOne);
        _classicCase(pair, input, output, rIn / 10, zeroForOne);
        _classicCase(pair, input, output, rIn / 2, zeroForOne);
    }

    /// @dev Quote equals MoeRouter.getAmountsOut, our route and the official swap pay it, and the raw pair
    ///      accepts exactly it (its K check rejects one more wei).
    function _classicCase(address pair, address input, address output, uint256 amount, bool zeroForOne)
        internal
        returns (uint256 q)
    {
        q = cq.quoteExactIn(input, output, amount, "");
        assertEq(q, IMoeRouterRef(MOE_ROUTER).getAmountsOut(amount, _path(input, output))[1]);
        uint256 s = vm.snapshotState();
        assertEq(_routerSwap(input, output, amount, cid, "", false), q);
        vm.revertToState(s);
        assertEq(_officialClassic(input, output, amount), q);
        vm.revertToState(s);
        _payPair(pair, input, amount);
        IMoePairRef(pair).swap(zeroForOne ? 0 : q, zeroForOne ? q : 0, REF_RECIPIENT, "");
        vm.revertToState(s);
        _payPair(pair, input, amount);
        vm.expectRevert(bytes("Moe: K"));
        IMoePairRef(pair).swap(zeroForOne ? 0 : q + 1, zeroForOne ? q + 1 : 0, REF_RECIPIENT, "");
        vm.revertToStateAndDelete(s);
    }

    function _officialClassic(address input, address output, uint256 amount) internal returns (uint256) {
        deal(input, REF_USER, amount);
        uint256 before = IERC20(output).balanceOf(REF_RECIPIENT);
        vm.startPrank(REF_USER);
        IERC20(input).approve(MOE_ROUTER, amount);
        IMoeRouterRef(MOE_ROUTER)
            .swapExactTokensForTokens(amount, 0, _path(input, output), REF_RECIPIENT, block.timestamp);
        vm.stopPrank();
        return IERC20(output).balanceOf(REF_RECIPIENT) - before;
    }

    function _payPair(address pair, address input, uint256 amount) internal {
        deal(input, REF_USER, amount);
        vm.prank(REF_USER);
        IERC20(input).transfer(pair, amount);
    }

    function _classicReserves(address pair, address input)
        internal
        view
        returns (uint256 rIn, uint256 rOut, bool zeroForOne)
    {
        (uint112 r0, uint112 r1,) = IMoePairRef(pair).getReserves();
        zeroForOne = IMoePairRef(pair).token0() == input;
        (rIn, rOut) = zeroForOne ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    function _path(address a, address b) internal pure returns (address[] memory p) {
        p = new address[](2);
        (p[0], p[1]) = (a, b);
    }

    // ------------------------------------------------------------------ LB

    /// @dev One raw WMNT unit is entirely consumed as fees. The pool quotes zero but rejects swap.
    function testForkLBRejectsZeroOutputQuoteAndRollsBackRouterFunding() public {
        _setup();
        address pair = _lbPair(WMNT, USDT, 15);
        (uint128 left, uint128 out, uint128 fee) = ILBPairRef(pair).getSwapOut(1, ILBPairRef(pair).getTokenX() == WMNT);
        assertEq(left, 0);
        assertEq(out, 0);
        assertEq(fee, 1);
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        lq.quoteExactIn(WMNT, USDT, 1, hex"000f");

        AdapterHarness harness = new AdapterHarness();
        deal(WMNT, address(harness), 1);
        assertEq(
            harness.executeExpectingRevert(address(lx), WMNT, USDT, 1, hex"000f"),
            abi.encodeWithSignature("LBPair__InsufficientAmountOut()")
        );

        deal(WMNT, USER, 1);
        vm.prank(USER);
        IERC20(WMNT).approve(address(router), 1);
        SwapRequest memory request =
            SwapRequest(WMNT, USDT, 1, 0, RECIPIENT, block.timestamp + 60, spot, router.executionVersion());
        uint256 poolInput = IERC20(WMNT).balanceOf(pair);
        uint256 poolOutput = IERC20(USDT).balanceOf(pair);
        uint256 recipientOutput = IERC20(USDT).balanceOf(RECIPIENT);
        uint256 engineInput = IERC20(WMNT).balanceOf(address(engine));
        uint256 routerInput = IERC20(WMNT).balanceOf(address(router));
        for (uint256 i; i < 2; ++i) {
            bool jit = i == 0;
            bytes memory route = _route(WMNT, USDT, lid, hex"000f", jit);
            bytes memory expected = jit
                ? abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, uint16(0), lid)
                : abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(0), lid);
            vm.prank(USER);
            vm.expectRevert(expected);
            router.swap(request, route);
            assertEq(IERC20(WMNT).balanceOf(USER), 1);
            assertEq(IERC20(WMNT).allowance(USER, address(router)), 1);
            assertEq(IERC20(WMNT).balanceOf(pair), poolInput);
            assertEq(IERC20(USDT).balanceOf(pair), poolOutput);
            assertEq(IERC20(USDT).balanceOf(RECIPIENT), recipientOutput);
            assertEq(IERC20(WMNT).balanceOf(address(engine)), engineInput);
            assertEq(IERC20(WMNT).balanceOf(address(router)), routerInput);
        }
    }

    function testForkLBWmntUsdtBs15() public {
        _setup();
        assertEq(_lbDirection(WMNT, USDT, 15, 185e18), 101547192);
        assertEq(_lbDirection(USDT, WMNT, 15, 310e6), 530912383223193825890);
    }

    function testForkLBWmntWethBs10() public {
        _setup();
        assertEq(_lbDirection(WMNT, WETH, 10, 2450e18), 537715164601178577);
        assertEq(_lbDirection(WETH, WMNT, 10, 1.79e18), 7878778605233696614313);
    }

    /// @dev Beyond the depth of the shallow USDC/USDT binStep-1 pair: the quoter rejects partial fill, the executor
    ///      surfaces the pair's own LBPair__OutOfLiquidity, and both routes revert rather than under-fill.
    function testForkLBInsufficientLiquidity() public {
        _setup();
        address pair = _lbPair(USDC, USDT, 1);
        assertEq(ILBPairRef(pair).getTokenX(), USDC);
        (, uint128 reserveY) = ILBPairRef(pair).getReserves();
        (uint128 full,,) = ILBPairRef(pair).getSwapIn(reserveY, true);
        uint256 amount = uint256(full) + full / 10;
        bytes memory data = abi.encodePacked(uint16(1));
        vm.expectRevert(AdapterBase.IncompleteInput.selector);
        lq.quoteExactIn(USDC, USDT, amount, data);
        uint256 s = vm.snapshotState();
        AdapterHarness harness = new AdapterHarness();
        deal(USDC, address(harness), amount);
        assertEq(
            harness.executeExpectingRevert(address(lx), USDC, USDT, amount, data),
            abi.encodeWithSignature("LBPair__OutOfLiquidity()")
        );
        vm.revertToState(s);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(0), lid));
        this.routerSwapExternal(USDC, USDT, amount, lid, data);
        vm.revertToStateAndDelete(s);
        vm.expectRevert(bytes4(keccak256("LBPair__OutOfLiquidity()")));
        this.officialLBExternal(USDC, USDT, amount, 1);
    }

    function routerSwapExternal(address input, address output, uint256 amount, uint16 id, bytes memory data) external {
        require(msg.sender == address(this));
        _routerSwap(input, output, amount, id, data, false);
    }

    function officialLBExternal(address input, address output, uint256 amount, uint16 binStep) external {
        require(msg.sender == address(this));
        _officialLB(input, output, amount, binStep);
    }

    /// @dev Checks a size that stays in the active bin and a literal size that crosses at least 10 bins;
    ///      returns the multi-bin quote.
    function _lbDirection(address input, address output, uint16 binStep, uint256 multi) internal returns (uint256 q) {
        address pair = _lbPair(input, output, binStep);
        bool swapForY = ILBPairRef(pair).getTokenX() == input;
        (uint128 bx, uint128 by) = ILBPairRef(pair).getBin(ILBPairRef(pair).getActiveId());
        (uint128 single,,) = ILBPairRef(pair).getSwapIn((swapForY ? by : bx) / 2, swapForY);
        uint256 moved;
        (, moved) = _lbCase(pair, input, output, binStep, single);
        assertEq(moved, 0);
        (q, moved) = _lbCase(pair, input, output, binStep, multi);
        assertGe(moved, 10);
    }

    /// @dev For LB, execution is the oracle: from one snapshot, our fixed route and the official
    ///      LBRouter.swapExactTokensForTokens both pay the quote and leave the pair with the same active id and
    ///      reserves. The pair.getSwapOut check only confirms direction and full fill, since the quoter reads it.
    ///      Returns the quote and how many bins the swap moved the active id.
    function _lbCase(address pair, address input, address output, uint16 binStep, uint256 amount)
        internal
        returns (uint256 q, uint256 moved)
    {
        bool swapForY = ILBPairRef(pair).getTokenX() == input;
        bytes memory data = abi.encodePacked(binStep);
        q = lq.quoteExactIn(input, output, amount, data);
        (uint128 left, uint128 out,) = ILBPairRef(pair).getSwapOut(uint128(amount), swapForY);
        assertEq(left, 0);
        assertEq(out, q);
        uint256 s = vm.snapshotState();
        uint24 id0 = ILBPairRef(pair).getActiveId();
        assertEq(_routerSwap(input, output, amount, lid, data, false), q);
        uint24 id1 = ILBPairRef(pair).getActiveId();
        (uint128 rx, uint128 ry) = ILBPairRef(pair).getReserves();
        moved = id1 > id0 ? id1 - id0 : id0 - id1;
        vm.revertToState(s);
        assertEq(_officialLB(input, output, amount, binStep), q);
        assertEq(ILBPairRef(pair).getActiveId(), id1);
        (uint128 refX, uint128 refY) = ILBPairRef(pair).getReserves();
        assertEq(refX, rx);
        assertEq(refY, ry);
        vm.revertToStateAndDelete(s);
    }

    function _officialLB(address input, address output, uint256 amount, uint16 binStep) internal returns (uint256) {
        ILBRouterRef.Path memory path;
        path.pairBinSteps = new uint256[](1);
        path.pairBinSteps[0] = binStep;
        path.versions = new ILBRouterRef.Version[](1);
        path.versions[0] = ILBRouterRef.Version.V2_2;
        path.tokenPath = _path(input, output);
        deal(input, REF_USER, amount);
        uint256 before = IERC20(output).balanceOf(REF_RECIPIENT);
        vm.startPrank(REF_USER);
        IERC20(input).approve(LB_ROUTER, amount);
        ILBRouterRef(LB_ROUTER).swapExactTokensForTokens(amount, 0, path, REF_RECIPIENT, block.timestamp);
        vm.stopPrank();
        return IERC20(output).balanceOf(REF_RECIPIENT) - before;
    }

    function _lbPair(address a, address b, uint16 binStep) internal view returns (address pair) {
        ILBFactoryRef.LBPairInformation memory info = ILBFactoryRef(LB_FACTORY).getLBPairInformation(a, b, binStep);
        pair = info.LBPair;
        assertTrue(pair != address(0));
        assertFalse(info.ignoredForRouting);
    }
}
