// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";

/// @notice No-op script used only to exercise Foundry wallet CLI parsing.
contract WalletCliSmoke is Script {
    function run() external {
        vm.startBroadcast();
        vm.stopBroadcast();
    }
}
