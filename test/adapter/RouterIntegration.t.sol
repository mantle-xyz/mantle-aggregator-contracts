// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AdapterTestBase, IAdapterRegistry, RouterEngine, B} from "./AdapterTestBase.sol";
import {Token, Wrapped} from "../helpers/Mocks.sol";
import {ClassicFactoryFixture, ClassicPairFixture, LBFactoryFixture, LBPairFixture} from "./AdapterFixtures.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MoeLBExecutor, MoeLBQuoter} from "../../src/adapter/MoeLBAdapter.sol";
import {V3Executor, V3Quoter} from "../../src/adapter/V3Adapter.sol";
import {V3FactoryFixture, V3PoolFixture} from "./V3Fixtures.sol";
import {RegistryV2Fixture} from "./RegistryUpgradeFixtures.sol";

contract AdapterRouterIntegrationTest is AdapterTestBase {
    Token private a;
    Token private b;
    ClassicPairFixture private cp;
    LBPairFixture private lp;
    V3PoolFixture private vp;
    MoeClassicQuoter private cq;
    MoeLBQuoter private lq;
    V3Quoter private vq;
    uint16 private classicId;
    uint16 private lbId;
    uint16 private v3Id;

    function setUp() public {
        a = new Token("A");
        b = new Token("B");
        _deployStack(address(new Wrapped()));
        ClassicFactoryFixture cf = new ClassicFactoryFixture();
        cp = new ClassicPairFixture(address(a), address(b));
        cf.setPair(address(cp));
        cq = new MoeClassicQuoter(address(cf));
        classicId =
            _register(address(new MoeClassicExecutor(address(cf))), address(cq), IAdapterRegistry.QuoteMode.STATIC);
        LBFactoryFixture lf = new LBFactoryFixture();
        lp = new LBPairFixture(address(a), address(b), 25);
        lf.setPair(25, address(lp), false);
        lq = new MoeLBQuoter(address(lf));
        lbId = _register(address(new MoeLBExecutor(address(lf))), address(lq), IAdapterRegistry.QuoteMode.STATIC);
        V3FactoryFixture vf = new V3FactoryFixture();
        bytes4 selector = bytes4(keccak256("agniSwapCallback(int256,int256,bytes)"));
        vp = new V3PoolFixture(address(a), address(b), 500, selector);
        vf.setPool(address(vp));
        vq = new V3Quoter(address(vf), selector);
        v3Id = _register(
            address(new V3Executor(address(vf), selector)), address(vq), IAdapterRegistry.QuoteMode.SANDBOX_CALL
        );
        a.mint(address(cp), 1e24);
        b.mint(address(cp), 1e24);
        cp.sync();
        a.mint(address(lp), 1e24);
        b.mint(address(lp), 1e24);
        lp.sync();
        a.mint(address(vp), 1e24);
        b.mint(address(vp), 1e24);
        a.mint(USER, 1e22);
        b.mint(USER, 1e22);
        a.mint(address(engine), 11);
        b.mint(address(engine), 13);
        a.mint(address(router), 17);
        b.mint(address(router), 19);
    }

    function testRealRegistryAndAdaptersFixedAndJITPreserveDust() public {
        for (uint256 i; i < 3; ++i) {
            uint16 id = i == 0 ? classicId : i == 1 ? lbId : v3Id;
            bytes memory data = i == 0 ? bytes("") : i == 1 ? bytes(hex"0019") : bytes(hex"0001f4");
            for (uint256 j; j < 2; ++j) {
                _swap(address(a), address(b), 1e18, 9e17, _route(address(a), address(b), id, data, j == 1));
                assertEq(a.balanceOf(address(engine)), 11);
                assertEq(b.balanceOf(address(engine)), 13);
                assertEq(a.balanceOf(address(router)), 17);
                assertEq(b.balanceOf(address(router)), 19);
            }
        }
    }

    function testRegistryUpgradePreservesExistingEngineBinding() public {
        address originalRegistry = address(registry);
        address originalEngine = address(engine);
        bytes memory entry = abi.encode(registry.getAdapter(v3Id));
        bytes memory route = _route(address(a), address(b), v3Id, hex"0001f4", true);
        _swap(address(a), address(b), 1e18, 1e18, route);

        RegistryV2Fixture next = new RegistryV2Fixture();
        bytes memory upgrade = abi.encodeCall(registry.upgradeToAndCall, (address(next), ""));
        bytes32 salt = keccak256("registry-upgrade-integration");
        timelock.schedule(address(registry), 0, upgrade, bytes32(0), salt, 48 hours);
        vm.warp(block.timestamp + 48 hours);
        timelock.execute(address(registry), 0, upgrade, bytes32(0), salt);

        assertEq(address(registry), originalRegistry);
        assertEq(address(engine), originalEngine);
        assertEq(address(engine.REGISTRY()), originalRegistry);
        assertEq(RegistryV2Fixture(address(registry)).version(), 2);
        assertEq(abi.encode(registry.getAdapter(v3Id)), entry);
        _swap(address(a), address(b), 1e18, 1e18, route);
        assertEq(b.balanceOf(RECIPIENT), 2e18);
        assertEq(a.balanceOf(address(engine)), 11);
        assertEq(b.balanceOf(address(engine)), 13);
    }

    function testMixedJITChoosesV3AndQuoteDoesNotLeavePoolChanges() public {
        bytes memory payload = abi.encodePacked(
            _candidate(classicId, ""), uint8(2), _candidate(lbId, hex"0019"), _candidate(v3Id, hex"0001f4"), uint16(0)
        );
        uint256 beforePool = a.balanceOf(address(vp));
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(1, 0, 0, 0, 1, payload);
        address[] memory tokens = new address[](2);
        tokens[0] = address(a);
        tokens[1] = address(b);
        _swap(address(a), address(b), 1e18, 1e18, B.route(tokens, hex"0001", ins));
        assertEq(a.balanceOf(address(vp)), beforePool + 1e18);
        assertEq(cp.swaps(), 0);
        assertEq(lp.swaps(), 0);
        assertEq(b.balanceOf(RECIPIENT), 1e18);
    }

    function testDisabledRealRegistryEntryRejectsEvenLosingCandidate() public {
        vm.prank(GUARDIAN);
        registry.disableAdapter(lbId);
        bytes memory payload =
            abi.encodePacked(_candidate(v3Id, hex"0001f4"), uint8(1), _candidate(lbId, hex"0019"), uint16(0));
        bytes[] memory ins = new bytes[](1);
        ins[0] = B.single(1, 0, 0, 0, 1, payload);
        address[] memory tokens = new address[](2);
        tokens[0] = address(a);
        tokens[1] = address(b);
        bytes memory route = B.route(tokens, hex"0001", ins);
        vm.startPrank(USER);
        a.approve(address(router), 1e18);
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.InvalidAdapter.selector, lbId));
        this.externalSwap(route);
        assertEq(b.balanceOf(RECIPIENT), 0);
    }

    function externalSwap(bytes calldata route) external {
        _swap(address(a), address(b), 1e18, 1, route);
    }

    function testV3PartialInputQuoteFailsAndFixedSwapRollsBack() public {
        vp.setMode(1);
        vm.expectRevert(abi.encodeWithSelector(RouterEngine.QuoteFailed.selector, uint16(0), v3Id));
        this.externalSwap(_route(address(a), address(b), v3Id, hex"0001f4", true));
        vm.expectRevert(RouterEngine.InexactInput.selector);
        this.externalSwap(_route(address(a), address(b), v3Id, hex"0001f4", false));
        assertEq(a.balanceOf(USER), 1e22);
        assertEq(b.balanceOf(RECIPIENT), 0);
        assertEq(a.balanceOf(address(engine)), 11);
    }
}
