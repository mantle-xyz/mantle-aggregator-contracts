// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {RouterTestBase, B, ExecutionReceipt} from "../helpers/RouterTestBase.sol";
import {RouteDecoder} from "../../src/engine/libraries/RouteDecoder.sol";
import {ProgramValidator} from "../../src/engine/libraries/ProgramValidator.sol";
import {RouteTypes as T} from "../../src/engine/libraries/RouteTypes.sol";

contract DecoderHarness {
    function check(bytes calldata data, address input, address output) external pure {
        T.Program memory p = RouteDecoder.decode(data, 32, 8, 4);
        ProgramValidator.validate(p, input, output);
    }

    function checkWithInstructionLimit(bytes calldata data, address input, address output, uint256 maxInstructions)
        external
        pure
        returns (bool[] memory)
    {
        return ProgramValidator.validate(RouteDecoder.decode(data, maxInstructions, 8, 4), input, output);
    }
}

contract EngineValidationTest is RouterTestBase {
    DecoderHarness internal harness;

    function setUp() public override {
        super.setUp();
        harness = new DecoderHarness();
    }

    function reject(bytes memory route) internal {
        vm.expectRevert();
        harness.check(route, address(a), address(b));
    }

    function testEveryTruncationAndTrailingByteRejected() public {
        bytes memory valid = fixedRoute(0);
        for (uint256 n; n < valid.length; ++n) {
            bytes memory truncated = new bytes(n);
            for (uint256 j; j < n; ++j) {
                truncated[j] = valid[j];
            }
            reject(truncated);
        }
        reject(bytes.concat(valid, hex"00"));
    }

    function testUnknownFormatOpcodeInputAmountAndOutOfBounds() public {
        bytes memory route = fixedRoute(0);
        route[0] = 0x02;
        reject(route);
        route = fixedRoute(0); // header + 2 addresses + 2 slots
        route[47] = 0x02;
        reject(route);
        route = fixedRoute(0);
        route[48] = 0x02;
        reject(route);
        route = fixedRoute(0);
        route[49] = 0xff;
        reject(route);
        route = fixedRoute(0);
        route[53] = 0x03;
        reject(route);
    }

    function testDuplicateAndNativeTokenRejected() public {
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 0));
        reject(B.route(tokens2(address(a), address(a)), hex"0001", ins));
        reject(B.route(tokens2(router.NATIVE(), address(b)), hex"0001", ins));
    }

    function testUnusedTokenRejectedAtEveryTablePosition() public {
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 0));
        for (uint256 unused; unused < 3; ++unused) {
            address[] memory ts = new address[](3);
            ts[unused] = address(c);
            uint8 input = unused == 0 ? 1 : 0;
            uint8 output = unused == 2 ? 1 : 2;
            ts[input] = address(a);
            ts[output] = address(b);
            bytes memory route = B.route(ts, abi.encodePacked(input, output), ins);
            vm.expectRevert(ProgramValidator.InvalidTokenTable.selector);
            harness.check(route, address(a), address(b));
        }
    }

    function testFullUint8TokenTableRequiresHighestReferenceBit() public {
        address[] memory ts = new address[](255);
        bytes memory slotTokens = new bytes(255);
        bytes[] memory ins = new bytes[](254);
        for (uint256 i; i < 255; ++i) {
            ts[i] = address(uint160(i + 1));
            slotTokens[i] = bytes1(uint8(i));
            if (i < 254) {
                ins[i] = B.single(0, uint8(i), 0, 0, uint8(i + 1), B.candidate(1, address(v), 0));
            }
        }
        bool[] memory terminals = harness.checkWithInstructionLimit(B.route(ts, slotTokens, ins), ts[0], ts[254], 254);
        assertEq(terminals.length, 255);
        for (uint256 i; i < 255; ++i) {
            assertEq(terminals[i], i == 254);
        }

        // Keep the slot graph intact and use a valid distinct-token final hop back to token 0.
        // Only token-table entry 254 is now unused; no same-token hop or terminal mismatch masks it.
        slotTokens[254] = 0;
        bytes memory missingHighestReference = B.route(ts, slotTokens, ins);
        vm.expectRevert(ProgramValidator.InvalidTokenTable.selector);
        harness.checkWithInstructionLimit(missingHighestReference, ts[0], ts[0], 254);
    }

    function testUnusedTokenRejectedBeforeExternalChecksAndFundingRolledBack() public {
        address[] memory ts = new address[](3);
        ts[0] = address(a);
        ts[1] = address(b);
        ts[2] = address(c);
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 0));
        bytes memory route = B.route(ts, hex"0001", ins);
        uint256 amount = 101;
        a.mint(address(engine), 13);
        a.mint(address(router), 11);
        b.mint(recipient, 17);
        uint256 payerBefore = a.balanceOf(user);
        vm.prank(user);
        a.approve(address(router), amount);
        vm.expectCall(address(a), abi.encodeCall(a.transferFrom, (user, address(engine), amount)), uint64(1));
        vm.expectCall(address(c), bytes(""), uint64(0));
        vm.expectCall(address(registry), bytes(""), uint64(0));
        vm.expectCall(address(executor), bytes(""), uint64(0));
        vm.expectCall(address(quoter), bytes(""), uint64(0));
        vm.expectRevert(ProgramValidator.InvalidTokenTable.selector);
        run(route, amount, 0);
        assertEq(a.balanceOf(user), payerBefore);
        assertEq(a.allowance(user, address(router)), amount, "input allowance must roll back with funding");
        assertEq(a.balanceOf(address(engine)), 13);
        assertEq(a.balanceOf(address(router)), 11);
        assertEq(b.balanceOf(recipient), 17);
        assertEq(v.calls(), 0);
    }

    function testOneTokenTableEntryCanBackMultipleValidSlots() public {
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v), 0));
        bytes memory route = B.route(tokens2(address(a), address(b)), hex"000101", ins);
        harness.check(route, address(a), address(b));
        uint256 payerBefore = a.balanceOf(user);
        uint256 recipientBefore = b.balanceOf(recipient);
        ExecutionReceipt memory receipt = run(route, 101, 101);
        assertEq(receipt.grossAmountOut, 101);
        assertEq(a.balanceOf(user), payerBefore - 101);
        assertEq(b.balanceOf(recipient), recipientBefore + 101);
        assertEq(v.calls(), 2);
        assertEq(v.lastInput(), 51, "remainder includes BPS rounding dust");
    }

    function testFutureInputSourceOverwriteAndSelfReferenceRejected() public {
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(0, 1, 0, 0, 1, B.candidate(1, address(v), 0));
        reject(B.route(tokens2(address(a), address(b)), hex"0001", ins));
        ins[0] = B.single(0, 0, 0, 0, 0, B.candidate(1, address(v), 0));
        reject(B.route(tokens2(address(a), address(b)), hex"0001", ins));
    }

    function testAllCannotHaveSecondConsumer() public {
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 0, 0, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 0, 0, 2, B.candidate(1, address(v), 0));
        reject(B.route(tokens2(address(a), address(b)), hex"000101", ins));
    }

    function testMissingRemainderAndOversubscribedBpsRejected() public {
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 1, 5000, 2, B.candidate(1, address(v), 0));
        reject(B.route(tokens2(address(a), address(b)), hex"000101", ins));
        bytes[] memory extra = new bytes[](3);
        extra[0] = ins[0];
        extra[1] = B.single(0, 0, 1, 5001, 2, B.candidate(1, address(v), 0));
        extra[2] = B.single(0, 0, 2, 0, 3, B.candidate(1, address(v), 0));
        reject(B.route(tokens2(address(a), address(b)), hex"00010101", extra));
    }

    function testMergeMembersSortedUniqueExclusiveAndSameAsset() public {
        address[] memory ts = new address[](3);
        ts[0] = address(a);
        ts[1] = address(b);
        ts[2] = address(c);
        bytes[] memory ins = new bytes[](3);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v), 0));
        ins[2] = B.merge(0, 3, 0, 0, hex"0201", 4, B.candidate(1, address(v), 0));
        reject(B.route(ts, hex"0002020201", ins));
        ins[2] = B.merge(0, 3, 0, 0, hex"0101", 4, B.candidate(1, address(v), 0));
        reject(B.route(ts, hex"0002020201", ins));
        ins[2] = B.merge(0, 3, 0, 0, hex"0102", 4, B.candidate(1, address(v), 0));
        reject(B.route(ts, hex"0002010201", ins));
        // A merge member cannot also have been consumed by an earlier BPS, even if rounded to zero.
        bytes[] memory four = new bytes[](4);
        four[0] = ins[0];
        four[1] = ins[1];
        four[2] = B.single(0, 1, 1, 1, 5, B.candidate(1, address(v), 0));
        four[3] = ins[2];
        reject(B.route(ts, hex"000202020101", four));
    }

    function testMergedSlotCannotAliasOrBeTerminal() public {
        address[] memory ts = new address[](3);
        ts[0] = address(a);
        ts[1] = address(b);
        ts[2] = address(c);
        bytes[] memory ins = new bytes[](3);
        ins[0] = B.single(0, 0, 1, 5000, 1, B.candidate(1, address(v), 0));
        ins[1] = B.single(0, 0, 2, 0, 2, B.candidate(1, address(v), 0));
        ins[2] = B.merge(0, 1, 0, 0, hex"0102", 3, B.candidate(1, address(v), 0));
        reject(B.route(ts, hex"00020201", ins));
        ins[2] = B.merge(0, 3, 1, 5000, hex"0102", 4, B.candidate(1, address(v), 0));
        reject(B.route(ts, hex"0002020201", ins));
    }

    function testCompilerExact182ByteFixtureDecodes() public {
        address[] memory ts = new address[](4);
        ts[0] = address(a);
        ts[1] = address(c);
        ts[2] = address(d);
        ts[3] = address(b);
        bytes memory header = abi.encodePacked(uint8(1), uint8(4), uint8(7), uint16(5));
        for (uint256 i; i < 4; ++i) {
            header = bytes.concat(header, bytes20(ts[i]));
        }
        bytes memory data = bytes.concat(
            header,
            hex"00010102010103",
            hex"010001000d0001138800070001a101000b0001f10001",
            hex"000002000500010dac00070001a2",
            hex"00000300050002000000080001c1",
            hex"00000400050300000000070001a3",
            hex"010106000d050000000301020400080001c201000c0001f20001"
        );
        assertEq(data.length, 182);
        harness.check(data, address(a), address(b));
    }

    function testFuzzUnknownVersionAlwaysRejected(uint8 version) public {
        vm.assume(version != 1);
        bytes memory data = fixedRoute(0);
        data[0] = bytes1(version);
        reject(data);
    }
}
