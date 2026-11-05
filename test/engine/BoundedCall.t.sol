// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BoundedCall} from "../../src/engine/libraries/BoundedCall.sol";

contract BoundedOutcomeFixture {
    uint256 public counter;

    function respond(bytes calldata response, bool fail, bool write) external {
        if (write) ++counter;
        bytes memory data = response;
        assembly ("memory-safe") {
            if fail { revert(add(data, 32), mload(data)) }
            return(add(data, 32), mload(data))
        }
    }

    function sized(uint256 length, bool fail) external pure {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 42)
            if fail { revert(ptr, length) }
            return(ptr, length)
        }
    }

    function burn(uint256 amount) external view returns (uint256) {
        uint256 started = gasleft();
        while (started - gasleft() < amount) {}
        return 42;
    }

    function exhaust() external pure {
        assembly ("memory-safe") { for {} 1 {} {} }
    }

    function bomb(bool fail) external view {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 42)
            mstore(add(ptr, sub(262144, 32)), 0)
            for {} gt(gas(), 1000) {} {}
            if fail { revert(ptr, 262144) }
            return(ptr, 262144)
        }
    }

    function delegated(uint256 value, uint256 length, bool fail) external {
        counter = value;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, value)
            if fail { revert(ptr, length) }
            return(ptr, length)
        }
    }
}

/// @dev Exercises the real library with explicit child outcomes. A successful sandbox
/// return or arbitrary selector is a library-boundary fixture, not a production Engine path.
contract BoundedCallHarness {
    uint256 public delegatedValue;

    function word(address target, bytes memory data, uint256 limit, bool readOnly, uint256 reserve)
        external
        returns (bool ok, uint256 value)
    {
        return BoundedCall.word(target, data, limit, readOnly, reserve);
    }

    function sandbox(address target, bytes memory data, uint256 limit, bytes4 selector, uint256 reserve)
        external
        returns (bool ok, uint256 value)
    {
        uint256[3] memory canary = [uint256(0x1234), uint256(0x5678), type(uint256).max];
        (ok, value) = BoundedCall.sandbox(target, data, limit, selector, reserve);
        require(canary[0] == 0x1234 && canary[1] == 0x5678 && canary[2] == type(uint256).max, "memory clobbered");
    }

    function unbounded(address target, bytes memory data, bool readOnly, uint256 reserve)
        external
        returns (bool ok, uint256 value, bool exhausted)
    {
        uint256 gasBefore = gasleft();
        (ok, value) = BoundedCall.word(target, data, BoundedCall.UNBOUNDED, readOnly, reserve);
        exhausted = !ok && BoundedCall.exhausted(gasBefore, reserve);
    }

    function delegated(address target, bytes memory data) external returns (bool) {
        return BoundedCall.delegate(target, data);
    }
}

contract BoundedCallTest is Test {
    BoundedCallHarness private harness;
    BoundedOutcomeFixture private target;
    bytes4 private constant QUOTE = bytes4(keccak256("QuoteResult(uint256)"));
    uint256 private constant BUDGET = 500_000;

    function setUp() public {
        harness = new BoundedCallHarness();
        target = new BoundedOutcomeFixture();
    }

    function _data(bytes memory response, bool fail, bool write) private pure returns (bytes memory) {
        return abi.encodeCall(BoundedOutcomeFixture.respond, (response, fail, write));
    }

    function testFuzzWordPreservesEveryBitInStaticAndMutableModes(uint256 expected, bool readOnly) public {
        (bool ok, uint256 value) =
            harness.word(address(target), _data(abi.encode(expected), false, false), BUDGET, readOnly, 50_000);
        assertTrue(ok);
        assertEq(value, expected);
    }

    function testWordRejectsEveryNonWordLengthIncludingReturnBombs() public {
        uint256[8] memory lengths = [uint256(0), 1, 31, 33, 64, 4096, 65536, 262144];
        for (uint256 i; i < lengths.length; ++i) {
            for (uint256 mode; mode < 2; ++mode) {
                (bool ok, uint256 value) = harness.word(
                    address(target), abi.encodeCall(target.sized, (lengths[i], false)), BUDGET, mode == 0, 50_000
                );
                assertFalse(ok);
                assertEq(value, 0);
            }
        }
        (bool valid, uint256 output) =
            harness.word(address(target), abi.encodeCall(target.sized, (uint256(32), false)), BUDGET, true, 50_000);
        assertTrue(valid);
        assertEq(output, 42);
    }

    function testRevertedWordIsNotAcceptedAsSuccessfulQuote() public {
        for (uint256 mode; mode < 2; ++mode) {
            (bool ok, uint256 value) = harness.word(
                address(target), _data(abi.encode(uint256(77)), true, mode != 0), BUDGET, mode == 0, 50_000
            );
            assertFalse(ok);
            assertEq(value, 0);
            assertEq(target.counter(), 0);
        }
    }

    function testStaticCallCannotMutateButOrdinaryCallCan() public {
        bytes memory data = _data(abi.encode(uint256(7)), false, true);
        (bool staticOk, uint256 staticValue) = harness.word(address(target), data, BUDGET, true, 50_000);
        assertFalse(staticOk);
        assertEq(staticValue, 0);
        assertEq(target.counter(), 0);
        (bool mutableOk, uint256 mutableValue) = harness.word(address(target), data, BUDGET, false, 50_000);
        assertTrue(mutableOk);
        assertEq(mutableValue, 7);
        assertEq(target.counter(), 1);
    }

    function testChildOutOfGasIsUnavailableAndParentStillReturns() public {
        for (uint256 mode; mode < 2; ++mode) {
            (bool ok, uint256 value) =
                harness.word(address(target), abi.encodeCall(target.exhaust, ()), 20_000, mode == 0, 50_000);
            assertFalse(ok);
            assertEq(value, 0);
        }
        (bool sandboxOk, uint256 sandboxValue) =
            harness.sandbox(address(target), abi.encodeCall(target.exhaust, ()), 20_000, QUOTE, 50_000);
        assertFalse(sandboxOk);
        assertEq(sandboxValue, 0);
    }

    function testParentGasGuardRejectsBeforeCallingChild() public {
        bytes memory data = _data(abi.encode(uint256(1)), false, true);
        vm.expectCall(address(target), data, uint64(0));
        (bool wordOk, bytes memory wordError) = address(harness).call{gas: 100_000}(
            abi.encodeCall(harness.word, (address(target), data, BUDGET, false, uint256(50_000)))
        );
        assertFalse(wordOk);
        assertEq(wordError, abi.encodeWithSelector(BoundedCall.InsufficientQuoteGas.selector));
        (bool sandboxOk, bytes memory sandboxError) = address(harness).call{gas: 100_000}(
            abi.encodeCall(harness.sandbox, (address(target), data, BUDGET, QUOTE, uint256(50_000)))
        );
        assertFalse(sandboxOk);
        assertEq(sandboxError, abi.encodeWithSelector(BoundedCall.InsufficientQuoteGas.selector));
        assertEq(target.counter(), 0);
    }

    function testFuzzSandboxAcceptsExactTaggedRevertAndRollsBackState(uint256 expected) public {
        (bool ok, uint256 value) = harness.sandbox(
            address(target), _data(abi.encodeWithSelector(QUOTE, expected), true, true), BUDGET, QUOTE, 50_000
        );
        assertTrue(ok);
        assertEq(value, expected);
        assertEq(target.counter(), 0);
    }

    function testSuccessfulTaggedReturnIsNotASandboxQuote() public {
        (bool ok, uint256 value) = harness.sandbox(
            address(target), _data(abi.encodeWithSelector(QUOTE, uint256(42)), false, false), BUDGET, QUOTE, 50_000
        );
        assertFalse(ok);
        assertEq(value, 0);
    }

    function testSandboxRejectsWrongSelectorsAndMalformedLengths() public {
        bytes[7] memory payloads = [
            bytes(""),
            hex"deadbeef",
            abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(42)),
            abi.encode(uint256(42)),
            abi.encodePacked(QUOTE, uint248(42)),
            abi.encodePacked(QUOTE, uint256(42), uint8(0)),
            abi.encodeWithSelector(BoundedCall.InsufficientQuoteGas.selector, uint256(42))
        ];
        for (uint256 i; i < payloads.length; ++i) {
            (bool ok, uint256 value) =
                harness.sandbox(address(target), _data(payloads[i], true, true), BUDGET, QUOTE, 50_000);
            assertFalse(ok);
            assertEq(value, 0);
            assertEq(target.counter(), 0);
        }
    }

    function testOnlyExactFourByteGasErrorBubblesFromTrustedSandbox() public {
        vm.expectRevert(BoundedCall.InsufficientQuoteGas.selector);
        harness.sandbox(
            address(target),
            _data(abi.encodeWithSelector(BoundedCall.InsufficientQuoteGas.selector), true, true),
            BUDGET,
            QUOTE,
            50_000
        );
        assertEq(target.counter(), 0);
        (bool ok, uint256 value) = harness.sandbox(
            address(target),
            _data(abi.encodePacked(BoundedCall.InsufficientQuoteGas.selector, uint8(0)), true, false),
            BUDGET,
            QUOTE,
            50_000
        );
        assertFalse(ok);
        assertEq(value, 0);
    }

    function testSandboxDiscardsOversizedRevertWithoutCopyingIt() public {
        (bool ok, uint256 value) = harness.sandbox(
            address(target), abi.encodeCall(target.sized, (uint256(262144), true)), BUDGET, QUOTE, 50_000
        );
        assertFalse(ok);
        assertEq(value, 0);
        (ok, value) = harness.sandbox(
            address(target), _data(abi.encodeWithSelector(QUOTE, uint256(0)), true, false), BUDGET, QUOTE, 50_000
        );
        assertTrue(ok);
        assertEq(value, 0);
    }

    function testReturndataBombCannotConsumeReservedParentGas() public {
        // The child expands 256 KiB and then burns its budget. Copying that buffer
        // costs more than the parent's remaining gas; bounded calls must survive.
        (bool ok, uint256 value) =
            harness.word{gas: 620_000}(address(target), abi.encodeCall(target.bomb, (false)), BUDGET, true, 50_000);
        assertFalse(ok);
        assertEq(value, 0);
        (ok, value) =
            harness.sandbox{gas: 620_000}(address(target), abi.encodeCall(target.bomb, (true)), BUDGET, QUOTE, 50_000);
        assertFalse(ok);
        assertEq(value, 0);
    }

    function testDelegatePreservesContextAndRollsBackFailedWritesWithLargeReturndata() public {
        assertTrue(
            harness.delegated(address(target), abi.encodeCall(target.delegated, (uint256(77), uint256(262144), false)))
        );
        assertEq(harness.delegatedValue(), 77);
        assertEq(target.counter(), 0);
        assertFalse(
            harness.delegated(address(target), abi.encodeCall(target.delegated, (uint256(99), uint256(262144), true)))
        );
        assertEq(harness.delegatedValue(), 77);
        assertEq(target.counter(), 0);
    }

    function testUnboundedWordForwardsBeyondAnyFixedBudget() public {
        for (uint256 mode; mode < 2; ++mode) {
            (bool ok, uint256 value, bool exhausted) =
                harness.unbounded(address(target), abi.encodeCall(target.burn, (BUDGET * 4)), mode == 0, 50_000);
            assertTrue(ok);
            assertEq(value, 42);
            assertFalse(exhausted);
        }
    }

    function testUnboundedExhaustionIsDetectedAndParentKeepsReserve() public {
        for (uint256 mode; mode < 2; ++mode) {
            (bool ok, uint256 value, bool exhausted) = harness.unbounded{gas: 1_000_000}(
                address(target), abi.encodeCall(target.exhaust, ()), mode == 0, 50_000
            );
            assertFalse(ok);
            assertEq(value, 0);
            assertTrue(exhausted);
        }
    }

    function testUnboundedEarlyRevertIsNotExhaustion() public {
        for (uint256 mode; mode < 2; ++mode) {
            (bool ok, uint256 value, bool exhausted) = harness.unbounded{gas: 1_000_000}(
                address(target), _data(abi.encode(uint256(1)), true, false), mode == 0, 50_000
            );
            assertFalse(ok);
            assertEq(value, 0);
            assertFalse(exhausted);
        }
    }

    function testUnboundedGuardRejectsWhenOnlyTheReserveRemains() public {
        bytes memory data = _data(abi.encode(uint256(1)), false, true);
        vm.expectCall(address(target), data, uint64(0));
        (bool ok, bytes memory reason) = address(harness).call{gas: 50_000}(
            abi.encodeCall(harness.unbounded, (address(target), data, false, uint256(50_000)))
        );
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSelector(BoundedCall.InsufficientQuoteGas.selector));
        assertEq(target.counter(), 0);
    }

    function testUnboundedReturndataBombCannotConsumeReservedParentGas() public {
        (bool ok, uint256 value,) =
            harness.unbounded{gas: 620_000}(address(target), abi.encodeCall(target.bomb, (false)), true, 50_000);
        assertFalse(ok);
        assertEq(value, 0);
    }

    function testFuzzGasRequirementUsesCeilingEip150Headroom(uint32 rawLimit, uint32 rawReserve) public pure {
        uint256 limit = rawLimit;
        uint256 reserve = rawReserve;
        uint256 ceiling = limit / 63 + (limit % 63 == 0 ? 0 : 1);
        assertEq(BoundedCall.gasRequired(limit, reserve), limit + ceiling + reserve + 5000);
    }
}
