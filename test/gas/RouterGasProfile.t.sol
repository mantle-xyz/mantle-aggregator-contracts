// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// Gas regression gate over the real Registry proxy, real adapters and protocol fixtures.
// Run with `forge test --isolate --match-path 'test/gas/*' -vv`: every swap is then its own cold
// transaction. Bounds are the measured values at the time of the last change plus 2%; without
// --isolate the numbers are lower and the bounds still hold.
import {console2} from "forge-std/Test.sol";
import {AdapterTestBase, IAdapterRegistry, B} from "../adapter/AdapterTestBase.sol";
import {Token, Wrapped} from "../helpers/Mocks.sol";
import {ClassicFactoryFixture, ClassicPairFixture} from "../adapter/AdapterFixtures.sol";
import {V3FactoryFixture, V3PoolFixture} from "../adapter/V3Fixtures.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {V3Executor, V3Quoter} from "../../src/adapter/V3Adapter.sol";
import {SwapRequest} from "../../src/interfaces/RouterTypes.sol";

contract RouterGasProfileTest is AdapterTestBase {
    Token private a;
    Token private b;
    uint16 private classicId;
    uint16 private v3Id;

    function setUp() public {
        a = new Token("A");
        b = new Token("B");
        _deployStack(address(new Wrapped()));
        ClassicFactoryFixture cf = new ClassicFactoryFixture();
        ClassicPairFixture cp = new ClassicPairFixture(address(a), address(b));
        cf.setPair(address(cp));
        classicId = _register(
            address(new MoeClassicExecutor(address(cf))),
            address(new MoeClassicQuoter(address(cf))),
            IAdapterRegistry.QuoteMode.STATIC
        );
        V3FactoryFixture vf = new V3FactoryFixture();
        bytes4 selector = bytes4(keccak256("agniSwapCallback(int256,int256,bytes)"));
        V3PoolFixture vp = new V3PoolFixture(address(a), address(b), 500, selector);
        vf.setPool(address(vp));
        v3Id = _register(
            address(new V3Executor(address(vf), selector)),
            address(new V3Quoter(address(vf), selector)),
            IAdapterRegistry.QuoteMode.SANDBOX_CALL
        );
        a.mint(address(cp), 1e24);
        b.mint(address(cp), 1e24);
        cp.sync();
        a.mint(address(vp), 1e24);
        b.mint(address(vp), 1e24);
        a.mint(USER, 1e22);
        b.mint(USER, 1e22);
        vm.startPrank(USER);
        a.approve(address(router), type(uint256).max);
        b.approve(address(router), type(uint256).max);
        vm.stopPrank();
        // Warm-up swap so token / pool / registry storage is in a realistic "already used" state;
        // --isolate still makes every later call a cold transaction of its own.
        _measure(
            "warmup",
            address(a),
            address(b),
            _route(address(a), address(b), v3Id, hex"0001f4", false),
            type(uint256).max
        );
    }

    function _measure(string memory label, address input, address output, bytes memory route, uint256 bound)
        private
        returns (uint256 used)
    {
        SwapRequest memory req = SwapRequest(
            input, output, 1e18, 1, RECIPIENT, block.timestamp + 1 hours, spot, router.executionVersion()
        );
        vm.prank(USER);
        uint256 before = gasleft();
        router.swap(req, route);
        used = before - gasleft();
        console2.log(label, used);
        assertLe(used, bound, label);
    }

    function _twoHop() private view returns (bytes memory) {
        address[] memory tokens = new address[](2);
        tokens[0] = address(a);
        tokens[1] = address(b);
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 0, 0, 1, _candidate(v3Id, hex"0001f4"));
        ins[1] = B.single(0, 1, 0, 0, 2, _candidate(classicId, ""));
        return B.route(tokens, hex"000100", ins);
    }

    function _jit() private view returns (bytes memory) {
        bytes memory payload = bytes.concat(
            _candidate(v3Id, hex"0001f4"),
            abi.encodePacked(uint8(1)),
            _candidate(classicId, ""),
            abi.encodePacked(uint16(0))
        );
        address[] memory tokens = new address[](2);
        tokens[0] = address(a);
        tokens[1] = address(b);
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(1, 0, 0, 0, 1, payload);
        return B.route(tokens, hex"0001", ins);
    }

    function testGas_OneHopV3() public {
        _measure("1hop-v3", address(a), address(b), _route(address(a), address(b), v3Id, hex"0001f4", false), 300_000);
    }

    function testGas_OneHopClassic() public {
        _measure("1hop-classic", address(a), address(b), _route(address(a), address(b), classicId, "", false), 318_000);
    }

    function _twoHopSameAdapter() private view returns (bytes memory) {
        address[] memory tokens = new address[](2);
        tokens[0] = address(a);
        tokens[1] = address(b);
        bytes[] memory ins = new bytes[](2);
        ins[0] = B.single(0, 0, 0, 0, 1, _candidate(classicId, ""));
        ins[1] = B.single(0, 1, 0, 0, 2, _candidate(classicId, ""));
        return B.route(tokens, hex"000100", ins);
    }

    function testGas_TwoHopSameAdapter() public {
        _measure("2hop-classic-classic", address(a), address(a), _twoHopSameAdapter(), 410_000);
    }

    function testGas_TwoHop() public {
        _measure("2hop-v3-classic", address(a), address(a), _twoHop(), 449_000);
    }

    function testGas_JitOneHop() public {
        _measure("jit-v3-base+classic", address(a), address(b), _jit(), 404_000);
    }
}
