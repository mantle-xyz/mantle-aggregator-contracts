// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {E2ERoleWallet} from "./RoleWallet.sol";

contract E2ETarget {
    uint256 public calls;
    bool public reject;

    function setReject(bool value) external {
        reject = value;
    }

    function act() external {
        require(!reject, "target rejected");
        ++calls;
    }
}

contract E2ERoleWalletTest is Test {
    E2ERoleWallet private wallet;
    E2ETarget private target;
    address private first = address(1);
    address private second = address(2);

    function setUp() public {
        wallet = new E2ERoleWallet(first, second);
        target = new E2ETarget();
    }

    function testTwoDistinctOwnersMustApproveExactCall() public {
        bytes memory data = abi.encodeCall(target.act, ());
        vm.startPrank(first);
        wallet.approve(address(target), data);
        wallet.approve(address(target), data);
        vm.expectRevert(bytes("two approvals required"));
        wallet.execute(address(target), data);
        vm.stopPrank();
        vm.prank(second);
        wallet.approve(address(target), data);
        vm.prank(first);
        wallet.execute(address(target), data);
        assertEq(target.calls(), 1);
        assertEq(wallet.nonce(), 1);
        vm.prank(first);
        vm.expectRevert(bytes("two approvals required"));
        wallet.execute(address(target), data);
    }

    function testApprovalsCannotAuthorizeDifferentTargetOrData() public {
        bytes memory data = abi.encodeCall(target.act, ());
        vm.prank(first);
        wallet.approve(address(target), data);
        vm.prank(second);
        wallet.approve(address(target), data);
        vm.startPrank(first);
        vm.expectRevert(bytes("two approvals required"));
        wallet.execute(address(target), abi.encodeCall(target.setReject, (true)));
        vm.expectRevert(bytes("two approvals required"));
        wallet.execute(address(3), data);
        vm.stopPrank();
    }

    function testRejectedTargetPreservesNonceAndApprovedOperation() public {
        bytes memory data = abi.encodeCall(target.act, ());
        vm.prank(first);
        wallet.approve(address(target), data);
        vm.prank(second);
        wallet.approve(address(target), data);
        target.setReject(true);
        vm.prank(first);
        vm.expectRevert(bytes("target rejected"));
        wallet.execute(address(target), data);
        assertEq(wallet.nonce(), 0);
        target.setReject(false);
        vm.prank(second);
        wallet.execute(address(target), data);
        assertEq(target.calls(), 1);
    }

    function testUnauthorizedCallerAndInvalidOwnersRejected() public {
        vm.expectRevert(bytes("not owner"));
        wallet.approve(address(target), abi.encodeCall(target.act, ()));
        vm.expectRevert(bytes("not owner"));
        wallet.execute(address(target), abi.encodeCall(target.act, ()));
        vm.expectRevert(bytes("invalid owners"));
        new E2ERoleWallet(first, first);
        vm.expectRevert(bytes("invalid owners"));
        new E2ERoleWallet(address(0), second);
    }
}
