// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MoeClassicBinding} from "../../src/adapter/MoeClassicAdapter.sol";
import {ExecutorBase} from "../../src/adapter/AdapterBase.sol";
import {IMoeClassicPair} from "../../src/adapter/interfaces/IMoe.sol";
import {StepContext} from "../../src/engine/libraries/StepContext.sol";

/// @notice Test-only switch, separate from delegatecall execution storage.
contract E2EFailureControl {
    address public immutable OWNER;
    bool public armed;

    constructor(address owner) {
        OWNER = owner;
    }

    function setArmed(bool value) external {
        require(msg.sender == OWNER, "not test owner");
        armed = value;
    }
}

/// @notice Test-only admitted executor. Uses the production Classic binding and a
/// real pool, then optionally rejects AFTER the pool swap returned successfully.
/// This is not a production adapter or evidence of a spontaneous venue failure.
contract E2EFailingClassicExecutor is MoeClassicBinding, ExecutorBase {
    E2EFailureControl public immutable CONTROL;
    error InjectedExecutionFailure();

    constructor(address factory, E2EFailureControl control) MoeClassicBinding(factory) {
        CONTROL = control;
    }

    function swap(address input, address output, uint256 amount, bytes calldata data) external {
        _requireExecution(input, output, amount);
        (IMoeClassicPair pair, bool zeroForOne, uint256 reserveIn, uint256 reserveOut) =
            _resolve(input, output, amount, data);
        StepContext.bindVenue(address(pair));
        StepContext.pay(input, address(pair), amount);
        uint256 paid = IERC20(input).balanceOf(address(pair)) - reserveIn;
        uint256 out = _amountOut(paid, reserveIn, reserveOut);
        pair.swap(zeroForOne ? 0 : out, zeroForOne ? out : 0, address(this), "");
        if (CONTROL.armed()) revert InjectedExecutionFailure();
    }
}
