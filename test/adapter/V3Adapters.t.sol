// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Token} from "../helpers/Mocks.sol";
import {AdapterHarness} from "./AdapterFixtures.sol";
import {V3FactoryFixture, V3PoolFixture} from "./V3Fixtures.sol";
import {V3Quoter, V3Executor} from "../../src/adapter/V3Adapter.sol";

contract V3AdaptersTest is Test {
    Token internal a;
    Token internal b;
    AdapterHarness internal engine;
    V3FactoryFixture internal factory;
    V3PoolFixture internal pool;
    V3Quoter internal quoter;
    V3Executor internal executor;
    bytes4 internal constant UNI = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 internal constant AGNI = bytes4(keccak256("agniSwapCallback(int256,int256,bytes)"));
    bytes4 internal constant FUSION = bytes4(keccak256("fusionXV3SwapCallback(int256,int256,bytes)"));

    function setUp() public {
        a = new Token("A");
        b = new Token("B");
        engine = new AdapterHarness();
        factory = new V3FactoryFixture();
        _deploy(UNI);
        a.mint(address(engine), 1e24);
        b.mint(address(engine), 1e24);
    }

    function _deploy(bytes4 selector) private {
        pool = new V3PoolFixture(address(a), address(b), 3000, selector);
        factory.setPool(address(pool));
        quoter = new V3Quoter(address(factory), selector);
        executor = new V3Executor(address(factory), selector);
        a.mint(address(pool), 1e25);
        b.mint(address(pool), 1e25);
    }

    function _quote() private returns (uint256) {
        return quoter.quoteExactIn(address(a), address(b), 1e18, hex"000bb8");
    }

    function _execute() private returns (uint256) {
        return engine.execute(address(executor), address(a), address(b), 1e18, hex"000bb8");
    }

    function testAllSelectorsAndBothDirections() public {
        bytes4[3] memory selectors = [UNI, AGNI, FUSION];
        for (uint256 s; s < 3; ++s) {
            _deploy(selectors[s]);
            pool.setRate(9700);
            for (uint256 i; i < 2; ++i) {
                (address input, address output) = i == 0 ? (address(a), address(b)) : (address(b), address(a));
                uint256 quoted = quoter.quoteExactIn(input, output, 1e18, hex"000bb8");
                assertEq(quoted, 97e16);
                assertEq(engine.execute(address(executor), input, output, 1e18, hex"000bb8"), quoted);
                assertTrue(engine.contextClosed());
            }
        }
    }

    function testQuoteRollsBackTransfersAndPoolState() public {
        uint256 balance = b.balanceOf(address(pool));
        assertEq(_quote(), 1e18);
        assertEq(_quote(), 1e18);
        assertEq(b.balanceOf(address(pool)), balance);
        assertEq(b.balanceOf(address(quoter)), 0);
        assertEq(pool.swaps(), 0);
    }

    function testMalformedPayload() public {
        vm.expectRevert();
        quoter.quoteExactIn(address(a), address(b), 1, hex"0bb8");
        vm.expectRevert();
        quoter.quoteExactIn(address(a), address(b), 1, hex"000bb800");
        vm.expectRevert();
        engine.execute(address(executor), address(a), address(b), 1, abi.encode(uint24(3000)));
    }

    function testMissingWrongTokensAndFee() public {
        factory.setPool(address(0));
        vm.expectRevert();
        _quote();
        factory.setPool(address(new V3PoolFixture(address(a), address(b), 500, UNI)));
        vm.expectRevert();
        _quote();
        vm.expectRevert();
        _execute();
        factory.setPool(address(new V3PoolFixture(address(a), address(new Token("C")), 3000, UNI)));
        vm.expectRevert();
        _quote();
        vm.expectRevert();
        _execute();
    }

    function testZeroAndOverflowAmounts() public {
        vm.expectRevert();
        quoter.quoteExactIn(address(a), address(b), 0, hex"000bb8");
        vm.expectRevert();
        quoter.quoteExactIn(address(a), address(b), uint256(type(int256).max) + 1, hex"000bb8");
        vm.expectRevert();
        engine.execute(address(executor), address(a), address(b), uint256(type(int256).max) + 1, hex"000bb8");
    }

    function testRejectsBadDeltasPayloadAndPartialInput() public {
        uint256 balance = a.balanceOf(address(engine));
        for (uint8 mode = 1; mode <= 6; ++mode) {
            pool.setMode(mode);
            vm.expectRevert();
            _quote();
            vm.expectRevert();
            _execute();
            assertEq(a.balanceOf(address(engine)), balance);
            assertTrue(engine.contextClosed());
        }
    }

    function testWrongSelectorAndDirectCallbacks() public {
        quoter = new V3Quoter(address(factory), AGNI);
        executor = new V3Executor(address(factory), AGNI);
        vm.expectRevert();
        _quote();
        vm.expectRevert();
        _execute();
        vm.expectRevert();
        quoter.agniSwapCallback(1, -1, "");
        vm.expectRevert();
        executor.agniSwapCallback(1, -1, "");
        vm.expectRevert();
        engine.agniSwapCallback(1, -1, "");
    }

    function testReplayCannotSpendTwiceAndQuoteReentrancyIsRejected() public {
        pool.setMode(7);
        vm.expectRevert();
        _execute();
        assertEq(pool.swaps(), 0);
        pool.setMode(8);
        assertEq(_quote(), 1e18);
        pool.setMode(0);
        assertEq(_execute(), 1e18);
        assertTrue(engine.contextClosed());
    }

    function testSignedMinimumOutputDoesNotOverflow() public {
        pool.setMode(9);
        assertEq(_quote(), uint256(1) << 255);
    }

    function testStandaloneAndDeploymentGuards() public {
        vm.expectRevert();
        executor.swap(address(a), address(b), 1e18, hex"000bb8");
        vm.expectRevert();
        new V3Quoter(address(0), UNI);
        vm.expectRevert();
        new V3Executor(address(factory), bytes4(0));
        vm.expectRevert();
        engine.execute(address(quoter), address(a), address(b), 1, hex"000bb8");
    }

    function testForgedSenderAndDebtCorners() public {
        for (uint8 i; i < 3; ++i) {
            pool.setMode(i == 0 ? 10 : i == 1 ? 12 : 13);
            vm.expectRevert();
            _quote();
            vm.expectRevert();
            _execute();
            assertTrue(engine.contextClosed());
        }
        pool.setMode(0);
        assertEq(_quote(), 1e18);
    }

    function testRejectsMalformedAndForeignQuoteRevertEnvelopes() public {
        pool.setMode(11);
        pool.setRevertData(abi.encode(uint256(1e18)));
        vm.expectRevert();
        _quote();
        pool.setRevertData(abi.encodeWithSelector(bytes4(0x12345678), uint256(1e18), uint256(1e18)));
        vm.expectRevert();
        _quote();
        pool.setRevertData(
            abi.encodeWithSelector(V3Quoter.QuoteResult.selector, uint256(1e18), uint256(1e18), uint256(0))
        );
        vm.expectRevert();
        _quote();
        pool.setRevertData(abi.encodeWithSelector(V3Quoter.QuoteResult.selector, uint256(1), uint256(1e18)));
        vm.expectRevert();
        _quote();
        pool.setMode(0);
        assertEq(_quote(), 1e18);
    }

    function testQuoterRejectsDelegatecallAndReturnsOneWord() public {
        bytes memory data = abi.encodeCall(quoter.quoteExactIn, (address(a), address(b), 1e18, hex"000bb8"));
        (bool delegated,) = address(quoter).delegatecall(data);
        assertFalse(delegated);
        (bool called, bytes memory result) = address(quoter).call(data);
        assertTrue(called);
        assertEq(result.length, 32);
        assertEq(abi.decode(result, (uint256)), 1e18);
        vm.prank(address(pool));
        vm.expectRevert();
        quoter.uniswapV3SwapCallback(1, -1, "");
    }

    function testMaximumSignedInputIsAccepted() public {
        uint256 amount = uint256(type(int256).max);
        pool.setRate(0);
        assertEq(quoter.quoteExactIn(address(a), address(b), amount, hex"000bb8"), 0);
        a.mint(address(engine), amount);
        assertEq(engine.execute(address(executor), address(a), address(b), amount, hex"000bb8"), 0);
        assertTrue(engine.contextClosed());
    }

    function testFuzzQuoteExecutionParity(uint96 raw, bool reverse, uint16 rawRate) public {
        uint256 amount = bound(raw, 1, 1e22);
        uint256 rate = bound(rawRate, 1, 20_000);
        pool.setRate(rate);
        (address input, address output) = reverse ? (address(b), address(a)) : (address(a), address(b));
        uint256 quote = quoter.quoteExactIn(input, output, amount, hex"000bb8");
        assertEq(quote, amount * rate / 10_000);
        assertEq(engine.execute(address(executor), input, output, amount, hex"000bb8"), quote);
    }
}
