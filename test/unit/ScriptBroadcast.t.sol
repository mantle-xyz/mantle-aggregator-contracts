// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Script} from "forge-std/Script.sol";

import {ScriptBroadcast} from "../../script/libraries/ScriptBroadcast.sol";

contract BroadcastCallerRecorder {
    address public caller;

    function record() external {
        caller = msg.sender;
    }
}

contract ScriptBroadcastHarness is Script {
    function resolveBound(string calldata keyName, address expected)
        external
        view
        returns (ScriptBroadcast.Signer memory)
    {
        return ScriptBroadcast.resolveBound(vm, keyName, expected);
    }

    function resolveUnbound(string calldata keyName) external view returns (ScriptBroadcast.Signer memory) {
        return ScriptBroadcast.resolveUnbound(vm, keyName);
    }

    function broadcastMode() external view returns (string memory) {
        return ScriptBroadcast.broadcastMode(vm);
    }

    function requireReadOnly() external view {
        ScriptBroadcast.requireReadOnly(vm);
    }

    function recordBound(string calldata keyName, address expected, BroadcastCallerRecorder recorder) external {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveBound(vm, keyName, expected);
        ScriptBroadcast.start(vm, signer);
        recorder.record();
        vm.stopBroadcast();
    }
}

contract ScriptBroadcastTest is Test {
    string private constant KEY_ENV = "SCRIPT_BROADCAST_TEST_KEY";

    ScriptBroadcastHarness private harness;
    BroadcastCallerRecorder private recorder;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        harness = new ScriptBroadcastHarness();
        recorder = new BroadcastCallerRecorder();
    }

    /// @dev vm.setEnv mutates process-global state, so the complete matrix runs
    ///      sequentially in one test instead of racing independent test workers.
    function testSignerResolutionAndBroadcastModes() public {
        if (!vm.envOr("RUN_EXTERNAL_WALLET_TEST", false)) vm.skip(true);
        // test/tools/script-broadcast.sh unsets both variables, so the absent case is real here.
        assertFalse(vm.envExists("BROADCAST_MODE"), "run through test/tools/script-broadcast.sh");
        assertFalse(vm.envExists("BROADCAST_SENDER"), "run through test/tools/script-broadcast.sh");
        vm.setEnv(KEY_ENV, "1");

        // An absent BROADCAST_MODE is legacy mode, and an absent selection is read-only.
        assertEq(harness.broadcastMode(), ScriptBroadcast.LEGACY_PRIVATE_KEY);
        harness.requireReadOnly();
        ScriptBroadcast.Signer memory signer = harness.resolveBound(KEY_ENV, vm.addr(1));
        assertEq(signer.account, vm.addr(1));
        assertEq(signer.privateKey, 1);
        assertFalse(signer.externalMode);

        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.WrongBroadcastSender.selector, vm.addr(1), vm.addr(2)));
        harness.resolveBound(KEY_ENV, vm.addr(2));

        vm.setEnv(KEY_ENV, "0");
        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.ZeroPrivateKey.selector, KEY_ENV));
        harness.resolveUnbound(KEY_ENV);

        // A blank variable must read exactly like an absent one in both readers.
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        assertEq(harness.broadcastMode(), ScriptBroadcast.LEGACY_PRIVATE_KEY);
        harness.requireReadOnly();

        address expected = makeAddr("external signer");
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(expected));
        vm.setEnv(KEY_ENV, "not-a-private-key");

        signer = harness.resolveBound(KEY_ENV, expected);
        assertEq(signer.account, expected);
        assertEq(signer.privateKey, 0);
        assertTrue(signer.externalMode);

        address configured = makeAddr("configured");
        expected = makeAddr("expected");
        vm.setEnv("BROADCAST_SENDER", vm.toString(configured));
        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.WrongBroadcastSender.selector, configured, expected));
        harness.resolveBound(KEY_ENV, expected);

        vm.setEnv("BROADCAST_SENDER", "0x0000000000000000000000000000000000000000");
        vm.expectRevert(ScriptBroadcast.ZeroBroadcastSender.selector);
        harness.resolveUnbound(KEY_ENV);

        configured = makeAddr("bootstrap deployer");
        vm.setEnv("BROADCAST_SENDER", vm.toString(configured));
        signer = harness.resolveUnbound(KEY_ENV);
        assertEq(signer.account, configured);
        assertTrue(signer.externalMode);

        // Read-only scripts reject any surviving wallet selection, one variable at a time.
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_MODE")
        );
        harness.requireReadOnly();
        vm.setEnv("BROADCAST_MODE", "");
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_SENDER")
        );
        harness.requireReadOnly();
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        harness.requireReadOnly();
        vm.setEnv("BROADCAST_MODE", "LEGACY_PRIVATE_KEY");
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_MODE")
        );
        harness.requireReadOnly();

        vm.setEnv("BROADCAST_MODE", "UNKNOWN");
        vm.expectRevert(abi.encodeWithSelector(ScriptBroadcast.InvalidBroadcastMode.selector, "UNKNOWN"));
        harness.resolveUnbound(KEY_ENV);

        configured = makeAddr("external caller");
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(configured));
        harness.recordBound(KEY_ENV, configured, recorder);
        assertEq(recorder.caller(), configured);

        vm.setEnv("BROADCAST_MODE", "LEGACY_PRIVATE_KEY");
        vm.setEnv(KEY_ENV, "1");
        harness.recordBound(KEY_ENV, vm.addr(1), recorder);
        assertEq(recorder.caller(), vm.addr(1));

        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
    }
}
