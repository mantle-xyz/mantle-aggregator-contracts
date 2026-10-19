// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {E2EFailureControl} from "./FailureExecutor.sol";
import {E2EGasQuoter, IE2ERealQuoter} from "./GasQuoter.sol";

contract E2EQuoteEcho is IE2ERealQuoter {
    function quoteExactIn(address, address, uint256 amount, bytes calldata) external pure returns (uint256) {
        return amount * 2;
    }
}

contract E2EGasQuoterTest is Test {
    function testBothCallModesExhaustChildBudgetAndRecover() public {
        E2EFailureControl control = new E2EFailureControl(address(this));
        E2EGasQuoter quoter = new E2EGasQuoter(control, new E2EQuoteEcho());
        bytes memory data = abi.encodeCall(quoter.quoteExactIn, (address(1), address(2), 123, ""));
        control.setArmed(true);
        uint256 start = gasleft();
        (bool ok, bytes memory result) = address(quoter).staticcall{gas: 100_000}(data);
        assertFalse(ok);
        assertEq(result.length, 0);
        assertGe(start - gasleft(), 100_000);
        start = gasleft();
        (ok, result) = address(quoter).call{gas: 100_000}(data);
        assertFalse(ok);
        assertEq(result.length, 0);
        assertGe(start - gasleft(), 100_000);
        control.setArmed(false);
        assertEq(quoter.quoteExactIn(address(1), address(2), 123, ""), 246);
    }
}
