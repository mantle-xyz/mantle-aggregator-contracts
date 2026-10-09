// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {MantleAggregator} from "../src/MantleAggregator.sol";
import {ScriptBroadcast} from "./libraries/ScriptBroadcast.sol";

/// @notice Deploys MantleAggregator from one resolved deployer signer and prints its address.
/// @dev The deployer holds no on-chain role, so its signer is resolved unbound. LEGACY_PRIVATE_KEY
///      mode reads DEPLOYER_PRIVATE_KEY; EXTERNAL mode signs as BROADCAST_SENDER through the wallet
///      the Task runner configured. Every run deploys a new instance: record the printed address as
///      the profile's MANTLE_AGGREGATOR and confirm it with VerifyAggregator.
contract DeployAggregator is Script {
    error DeploymentVerificationFailed(bytes32 field);

    function run() external returns (MantleAggregator aggregator) {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveUnbound(vm, "DEPLOYER_PRIVATE_KEY");
        uint64 nonce = vm.getNonce(signer.account);

        ScriptBroadcast.start(vm, signer);
        aggregator = new MantleAggregator();
        vm.stopBroadcast();

        _verifyDeployment(address(aggregator), signer.account, nonce);
        console2.log("deployer", signer.account);
        console2.log("MantleAggregator", address(aggregator));
    }

    /// @notice Requires the new contract to be the signer's own CREATE output holding the reviewed runtime.
    /// @dev MantleAggregator has no immutables and the compiler appends no metadata, so the runtime
    ///      compiled into this script is exactly what the deployment must leave on chain.
    function _verifyDeployment(address aggregator, address deployer, uint64 nonce) private view {
        if (aggregator != vm.computeCreateAddress(deployer, nonce)) revert DeploymentVerificationFailed("address");
        if (aggregator.codehash != keccak256(type(MantleAggregator).runtimeCode)) {
            revert DeploymentVerificationFailed("runtimeCode");
        }
    }
}
