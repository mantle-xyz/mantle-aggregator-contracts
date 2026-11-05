// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SwapSmoke} from "../../script/router/SwapSmoke.s.sol";
import {ScriptBroadcast} from "../../script/libraries/ScriptBroadcast.sol";
import {RouterTestBase, SwapRequest, ExecutionReceipt, AggregatorRouter, B} from "../helpers/RouterTestBase.sol";

/// @dev Process-wide environment variables are used; run with --threads 1. No RPC or real wallet is required.
contract SwapSmokeTest is RouterTestBase {
    string private constant PATH = "deployments/.swap-smoke-unit.json";
    uint256 private constant AMOUNT = 10_000;
    SwapSmoke private smoke;

    function setUp() public override {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        super.setUp();
        smoke = new SwapSmoke();
    }

    modifier cleanEnvironment() {
        vm.setEnv("SMOKE_FILE", PATH);
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(user));
        _;
        vm.setEnv("SMOKE_FILE", "");
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        if (vm.exists(PATH)) vm.removeFile(PATH);
    }

    function testReviewedERC20SwapUsesExactAllowanceAndProductionFee() public cleanEnvironment {
        setSpotFee(100);
        a.mint(address(router), 17);
        b.mint(address(router), 19);
        a.mint(address(engine), 23);
        b.mint(address(engine), 29);
        SwapRequest memory request = swapReq(address(a), address(b), AMOUNT, 9900);
        bytes memory route = fixedRoute(1);
        _write(request, route);
        vm.expectCall(address(a), abi.encodeCall(a.approve, (address(router), 0)), 1);
        vm.expectCall(address(a), abi.encodeCall(a.approve, (address(router), AMOUNT)), 1);
        uint256 beforeInput = a.balanceOf(user);
        ExecutionReceipt memory receipt = smoke.run();
        assertEq(receipt.payer, user);
        assertEq(receipt.routeHash, keccak256(route));
        assertEq(receipt.grossAmountOut, AMOUNT);
        assertEq(receipt.feeAmount, 100);
        assertEq(receipt.netAmountOut, request.minAmountOut);
        assertEq(a.balanceOf(user), beforeInput - AMOUNT);
        assertEq(b.balanceOf(recipient), 9900);
        assertEq(b.balanceOf(treasury), 100);
        assertEq(a.allowance(user, address(router)), 0);
        assertEq(a.balanceOf(address(router)), 17);
        assertEq(b.balanceOf(address(router)), 19);
        assertEq(a.balanceOf(address(engine)), 23);
        assertEq(b.balanceOf(address(engine)), 29);
    }

    function testExplicitlyReviewedZeroMinimumIsPreserved() public cleanEnvironment {
        SwapRequest memory request = swapReq(address(a), address(b), AMOUNT, 0);
        _write(request, fixedRoute(0));
        ExecutionReceipt memory receipt = smoke.run();
        assertEq(receipt.netAmountOut, AMOUNT);
        assertEq(vm.parseJsonUint(vm.readFile(PATH), ".request.minAmountOut"), 0);
        assertEq(a.allowance(user, address(router)), 0);
    }

    function testReviewedNativeInputWrapsOnlyCallerFunds() public cleanEnvironment {
        vm.deal(address(router), 41);
        SwapRequest memory request = swapReq(router.NATIVE(), address(b), AMOUNT, AMOUNT);
        _write(request, routeFor(address(wrapped), address(b), B.candidate(1, address(v), 0), 0));
        uint256 beforeNative = user.balance;
        ExecutionReceipt memory receipt = smoke.run();
        assertEq(user.balance, beforeNative - AMOUNT);
        assertEq(b.balanceOf(recipient), AMOUNT);
        assertEq(receipt.amountIn, AMOUNT);
        assertEq(receipt.tokenIn, router.NATIVE());
        assertEq(address(router).balance, 41);
        assertEq(wrapped.balanceOf(address(router)), 0);
        assertEq(wrapped.balanceOf(address(engine)), 0);
    }

    function testReviewedNativeOutputUsesStipendThroughProxyAndChargesWrappedFee() public cleanEnvironment {
        setSpotFee(100);
        vm.deal(address(router), 41);
        wrapped.deposit{value: 100}();
        wrapped.transfer(address(router), 47);
        wrapped.transfer(address(engine), 53);
        SwapRequest memory request = swapReq(address(a), router.NATIVE(), AMOUNT, 9900);
        _write(request, routeFor(address(a), address(wrapped), B.candidate(1, address(v), 2), 0));
        uint256 beforeNative = recipient.balance;
        ExecutionReceipt memory receipt = smoke.run();
        assertEq(recipient.balance - beforeNative, 9900);
        assertEq(wrapped.balanceOf(treasury), 100);
        assertEq(receipt.feeToken, address(wrapped));
        assertEq(receipt.netAmountOut, 9900);
        assertEq(address(router).balance, 41);
        assertEq(wrapped.balanceOf(address(router)), 47);
        assertEq(wrapped.balanceOf(address(engine)), 53);
    }

    function testRejectsChangedIdentityAndRequestBeforeApproval() public cleanEnvironment {
        string[8] memory paths = [
            ".schemaVersion",
            ".chainId",
            ".router",
            ".routeHash",
            ".request.expectedExecutionVersion",
            ".request.expectedFeePolicyHash",
            ".request.amountIn",
            ".request.tokenIn"
        ];
        string[8] memory values = [
            "2",
            vm.toString(block.chainid + 1),
            _quoted(vm.toString(address(0xBAD))),
            _quoted(vm.toString(bytes32(uint256(1)))),
            _quoted(vm.toString(bytes32(uint256(1)))),
            _quoted(vm.toString(bytes32(uint256(1)))),
            "0",
            _quoted(vm.toString(address(0)))
        ];
        bytes32[8] memory fields = [
            bytes32("schemaVersion"),
            "chainId",
            "router",
            "routeHash",
            "executionVersion",
            "feePolicyHash",
            "amountIn",
            "tokens"
        ];
        for (uint256 i; i < paths.length; ++i) {
            _write(swapReq(address(a), address(b), AMOUNT, AMOUNT), fixedRoute(0));
            vm.writeJson(values[i], PATH, paths[i]);
            _expectPreflight(fields[i]);
        }
    }

    function testRejectsWrongSignerBeforeApproval() public cleanEnvironment {
        _write(swapReq(address(a), address(b), AMOUNT, AMOUNT), fixedRoute(0));
        address other = address(0xBAD);
        vm.setEnv("BROADCAST_SENDER", vm.toString(other));
        uint256 beforeAllowance = a.allowance(user, address(router));
        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.WrongBroadcastSender.selector, other, user));
        smoke.run();
        assertEq(a.allowance(user, address(router)), beforeAllowance);
        assertEq(v.calls(), 0);
    }

    function testRejectsExpiredPausedAndDisabledPolicyBeforeApproval() public cleanEnvironment {
        vm.warp(100);
        SwapRequest memory request = swapReq(address(a), address(b), AMOUNT, AMOUNT);
        request.deadline = 99;
        _write(request, fixedRoute(0));
        _expectPreflight("deadline");
        request.deadline = 101;
        _write(request, fixedRoute(0));
        pause();
        _expectPreflight("paused");
        unpause();
        vm.prank(guardian_);
        router.setFeePolicyEnabled(spotHash, false);
        _expectPreflight("feePolicy");
    }

    function testRejectsUnfundedPayerWithoutMintingOrChangingTheRequest() public cleanEnvironment {
        _write(swapReq(address(a), address(b), 1e31, 1), fixedRoute(0));
        _expectPreflight("tokenBalance");
        _write(
            swapReq(router.NATIVE(), address(b), user.balance + 1, 1),
            routeFor(address(wrapped), address(b), B.candidate(1, address(v), 0), 0)
        );
        _expectPreflight("nativeBalance");
    }

    function testNeverLowersReviewedMinimumToMakeSmokeSucceed() public cleanEnvironment {
        SwapRequest memory request = swapReq(address(a), address(b), AMOUNT, AMOUNT + 1);
        _write(request, fixedRoute(0));
        uint256 beforeInput = a.balanceOf(user);
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.MinOutNotMet.selector, AMOUNT, AMOUNT + 1));
        smoke.run();
        vm.stopBroadcast();
        assertEq(a.balanceOf(user), beforeInput);
        assertEq(b.balanceOf(recipient), 0);
        assertEq(v.calls(), 0);
        assertEq(vm.parseJsonUint(vm.readFile(PATH), ".request.minAmountOut"), AMOUNT + 1);
    }

    function _expectPreflight(bytes32 field) private {
        uint256 beforeAllowance = a.allowance(user, address(router));
        uint256 beforeInput = a.balanceOf(user);
        uint64 beforeNonce = vm.getNonce(user);
        vm.expectRevert(abi.encodeWithSelector(SwapSmoke.InvalidSmokeInput.selector, field));
        smoke.run();
        assertEq(a.allowance(user, address(router)), beforeAllowance);
        assertEq(a.balanceOf(user), beforeInput);
        assertEq(vm.getNonce(user), beforeNonce);
        assertEq(v.calls(), 0);
    }

    function _write(SwapRequest memory request, bytes memory route) private {
        string memory key = "smokeRequest";
        vm.serializeAddress(key, "tokenIn", request.tokenIn);
        vm.serializeAddress(key, "tokenOut", request.tokenOut);
        vm.serializeUint(key, "amountIn", request.amountIn);
        vm.serializeUint(key, "minAmountOut", request.minAmountOut);
        vm.serializeAddress(key, "recipient", request.recipient);
        vm.serializeUint(key, "deadline", request.deadline);
        vm.serializeBytes32(key, "expectedFeePolicyHash", request.expectedFeePolicyHash);
        string memory requestJson =
            vm.serializeBytes32(key, "expectedExecutionVersion", request.expectedExecutionVersion);
        key = "smokePlan";
        vm.serializeJson(key, string.concat("{\"request\":", requestJson, "}"));
        vm.serializeUint(key, "schemaVersion", 1);
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeAddress(key, "router", address(router));
        vm.serializeAddress(key, "payer", user);
        vm.serializeBytes(key, "route", route);
        string memory json = vm.serializeBytes32(key, "routeHash", keccak256(route));
        vm.writeJson(json, PATH);
    }

    function _quoted(string memory value) private pure returns (string memory) {
        return string.concat("\"", value, "\"");
    }
}
