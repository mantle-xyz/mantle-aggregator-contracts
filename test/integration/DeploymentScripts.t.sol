// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {DeployPropAmmAdapter} from "../../script/adapter/DeployPropAmmAdapter.s.sol";
import {PrepareEngineSwitchBatch} from "../../script/router/PrepareEngineSwitchBatch.s.sol";
import {ScriptBroadcast} from "../../script/libraries/ScriptBroadcast.sol";
import {MantlePropAmmExecutor} from "../../src/adapter/MantlePropAmmAdapter.sol";
import {
    MantlePropAmmFactoryFixture,
    MantlePropAmmPoolFixture,
    MantlePropAmmVenueFixture,
    PropAmmToken
} from "../adapter/MantlePropAmmFixtures.sol";

/// @notice Real operator scripts under each signer mode. test/unit/ScriptBroadcast.t.sol covers every
///         library error; this suite proves that a deployment script broadcasts from the selected signer
///         and that a read-only script refuses a wallet selection left over from a deployment.
/// @dev vm.setEnv mutates process-global state, so each lifecycle runs sequentially in one function.
contract DeploymentScriptsIntegrationTest is Test {
    uint256 private constant DEPLOYER_KEY = 0xD3F10;
    /// @dev Foundry reports a failed strict env read (vm.envAddress and friends) with this error.
    bytes4 private constant CHEATCODE_ERROR = bytes4(keccak256("CheatcodeError(string)"));

    DeployPropAmmAdapter private deployScript;
    PrepareEngineSwitchBatch private readOnlyScript;
    address private deployer;
    address private venue;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        deployScript = new DeployPropAmmAdapter();
        readOnlyScript = new PrepareEngineSwitchBatch();
        deployer = vm.addr(DEPLOYER_KEY);
        address factory = address(new MantlePropAmmFactoryFixture());
        venue = address(
            new MantlePropAmmVenueFixture(
                factory,
                new MantlePropAmmPoolFixture(
                    address(new PropAmmToken("BASE")), address(new PropAmmToken("QUOTE")), factory
                )
            )
        );
    }

    function test_legacyPrivateKeyModeDeploysFromTheKeyAccount() public {
        // Pin every variable the scripts read so an inherited shell value cannot change the mode.
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("ADAPTER_MANTLE_PROPAMM_VENUE", vm.toString(venue));

        uint64 nonce = vm.getNonce(deployer);
        DeployPropAmmAdapter.DeployedPair memory pair = deployScript.run();
        _removeManifest(pair.executor);
        assertEq(pair.executor, vm.computeCreateAddress(deployer, nonce));
        assertEq(pair.quoter, vm.computeCreateAddress(deployer, nonce + 1));
        assertEq(vm.getNonce(deployer), nonce + 2);
        assertEq(MantlePropAmmExecutor(pair.executor).VENUE(), venue);

        // A profile placeholder never parses as an address, so deployment cannot start from it.
        vm.setEnv("ADAPTER_MANTLE_PROPAMM_VENUE", "REPLACE_ME");
        vm.expectPartialRevert(CHEATCODE_ERROR);
        deployScript.run();

        vm.setEnv("ADAPTER_MANTLE_PROPAMM_VENUE", vm.toString(venue));
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "0");
        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.ZeroPrivateKey.selector, "DEPLOYER_PRIVATE_KEY"));
        deployScript.run();
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "");
    }

    /// @dev Switches BROADCAST_MODE, so it runs only in the dedicated process of test/tools/script-broadcast.sh.
    function test_externalWalletModeDeploysFromTheConfiguredSender() public {
        if (!vm.envOr("RUN_EXTERNAL_WALLET_TEST", false)) vm.skip(true);
        address sender = makeAddr("external deployer");
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(sender));
        // External mode must never read the legacy key, so an unusable value proves it is ignored.
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "not-a-private-key");
        vm.setEnv("ADAPTER_MANTLE_PROPAMM_VENUE", vm.toString(venue));

        uint64 nonce = vm.getNonce(sender);
        DeployPropAmmAdapter.DeployedPair memory pair = deployScript.run();
        _removeManifest(pair.executor);
        assertEq(pair.executor, vm.computeCreateAddress(sender, nonce));
        assertEq(pair.quoter, vm.computeCreateAddress(sender, nonce + 1));
        assertEq(vm.getNonce(sender), nonce + 2);

        // A read-only script rejects a wallet selection left over from the deployment, before reading
        // any of its own inputs.
        vm.setEnv("ENGINE_SWITCH_CHECK_FILE", "");
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_MODE")
        );
        readOnlyScript.run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_SENDER")
        );
        readOnlyScript.run();
        // With the selection cleared it passes the guard and stops only at its first missing input.
        vm.setEnv("BROADCAST_SENDER", "");
        vm.setEnv("ENGINE_MANIFEST", "");
        vm.expectPartialRevert(CHEATCODE_ERROR);
        readOnlyScript.run();

        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.expectRevert(ScriptBroadcast.ZeroBroadcastSender.selector);
        deployScript.run();

        vm.setEnv("BROADCAST_MODE", "UNKNOWN");
        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.InvalidBroadcastMode.selector, "UNKNOWN"));
        deployScript.run();

        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "");
    }

    function _removeManifest(address executor) private {
        vm.removeFile(
            string.concat(
                "deployments/propamm-adapter-", vm.toString(block.chainid), "-", vm.toString(executor), ".json"
            )
        );
    }
}
