// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AdapterTestBase, IAdapterRegistry, RouterEngine, B} from "./AdapterTestBase.sol";
import {Wrapped} from "../helpers/Mocks.sol";
import {ClassicFactoryFixture, ClassicPairFixture} from "./AdapterFixtures.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MantlePropAmmExecutor, MantlePropAmmQuoter} from "../../src/adapter/MantlePropAmmAdapter.sol";
import {IMantlePropAmmVenue} from "../../src/adapter/interfaces/IMantlePropAmm.sol";

interface IMantlePricingTargetAge {
    function maxParameterAge() external view returns (uint32);
}

/// @dev Opt-in (PROPAMM_FORK=true, set by task CheckSepoliaFork) fork of the Mantle Sepolia PropAMM deployment.
///      Pinned after the PUR migration: the Venue resolves WETH/USDT to pool 0x4054…040F (active since block
///      45816083) and the PricingTarget accepts a publication for only 4 s. The pinned block carries a fresh
///      publication, the first after a 1 h 39 min publisher outage. All writes and deployments stay inside the
///      local fork EVM; nothing is broadcast.
contract MantleSepoliaPropAmmForkTest is AdapterTestBase {
    uint256 private constant FORK_BLOCK = 45859048;
    address private constant VENUE = 0xA6A55433ab418bb13ef577ccA134eE3F0D5b96a5;
    address private constant POOL = 0x4054AbAAd2B0945093C9013f925C51457031040F;
    address private constant WETH = 0xC2F9Fa71584CE6f45a3F4e4dbe1D9386a776fB2f;
    address private constant USDT = 0x086b0627e9A8cE9cfD9e76e917954284097B2A94;
    address private constant PRICING_TARGET = 0x5902Ed77100b693506dB996aa4b277BB3445C68e;
    // Selectors computed independently with `cast sig`.
    bytes4 private constant STALE_UPDATE = 0x666a2814;
    bytes4 private constant INSUFFICIENT_QUOTED_DEPTH = 0xdc5ebeb3;
    // Quote gas limit of adapter 13 in the live Sepolia Registry.
    uint256 private constant SEPOLIA_QUOTE_GAS = 300_000;
    address private constant PAYER = address(0x30001);
    address private constant PAYER_RECIPIENT = address(0x30002);

    MantlePropAmmQuoter private quoter;
    uint16 private propId;

    function testForkQuoterMatchesTheVenueInBothDirections() public {
        _fork();
        // Values read with `cast call` at the pinned block.
        assertEq(quoter.quoteExactIn(WETH, USDT, 1e17, ""), 231496524);
        assertEq(quoter.quoteExactIn(USDT, WETH, 1e8, ""), 43171095801283048);
        uint256[4] memory weth = [uint256(1e16), 1e17, 5e17, 5e18];
        uint256[4] memory usdt = [uint256(1e7), 1e8, 5e8, 1e9];
        for (uint256 i; i < 4; ++i) {
            assertEq(
                quoter.quoteExactIn(WETH, USDT, weth[i], ""), IMantlePropAmmVenue(VENUE).quote(WETH, USDT, weth[i])
            );
            assertEq(
                quoter.quoteExactIn(USDT, WETH, usdt[i], ""), IMantlePropAmmVenue(VENUE).quote(USDT, WETH, usdt[i])
            );
        }
    }

    function testForkEngineSwapMatchesADirectVenueSwap() public {
        _fork();
        address[2] memory tokens = [WETH, USDT];
        uint256[2] memory amounts = [uint256(1e17), 1e8];
        for (uint256 i; i < 2; ++i) {
            (address input, address output) = (tokens[i], tokens[1 - i]);
            uint256 snapshot = vm.snapshotState();
            uint256 direct = _directSwap(input, output, amounts[i]);
            vm.revertToState(snapshot);
            uint256 routed = _routerSwap(input, output, amounts[i], _route(input, output, propId, "", false));
            assertGt(routed, 0);
            assertEq(routed, direct);
            assertEq(IERC20(input).allowance(address(engine), VENUE), 0);
            _assertDust();
        }
    }

    function testForkSplitMatchesTwoSequentialDirectSwaps() public {
        _fork();
        uint256 snapshot = vm.snapshotState();
        uint256 expected = _directSwap(WETH, USDT, 5e17);
        expected += _directSwap(WETH, USDT, 5e17);
        vm.revertToState(snapshot);
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, 5000, 1, _candidate(propId, ""));
        ins[1] = B.single(1, 0, 2, 0, 2, bytes.concat(_candidate(propId, ""), abi.encodePacked(uint8(0), uint16(0))));
        assertEq(_routerSwap(WETH, USDT, 1e18, B.route(_tokens(), hex"000101", ins)), expected);
        assertEq(IERC20(WETH).allowance(address(engine), VENUE), 0);
        _assertDust();
    }

    function testForkJITUsesPropAmmWhileFreshAndTheBaselineOnceStale() public {
        _fork();
        ClassicFactoryFixture cf = new ClassicFactoryFixture();
        ClassicPairFixture cp = new ClassicPairFixture(WETH, USDT);
        cf.setPair(address(cp));
        MoeClassicQuoter cq = new MoeClassicQuoter(address(cf));
        uint16 classicId =
            _register(address(new MoeClassicExecutor(address(cf))), address(cq), IAdapterRegistry.QuoteMode.STATIC);
        // A deliberately worse baseline: 2,000 USDT per WETH against PropAMM's ~2,317.
        deal(WETH, address(cp), 100e18);
        deal(USDT, address(cp), 200_000e6);
        cp.sync();
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(
            1, 0, 0, 0, 1, abi.encodePacked(_candidate(classicId, ""), uint8(1), _candidate(propId, ""), uint16(0))
        );
        bytes memory route = B.route(_tokens(), hex"0001", ins);

        uint256 snapshot = vm.snapshotState();
        uint256 fresh = IMantlePropAmmVenue(VENUE).quote(WETH, USDT, 1e17);
        assertEq(_routerSwap(WETH, USDT, 1e17, route), fresh);
        vm.revertToState(snapshot);

        // The freshness window is the PricingTarget's maxParameterAge (4 s at the pinned block, 7200 s before the
        // PUR migration). Moving one second past it makes the latest publication stale whatever its exact timestamp.
        vm.warp(block.timestamp + IMantlePricingTargetAge(PRICING_TARGET).maxParameterAge() + 1);
        vm.expectRevert(abi.encodeWithSelector(STALE_UPDATE));
        quoter.quoteExactIn(WETH, USDT, 1e17, "");
        uint256 baseline = cq.quoteExactIn(WETH, USDT, 1e17, "");
        uint256 poolWeth = IERC20(WETH).balanceOf(POOL);
        uint256 poolUsdt = IERC20(USDT).balanceOf(POOL);
        assertEq(_routerSwap(WETH, USDT, 1e17, route), baseline);
        assertEq(IERC20(WETH).balanceOf(POOL), poolWeth);
        assertEq(IERC20(USDT).balanceOf(POOL), poolUsdt);
    }

    function testForkDepthBeyondTheCurveRejectsQuoteAndSwap() public {
        _fork();
        vm.expectRevert(abi.encodeWithSelector(INSUFFICIENT_QUOTED_DEPTH));
        quoter.quoteExactIn(WETH, USDT, 50e18, "");
        deal(WETH, USER, 50e18);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.ExecutorFailed.selector, uint16(0), uint8(0), propId));
        this.externalFixedSwap(50e18);
    }

    function testForkQuoteGasFitsTheRegisteredLimit() public {
        _fork();
        // Each amount sits just inside the curve's depth at the pinned block, so the quote walks every step.
        uint256[2] memory amounts = [uint256(44.89e18), 104_000e6];
        address[2] memory tokens = [WETH, USDT];
        for (uint256 i; i < 2; ++i) {
            bytes memory data =
                abi.encodeCall(MantlePropAmmQuoter.quoteExactIn, (tokens[i], tokens[1 - i], amounts[i], ""));
            // "cold" is the first call: pool and PricingTarget storage are cold, but the Venue address is already
            // warm because the quoter constructor checked its code in this same transaction.
            uint256 cold = _staticGas(data);
            uint256 warm = _staticGas(data);
            emit log_named_uint(
                i == 0
                    ? "mantle_propamm_full_depth_sell_weth_gas_cold"
                    : "mantle_propamm_full_depth_sell_usdt_gas_cold",
                cold
            );
            assertLt(cold, SEPOLIA_QUOTE_GAS, "full-depth quote exceeds the registered Sepolia limit");
            assertLe(warm, cold);
        }
    }

    function externalFixedSwap(uint256 amount) external {
        _swap(WETH, USDT, amount, 1, _route(WETH, USDT, propId, "", false));
    }

    function _fork() private {
        vm.skip(!vm.envOr("PROPAMM_FORK", false));
        vm.createSelectFork(vm.envOr("SEPOLIA_RPC_URL", string("https://rpc.sepolia.mantle.xyz")), FORK_BLOCK);
        assertEq(block.chainid, 5003);
        assertEq(block.number, FORK_BLOCK);
        _deployStack(address(new Wrapped()));
        quoter = new MantlePropAmmQuoter(VENUE);
        propId =
            _register(address(new MantlePropAmmExecutor(VENUE)), address(quoter), IAdapterRegistry.QuoteMode.STATIC);
        deal(WETH, address(engine), 11);
        deal(USDT, address(engine), 13);
        deal(WETH, address(router), 17);
        deal(USDT, address(router), 19);
    }

    function _directSwap(address input, address output, uint256 amount) private returns (uint256) {
        deal(input, PAYER, amount);
        uint256 before = IERC20(output).balanceOf(PAYER_RECIPIENT);
        vm.startPrank(PAYER);
        IERC20(input).approve(VENUE, amount);
        IMantlePropAmmVenue(VENUE).swap(input, output, amount, 0, PAYER_RECIPIENT, block.timestamp);
        vm.stopPrank();
        return IERC20(output).balanceOf(PAYER_RECIPIENT) - before;
    }

    function _routerSwap(address input, address output, uint256 amount, bytes memory route) private returns (uint256) {
        deal(input, USER, amount);
        uint256 before = IERC20(output).balanceOf(RECIPIENT);
        _swap(input, output, amount, 1, route);
        return IERC20(output).balanceOf(RECIPIENT) - before;
    }

    function _staticGas(bytes memory data) private view returns (uint256 used) {
        uint256 start = gasleft();
        (bool ok, bytes memory result) = address(quoter).staticcall(data);
        used = start - gasleft();
        require(ok && result.length == 32, "quote failed");
    }

    function _tokens() private pure returns (address[] memory tokens) {
        tokens = new address[](2);
        tokens[0] = WETH;
        tokens[1] = USDT;
    }

    function _assertDust() private view {
        assertEq(IERC20(WETH).balanceOf(address(engine)), 11);
        assertEq(IERC20(USDT).balanceOf(address(engine)), 13);
        assertEq(IERC20(WETH).balanceOf(address(router)), 17);
        assertEq(IERC20(USDT).balanceOf(address(router)), 19);
    }
}
