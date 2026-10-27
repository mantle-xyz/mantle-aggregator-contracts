// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {AdapterBase} from "../../src/adapter/AdapterBase.sol";
import {MantlePropAmmExecutor, MantlePropAmmQuoter} from "../../src/adapter/MantlePropAmmAdapter.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";
import {AdapterHarness} from "./AdapterFixtures.sol";
import {
    CallbackVenue,
    MantlePropAmmFactoryFixture,
    MantlePropAmmPoolFixture,
    MantlePropAmmVenueFixture,
    OverPullVenue,
    PropAmmToken
} from "./MantlePropAmmFixtures.sol";

contract MantlePropAmmAdapterTest is Test {
    PropAmmToken internal a; // Base
    PropAmmToken internal b; // Quote
    MantlePropAmmPoolFixture internal pool;
    MantlePropAmmVenueFixture internal venue;
    MantlePropAmmQuoter internal quoter;
    MantlePropAmmExecutor internal executor;
    AdapterHarness internal engine;

    function setUp() public {
        a = new PropAmmToken("A");
        b = new PropAmmToken("B");
        address factory = address(new MantlePropAmmFactoryFixture());
        pool = new MantlePropAmmPoolFixture(address(a), address(b), factory);
        venue = new MantlePropAmmVenueFixture(factory, pool);
        quoter = new MantlePropAmmQuoter(address(venue));
        executor = new MantlePropAmmExecutor(address(venue));
        engine = new AdapterHarness();
        a.mint(address(pool), 1e24);
        b.mint(address(pool), 1e24);
        a.mint(address(engine), 1e22);
        b.mint(address(engine), 1e22);
    }

    function testQuoteAndExecutionBothDirections() public {
        // Fixture prices: selling Base pays 3/2 Quote, buying Base pays 3/5 Base per Quote.
        uint256[2] memory expected = [uint256(15e17), 6e17];
        for (uint256 i; i < 2; ++i) {
            (address input, address output) = i == 0 ? (address(a), address(b)) : (address(b), address(a));
            assertEq(quoter.quoteExactIn(input, output, 1e18, ""), expected[i]);
            (uint256 received, uint256 remaining) = engine.executeAndInspect(address(executor), input, output, 1e18, "");
            assertEq(received, expected[i]);
            assertEq(remaining, 0);
        }
        assertEq(venue.swaps(), 2);
    }

    function testFuzzQuoteMatchesExecution(uint256 amount, bool sellBase) public {
        amount = bound(amount, 2, 1e22);
        (address input, address output) = sellBase ? (address(a), address(b)) : (address(b), address(a));
        uint256 quoted = quoter.quoteExactIn(input, output, amount, "");
        assertEq(engine.execute(address(executor), input, output, amount, ""), quoted);
    }

    function testPayloadIsRejectedBeforeAnyApproval() public {
        a.setApproveTrap(true);
        vm.expectRevert(AdapterBase.InvalidPayload.selector);
        quoter.quoteExactIn(address(a), address(b), 1e18, hex"00");
        // An approval before the payload check would surface ApproveTrapped instead.
        assertEq(
            _executeRevert(address(executor), address(a), address(b), 1e18, hex"00"),
            _err(AdapterBase.InvalidPayload.selector)
        );
        a.setApproveTrap(false);
        _recover();
    }

    function testQuoterRejectsInvalidTokensAndAmount() public {
        vm.expectRevert(AdapterBase.InvalidTokens.selector);
        quoter.quoteExactIn(address(0), address(b), 1e18, "");
        vm.expectRevert(AdapterBase.InvalidTokens.selector);
        quoter.quoteExactIn(address(a), address(0), 1e18, "");
        vm.expectRevert(AdapterBase.InvalidTokens.selector);
        quoter.quoteExactIn(address(a), address(a), 1e18, "");
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        quoter.quoteExactIn(address(a), address(b), 0, "");
    }

    function testExecutorRejectsZeroAmountAndEqualTokens() public {
        // Zero-address tokens are not exercised here: the harness reads balanceOf before opening the step.
        assertEq(
            _executeRevert(address(executor), address(a), address(b), 0, ""), _err(AdapterBase.InvalidAmount.selector)
        );
        assertEq(
            _executeRevert(address(executor), address(a), address(a), 1e18, ""),
            _err(AdapterBase.InvalidTokens.selector)
        );
        _recover();
    }

    function testPausedPoolIsRejectedByTheVenue() public {
        pool.setPaused(true);
        bytes memory reason =
            abi.encodeWithSelector(MantlePropAmmVenueFixture.ResolvedPoolPaused.selector, address(pool));
        vm.expectRevert(reason);
        quoter.quoteExactIn(address(a), address(b), 1e18, "");
        assertEq(_executeRevert(address(executor), address(a), address(b), 1e18, ""), reason);
        pool.setPaused(false);
        _recover();
    }

    function testStalePublicationRejectsQuoteAndSwap() public {
        pool.setStale(true);
        bytes memory reason = _err(MantlePropAmmPoolFixture.StaleUpdate.selector);
        vm.expectRevert(reason);
        quoter.quoteExactIn(address(a), address(b), 1e18, "");
        assertEq(_executeRevert(address(executor), address(a), address(b), 1e18, ""), reason);
        pool.setStale(false);
        _recover();
    }

    function testInsufficientDepthRevertsWithoutPartialFill() public {
        pool.setCapacities(type(uint128).max, 1e18); // 1e18 Quote available to Base sellers
        bytes memory reason = _err(MantlePropAmmPoolFixture.InsufficientQuotedDepth.selector);
        vm.expectRevert(reason);
        quoter.quoteExactIn(address(a), address(b), 1e18, ""); // needs 1.5e18 Quote
        assertEq(_executeRevert(address(executor), address(a), address(b), 1e18, ""), reason);
        assertEq(engine.execute(address(executor), address(a), address(b), 5e17, ""), 75e16);
    }

    function testZeroOutputIsRejected() public {
        // One Quote unit buys 3/5 of a Base unit, which rounds to zero; the pool refuses it.
        bytes memory reason =
            abi.encodeWithSelector(MantlePropAmmPoolFixture.ZeroAmountOut.selector, address(b), uint256(1));
        vm.expectRevert(reason);
        quoter.quoteExactIn(address(b), address(a), 1, "");
        assertEq(_executeRevert(address(executor), address(b), address(a), 1, ""), reason);
        // The Quoter's own check covers a Venue that returns zero instead of reverting.
        pool.setQuoteReturnsZero(true);
        vm.expectRevert(AdapterBase.InvalidAmount.selector);
        quoter.quoteExactIn(address(a), address(b), 1e18, "");
        pool.setQuoteReturnsZero(false);
        _recover();
    }

    function testExistingAllowanceToTheVenueIsRejected() public {
        vm.prank(address(engine));
        a.approve(address(venue), 1);
        assertEq(
            _executeRevert(address(executor), address(a), address(b), 1e18, ""),
            _err(StepContext.ResidualApproval.selector)
        );
        vm.prank(address(engine));
        a.approve(address(venue), 0);
        _recover();
    }

    function testVenueCannotPullMoreThanTheExactAllowance() public {
        OverPullVenue greedy = new OverPullVenue();
        MantlePropAmmExecutor greedyExecutor = new MantlePropAmmExecutor(address(greedy));
        bytes memory reason = abi.encodeWithSelector(
            IERC20Errors.ERC20InsufficientAllowance.selector, address(greedy), uint256(1e18), uint256(1e18 + 1)
        );
        assertEq(_executeRevert(address(greedyExecutor), address(a), address(b), 1e18, ""), reason);
        _recover();
    }

    function testVenueCallbackIntoTheEngineFails() public {
        MantlePropAmmExecutor callbackExecutor = new MantlePropAmmExecutor(address(new CallbackVenue()));
        // The forwarded callback finds no function and no fallback in the executor, so it reverts with no data.
        // Had it succeeded, the step would instead fail the harness's exact-input check with a string.
        assertEq(_executeRevert(address(callbackExecutor), address(a), address(b), 1e18, ""), "");
        _recover();
    }

    function testRejectsMismatchedContextAndDirectCalls() public {
        for (uint8 mode; mode < 5; ++mode) {
            vm.expectRevert(AdapterBase.InvalidExecutionContext.selector);
            engine.executeMismatched(address(executor), address(a), address(b), 1e18, "", mode);
        }
        vm.expectRevert(AdapterBase.InvalidExecutionContext.selector);
        executor.swap(address(a), address(b), 1e18, "");
        _recover();
    }

    function testConstructorsRejectAVenueWithoutCode() public {
        vm.expectRevert(AdapterBase.InvalidConfiguration.selector);
        new MantlePropAmmQuoter(address(0x1234));
        vm.expectRevert(AdapterBase.InvalidConfiguration.selector);
        new MantlePropAmmExecutor(address(0x1234));
        assertEq(quoter.VENUE(), address(venue));
        assertEq(executor.VENUE(), address(venue));
    }

    /// @dev A successful step after each failure shows the adapter and harness remain usable; the failed step itself was rolled back.
    function _recover() private {
        assertEq(engine.execute(address(executor), address(a), address(b), 1e18, ""), 15e17);
        assertEq(a.allowance(address(engine), address(venue)), 0);
    }

    function _executeRevert(address target, address input, address output, uint256 amount, bytes memory data)
        private
        returns (bytes memory)
    {
        return engine.executeExpectingRevert(target, input, output, amount, data);
    }

    function _err(bytes4 selector) private pure returns (bytes memory) {
        return abi.encodeWithSelector(selector);
    }
}
