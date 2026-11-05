// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";

/// @notice Resolves one script signer without changing the script's business logic.
/// @dev LEGACY_PRIVATE_KEY preserves direct Forge usage. EXTERNAL delegates signing
///      to Forge's configured wallet (Ledger, mnemonic, AWS KMS, or private key).
library ScriptBroadcast {
    struct Signer {
        address account;
        uint256 privateKey;
        bool externalMode;
    }

    error InvalidBroadcastMode(string mode);
    error ZeroPrivateKey(string keyName);
    error ZeroBroadcastSender();
    error WrongBroadcastSender(address actual, address expected);
    error UnexpectedBroadcastConfiguration(string variable);

    string internal constant LEGACY_PRIVATE_KEY = "LEGACY_PRIVATE_KEY";
    string internal constant EXTERNAL = "EXTERNAL";

    /// @notice Requires a read-only task to have received no wallet or broadcast selection.
    function requireReadOnly(Vm vm) internal view {
        if (bytes(vm.envOr("BROADCAST_MODE", string(""))).length != 0) {
            revert UnexpectedBroadcastConfiguration("BROADCAST_MODE");
        }
        if (vm.envOr("BROADCAST_SENDER", address(0)) != address(0)) {
            revert UnexpectedBroadcastConfiguration("BROADCAST_SENDER");
        }
    }

    /// @notice Reads the broadcast selection, treating an empty value as no selection at all.
    /// @dev requireReadOnly already treats an empty variable as absent, and the task runner unsets
    ///      these variables rather than blanking them, so both readers must agree. Without this the
    ///      two behave differently for the same input.
    function broadcastMode(Vm vm) internal view returns (string memory mode) {
        mode = vm.envOr("BROADCAST_MODE", LEGACY_PRIVATE_KEY);
        if (bytes(mode).length == 0) mode = LEGACY_PRIVATE_KEY;
    }

    /// @notice Resolves a signer and requires it to match a live on-chain role.
    function resolveBound(Vm vm, string memory keyName, address expected) internal view returns (Signer memory signer) {
        signer = resolveUnbound(vm, keyName);
        if (signer.account != expected) {
            revert WrongBroadcastSender(signer.account, expected);
        }
    }

    /// @notice Resolves a signer whose authorization is checked by the caller.
    /// @dev Used for permissionless bootstrap operations such as the initial deployment.
    function resolveUnbound(Vm vm, string memory keyName) internal view returns (Signer memory signer) {
        string memory mode = broadcastMode(vm);
        bytes32 modeHash = keccak256(bytes(mode));

        if (modeHash == keccak256(bytes(LEGACY_PRIVATE_KEY))) {
            uint256 privateKey = vm.envOr(keyName, uint256(0));
            if (privateKey == 0) revert ZeroPrivateKey(keyName);

            signer.account = vm.addr(privateKey);
            signer.privateKey = privateKey;
            return signer;
        }

        if (modeHash == keccak256(bytes(EXTERNAL))) {
            address account = vm.envOr("BROADCAST_SENDER", address(0));
            if (account == address(0)) revert ZeroBroadcastSender();

            signer.account = account;
            signer.externalMode = true;
            return signer;
        }

        revert InvalidBroadcastMode(mode);
    }

    /// @notice Starts broadcasting with exactly the resolved signer.
    function start(Vm vm, Signer memory signer) internal {
        if (signer.externalMode) {
            vm.startBroadcast(signer.account);
        } else {
            vm.startBroadcast(signer.privateKey);
        }
    }
}
