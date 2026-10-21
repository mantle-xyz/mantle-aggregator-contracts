// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {RouterTestBase, AggregatorRouter, FeePolicy, FeeProduct} from "../helpers/RouterTestBase.sol";
import {FeePolicyPlanScript} from "../../script/libraries/FeePolicyPlanScript.sol";
import {PrepareFeePolicyBatch} from "../../script/router/PrepareFeePolicyBatch.s.sol";
import {VerifyFeePolicy} from "../../script/router/VerifyFeePolicy.s.sol";

/// @dev Environment variables and artifact files are process-wide; run with --threads 1.
contract FeeOperationsTest is RouterTestBase {
    bytes32 private constant TX = keccak256("fee operation transaction");
    bytes32 private constant BLOCK_HASH = keccak256("fee operation block");
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    PrepareFeePolicyBatch private preparer;
    VerifyFeePolicy private verifier;
    string[] private files;
    string private planPath;
    string private evidencePath;
    string private receipt;
    string private canonical;

    function setUp() public override {
        vm.setEnv("GOVERNANCE_DELAY_SECONDS", "172800");
        super.setUp();
        preparer = PrepareFeePolicyBatch(deployCode("PrepareFeePolicyBatch.s.sol:PrepareFeePolicyBatch"));
        verifier = VerifyFeePolicy(deployCode("VerifyFeePolicy.s.sol:VerifyFeePolicy"));
    }

    modifier cleanFiles() {
        _inputs();
        _;
        for (uint256 i; i < files.length; ++i) {
            if (vm.exists(files[i])) vm.removeFile(files[i]);
        }
    }

    function _inputs() private {
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
        vm.setEnv("FEE_POLICY_CHECK_FILE", "");
        vm.setEnv("ROUTER_ADDRESS", vm.toString(address(router)));
        vm.setEnv("GOVERNANCE_MULTISIG", vm.toString(address(this)));
        vm.setEnv("FEE_BPS", "25");
        vm.setEnv("FEE_RECIPIENT", vm.toString(treasury));
        vm.setEnv("FEE_POLICY_SALT", vm.toString(keccak256("reviewed fee change")));
        vm.setEnv("FEE_POLICY_EXECUTION_TX", vm.toString(TX));
    }

    function testNewNonzeroPolicyExecutesAfterDelayAndVerifiesWithoutUpgrade() public cleanFiles {
        bytes32 initial = router.currentFeePolicy(FeeProduct.SPOT);
        bytes32 version = router.executionVersion();
        uint64 nonce = vm.getNonce(address(this));
        FeePolicyPlanScript.Batch memory batch = _prepare();
        assertEq(vm.getNonce(address(this)), nonce);
        assertEq(batch.calls.length, 2);
        assertEq(router.currentFeePolicy(FeeProduct.SPOT), initial);
        _schedule(batch);
        vm.expectRevert();
        timelock.executeBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt);
        vm.warp(block.timestamp + 48 hours);
        vm.setEnv("FEE_POLICY_CHECK_FILE", planPath);
        // Rechecks use the frozen file, never changed fee inputs.
        vm.setEnv("FEE_BPS", "9999");
        assertEq(preparer.run().operationId, batch.operationId);
        vm.setEnv("FEE_POLICY_CHECK_FILE", "");
        _execute(batch);
        VerifyFeePolicy.Report memory report = verifier.run();
        assertEq(report.feeBps, 25);
        assertEq(report.feeRecipient, treasury);
        assertEq(report.operationId, batch.operationId);
        assertEq(report.transactionHash, TX);
        assertEq(report.policyHash, router.currentFeePolicy(FeeProduct.SPOT));
        assertEq(router.executionVersion(), version);
        assertFalse(router.paused());
        spotHash = report.policyHash;
        assertEq(run(fixedRoute(0), 10_000, 9_975).feeAmount, 25);
    }

    function testExistingZeroPolicyRestoresWithSingleCall() public cleanFiles {
        setSpotFee(25);
        vm.setEnv("FEE_BPS", "0");
        FeePolicyPlanScript.Batch memory batch = _prepare();
        assertEq(batch.calls.length, 1);
        _scheduleAndExecute(batch);
        assertEq(verifier.run().feeBps, 0);
    }

    function testDisabledPolicyCanBeExplicitlyReenabledAndSelected() public cleanFiles {
        bytes32 target = registerPolicy(FeeProduct.SPOT, 25, treasury);
        vm.prank(guardian_);
        router.setFeePolicyEnabled(target, false);
        FeePolicyPlanScript.Batch memory batch = _prepare();
        assertEq(batch.calls.length, 2);
        _scheduleAndExecute(batch);
        assertEq(verifier.run().policyHash, target);
        (, bool enabled) = router.getFeePolicy(target);
        assertTrue(enabled);
    }

    function testRejectsNoChangeInvalidRateSaltAndEngineRecipient() public cleanFiles {
        vm.setEnv("FEE_BPS", "0");
        _expectPrepare("noChange");
        vm.setEnv("FEE_BPS", "10000");
        _expectPrepare("terms");
        vm.setEnv("FEE_BPS", "25");
        vm.setEnv("FEE_POLICY_SALT", vm.toString(bytes32(0)));
        _expectPrepare("salt");
        vm.setEnv("FEE_POLICY_SALT", vm.toString(bytes32(uint256(1))));
        vm.setEnv("FEE_RECIPIENT", vm.toString(address(engine)));
        _expectPrepare("terms");
    }

    function testCheckRejectsUnscheduledPendingAndCancelledOperation() public cleanFiles {
        FeePolicyPlanScript.Batch memory batch = _prepare();
        vm.setEnv("FEE_POLICY_CHECK_FILE", planPath);
        _expectPrepare("operationNotReady");
        _schedule(batch);
        _expectPrepare("operationNotReady");
        vm.warp(block.timestamp + 48 hours);
        timelock.cancel(batch.operationId);
        _expectPrepare("operationNotReady");
    }

    function testGenerationDoesNotReplaceScheduledPlan() public cleanFiles {
        FeePolicyPlanScript.Batch memory batch = _prepare();
        string memory beforeJson = vm.readFile(planPath);
        _schedule(batch);
        _expectPrepare("operationAlreadyScheduled");
        assertEq(vm.readFile(planPath), beforeJson);
    }

    function testCheckRejectsPriorPolicyAndEnablementDrift() public cleanFiles {
        _prepare();
        vm.setEnv("FEE_POLICY_CHECK_FILE", planPath);
        bytes32 initial = spotHash;
        setSpotFee(10);
        _expectPrepare("previousPolicy");
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, initial);
        vm.prank(guardian_);
        router.setFeePolicyEnabled(initial, false);
        _expectPrepare("previousPolicy");
    }

    function testCheckRejectsTargetRegistrationAfterPlanGeneration() public cleanFiles {
        _prepare();
        registerPolicy(FeeProduct.SPOT, 25, treasury);
        vm.setEnv("FEE_POLICY_CHECK_FILE", planPath);
        _expectPrepare("targetState");
    }

    function testCheckRejectsPauseAndImplementationChanges() public cleanFiles {
        _prepare();
        vm.setEnv("FEE_POLICY_CHECK_FILE", planPath);
        vm.prank(guardian_);
        router.setPaused(true);
        _expectPrepare("configuration");
        vm.prank(operator_);
        router.setPaused(false);
        vm.store(address(router), IMPLEMENTATION_SLOT, bytes32(uint256(uint160(address(new AggregatorRouter())))));
        _expectPrepare("configuration");
    }

    function testCheckRejectsEngineRuntimeAndImmutableLimitChanges() public cleanFiles {
        _prepare();
        vm.setEnv("FEE_POLICY_CHECK_FILE", planPath);
        vm.mockCall(address(engine), abi.encodeWithSignature("MAX_QUOTE_GAS()"), abi.encode(uint32(300_000)));
        _expectPrepare("engineIdentity");
        vm.clearMockedCalls();
        vm.etch(address(engine), bytes.concat(address(engine).code, hex"00"));
        _expectPrepare("engineIdentity");
    }

    function testRejectsReadableFieldsAndCalldataTampering() public cleanFiles {
        _prepare();
        vm.setEnv("FEE_POLICY_CHECK_FILE", planPath);
        string memory original = vm.readFile(planPath);
        vm.writeJson("26", planPath, ".feeBps");
        _expectPrepare("savedBatch");
        vm.writeFile(planPath, original);
        vm.writeJson('"0x00"', planPath, ".executeCalldata");
        _expectPrepare("savedBatch");
        vm.writeFile(planPath, original);
        vm.writeJson(vm.toString(block.chainid + 1), planPath, ".chainId");
        _expectPrepare("savedBatch");
    }

    function testVerifierRejectsActivePolicyAndConfigurationDrift() public cleanFiles {
        FeePolicyPlanScript.Batch memory batch = _prepare();
        _scheduleAndExecute(batch);
        vm.prank(guardian_);
        router.setFeePolicyEnabled(batch.policyHash, false);
        _expectVerifyPlan("activePolicy");
        vm.prank(address(timelock));
        router.setFeePolicyEnabled(batch.policyHash, true);
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, spotHash);
        _expectVerifyPlan("activePolicy");
        vm.prank(address(timelock));
        router.setCurrentFeePolicy(FeeProduct.SPOT, batch.policyHash);
        vm.prank(guardian_);
        router.setPaused(true);
        _expectVerifyPlan("configuration");
    }

    function testVerifierRejectsNotCompletedOperation() public cleanFiles {
        FeePolicyPlanScript.Batch memory batch = _prepare();
        _scheduleAndExecute(batch);
        vm.mockCall(
            address(timelock), abi.encodeWithSignature("isOperationDone(bytes32)", batch.operationId), abi.encode(false)
        );
        _expectVerifyPlan("operationNotDone");
    }

    function testVerifierRejectsStaleEvidenceFailedReceiptAndWrongTransaction() public cleanFiles {
        FeePolicyPlanScript.Batch memory batch = _prepare();
        _scheduleAndExecute(batch);
        vm.writeJson("99", evidencePath, ".verificationBlock");
        _expectReceipt("verificationBlock");
        _writeEvidence();
        vm.setEnv("FEE_POLICY_EXECUTION_TX", vm.toString(bytes32(uint256(1))));
        _expectReceipt("transactionHash");
        vm.setEnv("FEE_POLICY_EXECUTION_TX", vm.toString(TX));
        string memory path = string.concat(planPath, ".receipt-test.json");
        files.push(path);
        vm.writeFile(path, receipt);
        vm.writeJson("0", path, ".status");
        receipt = vm.readFile(path);
        _writeEvidence();
        _expectReceipt("status");
    }

    function testVerifierRejectsOrphanedBlockAndIncorrectTransactionIndex() public cleanFiles {
        FeePolicyPlanScript.Batch memory batch = _prepare();
        _scheduleAndExecute(batch);
        string memory path = string.concat(planPath, ".canonical-test.json");
        files.push(path);
        string memory original = canonical;
        vm.writeFile(path, canonical);
        vm.writeJson(_quote(vm.toString(bytes32(uint256(1)))), path, ".hash");
        canonical = vm.readFile(path);
        _writeEvidence();
        _expectReceipt("canonicalBlock");
        vm.writeFile(path, original);
        vm.writeJson(string.concat('["', vm.toString(bytes32(uint256(1))), '"]'), path, ".transactions");
        canonical = vm.readFile(path);
        _writeEvidence();
        _expectReceipt("transactionIndex");
    }

    function testVerifierRejectsMissingChangedAndRemovedExecutionEvents() public cleanFiles {
        FeePolicyPlanScript.Batch memory batch = _prepare();
        _scheduleAndExecute(batch);
        string memory path = string.concat(planPath, ".receipt-test.json");
        files.push(path);
        string memory original = receipt;
        vm.writeFile(path, receipt);
        vm.writeJson("[]", path, ".logs");
        receipt = vm.readFile(path);
        _writeEvidence();
        _expectReceipt("eventCount");
        // Registration precedes the first CallExecuted event. Replace the exact encoded data;
        // writeJson does not support array indexing when updating nested object keys.
        receipt = vm.replace(original, vm.toString(vm.parseJsonBytes(original, ".logs[1].data")), "0x00");
        _writeEvidence();
        _expectReceipt("callData");
        receipt = vm.replace(original, '"removed":false', '"removed":true');
        _writeEvidence();
        _expectReceipt("logMetadata");
    }

    function _prepare() private returns (FeePolicyPlanScript.Batch memory batch) {
        batch = preparer.run();
        planPath = string.concat(
            "deployments/fee-policy-", vm.toString(block.chainid), "-", vm.toString(batch.operationId), ".json"
        );
        evidencePath = string.concat(planPath, ".rpc-test.json");
        files.push(planPath);
        files.push(evidencePath);
        vm.setEnv("FEE_POLICY_VERIFY_FILE", planPath);
        vm.setEnv("FEE_POLICY_RPC_EVIDENCE_FILE", evidencePath);
    }

    function _schedule(FeePolicyPlanScript.Batch memory batch) private {
        timelock.scheduleBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt, 48 hours);
    }

    function _scheduleAndExecute(FeePolicyPlanScript.Batch memory batch) private {
        _schedule(batch);
        vm.warp(block.timestamp + 48 hours);
        _execute(batch);
    }

    function _execute(FeePolicyPlanScript.Batch memory batch) private {
        vm.roll(100);
        vm.recordLogs();
        timelock.executeBatch(batch.targets, batch.values, batch.calls, bytes32(0), batch.salt);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        string memory entries;
        for (uint256 i; i < logs.length; ++i) {
            string memory topics;
            for (uint256 j; j < logs[i].topics.length; ++j) {
                topics = string.concat(topics, j == 0 ? "" : ",", _quote(vm.toString(logs[i].topics[j])));
            }
            entries = string.concat(
                entries,
                i == 0 ? "" : ",",
                '{"address":',
                _quote(vm.toString(logs[i].emitter)),
                ',"topics":[',
                topics,
                '],"data":',
                _quote(vm.toString(logs[i].data)),
                ',"removed":false,',
                _metadata(),
                "}"
            );
        }
        receipt = string.concat('{"status":1,', _metadata(), ',"logs":[', entries, "]}");
        canonical = string.concat(
            '{"number":100,"hash":', _quote(vm.toString(BLOCK_HASH)), ',"transactions":[', _quote(vm.toString(TX)), "]}"
        );
        _writeEvidence();
    }

    function _metadata() private pure returns (string memory) {
        return string.concat(
            '"transactionHash":',
            _quote(vm.toString(TX)),
            ',"blockHash":',
            _quote(vm.toString(BLOCK_HASH)),
            ',"blockNumber":100,"transactionIndex":0'
        );
    }

    function _writeEvidence() private {
        vm.writeFile(
            evidencePath,
            string.concat(
                '{"verificationBlock":100,"receipt":', _quote(receipt), ',"canonical":', _quote(canonical), "}"
            )
        );
    }

    function _quote(string memory value) private pure returns (string memory) {
        bytes memory data = bytes(value);
        bytes memory escaped = new bytes(data.length * 6 + 2);
        uint256 at;
        escaped[at++] = '"';
        bytes memory digits = "0123456789abcdef";
        for (uint256 i; i < data.length; ++i) {
            if (uint8(data[i]) < 32) {
                escaped[at++] = "\\";
                escaped[at++] = "u";
                escaped[at++] = "0";
                escaped[at++] = "0";
                escaped[at++] = digits[uint8(data[i]) >> 4];
                escaped[at++] = digits[uint8(data[i]) & 15];
            } else {
                if (data[i] == '"' || data[i] == "\\") escaped[at++] = "\\";
                escaped[at++] = data[i];
            }
        }
        escaped[at++] = '"';
        assembly ("memory-safe") { mstore(escaped, at) }
        return string(escaped);
    }

    function _expectPrepare(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(FeePolicyPlanScript.InvalidFeePlan.selector, field));
        preparer.run();
    }

    function _expectVerifyPlan(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(FeePolicyPlanScript.InvalidFeePlan.selector, field));
        verifier.run();
    }

    function _expectReceipt(bytes32 field) private {
        vm.expectRevert(abi.encodeWithSelector(VerifyFeePolicy.InvalidFeeReceipt.selector, field));
        verifier.run();
    }
}
