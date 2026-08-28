// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {PropAMMAdapter} from "../src/adapters/PropAMMAdapter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {IAdapter} from "../src/interfaces/IAdapter.sol";
import {IQuoterV2, IV3SwapRouter} from "../src/interfaces/IUniswapV3.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {
    RouterStub,
    MockPropFactory,
    MockPropPool,
    MockPropVenue,
    MockV3Factory,
    MockV3Pool,
    MockQuoterV2,
    MockSwapRouter
} from "./mocks/MockProtocols.sol";

contract AdaptersTest is Test {
    address private recipient = makeAddr("recipient");

    RouterStub private router;
    MockERC20 private token0;
    MockERC20 private token1;

    function setUp() external {
        router = new RouterStub();
        token0 = new MockERC20("Token 0", "T0");
        token1 = new MockERC20("Token 1", "T1");
    }

    function test_propAdapter_quotesAndExecutesThroughUnifiedVenue() external {
        bytes32 pairId = keccak256("pair");
        MockPropFactory factory = new MockPropFactory();
        MockPropPool pool = new MockPropPool(pairId, address(token0), address(token1));
        MockPropVenue venue = new MockPropVenue(address(factory));
        venue.setActivePool(address(pool));
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(venue));

        pool.configure(125 ether, false);
        assertEq(adapter.quote(address(venue), address(token0), address(token1), 100 ether), 125 ether);
        assertEq(adapter.quote(address(venue), address(token1), address(token0), 100 ether), 125 ether);

        token0.setDecrementAllowance(false);
        token0.mint(address(adapter), 100 ether);
        vm.prank(address(router));
        adapter.exec(address(venue), address(token0), address(token1), 100 ether, 120 ether, block.timestamp, recipient);

        assertEq(token0.balanceOf(address(adapter)), 0);
        assertEq(token0.allowance(address(adapter), address(venue)), 0);
        assertEq(token0.balanceOf(address(venue)), 0);
        assertEq(token0.allowance(address(venue), address(pool)), 0);
        assertEq(token1.balanceOf(recipient), 125 ether);
        assertEq(venue.lastCaller(), address(adapter));
        assertEq(pool.lastPayer(), address(venue));
    }

    function test_propAdapter_keepsStableVenueAcrossActivePoolSwitch() external {
        bytes32 pairId = keccak256("pair");
        MockPropFactory factory = new MockPropFactory();
        MockPropPool oldPool = new MockPropPool(pairId, address(token0), address(token1));
        MockPropPool newPool = new MockPropPool(pairId, address(token0), address(token1));
        MockPropVenue venue = new MockPropVenue(address(factory));
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(venue));

        oldPool.configure(1 ether, false);
        venue.setActivePool(address(oldPool));
        assertEq(adapter.quote(address(venue), address(token0), address(token1), 1 ether), 1 ether);

        newPool.configure(2 ether, false);
        venue.setActivePool(address(newPool));
        assertEq(adapter.quote(address(venue), address(token0), address(token1), 1 ether), 2 ether);

        vm.expectRevert(abi.encodeWithSelector(PropAMMAdapter.NonCanonicalPropVenue.selector, address(oldPool)));
        adapter.quote(address(oldPool), address(token0), address(token1), 1 ether);
    }

    function test_propAdapter_rejectsUnconfiguredVenue() external {
        MockPropFactory factory = new MockPropFactory();
        MockPropVenue venue = new MockPropVenue(address(factory));
        MockPropVenue otherVenue = new MockPropVenue(address(factory));
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(venue));

        vm.expectRevert(abi.encodeWithSelector(PropAMMAdapter.NonCanonicalPropVenue.selector, address(otherVenue)));
        adapter.quote(address(otherVenue), address(token0), address(token1), 1 ether);
    }

    function test_propQuoteFailureHasFixedAdapterError() external {
        bytes32 pairId = keccak256("pair");
        MockPropFactory factory = new MockPropFactory();
        MockPropPool pool = new MockPropPool(pairId, address(token0), address(token1));
        MockPropVenue venue = new MockPropVenue(address(factory));
        venue.setActivePool(address(pool));
        pool.configure(0, true);
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(venue));

        vm.expectRevert(abi.encodeWithSelector(PropAMMAdapter.PropQuoteFailed.selector, address(venue)));
        adapter.quote(address(venue), address(token0), address(token1), 1 ether);
    }

    function test_propAdapter_rejectsZeroVenueAndTrustsNonzeroVenue() external {
        vm.expectRevert(abi.encodeWithSelector(PropAMMAdapter.InvalidPropVenue.selector, address(0)));
        new PropAMMAdapter(address(router), address(0));

        address trustedVenue = address(0xBEEF);
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), trustedVenue);
        assertEq(adapter.PROP_VENUE(), trustedVenue);
    }

    function test_adapterRejectsZeroRouterAndTrustsNonzeroRouter() external {
        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.InvalidRouter.selector, address(0)));
        new PropAMMAdapter(address(0), address(0xBEEF));

        address trustedRouter = address(0xA11CE);
        PropAMMAdapter adapter = new PropAMMAdapter(trustedRouter, address(0xBEEF));
        assertEq(adapter.ROUTER(), trustedRouter);
    }

    function test_propExecutionFailureIsNormalizedAndApprovalRollsBack() external {
        bytes32 pairId = keccak256("pair");
        MockPropFactory factory = new MockPropFactory();
        MockPropPool pool = new MockPropPool(pairId, address(token0), address(token1));
        MockPropVenue venue = new MockPropVenue(address(factory));
        venue.setActivePool(address(pool));
        pool.configure(0, true);
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(venue));
        token0.mint(address(adapter), 1 ether);

        vm.expectRevert(IAdapter.AdapterExecutionFailed.selector);
        vm.prank(address(router));
        adapter.exec(address(venue), address(token0), address(token1), 1 ether, 1, block.timestamp, recipient);

        assertEq(token0.balanceOf(address(adapter)), 1 ether);
        assertEq(token0.allowance(address(adapter), address(venue)), 0);
        assertEq(token0.balanceOf(address(venue)), 0);
    }

    /// @dev The V3 mocks implement the same interfaces the Adapter calls, so a struct edit moves
    /// both sides together and every other V3 test stays green. These literals are the only thing
    /// tying the Adapter to the deployed SwapRouter02 and QuoterV2 ABIs.
    function test_v3PeripherySelectorsArePinned() external pure {
        assertEq(IV3SwapRouter.exactInputSingle.selector, bytes4(0x04e45aaf));
        assertEq(IQuoterV2.quoteExactInputSingle.selector, bytes4(0xc6a5026a));
    }

    function test_v3Adapter_quotesCanonicalPoolAndExecutesWithAllowanceCleanup() external {
        MockV3Factory factory = new MockV3Factory();
        MockV3Pool pool = new MockV3Pool(address(token0), address(token1), 500);
        factory.setPool(address(token0), address(token1), 500, address(pool));
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));
        quoter.configure(121 ether, false);
        swapRouter.configure(119 ether, false);
        UniswapV3Adapter adapter =
            new UniswapV3Adapter(address(router), address(factory), address(quoter), address(swapRouter));

        assertEq(adapter.quote(address(pool), address(token0), address(token1), 100 ether), 121 ether);

        token0.setDecrementAllowance(false);
        token0.mint(address(adapter), 100 ether);
        vm.prank(address(router));
        adapter.exec(address(pool), address(token0), address(token1), 100 ether, 110 ether, block.timestamp, recipient);

        assertEq(token0.balanceOf(address(adapter)), 0);
        assertEq(token0.allowance(address(adapter), address(swapRouter)), 0);
        assertEq(token1.balanceOf(recipient), 119 ether);
    }

    function test_v3Adapter_supportsMultipleFeeTierPoolsWithOneAdapter() external {
        MockV3Factory factory = new MockV3Factory();
        MockV3Pool lowFeePool = new MockV3Pool(address(token0), address(token1), 500);
        MockV3Pool mediumFeePool = new MockV3Pool(address(token0), address(token1), 3_000);
        factory.setPool(address(token0), address(token1), 500, address(lowFeePool));
        factory.setPool(address(token0), address(token1), 3_000, address(mediumFeePool));
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));
        UniswapV3Adapter adapter =
            new UniswapV3Adapter(address(router), address(factory), address(quoter), address(swapRouter));

        quoter.configure(121 ether, false);
        assertEq(adapter.quote(address(lowFeePool), address(token0), address(token1), 100 ether), 121 ether);

        quoter.configure(123 ether, false);
        assertEq(adapter.quote(address(mediumFeePool), address(token0), address(token1), 100 ether), 123 ether);
    }

    function test_v3Adapter_rejectsZeroDependenciesAndTrustsNonzeroDependencies() external {
        address trustedFactory = address(0xF001);
        address trustedQuoter = address(0xF002);
        address trustedSwapRouter = address(0xF003);

        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.InvalidV3Dependency.selector, address(0)));
        new UniswapV3Adapter(address(router), address(0), trustedQuoter, trustedSwapRouter);

        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.InvalidV3Dependency.selector, address(0)));
        new UniswapV3Adapter(address(router), trustedFactory, address(0), trustedSwapRouter);

        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.InvalidV3Dependency.selector, address(0)));
        new UniswapV3Adapter(address(router), trustedFactory, trustedQuoter, address(0));

        UniswapV3Adapter adapter =
            new UniswapV3Adapter(address(router), trustedFactory, trustedQuoter, trustedSwapRouter);
        assertEq(adapter.V3_FACTORY(), trustedFactory);
        assertEq(adapter.QUOTER_V2(), trustedQuoter);
        assertEq(adapter.SWAP_ROUTER(), trustedSwapRouter);
    }

    function test_v3Adapter_rejectsFakePoolWrongFactoryAndWrongPair() external {
        MockV3Factory factory = new MockV3Factory();
        MockV3Pool pool = new MockV3Pool(address(token0), address(token1), 3_000);
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));
        UniswapV3Adapter adapter =
            new UniswapV3Adapter(address(router), address(factory), address(quoter), address(swapRouter));

        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.NonCanonicalV3Pool.selector, address(pool)));
        adapter.quote(address(pool), address(token0), address(token1), 1 ether);

        factory.setPool(address(token0), address(token1), 3_000, address(pool));
        MockERC20 other = new MockERC20("Other", "OTHER");
        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.NonCanonicalV3Pool.selector, address(pool)));
        adapter.quote(address(pool), address(token0), address(other), 1 ether);
    }

    function test_v3QuoteFailureHasFixedAdapterError() external {
        MockV3Factory factory = new MockV3Factory();
        MockV3Pool pool = new MockV3Pool(address(token0), address(token1), 500);
        factory.setPool(address(token0), address(token1), 500, address(pool));
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));
        quoter.configure(0, true);
        UniswapV3Adapter adapter =
            new UniswapV3Adapter(address(router), address(factory), address(quoter), address(swapRouter));

        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.V3QuoteFailed.selector, address(pool)));
        adapter.quote(address(pool), address(token0), address(token1), 1 ether);
    }

    function test_execOnlyAcceptsFixedRouter() external {
        MockV3Factory factory = new MockV3Factory();
        MockV3Pool pool = new MockV3Pool(address(token0), address(token1), 500);
        factory.setPool(address(token0), address(token1), 500, address(pool));
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));
        UniswapV3Adapter adapter =
            new UniswapV3Adapter(address(router), address(factory), address(quoter), address(swapRouter));

        vm.expectRevert(abi.encodeWithSelector(BaseAdapter.OnlyRouter.selector, address(this)));
        adapter.exec(address(pool), address(token0), address(token1), 1 ether, 1, block.timestamp, recipient);
    }

    function test_executorRevertIsNormalizedAndApprovalRollsBack() external {
        MockV3Factory factory = new MockV3Factory();
        MockV3Pool pool = new MockV3Pool(address(token0), address(token1), 500);
        factory.setPool(address(token0), address(token1), 500, address(pool));
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));
        swapRouter.configure(0, true);
        UniswapV3Adapter adapter =
            new UniswapV3Adapter(address(router), address(factory), address(quoter), address(swapRouter));
        token0.mint(address(adapter), 1 ether);

        vm.expectRevert(IAdapter.AdapterExecutionFailed.selector);
        vm.prank(address(router));
        adapter.exec(address(pool), address(token0), address(token1), 1 ether, 1, block.timestamp, recipient);
        assertEq(token0.allowance(address(adapter), address(swapRouter)), 0);
        assertEq(token0.balanceOf(address(adapter)), 1 ether);
    }
}
