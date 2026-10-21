// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {DeployAggregator} from "../../script/DeployAggregator.s.sol";
import {VerifyAggregator} from "../../script/VerifyAggregator.s.sol";
import {ScriptBroadcast} from "../../script/libraries/ScriptBroadcast.sol";
import {MantleAggregator} from "../../src/MantleAggregator.sol";

/// @dev Any runtime other than the reviewed MantleAggregator, used to prove verification fails closed.
contract NotMantleAggregator {
    function probe() external pure returns (uint256) {
        return 1;
    }
}

contract DeploymentScriptsIntegrationTest is Test {
    uint256 private constant DEPLOYER_KEY = 0xD3F10;
    /// @dev Foundry reports a failed strict env read (vm.envAddress and friends) with this error.
    bytes4 private constant CHEATCODE_ERROR = bytes4(keccak256("CheatcodeError(string)"));

    DeployAggregator private deployAggregator;
    VerifyAggregator private verifyAggregator;
    address private deployer;
    bytes32 private reviewedRuntimeHash;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        deployAggregator = new DeployAggregator();
        verifyAggregator = new VerifyAggregator();
        deployer = vm.addr(DEPLOYER_KEY);
        reviewedRuntimeHash = keccak256(type(MantleAggregator).runtimeCode);
    }

    /// @dev vm.setEnv mutates process-global state. This is the only test in the default suite that
    ///      writes the environment, so the whole legacy-mode lifecycle runs sequentially in one function.
    function test_operatorRunEntrypointsDeployAndVerifyTheAggregator() public {
        // Pin every variable the scripts read so an inherited shell value cannot change the mode.
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));

        uint64 nonce = vm.getNonce(deployer);
        MantleAggregator aggregator = deployAggregator.run();
        assertEq(address(aggregator), vm.computeCreateAddress(deployer, nonce));
        assertEq(vm.getNonce(deployer), nonce + 1);
        assertEq(address(aggregator).code, type(MantleAggregator).runtimeCode);

        vm.setEnv("MANTLE_AGGREGATOR", vm.toString(address(aggregator)));
        verifyAggregator.run();

        NotMantleAggregator wrongCode = new NotMantleAggregator();
        vm.setEnv("MANTLE_AGGREGATOR", vm.toString(address(wrongCode)));
        vm.expectRevert(
            abi.encodeWithSelector(
                VerifyAggregator.RuntimeCodeMismatch.selector,
                address(wrongCode),
                reviewedRuntimeHash,
                address(wrongCode).codehash
            )
        );
        verifyAggregator.run();

        address eoa = makeAddr("externally owned account");
        vm.setEnv("MANTLE_AGGREGATOR", vm.toString(eoa));
        vm.expectRevert(abi.encodeWithSelector(VerifyAggregator.MissingRuntimeCode.selector, eoa));
        verifyAggregator.run();

        vm.setEnv("MANTLE_AGGREGATOR", vm.toString(address(0)));
        vm.expectRevert(VerifyAggregator.ZeroAggregator.selector);
        verifyAggregator.run();

        // A profile placeholder never parses as an address, so verification cannot start from it.
        vm.setEnv("MANTLE_AGGREGATOR", "REPLACE_ME");
        vm.expectPartialRevert(CHEATCODE_ERROR);
        verifyAggregator.run();

        vm.setEnv("DEPLOYER_PRIVATE_KEY", "0");
        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.ZeroPrivateKey.selector, "DEPLOYER_PRIVATE_KEY"));
        deployAggregator.run();
    }

    /// @dev Switches BROADCAST_MODE, so it runs only in the dedicated process of test/tools/script-broadcast.sh.
    function test_externalWalletModeDeploysFromTheConfiguredSender() public {
        if (!vm.envOr("RUN_EXTERNAL_WALLET_TEST", false)) vm.skip(true);
        address sender = makeAddr("external deployer");
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(sender));
        // External mode must never read the legacy key, so an unusable value proves it is ignored.
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "not-a-private-key");

        uint64 nonce = vm.getNonce(sender);
        MantleAggregator aggregator = deployAggregator.run();
        assertEq(address(aggregator), vm.computeCreateAddress(sender, nonce));
        assertEq(vm.getNonce(sender), nonce + 1);
        assertEq(address(aggregator).codehash, reviewedRuntimeHash);

        // Verification is read-only: a wallet selection left over from the deployment is rejected.
        vm.setEnv("MANTLE_AGGREGATOR", vm.toString(address(aggregator)));
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_MODE")
        );
        verifyAggregator.run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_SENDER")
        );
        verifyAggregator.run();
        vm.setEnv("BROADCAST_SENDER", "");
        verifyAggregator.run();

        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.expectRevert(ScriptBroadcast.ZeroBroadcastSender.selector);
        deployAggregator.run();

        vm.setEnv("BROADCAST_MODE", "UNKNOWN");
        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.InvalidBroadcastMode.selector, "UNKNOWN"));
        deployAggregator.run();

        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
    }
}
