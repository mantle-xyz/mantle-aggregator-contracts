// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployPropAmmAdapter} from "../../script/adapter/DeployPropAmmAdapter.s.sol";
import {MantlePropAmmExecutor, MantlePropAmmQuoter} from "../../src/adapter/MantlePropAmmAdapter.sol";
import {
    MantlePropAmmFactoryFixture,
    MantlePropAmmPoolFixture,
    MantlePropAmmVenueFixture,
    PropAmmToken
} from "./MantlePropAmmFixtures.sol";

/// @dev A code-bearing contract without factory(), such as a pool pasted in place of the Venue.
contract NotAVenue {}

/// @dev A Venue whose Factory address has no code.
contract VenueWithoutFactory {
    function factory() external pure returns (address) {
        return address(0xFAC7);
    }
}

/// @dev These tests modify process-wide environment variables; run with --threads 1.
contract DeployPropAmmAdapterTest is Test {
    address private constant DEPLOYER = address(0xD3);

    DeployPropAmmAdapter private script;
    MantlePropAmmVenueFixture private venue;
    address private factory;

    function setUp() public {
        script = new DeployPropAmmAdapter();
        factory = address(new MantlePropAmmFactoryFixture());
        MantlePropAmmPoolFixture pool = new MantlePropAmmPoolFixture(
            address(new PropAmmToken("BASE")), address(new PropAmmToken("QUOTE")), factory
        );
        venue = new MantlePropAmmVenueFixture(factory, pool);
    }

    function testDeploysExecutorThenQuoterBoundToTheVenue() public {
        vm.setEnv("ADAPTER_MANTLE_PROPAMM_VENUE", vm.toString(address(venue)));
        uint64 nonce = vm.getNonce(DEPLOYER);
        DeployPropAmmAdapter.DeployedPair memory pair = _run();
        string memory manifest = _takeManifest(pair.executor);

        assertEq(vm.getNonce(DEPLOYER), nonce + 2);
        assertEq(pair.executor, vm.computeCreateAddress(DEPLOYER, nonce));
        assertEq(pair.quoter, vm.computeCreateAddress(DEPLOYER, nonce + 1));
        assertEq(MantlePropAmmExecutor(pair.executor).VENUE(), address(venue));
        assertEq(MantlePropAmmQuoter(pair.quoter).VENUE(), address(venue));
        assertEq(pair.factory, factory);

        assertEq(vm.parseJsonUint(manifest, ".chainId"), block.chainid);
        assertEq(vm.parseJsonAddress(manifest, ".deployer"), DEPLOYER);
        string[] memory sources = vm.parseJsonStringArray(manifest, ".sources");
        assertEq(sources.length, 1);
        assertEq(sources[0], "mantlePropAmm");
        assertEq(vm.parseJsonAddress(manifest, ".mantlePropAmm.venue"), address(venue));
        assertEq(vm.parseJsonAddress(manifest, ".mantlePropAmm.factory"), factory);
        assertEq(vm.parseJsonAddress(manifest, ".mantlePropAmm.executor"), pair.executor);
        assertEq(vm.parseJsonAddress(manifest, ".mantlePropAmm.quoter"), pair.quoter);
        assertEq(vm.parseJsonBytes32(manifest, ".mantlePropAmm.executorCodehash"), pair.executor.codehash);
        assertEq(vm.parseJsonBytes32(manifest, ".mantlePropAmm.quoterCodehash"), pair.quoter.codehash);
        assertEq(vm.parseJsonString(manifest, ".mantlePropAmm.executorContract"), "MantlePropAmmExecutor");
        assertEq(vm.parseJsonString(manifest, ".mantlePropAmm.quoterContract"), "MantlePropAmmQuoter");
        assertEq(vm.parseJsonUint(manifest, ".mantlePropAmm.quoteMode"), 1);
        // No callback: the revision calculator reads an absent selector as zero.
        assertFalse(vm.keyExistsJson(manifest, ".mantlePropAmm.callbackSelector"));
    }

    function testRejectsAVenueWithoutCodeBeforeBroadcast() public {
        _expectInvalidVenue(makeAddr("not a venue"));
    }

    function testRejectsAContractThatIsNotAVenueBeforeBroadcast() public {
        _expectInvalidVenue(address(new NotAVenue()));
    }

    function testRejectsAVenueWhoseFactoryHasNoCodeBeforeBroadcast() public {
        _expectInvalidVenue(address(new VenueWithoutFactory()));
    }

    function _expectInvalidVenue(address candidate) private {
        vm.setEnv("ADAPTER_MANTLE_PROPAMM_VENUE", vm.toString(candidate));
        uint64 nonce = vm.getNonce(DEPLOYER);
        _setSigner();
        vm.expectRevert(
            abi.encodeWithSelector(DeployPropAmmAdapter.InvalidInput.selector, bytes32("ADAPTER_MANTLE_PROPAMM_VENUE"))
        );
        script.run();
        _clearSigner();
        assertEq(vm.getNonce(DEPLOYER), nonce, "validation must precede broadcast");
    }

    function _run() private returns (DeployPropAmmAdapter.DeployedPair memory pair) {
        _setSigner();
        pair = script.run();
        _clearSigner();
    }

    function _setSigner() private {
        vm.setEnv("BROADCAST_MODE", "EXTERNAL");
        vm.setEnv("BROADCAST_SENDER", vm.toString(DEPLOYER));
    }

    function _clearSigner() private {
        vm.setEnv("BROADCAST_MODE", "");
        vm.setEnv("BROADCAST_SENDER", vm.toString(address(0)));
    }

    function _takeManifest(address executor) private returns (string memory manifest) {
        string memory path = string.concat(
            "deployments/propamm-adapter-", vm.toString(block.chainid), "-", vm.toString(executor), ".json"
        );
        manifest = vm.readFile(path);
        vm.removeFile(path);
    }
}
