// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, B, SwapRequest, ExecutionReceipt, AggregatorRouter} from "../helpers/RouterTestBase.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

contract ForceNativeDuringHook {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}

contract ExactHookToken is ERC20 {
    address private router;
    address private edgeFrom;
    address private edgeTo;
    bytes32 private feeHash;
    bytes private swapPayload;
    bool private forceNative;
    uint256 public calls;
    bool public pauseSucceeded;
    bool public disableSucceeded;
    bool public swapSucceeded;
    bytes public pauseFailure;
    bytes public disableFailure;
    bytes public swapFailure;

    constructor() ERC20("Exact Hook Token", "EHT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function configure(address r, address from, address to, bytes32 h, bytes memory payload, bool force) external {
        router = r;
        edgeFrom = from;
        edgeTo = to;
        feeHash = h;
        swapPayload = payload;
        forceNative = force;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (router == address(0) || from != edgeFrom || to != edgeTo) return;
        ++calls;
        (pauseSucceeded, pauseFailure) = router.call(abi.encodeWithSignature("setPaused(bool)", true));
        (disableSucceeded, disableFailure) =
            router.call(abi.encodeWithSignature("setFeePolicyEnabled(bytes32,bool)", feeHash, false));
        (swapSucceeded, swapFailure) = router.call(swapPayload);
        if (forceNative) new ForceNativeDuringHook{value: 1}(payable(router));
    }
}

contract AdversarialSettlementTest is RouterTestBase {
    ExactHookToken private hook;

    function setUp() public override {
        super.setUp();
        hook = new ExactHookToken();
        hook.mint(user, 100_000);
        hook.mint(address(v), 100_000);
        hook.mint(address(router), 17);
        hook.mint(address(engine), 19);
        vm.prank(address(timelock));
        router.setRoles(operator_, address(hook));
        vm.prank(user);
        hook.approve(address(router), 10_000);
        vm.deal(address(hook), 1);
    }

    function testFundingHookCannotUseGuardianAuthorityOrReenter() public {
        SwapRequest memory req = swapReq(address(hook), address(b), 10_000, 10_000);
        bytes memory route = routeFor(address(hook), address(b), B.candidate(1, address(v), 1), 0);
        hook.configure(
            address(router), user, address(engine), spotHash, abi.encodeCall(router.swap, (req, route)), false
        );
        vm.prank(user);
        router.swap(req, route);
        _assertRejected();
        assertEq(hook.balanceOf(address(router)), 17);
        assertEq(hook.balanceOf(address(engine)), 19);
        assertEq(hook.allowance(user, address(router)), 0);
    }

    function testFuzzSettlementHookCannotUseGuardianAuthorityOrReenter(uint8 rawEdge) public {
        setSpotFee(100);
        uint8 edge = rawEdge % 3;
        address from = edge == 0 ? address(engine) : address(router);
        address to = edge == 0 ? address(router) : edge == 1 ? treasury : recipient;
        SwapRequest memory req = swapReq(address(a), address(hook), 10_000, 9_900);
        bytes memory route = routeFor(address(a), address(hook), B.candidate(1, address(v), 1), 0);
        hook.configure(address(router), from, to, spotHash, abi.encodeCall(router.swap, (req, route)), false);
        vm.prank(user);
        ExecutionReceipt memory receipt = router.swap(req, route);
        _assertRejected();
        assertEq(receipt.feeAmount, 100);
        assertEq(hook.balanceOf(recipient), 9_900);
        assertEq(hook.balanceOf(treasury), 100);
        assertEq(hook.balanceOf(address(router)), 17);
        assertEq(hook.balanceOf(address(engine)), 19);
    }

    function testForcedNativeDonationDuringHookRollsBackAndLaterSwapWorks() public {
        SwapRequest memory req = swapReq(address(hook), address(b), 10_000, 10_000);
        bytes memory route = routeFor(address(hook), address(b), B.candidate(1, address(v), 1), 0);
        hook.configure(
            address(router), user, address(engine), spotHash, abi.encodeCall(router.swap, (req, route)), true
        );
        uint256 userBefore = hook.balanceOf(user);
        uint256 outputBefore = b.balanceOf(recipient);
        vm.expectRevert(AggregatorRouter.ResidualBalance.selector);
        vm.prank(user);
        router.swap(req, route);
        assertEq(hook.balanceOf(user), userBefore);
        assertEq(hook.allowance(user, address(router)), 10_000);
        assertEq(b.balanceOf(recipient), outputBefore);
        assertEq(address(router).balance, 0);
        assertEq(address(hook).balance, 1);
        assertEq(v.calls(), 0);
        assertFalse(router.executionActive());
        hook.configure(address(0), address(0), address(0), bytes32(0), bytes(""), false);
        vm.prank(user);
        router.swap(req, route);
        assertEq(hook.balanceOf(user), userBefore - 10_000);
        assertEq(b.balanceOf(recipient), outputBefore + 10_000);
    }

    function _assertRejected() private view {
        assertEq(hook.calls(), 1);
        assertFalse(hook.pauseSucceeded());
        assertFalse(hook.disableSucceeded());
        assertFalse(hook.swapSucceeded());
        bytes memory expected = abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(hook.pauseFailure(), expected);
        assertEq(hook.disableFailure(), expected);
        assertEq(hook.swapFailure(), expected);
        assertFalse(router.paused());
        (, bool enabled) = router.getFeePolicy(spotHash);
        assertTrue(enabled);
        assertFalse(router.executionActive());
    }
}
