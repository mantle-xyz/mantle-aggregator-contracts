// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {
    MockPropFactory,
    MockPropVenue,
    MockV3Factory,
    MockQuoterV2,
    MockSwapRouter,
    RouterStub
} from "./mocks/MockProtocols.sol";
import {MockWrappedNative} from "./mocks/MockWrappedNative.sol";

contract DeployHarness is Deploy {
    function validatePropVenue(address propVenue) external view returns (address factoryAddress) {
        return _validatePropVenue(propVenue);
    }

    function validateV3Dependencies(address v3Factory, address quoterV2, address swapRouter) external view {
        _validateV3Dependencies(v3Factory, quoterV2, swapRouter);
    }

    function validateWrappedNative(address wrappedNative) external view {
        _validateWrappedNative(wrappedNative);
    }
}

contract DeployTest is Test {
    DeployHarness private deployHarness;

    function setUp() external {
        deployHarness = new DeployHarness();
    }

    /// @dev The wrapped native token is bound once in `initialize` and has no setter, so a
    /// mistake is only correctable by redeploying the Proxy. The script checks only what it can
    /// actually establish: probing `deposit` and `withdraw` selectors would be a heuristic that
    /// neither proves WETH9 semantics nor sees through a proxy.
    function test_validateWrappedNativeAcceptsContract() external {
        MockWrappedNative wrappedNative = new MockWrappedNative();
        deployHarness.validateWrappedNative(address(wrappedNative));
    }

    function test_validateWrappedNativeRejectsZeroAddress() external {
        vm.expectRevert("WRAPPED_NATIVE");
        deployHarness.validateWrappedNative(address(0));
    }

    function test_validateWrappedNativeRejectsCodelessAddress() external {
        vm.expectRevert("WRAPPED_NATIVE");
        deployHarness.validateWrappedNative(address(0xBEEF));
    }

    function test_validatePropVenueReturnsFactory() external {
        MockPropFactory factory = new MockPropFactory();
        MockPropVenue venue = new MockPropVenue(address(factory));

        assertEq(deployHarness.validatePropVenue(address(venue)), address(factory));
    }

    function test_validatePropVenueRejectsMissingVenueCode() external {
        vm.expectRevert("PROP_VENUE");
        deployHarness.validatePropVenue(address(0xBEEF));
    }

    function test_validatePropVenueRejectsMissingFactoryGetter() external {
        RouterStub invalidVenue = new RouterStub();

        vm.expectRevert("PROP_VENUE_FACTORY");
        deployHarness.validatePropVenue(address(invalidVenue));
    }

    function test_validatePropVenueRejectsMissingFactoryCode() external {
        MockPropVenue venue = new MockPropVenue(address(0xBEEF));

        vm.expectRevert("PROP_FACTORY");
        deployHarness.validatePropVenue(address(venue));
    }

    function test_validateV3DependenciesAcceptsMatchingSuite() external {
        MockV3Factory factory = new MockV3Factory();
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));

        deployHarness.validateV3Dependencies(address(factory), address(quoter), address(swapRouter));
    }

    function test_validateV3DependenciesRejectsMissingCode() external {
        MockV3Factory factory = new MockV3Factory();
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));

        vm.expectRevert("V3_FACTORY");
        deployHarness.validateV3Dependencies(address(0xF001), address(quoter), address(swapRouter));

        vm.expectRevert("V3_QUOTER_V2");
        deployHarness.validateV3Dependencies(address(factory), address(0xF002), address(swapRouter));

        vm.expectRevert("V3_SWAP_ROUTER");
        deployHarness.validateV3Dependencies(address(factory), address(quoter), address(0xF003));
    }

    function test_validateV3DependenciesRejectsMissingFactoryGetter() external {
        MockV3Factory factory = new MockV3Factory();
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));
        RouterStub invalidPeriphery = new RouterStub();

        vm.expectRevert("V3_QUOTER_FACTORY");
        deployHarness.validateV3Dependencies(address(factory), address(invalidPeriphery), address(swapRouter));

        vm.expectRevert("V3_ROUTER_FACTORY");
        deployHarness.validateV3Dependencies(address(factory), address(quoter), address(invalidPeriphery));
    }

    function test_validateV3DependenciesRejectsFactoryMismatch() external {
        MockV3Factory factory = new MockV3Factory();
        MockV3Factory wrongFactory = new MockV3Factory();
        MockQuoterV2 quoter = new MockQuoterV2(address(factory));
        MockQuoterV2 wrongQuoter = new MockQuoterV2(address(wrongFactory));
        MockSwapRouter swapRouter = new MockSwapRouter(address(factory));
        MockSwapRouter wrongSwapRouter = new MockSwapRouter(address(wrongFactory));

        vm.expectRevert("V3_QUOTER_FACTORY");
        deployHarness.validateV3Dependencies(address(factory), address(wrongQuoter), address(swapRouter));

        vm.expectRevert("V3_ROUTER_FACTORY");
        deployHarness.validateV3Dependencies(address(factory), address(quoter), address(wrongSwapRouter));
    }
}
