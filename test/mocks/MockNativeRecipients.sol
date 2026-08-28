// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Recipient contract with no way to accept native currency.
/// @dev Delivering native to it reverts, which fails the whole route. That is a
/// self-inflicted denial of service, not a loss, and is the accepted outcome.
contract NativeRejectingRecipient {}

/// @notice Recipient that calls back into the Router while receiving native currency.
/// @dev Used to prove the entrypoint reentrancy guard still covers the payout, which
/// happens after every balance assertion but before the entrypoint returns.
contract NativeReentrantRecipient {
    address private immutable ROUTER;
    bytes private reentryData;

    constructor(address router_) {
        ROUTER = router_;
    }

    function setReentryData(bytes calldata data) external {
        reentryData = data;
    }

    receive() external payable {
        (bool ok, bytes memory returnData) = ROUTER.call(reentryData);
        // Bubble the guard's revert so the payout, and therefore the whole route, fails.
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(returnData, 0x20), mload(returnData))
            }
        }
    }
}
