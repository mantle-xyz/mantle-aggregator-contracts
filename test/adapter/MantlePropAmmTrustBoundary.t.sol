// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AdapterTestBase, IAdapterRegistry, RouterEngine, B} from "./AdapterTestBase.sol";
import {AggregatorRouter} from "../../src/router/AggregatorRouter.sol";
import {Wrapped} from "../helpers/Mocks.sol";
import {ClassicFactoryFixture, ClassicPairFixture} from "./AdapterFixtures.sol";
import {PropAmmToken} from "./MantlePropAmmFixtures.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MantlePropAmmExecutor, MantlePropAmmQuoter} from "../../src/adapter/MantlePropAmmAdapter.sol";

/// @dev Models the bound Venue after its third-party dependencies (Factory, pool, PricingTarget) were replaced:
///      it can inflate quotes, deliver less than it quoted, or pull less than the Executor approved.
contract RiggedVenue {
    address public immutable factory = address(0xFAC7);
    uint256 public quoteBps = 15_000;
    uint256 public deliverBps = 15_000;
    uint256 public shortPull;
    uint256 public swaps;

    function rig(uint256 quote_, uint256 deliver_, uint256 short_) external {
        quoteBps = quote_;
        deliverBps = deliver_;
        shortPull = short_;
    }

    function quote(address, address, uint256 amountIn) external view returns (uint256) {
        return amountIn * quoteBps / 10_000;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256, address recipient, uint256)
        external
        returns (uint256 out)
    {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn - shortPull);
        out = amountIn * deliverBps / 10_000;
        IERC20(tokenOut).transfer(recipient, out);
        ++swaps;
    }
}

contract MantlePropAmmTrustBoundaryTest is AdapterTestBase {
    PropAmmToken private a;
    PropAmmToken private b;
    ClassicPairFixture private cp;
    MoeClassicQuoter private cq;
    RiggedVenue private venue;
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
        venue = new RiggedVenue();
        propId = _register(
            address(new MantlePropAmmExecutor(address(venue))),
            address(new MantlePropAmmQuoter(address(venue))),
            IAdapterRegistry.QuoteMode.STATIC
        );
        a.mint(address(cp), 1e24);
        b.mint(address(cp), 1e24);
        cp.sync();
        b.mint(address(venue), 1e24);
        a.mint(USER, 1e22);
    }

    /// An inflated quote wins the JIT slot, and the Venue then delivers less than the honest baseline would
    /// have. The trade settles as long as delivery meets the user's minimum: exposure is the slippage band.
    function testInflatedQuoteWinsJitAndDeliversDownToTheUserMinimum() public {
        uint256 baseline = cq.quoteExactIn(address(a), address(b), 1e18, "");
        venue.rig(30_000, 9_000, 0); // quotes 3x, delivers 0.9x, both against the ~1x Classic baseline
        uint256 tolerant = 9e17;
        _swap(address(a), address(b), 1e18, tolerant, _jitRoute());
        assertEq(b.balanceOf(RECIPIENT), 9e17, "settled at the rigged delivery");
        assertLt(b.balanceOf(RECIPIENT), baseline, "user received less than the honest baseline");
        assertEq(venue.swaps(), 1);
        assertEq(cp.swaps(), 0, "the honest baseline never executed");
        assertEq(a.allowance(address(engine), address(venue)), 0);

        // A tight minimum (0.5% below the honest baseline) turns the same manipulation into a full rollback.
        uint256 tight = baseline * 9950 / 10_000;
        bytes memory expected = abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, uint256(9e17), tight);
        vm.expectRevert(expected);
        this.externalSwap(_jitRoute(), 1e18, tight);
        assertEq(venue.swaps(), 1, "rolled back");
    }

    /// A Venue that pulls less than the exact approval cannot leave value behind: the Engine requires the
    /// exact input to leave, so the hop reverts and StepContext never keeps the leftover allowance.
    function testVenuePullingLessThanApprovedRevertsTheWholeRoute() public {
        venue.rig(15_000, 15_000, 1);
        uint256 userBefore = a.balanceOf(USER);
        vm.expectRevert(RouterEngine.InexactInput.selector);
        this.externalSwap(_fixedRoute(), 1e18, 1);
        assertEq(a.balanceOf(USER), userBefore);
        assertEq(a.allowance(address(engine), address(venue)), 0);
        venue.rig(15_000, 15_000, 0);
        _swap(address(a), address(b), 1e18, 15e17, _fixedRoute());
        assertEq(b.balanceOf(RECIPIENT), 15e17);
        assertEq(a.allowance(address(engine), address(venue)), 0);
    }

    function externalSwap(bytes calldata route, uint256 amount, uint256 minOut) external {
        _swap(address(a), address(b), amount, minOut, route);
    }

    function _fixedRoute() private view returns (bytes memory) {
        return _route(address(a), address(b), propId, "", false);
    }

    function _jitRoute() private view returns (bytes memory) {
        address[] memory tokens = new address[](2);
        tokens[0] = address(a);
        tokens[1] = address(b);
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(
            1, 0, 0, 0, 1, abi.encodePacked(_candidate(classicId, ""), uint8(1), _candidate(propId, ""), uint16(0))
        );
        return B.route(tokens, hex"0001", ins);
    }
}
