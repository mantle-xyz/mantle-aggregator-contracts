// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Test-only token. A fault affects exactly one transfer edge so later settlement
/// checks can be exercised without first failing during funding or Engine handback.
contract SettlementToken is ERC20 {
    enum Fault {
        NONE,
        SENDER_SURCHARGE,
        SHORT_CREDIT,
        EXTRA_CREDIT,
        REJECT
    }

    address private faultFrom;
    address private faultTo;
    Fault private fault;
    uint8 private immutable precision;

    error TransferRejected();

    constructor(uint8 decimals_) ERC20("Settlement test token", "SET") {
        precision = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return precision;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFault(address from, address to, Fault mode) external {
        faultFrom = from;
        faultTo = to;
        fault = mode;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0) || from != faultFrom || to != faultTo || fault == Fault.NONE) {
            super._update(from, to, value);
            return;
        }
        if (fault == Fault.REJECT) revert TransferRejected();
        if (fault == Fault.SENDER_SURCHARGE) super._update(from, address(0), 1);
        if (fault == Fault.SHORT_CREDIT) {
            super._update(from, address(0), 1);
            super._update(from, to, value - 1);
        } else {
            super._update(from, to, value);
        }
        if (fault == Fault.EXTRA_CREDIT) super._update(address(0), to, 1);
    }
}

/// @dev Attempts to reenter during the final native payout, after the Engine has returned.
contract SettlementReentryReceiver {
    address private immutable router;
    bytes private request;
    uint256 public payments;
    bool public reentrySucceeded;
    bytes public reentryResult;

    constructor(address router_, bytes memory request_) {
        router = router_;
        request = request_;
    }

    receive() external payable {
        ++payments;
        (reentrySucceeded, reentryResult) = router.call(request);
    }
}
