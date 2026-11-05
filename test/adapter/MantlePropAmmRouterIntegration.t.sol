// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AdapterTestBase, IAdapterRegistry, RouterEngine, B} from "./AdapterTestBase.sol";
import {Wrapped} from "../helpers/Mocks.sol";
import {ClassicFactoryFixture, ClassicPairFixture} from "./AdapterFixtures.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MantlePropAmmExecutor, MantlePropAmmQuoter} from "../../src/adapter/MantlePropAmmAdapter.sol";
import {IMantlePropAmmVenue} from "../../src/adapter/interfaces/IMantlePropAmm.sol";
import {
    MantlePropAmmFactoryFixture,
    MantlePropAmmPoolFixture,
    MantlePropAmmVenueFixture,
    PropAmmToken
} from "./MantlePropAmmFixtures.sol";

contract MantlePropAmmRouterIntegrationTest is AdapterTestBase {
    PropAmmToken private a;
    PropAmmToken private b;
    ClassicPairFixture private cp;
    MoeClassicQuoter private cq;
    MantlePropAmmPoolFixture private pool;
    MantlePropAmmVenueFixture private venue;
    uint16 private classicId;
    uint16 private propId;

    function setUp() public {
        a = new PropAmmToken("A");
        b = new PropAmmToken("B");
        _deployStack(address(new Wrapped()));
        ClassicFactoryFixture cf = new ClassicFactoryFixture();
        cp = new ClassicPairFixture(address(a), address(b));
        cf.setPair(address(cp));
        cq = new MoeClassicQuoter(address(cf));
        classicId =
            _register(address(new MoeClassicExecutor(address(cf))), address(cq), IAdapterRegistry.QuoteMode.STATIC);
        address factory = address(new MantlePropAmmFactoryFixture());
        pool = new MantlePropAmmPoolFixture(address(a), address(b), factory);
        venue = new MantlePropAmmVenueFixture(factory, pool);
        propId = _register(
            address(new MantlePropAmmExecutor(address(venue))),
            address(new MantlePropAmmQuoter(address(venue))),
            IAdapterRegistry.QuoteMode.STATIC
        );
        a.mint(address(cp), 1e24);
        b.mint(address(cp), 1e24);
        cp.sync();
        a.mint(address(pool), 1e24);
        b.mint(address(pool), 1e24);
        a.mint(USER, 1e22);
        b.mint(USER, 1e22);
        a.mint(address(engine), 11);
        b.mint(address(engine), 13);
        a.mint(address(router), 17);
        b.mint(address(router), 19);
    }

    function testFixedSwapsSendTheExactVenueCallAndPreserveDust() public {
        uint256[2] memory expected = [uint256(15e17), 6e17];
        for (uint256 i; i < 2; ++i) {
            (PropAmmToken input, PropAmmToken output) = i == 0 ? (a, b) : (b, a);
            vm.expectCall(
                address(venue),
                abi.encodeCall(
                    IMantlePropAmmVenue.swap,
                    (address(input), address(output), 1e18, 0, address(engine), block.timestamp)
                )
            );
            uint256 before = output.balanceOf(RECIPIENT);
            _swap(
                address(input),
                address(output),
                1e18,
                expected[i],
                _route(address(input), address(output), propId, "", false)
            );
            assertEq(output.balanceOf(RECIPIENT) - before, expected[i]);
            assertEq(input.allowance(address(engine), address(venue)), 0);
            _assertDust();
        }
        assertEq(venue.swaps(), 2);
    }

    function testSplitSendsTwoLegsThroughThePool() public {
        _swap(address(a), address(b), 2e18, 3e18, _splitRoute());
        assertEq(b.balanceOf(RECIPIENT), 3e18);
        assertEq(venue.swaps(), 2);
        assertEq(pool.consumedQuote(), 3e18);
        assertEq(a.allowance(address(engine), address(venue)), 0);
        _assertDust();
    }

    function testSecondLegQuoteSeesTheDepthTheFirstLegConsumed() public {
        pool.setCapacities(type(uint128).max, 15e17); // exactly the first leg's output
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, uint16(1), propId));
        this.externalSwap(_splitRoute(), 2e18);
        pool.setCapacities(type(uint128).max, 3e18);
        _swap(address(a), address(b), 2e18, 3e18, _splitRoute());
        assertEq(b.balanceOf(RECIPIENT), 3e18);
    }

    function testJITChoosesPropAmmWhenBetterAndSkipsItWhenStaleOrPaused() public {
        assertLt(cq.quoteExactIn(address(a), address(b), 1e18, ""), 15e17);
        _swap(address(a), address(b), 1e18, 1, _jitRoute(classicId, propId));
        assertEq(b.balanceOf(RECIPIENT), 15e17);
        assertEq(venue.swaps(), 1);
        assertEq(cp.swaps(), 0);
        for (uint256 i; i < 2; ++i) {
            if (i == 0) {
                pool.setStale(true);
            } else {
                pool.setStale(false);
                pool.setPaused(true);
            }
            uint256 baseline = cq.quoteExactIn(address(a), address(b), 1e18, "");
            uint256 before = b.balanceOf(RECIPIENT);
            _swap(address(a), address(b), 1e18, 1, _jitRoute(classicId, propId));
            assertEq(b.balanceOf(RECIPIENT) - before, baseline);
            assertEq(venue.swaps(), 1);
            assertEq(cp.swaps(), i + 1);
        }
        _assertDust();
    }

    function testPropAmmBaselineFailureReportsQuoteFailed() public {
        pool.setStale(true);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, uint16(0), propId));
        this.externalSwap(_jitRoute(propId, classicId), 1e18);
        pool.setStale(false);
        _swap(address(a), address(b), 1e18, 15e17, _jitRoute(propId, classicId));
        assertEq(b.balanceOf(RECIPIENT), 15e17);
    }

    function testFixedSwapOnAPausedPoolReportsExecutorFailed() public {
        pool.setPaused(true);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(0), propId));
        this.externalSwap(_route(address(a), address(b), propId, "", false), 1e18);
        pool.setPaused(false);
        _swap(address(a), address(b), 1e18, 15e17, _route(address(a), address(b), propId, "", false));
        assertEq(b.balanceOf(RECIPIENT), 15e17);
    }

    function testQuoteThatSucceedsButSwapThatRevertsFailsTheWholeRoute() public {
        // The Quote token blocks the pool, so the pool cannot pay out. Quoting reads no balances, so PropAMM
        // still wins the JIT slot, and the winner has no fallback to the baseline once dispatched.
        b.setBlocked(address(pool), true);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(1), propId));
        this.externalSwap(_jitRoute(classicId, propId), 1e18);
        b.setBlocked(address(pool), false);
        _swap(address(a), address(b), 1e18, 15e17, _jitRoute(classicId, propId));
        assertEq(b.balanceOf(RECIPIENT), 15e17);
    }

    function externalSwap(bytes calldata route, uint256 amount) external {
        _swap(address(a), address(b), amount, 1, route);
    }

    function _splitRoute() private view returns (bytes memory) {
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, 5000, 1, _candidate(propId, ""));
        ins[1] = B.single(1, 0, 2, 0, 2, bytes.concat(_candidate(propId, ""), abi.encodePacked(uint8(0), uint16(0))));
        return B.route(_tokens(), hex"000101", ins);
    }

    function _jitRoute(uint16 baselineId, uint16 candidateId) private view returns (bytes memory) {
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(
            1,
            0,
            0,
            0,
            1,
            abi.encodePacked(_candidate(baselineId, ""), uint8(1), _candidate(candidateId, ""), uint16(0))
        );
        return B.route(_tokens(), hex"0001", ins);
    }

    function _tokens() private view returns (address[] memory tokens) {
        tokens = new address[](2);
        tokens[0] = address(a);
        tokens[1] = address(b);
    }

    function _assertDust() private view {
        assertEq(a.balanceOf(address(engine)), 11);
        assertEq(b.balanceOf(address(engine)), 13);
        assertEq(a.balanceOf(address(router)), 17);
        assertEq(b.balanceOf(address(router)), 19);
    }
}
