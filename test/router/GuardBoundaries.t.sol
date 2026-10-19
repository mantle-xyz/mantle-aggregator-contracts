// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {RouterTestBase, AggregatorRouter, SwapRequest, B, FeeProduct} from "../helpers/RouterTestBase.sol";
import {Token} from "../helpers/Mocks.sol";

contract GuardWrappedToken is Token {
    bool public shortDeposit;
    bool public shortWithdraw;
    constructor() Token("FAULT-WMNT") {}

    function configure(bool depositFault, bool withdrawFault) external {
        shortDeposit = depositFault;
        shortWithdraw = withdrawFault;
    }

    function deposit() external payable {
        _mint(msg.sender, msg.value - (shortDeposit ? 1 : 0));
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool ok,) = payable(msg.sender).call{value: amount - (shortWithdraw ? 1 : 0)}("");
        require(ok, "withdraw payment failed");
    }
}

contract GuardRefundingToken is ERC20 {
    address private payer;
    address private target;
    bool private faulty;
    constructor() ERC20("Refund test token", "REFUND") {}

    function mint(address holder, uint256 amount) external {
        _mint(holder, amount);
    }

    function configure(address from, address to, bool fault) external {
        payer = from;
        target = to;
        faulty = fault;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (faulty && from == payer && to == target) _mint(from, amount + 1);
    }
}

/// @dev Created and destroyed in the same transaction; forces native value past receive().
contract GuardForceNative {
    constructor(address payable recipient) payable {
        selfdestruct(recipient);
    }
}

contract GuardDonatingRecipient {
    address payable private immutable router;
    bool public donate = true;

    constructor(address payable target) {
        router = target;
    }

    function disableDonation() external {
        donate = false;
    }

    receive() external payable {
        if (donate) new GuardForceNative{value: 1}(router);
    }
}

contract RouterGuardBoundariesTest is RouterTestBase {
    function _proxy(address wrapper, address reg) private returns (AggregatorRouter) {
        return AggregatorRouter(
            payable(address(
                    new ERC1967Proxy(
                        address(new AggregatorRouter()),
                        abi.encodeCall(
                            AggregatorRouter.initialize, (address(timelock), operator_, guardian_, wrapper, reg)
                        )
                    )
                ))
        );
    }

    function _useWrapper(GuardWrappedToken wrapper) private {
        router = _proxy(address(wrapper), address(registry));
        engine = deployEngine(address(router), registry);
        vm.prank(address(timelock));
        router.setEngine(address(engine));
        spotHash = registerPolicy(FeeProduct.SPOT, 0, treasury);
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, spotHash);
        unpause();
        vm.prank(user);
        a.approve(address(router), 1000);
        wrapper.deposit{value: 1e6}();
        wrapper.transfer(address(v), 900_000);
        wrapper.transfer(address(router), 17);
        wrapper.transfer(address(engine), 23);
        vm.deal(address(router), 41);
    }

    function _snapshot(address wrapper) private view returns (bytes32) {
        Token w = Token(wrapper);
        return keccak256(
            abi.encode(
                user.balance,
                recipient.balance,
                address(router).balance,
                wrapper.balance,
                a.balanceOf(user),
                a.allowance(user, address(router)),
                a.balanceOf(address(v)),
                a.balanceOf(address(engine)),
                w.balanceOf(address(router)),
                w.balanceOf(address(engine)),
                w.balanceOf(address(v)),
                w.balanceOf(treasury),
                b.balanceOf(recipient),
                v.calls(),
                router.executionActive()
            )
        );
    }

    function testInitializationRequiresWrapperAndRegistryCode() public {
        vm.expectRevert(AggregatorRouter.InvalidRequest.selector);
        this.createProxy(address(0), address(registry));
        vm.expectRevert(AggregatorRouter.InvalidRequest.selector);
        this.createProxy(address(wrapped), address(0xBEEF));
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }

    function createProxy(address wrapper, address reg) external returns (AggregatorRouter) {
        return _proxy(wrapper, reg);
    }

    function testUnboundRouterReportsZeroVersionAndCannotSwap() public {
        AggregatorRouter unbound = _proxy(address(wrapped), address(registry));
        assertEq(unbound.executionVersion(), bytes32(0));
        vm.prank(operator_);
        unbound.setPaused(false);
        SwapRequest memory req = swapReq(address(a), address(b), 1000, 1);
        vm.expectRevert(AggregatorRouter.InvalidEngine.selector);
        vm.prank(user);
        unbound.swap(req, fixedRoute(0));
        assertFalse(unbound.executionActive());
        assertEq(a.balanceOf(address(unbound)), 0);
    }

    function testBoundaryTokensNeedCodeBeforeFunding() public {
        uint256 beforeBalance = a.balanceOf(user);
        uint256 beforeApproval = a.allowance(user, address(router));
        for (uint256 i; i < 2; ++i) {
            SwapRequest memory req =
                swapReq(i == 0 ? address(0xBEEF) : address(a), i == 0 ? address(b) : address(0xBEEF), 1000, 1);
            vm.expectRevert(AggregatorRouter.InvalidRequest.selector);
            vm.prank(user);
            router.swap(req, fixedRoute(0));
            assertEq(a.balanceOf(user), beforeBalance);
            assertEq(a.allowance(user, address(router)), beforeApproval);
            assertEq(v.calls(), 0);
            assertFalse(router.executionActive());
        }
        assertEq(run(fixedRoute(0), 1000, 1000).netAmountOut, 1000);
    }

    function testNativeDepositMustMintExactInputAndFailureRecovers() public {
        GuardWrappedToken wrapper = new GuardWrappedToken();
        _useWrapper(wrapper);
        wrapper.configure(true, false);
        bytes memory route = routeFor(address(wrapper), address(b), B.candidate(1, address(v), 0), 0);
        SwapRequest memory req = swapReq(router.NATIVE(), address(b), 1000, 1000);
        bytes32 beforeState = _snapshot(address(wrapper));
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.InexactTransfer.selector, address(wrapper)));
        vm.prank(user);
        router.swap{value: 1000}(req, route);
        assertEq(_snapshot(address(wrapper)), beforeState);
        wrapper.configure(false, false);
        vm.prank(user);
        router.swap{value: 1000}(req, route);
        assertEq(b.balanceOf(recipient), 1000);
        assertEq(wrapper.balanceOf(address(router)), 17);
        assertEq(wrapper.balanceOf(address(engine)), 23);
    }

    function testNativeWithdrawalMustPayExactNetAndRollBackFee() public {
        GuardWrappedToken wrapper = new GuardWrappedToken();
        _useWrapper(wrapper);
        setSpotFee(100);
        wrapper.configure(false, true);
        bytes memory route = routeFor(address(a), address(wrapper), B.candidate(1, address(v), 0), 0);
        SwapRequest memory req = swapReq(address(a), router.NATIVE(), 1000, 990);
        bytes32 beforeState = _snapshot(address(wrapper));
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.InexactTransfer.selector, address(wrapper)));
        vm.prank(user);
        router.swap(req, route);
        assertEq(_snapshot(address(wrapper)), beforeState);
        uint256 beforeRecipient = recipient.balance;
        wrapper.configure(false, false);
        vm.prank(user);
        router.swap(req, route);
        assertEq(recipient.balance - beforeRecipient, 990);
        assertEq(wrapper.balanceOf(treasury), 10);
        assertEq(wrapper.balanceOf(address(router)), 17);
        assertEq(wrapper.balanceOf(address(engine)), 23);
    }

    function testInputTransferCannotIncreasePayerBalance() public {
        GuardRefundingToken token = new GuardRefundingToken();
        token.mint(user, 1000);
        vm.prank(user);
        token.approve(address(router), 1000);
        token.configure(user, address(engine), true);
        bytes memory route = routeFor(address(token), address(b), B.candidate(1, address(v), 0), 0);
        SwapRequest memory req = swapReq(address(token), address(b), 1000, 1000);
        vm.expectRevert(abi.encodeWithSelector(AggregatorRouter.InexactTransfer.selector, address(token)));
        vm.prank(user);
        router.swap(req, route);
        assertEq(token.balanceOf(user), 1000);
        assertEq(token.totalSupply(), 1000);
        assertEq(token.balanceOf(address(engine)), 0);
        assertEq(token.allowance(user, address(router)), 1000);
        assertEq(v.calls(), 0);
        assertFalse(router.executionActive());
        token.configure(user, address(engine), false);
        vm.prank(user);
        router.swap(req, route);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.allowance(user, address(router)), 0);
        assertEq(b.balanceOf(recipient), 1000);
    }

    function testNativeDonationDuringPayoutRollsBackSettlementAndRecovers() public {
        GuardDonatingRecipient receiver = new GuardDonatingRecipient(payable(address(router)));
        setSpotFee(100);
        SwapRequest memory req = swapReq(address(a), router.NATIVE(), 1000, 990);
        req.recipient = address(receiver);
        bytes memory route = routeFor(address(a), address(wrapped), B.candidate(1, address(v), 0), 0);
        bytes32 beforeState = _snapshot(address(wrapped));
        vm.expectRevert(AggregatorRouter.ResidualBalance.selector);
        vm.prank(user);
        router.swap(req, route);
        assertEq(_snapshot(address(wrapped)), beforeState);
        assertEq(address(receiver).balance, 0);
        receiver.disableDonation();
        vm.prank(user);
        router.swap(req, route);
        assertEq(address(receiver).balance, 990);
        assertEq(wrapped.balanceOf(treasury), 10);
        assertEq(address(router).balance, 0);
    }

    function testUnsolicitedNativePaymentRejectedIncludingWrappedSender() public {
        uint256 beforeNative = address(router).balance;
        for (uint256 i; i < 2; ++i) {
            vm.prank(i == 0 ? user : address(wrapped));
            (bool ok, bytes memory reason) = address(router).call{value: 1}("");
            assertFalse(ok);
            assertEq(reason, abi.encodeWithSelector(AggregatorRouter.InvalidNativeValue.selector));
        }
        assertEq(address(router).balance, beforeNative);
        assertFalse(router.executionActive());
    }
}
