// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {RouterTestBase, B} from "../helpers/RouterTestBase.sol";
import {RouteDecoder} from "../../src/engine/libraries/RouteDecoder.sol";
import {ProgramValidator} from "../../src/engine/libraries/ProgramValidator.sol";
import {RouteTypes as T} from "../../src/engine/libraries/RouteTypes.sol";

contract DecoderHarness {
    function check(bytes calldata data, address input, address output) external pure {
        T.Program memory p = RouteDecoder.decode(data, 32, 8, 4);
        ProgramValidator.validate(p, input, output);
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
