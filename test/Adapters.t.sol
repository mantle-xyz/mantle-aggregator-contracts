// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {PropAMMAdapter} from "../src/adapters/PropAMMAdapter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {BaseAdapter} from "../src/adapters/BaseAdapter.sol";
import {IAdapter} from "../src/interfaces/IAdapter.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {
    RouterStub,
    MockPropFactory,
    MockPropPool,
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

    function test_propAdapter_quotesAndExecutesBothCanonicalDirections() external {
        bytes32 pairId = keccak256("pair");
        MockPropFactory factory = new MockPropFactory();
        MockPropPool pool = new MockPropPool(pairId, address(token0), address(token1));
        factory.register(address(pool), pairId, 7, true);
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(factory));

        pool.configure(125 ether, false);
        assertEq(adapter.quote(address(pool), address(token0), address(token1), 100 ether), 125 ether);
        assertEq(adapter.quote(address(pool), address(token1), address(token0), 100 ether), 125 ether);

        token0.mint(address(adapter), 100 ether);
        vm.prank(address(router));
        adapter.exec(address(pool), address(token0), address(token1), 100 ether, 120 ether, block.timestamp, recipient);

        assertEq(token0.balanceOf(address(adapter)), 0);
        assertEq(token0.allowance(address(adapter), address(pool)), 0);
        assertEq(token1.balanceOf(recipient), 125 ether);
    }

    function test_propAdapter_rejectsOldPoolAfterActiveVersionSwitch() external {
        bytes32 pairId = keccak256("pair");
        MockPropFactory factory = new MockPropFactory();
        MockPropPool oldPool = new MockPropPool(pairId, address(token0), address(token1));
        MockPropPool newPool = new MockPropPool(pairId, address(token0), address(token1));
        factory.register(address(oldPool), pairId, 1, true);
        factory.register(address(newPool), pairId, 2, true);
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(factory));

        vm.expectRevert(abi.encodeWithSelector(PropAMMAdapter.NonCanonicalPropPool.selector, address(oldPool)));
        adapter.quote(address(oldPool), address(token0), address(token1), 1 ether);

        newPool.configure(2 ether, false);
        assertEq(adapter.quote(address(newPool), address(token0), address(token1), 1 ether), 2 ether);
    }

    function test_propAdapter_rejectsPairThatFactoryCannotResolve() external {
        bytes32 pairId = keccak256("pair");
        MockPropFactory factory = new MockPropFactory();
        MockPropPool pool = new MockPropPool(pairId, address(token0), address(token1));
        factory.register(address(pool), pairId, 1, true);
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(factory));

        MockERC20 other = new MockERC20("Other", "OTHER");
        vm.expectRevert(abi.encodeWithSelector(PropAMMAdapter.NonCanonicalPropPool.selector, address(pool)));
        adapter.quote(address(pool), address(token0), address(other), 1 ether);
    }

    function test_propQuoteFailureHasFixedAdapterError() external {
        bytes32 pairId = keccak256("pair");
        MockPropFactory factory = new MockPropFactory();
        MockPropPool pool = new MockPropPool(pairId, address(token0), address(token1));
        factory.register(address(pool), pairId, 1, true);
        pool.configure(0, true);
        PropAMMAdapter adapter = new PropAMMAdapter(address(router), address(factory));

        vm.expectRevert(abi.encodeWithSelector(PropAMMAdapter.PropQuoteFailed.selector, address(pool)));
        adapter.quote(address(pool), address(token0), address(token1), 1 ether);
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

    function test_v3Adapter_rejectsMismatchedPeripheryFactories() external {
        MockV3Factory expectedFactory = new MockV3Factory();
        MockV3Factory wrongFactory = new MockV3Factory();
        MockQuoterV2 matchingQuoter = new MockQuoterV2(address(expectedFactory));
        MockQuoterV2 mismatchedQuoter = new MockQuoterV2(address(wrongFactory));
        MockSwapRouter matchingSwapRouter = new MockSwapRouter(address(expectedFactory));
        MockSwapRouter mismatchedSwapRouter = new MockSwapRouter(address(wrongFactory));

        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3Adapter.V3FactoryMismatch.selector,
                address(mismatchedQuoter),
                address(expectedFactory),
                address(wrongFactory)
            )
        );
        new UniswapV3Adapter(
            address(router), address(expectedFactory), address(mismatchedQuoter), address(matchingSwapRouter)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3Adapter.V3FactoryMismatch.selector,
                address(mismatchedSwapRouter),
                address(expectedFactory),
                address(wrongFactory)
            )
        );
        new UniswapV3Adapter(
            address(router), address(expectedFactory), address(matchingQuoter), address(mismatchedSwapRouter)
        );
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
