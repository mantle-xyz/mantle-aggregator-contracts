// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {DeployGovernance} from "../../script/governance/DeployGovernance.s.sol";
import {VerifyGovernance} from "../../script/governance/VerifyGovernance.s.sol";
import {TimelockChecks} from "../../script/libraries/TimelockChecks.sol";
import {ScriptBroadcast} from "../../script/libraries/ScriptBroadcast.sol";
import {RoleMock} from "../helpers/Mocks.sol";

/// @dev Environment variables and fixture files are process-wide; run with --threads 1.
contract GovernanceVerificationTest is Test {
    address private constant DEPLOYER = address(0xD3);
    bytes32 private constant TRANSACTION = keccak256("governance deployment");
    bytes32 private constant BLOCK_HASH = keccak256("governance block");
    string private constant MANIFEST_PATH = "deployments/governance-verification-test.json";
    string private constant EVIDENCE_PATH = "deployments/governance-verification-test.rpc.json";
    string private constant PATCH_PATH = "deployments/governance-verification-test.patch.json";

    VerifyGovernance private verifier;
    TimelockController private timelock;
    address private multisig;
    string private manifest;
    string private transaction;
    string private receipt;
    string private canonical;

    function setUp() public {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        multisig = address(new RoleMock());
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(multisig));
        vm.setNonce(DEPLOYER, 3);
        vm.roll(100);
        timelock = (DeployGovernance(deployCode("DeployGovernance.s.sol:DeployGovernance"))).run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        string memory path = string.concat(
            "deployments/governance-", vm.toString(block.chainid), "-", vm.toString(address(timelock)), ".json"
        );
        manifest = vm.readFile(path);
        vm.removeFile(path);
        verifier = VerifyGovernance(deployCode("VerifyGovernance.s.sol:VerifyGovernance"));
        transaction = string.concat(
            '{"hash":',
            _quoted(TRANSACTION),
            ',"from":',
            _address(DEPLOYER),
            ',"nonce":"0x3","value":"0x0","to":null,"input":"',
            vm.toString(
                bytes.concat(
                    type(TimelockController).creationCode, vm.parseJsonBytes(manifest, ".constructorArguments")
                )
            ),
            '","chainId":',
            vm.toString(block.chainid),
            ',"blockNumber":"0x64","transactionIndex":"0x0","blockHash":',
            _quoted(BLOCK_HASH),
            "}"
        );
        receipt = string.concat(
            '{"transactionHash":',
            _quoted(TRANSACTION),
            ',"from":',
            _address(DEPLOYER),
            ',"to":null,"contractAddress":',
            _address(address(timelock)),
            ',"status":"0x1","blockNumber":"0x64","transactionIndex":"0x0","blockHash":',
            _quoted(BLOCK_HASH),
            "}"
        );
        canonical = string.concat(
            '{"number":"0x64","hash":', _quoted(BLOCK_HASH), ',"transactions":[', _quoted(TRANSACTION), "]}"
        );
    }

    modifier inputs() {
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
        vm.setEnv("GOVERNANCE_MANIFEST", MANIFEST_PATH);
        vm.setEnv("GOVERNANCE_DEPLOYMENT_TX", vm.toString(TRANSACTION));
        vm.setEnv("GOVERNANCE_RPC_EVIDENCE_FILE", EVIDENCE_PATH);
        vm.writeFile(MANIFEST_PATH, manifest);
        _writeEvidence();
        _;
        vm.removeFile(MANIFEST_PATH);
        vm.removeFile(EVIDENCE_PATH);
        vm.setEnv("GOVERNANCE_RPC_EVIDENCE_FILE", "");
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", "");
    }

    function testAcceptsCreationEvidenceWithoutMutatingTheDeploymentOrManifest() public inputs {
        uint64 nonce = vm.getNonce(DEPLOYER);
        uint64 verifierNonce = vm.getNonce(address(verifier));
        string memory beforeEvidence = vm.readFile(EVIDENCE_PATH);
        VerifyGovernance.Report memory report = verifier.run();
        assertEq(report.chainId, block.chainid);
        assertEq(report.verificationBlock, 100);
        assertEq(report.deploymentBlock, 100);
        assertEq(report.transactionHash, TRANSACTION);
        assertEq(report.timelock, address(timelock));
        assertEq(vm.getNonce(DEPLOYER), nonce);
        assertEq(vm.getNonce(address(verifier)), verifierNonce);
        assertEq(vm.readFile(MANIFEST_PATH), manifest);
        assertEq(vm.readFile(EVIDENCE_PATH), beforeEvidence);
        assertEq(timelock.getMinDelay(), 48 hours);
    }

    function testRejectsManifestThatDoesNotDescribeTheReviewedConstructor() public inputs {
        _badManifest(".schemaVersion", "2", "schemaVersion");
        _badManifest(".chainId", vm.toString(block.chainid + 1), "chainId");
        _badManifest(".deployer", _address(address(0)), "deployer");
        _badManifest(".governanceMultisig", _address(DEPLOYER), "governanceMultisig");
        _badManifest(".creationNonce", vm.toString(uint256(type(uint64).max) + 1), "creationNonce");
        _badManifest(".creationNonce", "4", "timelock");
        _badManifest(".timelock", _address(multisig), "timelock");
        _badManifest(".minDelay", "0", "minDelay");
        _badManifest(".bootstrapAdmin", _address(DEPLOYER), "bootstrapAdmin");
        _badManifest(".proposers", "[]", "roles");
        _badManifest(".executors", string.concat("[", _address(address(0)), "]"), "roles");
        _badManifest(".constructorArguments", '"0x"', "constructorArguments");
        _badManifest(".creationCodeHash", _quoted(bytes32(0)), "creationCodeHash");
        _badManifest(".initCodeHash", _quoted(bytes32(0)), "initCodeHash");
        _badManifest(".runtimeCodeHash", _quoted(bytes32(0)), "runtimeCodeHash");
    }

    function testRejectsDifferentCreationTransactionAndUnexpectedValueOrDestination() public inputs {
        _badTransaction(".hash", _quoted(bytes32(uint256(1))), "transactionHash");
        _badTransaction(".from", _address(multisig), "sender");
        _badTransaction(".nonce", "4", "nonce");
        _badTransaction(".value", "1", "value");
        _badTransaction(".to", _address(multisig), "destination");
        _badTransaction(".input", '"0x1234"', "initCode");
        _badTransaction(".chainId", vm.toString(block.chainid + 1), "chainId");
        _badTransaction(".blockNumber", "99", "transactionBlock");
        _badTransaction(".blockHash", _quoted(bytes32(uint256(1))), "transactionBlock");
        _badTransaction(".transactionIndex", "1", "transactionBlock");
    }

    function testRejectsReceiptFailuresWrongCreationAndInconsistentBlockMetadata() public inputs {
        _badReceipt(".transactionHash", _quoted(bytes32(uint256(1))), "transactionHash");
        _badReceipt(".status", "0", "status");
        _badReceipt(".contractAddress", _address(multisig), "contractAddress");
        _badReceipt(".from", _address(multisig), "receiptFrom");
        _badReceipt(".to", _address(multisig), "destination");
        _badReceipt(".blockNumber", "101", "deploymentBlock");
        _badReceipt(".blockHash", _quoted(bytes32(0)), "blockHash");
        _badReceipt(".blockHash", _quoted(bytes32(uint256(1))), "canonicalBlock");
        _badReceipt(".transactionIndex", "1", "transactionIndex");
    }

    function testRejectsOrphanedBlocksAndWrongCanonicalTransaction() public inputs {
        string memory original = canonical;
        canonical = _patch(original, ".hash", _quoted(bytes32(uint256(1))));
        _writeEvidence();
        _expectEvidence("canonicalBlock");
        canonical = _patch(original, ".number", "99");
        _writeEvidence();
        _expectEvidence("canonicalBlock");
        canonical = _patch(original, ".transactions", string.concat("[", _quoted(bytes32(uint256(1))), "]"));
        _writeEvidence();
        _expectEvidence("transactionIndex");
        canonical = _patch(original, ".transactions", "[]");
        _writeEvidence();
        _expectEvidence("transactionIndex");
    }

    function testRejectsWrongSnapshotAndZeroDeploymentHash() public inputs {
        vm.writeJson("99", EVIDENCE_PATH, ".verificationBlock");
        _expectEvidence("verificationBlock");
        _writeEvidence();
        vm.setEnv("GOVERNANCE_DEPLOYMENT_TX", vm.toString(bytes32(0)));
        _expectEvidence("transactionHash");
    }

    function testRejectsMissingAndPendingRpcEvidence() public inputs {
        string memory original = receipt;
        receipt = "null";
        _writeEvidence();
        vm.expectRevert();
        verifier.run();
        receipt = original;
        transaction = "null";
        _writeEvidence();
        vm.expectRevert();
        verifier.run();
    }

    function testRejectsGovernanceDriftEvenWithValidCreationEvidence() public inputs {
        vm.prank(address(timelock));
        timelock.updateDelay(72 hours);
        vm.expectRevert(
            abi.encodeWithSelector(TimelockChecks.TimelockDelayMismatch.selector, address(timelock), uint256(72 hours))
        );
        verifier.run();
        vm.prank(address(timelock));
        timelock.updateDelay(48 hours);
        bytes32 role = timelock.EXECUTOR_ROLE();
        vm.prank(address(timelock));
        timelock.grantRole(role, address(0));
        vm.expectRevert(abi.encodeWithSelector(TimelockChecks.OpenTimelockRole.selector, role));
        verifier.run();
        vm.prank(address(timelock));
        timelock.revokeRole(role, address(0));
        role = timelock.DEFAULT_ADMIN_ROLE();
        vm.prank(address(timelock));
        timelock.grantRole(role, DEPLOYER);
        vm.expectRevert(abi.encodeWithSelector(TimelockChecks.UnexpectedTimelockRole.selector, role, DEPLOYER));
        verifier.run();
    }

    function testRejectsRuntimeCodeMismatchAndMissingCode() public inputs {
        bytes32 expected = address(timelock).codehash;
        vm.etch(address(timelock), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockChecks.TimelockCodeMismatch.selector, address(timelock), expected, address(timelock).codehash
            )
        );
        verifier.run();
        vm.etch(address(timelock), hex"");
        vm.expectRevert(abi.encodeWithSelector(TimelockChecks.TimelockWithoutCode.selector, address(timelock)));
        verifier.run();
    }

    function testRejectsAnyBroadcastSelection() public inputs {
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_MODE")
        );
        verifier.run();
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
        vm.expectRevert(
            abi.encodeWithSelector(ScriptBroadcast.UnexpectedBroadcastConfiguration.selector, "BROADCAST_SENDER")
        );
        verifier.run();
    }

    function _badManifest(string memory key, string memory value, bytes32 field) private {
        vm.writeFile(MANIFEST_PATH, _patch(manifest, key, value));
        vm.expectRevert(abi.encodeWithSelector(VerifyGovernance.InvalidManifest.selector, field));
        verifier.run();
        vm.writeFile(MANIFEST_PATH, manifest);
    }

    function _badTransaction(string memory key, string memory value, bytes32 field) private {
        string memory original = transaction;
        transaction = _patch(original, key, value);
        _writeEvidence();
        _expectEvidence(field);
        transaction = original;
    }

    function _badReceipt(string memory key, string memory value, bytes32 field) private {
        string memory original = receipt;
        receipt = _patch(original, key, value);
        _writeEvidence();
        _expectEvidence(field);
        receipt = original;
    }

    function _expectEvidence(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(VerifyGovernance.InvalidEvidence.selector, field));
        verifier.run();
    }

    function _writeEvidence() private {
        vm.writeFile(
            EVIDENCE_PATH,
            string.concat(
                '{"transaction":',
                _quotedJson(transaction),
                ',"receipt":',
                _quotedJson(receipt),
                ',"canonical":',
                _quotedJson(canonical),
                ',"verificationBlock":',
                vm.toString(block.number),
                "}"
            )
        );
    }

    function _patch(string memory json, string memory key, string memory value) private returns (string memory) {
        vm.writeFile(PATCH_PATH, json);
        vm.writeJson(value, PATCH_PATH, key);
        string memory modified = vm.readFile(PATCH_PATH);
        vm.removeFile(PATCH_PATH);
        return modified;
    }

    function _quotedJson(string memory json) private pure returns (string memory) {
        string memory escaped = vm.replace(vm.replace(json, "\\", "\\\\"), '"', '\\"');
        escaped = vm.replace(vm.replace(vm.replace(escaped, "\n", "\\n"), "\r", "\\r"), "\t", "\\t");
        return string.concat('"', escaped, '"');
    }

    function _address(address value) private pure returns (string memory) {
        return string.concat('"', vm.toString(value), '"');
    }

    function _quoted(bytes32 value) private pure returns (string memory) {
        return string.concat('"', vm.toString(value), '"');
    }
}
