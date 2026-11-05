// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @notice On-chain checks a deployment script runs before binding a contract to the shared
///         governance timelock.
/// @dev What these checks cannot prove:
///      - The code hash proves the runtime code, not the storage the creation transaction left behind.
///        A creation transaction can write extra role grants or ready operations into storage, emit
///        any events, and still return this exact runtime.
///      - AccessControl keeps no list of role holders, so only the accounts passed in are tested.
///      Ruling out unknown role holders and pending operations takes two further checks: that the
///      governance deployment step created the timelock with the expected arguments, and an audit of
///      the timelock's events since that creation.
library TimelockChecks {
    error InvalidConfiguredDelay(uint256 delay);

    /// @notice Explicit deployment policy from the selected YAML profile; no implicit fallback.
    function configuredDelay() internal view returns (uint256 delay) {
        Vm vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
        delay = vm.envUint("GOVERNANCE_DELAY_SECONDS");
        if (delay == 0 || delay > type(uint32).max) revert InvalidConfiguredDelay(delay);
    }

    error TimelockWithoutCode(address timelock);
    error TimelockCodeMismatch(address timelock, bytes32 expected, bytes32 actual);
    error TimelockDelayMismatch(address timelock, uint256 delay);
    error MissingTimelockRole(bytes32 role, address account);
    error OpenTimelockRole(bytes32 role);
    error MissingTimelockSelfAdmin(address timelock);
    error UnexpectedTimelockRole(bytes32 role, address account);

    /// @notice Requires `timelock` to be the reviewed OpenZeppelin TimelockController with exactly the
    ///         governance delay, where:
    ///         - the multisig holds the proposer, executor, and canceller roles but not the admin role;
    ///         - address(0) holds none of the proposer, executor, and canceller roles;
    ///         - the timelock administers itself;
    ///         - no account in `outsiders` holds any of the four roles.
    /// @dev TimelockController has no immutables and the compiler appends no metadata, so every instance
    ///      compiled with this repository's settings has the same runtime code. Getter answers alone
    ///      could come from any contract.
    function requireGovernanceTimelock(address timelock, address multisig, address[] memory outsiders) internal view {
        if (timelock.code.length == 0) revert TimelockWithoutCode(timelock);
        bytes32 expected = keccak256(type(TimelockController).runtimeCode);
        if (timelock.codehash != expected) revert TimelockCodeMismatch(timelock, expected, timelock.codehash);

        TimelockController controller = TimelockController(payable(timelock));
        uint256 delay = controller.getMinDelay();
        if (delay != configuredDelay()) revert TimelockDelayMismatch(timelock, delay);

        bytes32 adminRole = controller.DEFAULT_ADMIN_ROLE();
        bytes32[3] memory governanceRoles =
            [controller.PROPOSER_ROLE(), controller.EXECUTOR_ROLE(), controller.CANCELLER_ROLE()];
        for (uint256 i; i < governanceRoles.length; ++i) {
            if (!controller.hasRole(governanceRoles[i], multisig)) {
                revert MissingTimelockRole(governanceRoles[i], multisig);
            }
            // EXECUTOR_ROLE on address(0) lets anyone execute ready operations. On the other roles it
            // marks a timelock that was not configured the way the governance deployment configures it.
            if (controller.hasRole(governanceRoles[i], address(0))) revert OpenTimelockRole(governanceRoles[i]);
        }
        if (!controller.hasRole(adminRole, timelock)) revert MissingTimelockSelfAdmin(timelock);
        if (controller.hasRole(adminRole, multisig)) revert UnexpectedTimelockRole(adminRole, multisig);

        bytes32[4] memory roles = [adminRole, governanceRoles[0], governanceRoles[1], governanceRoles[2]];
        for (uint256 i; i < outsiders.length; ++i) {
            for (uint256 r; r < roles.length; ++r) {
                if (controller.hasRole(roles[r], outsiders[i])) revert UnexpectedTimelockRole(roles[r], outsiders[i]);
            }
        }
    }

    /// @notice True when `account` holds contract code: not an externally owned account and not one
    ///         delegated under EIP-7702, whose code is the 23-byte designator 0xef0100 || delegate.
    /// @dev A delegated account still has a single key that can act on its own, so it cannot stand in
    ///      for a multisig.
    function isContractAccount(address account) internal view returns (bool) {
        bytes memory code = account.code;
        return code.length != 0 && !(code.length == 23 && bytes3(code) == 0xef0100);
    }
}
