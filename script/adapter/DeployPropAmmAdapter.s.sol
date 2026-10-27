// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {MantlePropAmmExecutor, MantlePropAmmQuoter} from "../../src/adapter/MantlePropAmmAdapter.sol";
import {IMantlePropAmmVenue} from "../../src/adapter/interfaces/IMantlePropAmm.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Deploys the Mantle PropAMM Executor/Quoter pair bound to one PropAMM Venue.
/// @dev Separate from DeployAdapters because PropAMM runs only where it has been deployed (Mantle
///      Sepolia so far), and because it is added to a Registry that is already live: registration is a
///      later timelock batch with its own quote gas limit and revision. The pair is an immutable binding
///      to one Venue, so a wrong Venue is fixed by deploying a new pair.
contract DeployPropAmmAdapter is Script {
    string internal constant SOURCE = "mantlePropAmm";

    struct DeployedPair {
        address venue;
        /// @dev The Venue's immutable Factory, recorded as the revision's factory binding.
        address factory;
        address executor;
        address quoter;
    }

    error InvalidInput(bytes32 field);
    error DeploymentVerificationFailed(bytes32 field);

    function run() external returns (DeployedPair memory pair) {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveUnbound(vm, "DEPLOYER_PRIVATE_KEY");
        pair.venue = vm.envAddress("ADAPTER_MANTLE_PROPAMM_VENUE");
        // The constructors reject a Venue without code too; checking first names the input. Reading the
        // Factory also rejects a contract that is not a Venue, such as a pool pasted in its place.
        if (pair.venue.code.length == 0) revert InvalidInput("ADAPTER_MANTLE_PROPAMM_VENUE");
        try IMantlePropAmmVenue(pair.venue).factory() returns (address factory) {
            pair.factory = factory;
        } catch {
            revert InvalidInput("ADAPTER_MANTLE_PROPAMM_VENUE");
        }
        if (pair.factory.code.length == 0) revert InvalidInput("ADAPTER_MANTLE_PROPAMM_VENUE");

        uint64 nonce = vm.getNonce(signer.account);
        ScriptBroadcast.start(vm, signer);
        pair.executor = address(new MantlePropAmmExecutor(pair.venue));
        pair.quoter = address(new MantlePropAmmQuoter(pair.venue));
        vm.stopBroadcast();

        // Executor before Quoter, both the signer's own CREATE output, as DeployAdapters requires.
        if (pair.executor != vm.computeCreateAddress(signer.account, nonce)) {
            revert DeploymentVerificationFailed("executor");
        }
        if (pair.quoter != vm.computeCreateAddress(signer.account, nonce + 1)) {
            revert DeploymentVerificationFailed("quoter");
        }
        if (
            MantlePropAmmExecutor(pair.executor).VENUE() != pair.venue
                || MantlePropAmmQuoter(pair.quoter).VENUE() != pair.venue
        ) revert DeploymentVerificationFailed("venue");

        console2.log("Deployer", signer.account);
        console2.log("Venue", pair.venue);
        console2.log("Venue factory", pair.factory);
        console2.log("mantlePropAmm executor (not registered)", pair.executor);
        console2.log("mantlePropAmm quoter (not registered)", pair.quoter);
        _writeManifest(pair, signer.account);
    }

    /// @dev Same shape as one DeployAdapters source, under `sources: ["mantlePropAmm"]`, so the revision
    ///      calculator reads both. Written during simulation; every address must be checked on chain.
    function _writeManifest(DeployedPair memory pair, address deployer) private {
        string memory object = "adapters.mantlePropAmm";
        vm.serializeAddress(object, "venue", pair.venue);
        vm.serializeAddress(object, "factory", pair.factory);
        vm.serializeAddress(object, "executor", pair.executor);
        vm.serializeString(object, "executorContract", "MantlePropAmmExecutor");
        vm.serializeBytes32(object, "executorCodehash", pair.executor.codehash);
        vm.serializeAddress(object, "quoter", pair.quoter);
        vm.serializeString(object, "quoterContract", "MantlePropAmmQuoter");
        vm.serializeBytes32(object, "quoterCodehash", pair.quoter.codehash);
        string memory entry = vm.serializeUint(object, "quoteMode", uint256(IAdapterRegistry.QuoteMode.STATIC));

        string memory root = "adapters";
        string[] memory sources = new string[](1);
        sources[0] = SOURCE;
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeAddress(root, "deployer", deployer);
        vm.serializeString(root, "sources", sources);
        string memory json = vm.serializeString(root, SOURCE, entry);
        vm.writeJson(
            json,
            string.concat(
                "deployments/propamm-adapter-", vm.toString(block.chainid), "-", vm.toString(pair.executor), ".json"
            )
        );
    }
}
