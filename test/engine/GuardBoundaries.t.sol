// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, RouterEngine, IAdapterRegistry, B} from "../helpers/RouterTestBase.sol";
import {Token, VenueMock} from "../helpers/Mocks.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";
import {RouteDecoder} from "../../src/engine/libraries/RouteDecoder.sol";
import {ProgramValidator} from "../../src/engine/libraries/ProgramValidator.sol";

contract GuardBurnableToken is Token {
    constructor() Token("BURN") {}

    function burn(address holder, uint256 amount) external {
        _burn(holder, amount);
    }
}

/// @dev An intentionally faulty admitted executor; this does not model a delegatecall sandbox.
contract GuardFaultExecutor {
    address private immutable extraToken;

    constructor(address extra) {
        extraToken = extra;
    }

    function swap(address input, address output, uint256 amount, bytes calldata data) external {
        (address venue,) = abi.decode(data, (address, uint8));
        StepContext.bindVenue(venue);
        StepContext.pay(input, venue, amount);
        if (extraToken == address(0)) {
            GuardBurnableToken(output).burn(address(this), 1);
        } else {
            VenueMock(venue).swap(input, output, amount, 0);
            Token(extraToken).mint(address(this), 1);
        }
    }
}

contract EngineGuardBoundariesTest is RouterTestBase {
    function _snapshot() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                a.balanceOf(user),
                a.allowance(user, address(router)),
                a.balanceOf(address(router)),
                a.balanceOf(address(engine)),
                b.balanceOf(address(engine)),
                c.balanceOf(address(engine)),
                a.balanceOf(address(v)),
                b.balanceOf(address(v)),
                c.balanceOf(address(v)),
                b.balanceOf(recipient),
                c.balanceOf(recipient),
                v.calls(),
                router.executionActive()
            )
        );
    }

    function _reject(bytes memory route, bytes memory error) private {
        bytes32 beforeState = _snapshot();
        vm.expectRevert(error);
        run(route, 1000, 1);
        assertEq(_snapshot(), beforeState, "failed route changed funding or pool state");
    }

    function testEngineResourceGuardPrecedesDecodeAndFunding() public {
        bytes memory route = fixedRoute(0);
        bytes memory oversized = new bytes(engine.MAX_ROUTE_BYTES() + 1);
        vm.expectRevert(RouteDecoder.ResourceLimit.selector);
        vm.prank(address(router));
        engine.execute(address(a), address(b), 0, route);
        vm.expectRevert(RouteDecoder.ResourceLimit.selector);
        vm.prank(address(router));
        engine.execute(address(a), address(b), 1, oversized);
        assertEq(a.balanceOf(address(engine)), 0);
        assertEq(v.calls(), 0);
        assertEq(run(route, 1000, 1000).netAmountOut, 1000);
    }

    function testEngineRequiresActualFundingBeforeDispatchAndRecovers() public {
        a.mint(address(engine), 999);
        bytes memory route = fixedRoute(0);
        vm.expectRevert(RouterEngine.InexactInput.selector);
        vm.prank(address(router));
        engine.execute(address(a), address(b), 1000, route);
        assertEq(a.balanceOf(address(engine)), 999);
        assertEq(v.calls(), 0);
        a.mint(address(engine), 1);
        vm.prank(address(router));
        assertEq(engine.execute(address(a), address(b), 1000, route), 1000);
        assertEq(a.balanceOf(address(engine)), 0);
        assertEq(v.calls(), 1);
    }

    function testFundedEnginePreservesDustAndHandsBackActualOutput() public {
        a.mint(address(engine), 1007);
        bytes memory route = fixedRoute(0);
        uint256 beforeOut = b.balanceOf(address(router));
        vm.prank(address(router));
        assertEq(engine.execute(address(a), address(b), 1000, route), 1000);
        assertEq(a.balanceOf(address(engine)), 7);
        assertEq(b.balanceOf(address(engine)), 0);
        assertEq(b.balanceOf(address(router)) - beforeOut, 1000);
        assertEq(v.calls(), 1);
    }

    function testZeroAdapterIdRejectedBeforeExecutionThenValidRouteRecovers() public {
        // Isolate the reserved-ID guard: all other registry-entry checks would succeed.
        registry.set(0, registry.getAdapter(1));
        _reject(
            routeFor(address(a), address(b), B.candidate(0, address(v), 0), 0),
            abi.encodeWithSelector(RouterEngine.InvalidAdapter.selector, uint16(0))
        );
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }

    function testJitRequiresQuoterCodeAndHashWhileFixedRouteDoesNotQuote() public {
        IAdapterRegistry.AdapterEntry memory original = registry.getAdapter(1);
        for (uint256 i; i < 2; ++i) {
            IAdapterRegistry.AdapterEntry memory bad = registry.getAdapter(1);
            if (i == 0) {
                bad.quoter = address(0xBEEF);
            } else {
                bad.quoter = original.quoter;
                bad.quoterCodehash = bytes32(uint256(42));
            }
            registry.set(1, bad);
            _reject(jit(1, 1, 0), abi.encodeWithSelector(RouterEngine.InvalidAdapter.selector, uint16(1)));
            assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
        }
        registry.set(1, original);
        assertEq(run(jit(1, 1, 0), 1000, 1000).netAmountOut, 1000);
    }

    function testOutputBalanceCannotDecreaseDuringAnAdmittedStep() public {
        GuardBurnableToken out = new GuardBurnableToken();
        out.mint(address(engine), 17);
        out.mint(address(v), 10_000);
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(1);
        address original = entry.executor;
        entry.executor = address(new GuardFaultExecutor(address(0)));
        entry.executorCodehash = entry.executor.codehash;
        registry.set(1, entry);
        bytes memory route = routeFor(address(a), address(out), B.candidate(1, address(v), 0), 0);
        bytes32 beforeState = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.BalanceMismatch.selector, address(out)));
        vm.prank(user);
        router.swap(swapReq(address(a), address(out), 1000, 1), route);
        assertEq(_snapshot(), beforeState);
        assertEq(out.balanceOf(address(engine)), 17);
        assertEq(out.totalSupply(), 10_017);
        entry.executor = original;
        entry.executorCodehash = original.codehash;
        registry.set(1, entry);
        vm.prank(user);
        router.swap(swapReq(address(a), address(out), 1000, 1000), route);
        assertEq(out.balanceOf(recipient), 1000);
        assertEq(out.balanceOf(address(engine)), 17);
    }

    function testUnrelatedRouteTokenChangeFailsIntermediateBalanceCheck() public {
        c.mint(address(engine), 23);
        IAdapterRegistry.AdapterEntry memory entry = registry.getAdapter(1);
        address original = entry.executor;
        entry.executor = address(new GuardFaultExecutor(address(c)));
        entry.executorCodehash = entry.executor.codehash;
        registry.set(1, entry);
        address[] memory tokens = new address[](3);
        tokens[0] = address(a);
        tokens[1] = address(b);
        tokens[2] = address(c);
        bytes[] memory instructions = new bytes[](2);
        instructions[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 0));
        instructions[1] = B.single(0, 1, 0, 0, 2, B.candidate(2, address(v), 0));
        bytes memory route = B.route(tokens, hex"000102", instructions);
        bytes32 beforeState = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.BalanceMismatch.selector, address(c)));
        vm.prank(user);
        router.swap(swapReq(address(a), address(c), 1000, 1), route);
        assertEq(_snapshot(), beforeState);
        entry.executor = original;
        entry.executorCodehash = original.codehash;
        registry.set(1, entry);
        vm.prank(user);
        router.swap(swapReq(address(a), address(c), 1000, 1000), route);
        assertEq(c.balanceOf(recipient), 1000);
        assertEq(c.balanceOf(address(engine)), 23);
    }

    function testRouteInputMustMatchRequestBeforeAnyVenueRuns() public {
        _reject(
            routeFor(address(b), address(a), B.candidate(1, address(v), 0), 0),
            abi.encodeWithSelector(ProgramValidator.InvalidSlot.selector, uint256(0))
        );
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }

    function testTerminalTokenMustMatchRequestedOutput() public {
        _reject(
            routeFor(address(a), address(c), B.candidate(1, address(v), 0), 0),
            abi.encodeWithSelector(ProgramValidator.InvalidSlot.selector, uint256(1))
        );
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }

    function testAllCannotConsumePreviouslySplitSource() public {
        bytes[] memory instructions = new bytes[](2);
        instructions[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        instructions[1] = B.single(0, 0, 0, 0, 2, B.candidate(1, address(v), 0));
        _reject(
            B.route(tokens2(address(a), address(b)), hex"000101", instructions),
            abi.encodeWithSelector(ProgramValidator.InvalidConsumption.selector, uint256(0))
        );
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }

    function testRemainderWithoutPriorSplitAndZeroBpsEncodingRejected() public {
        bytes[] memory first = new bytes[](1);
        first[0] = B.single(0, 0, 2, 0, 1, B.candidate(1, address(v), 0));
        bytes memory error = abi.encodeWithSelector(ProgramValidator.InvalidConsumption.selector, uint256(0));
        _reject(B.route(tokens2(address(a), address(b)), hex"0001", first), error);
        bytes[] memory split = new bytes[](2);
        split[0] = B.single(0, 0, 1, 0, 1, B.candidate(1, address(v), 0));
        split[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v), 0));
        // Zero BPS is rejected by the decoder before the consumption validator is entered.
        _reject(
            B.route(tokens2(address(a), address(b)), hex"000101", split),
            abi.encodeWithSelector(RouteDecoder.MalformedRoute.selector, uint256(55))
        );
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }
}
