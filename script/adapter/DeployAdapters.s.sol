// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IAdapterRegistry} from "../../src/interfaces/IAdapterRegistry.sol";
import {MoeClassicExecutor, MoeClassicQuoter} from "../../src/adapter/MoeClassicAdapter.sol";
import {MoeLBExecutor, MoeLBQuoter} from "../../src/adapter/MoeLBAdapter.sol";
import {V3Executor, V3Quoter} from "../../src/adapter/V3Adapter.sol";
import {ScriptBroadcast} from "../libraries/ScriptBroadcast.sol";

/// @notice Deploys one Executor/Quoter pair for each of the six external sources.
/// @dev Step 3 of the deployment order in script/README.md. It takes no governance input: a later
///      timelock batch registers the pairs together with each quote gas limit and revision. Each pair is
///      an immutable binding to one factory and, for V3, one callback selector, so a wrong binding is
///      fixed by deploying a new pair. Every run deploys all six pairs; the deployment targets Mantle
///      mainnet, where the six protocols were tested.
contract DeployAdapters is Script {
    struct DeployedPair {
        string source;
        address factory;
        /// @dev Zero for the Moe sources, which have no swap callback.
        bytes4 callbackSelector;
        /// @dev The registry quote mode this pair requires.
        IAdapterRegistry.QuoteMode quoteMode;
        string executorContract;
        string quoterContract;
        address executor;
        address quoter;
    }

    bytes4 private constant UNISWAP_V3_CALLBACK = bytes4(keccak256("uniswapV3SwapCallback(int256,int256,bytes)"));
    bytes4 private constant AGNI_CALLBACK = bytes4(keccak256("agniSwapCallback(int256,int256,bytes)"));
    bytes4 private constant FUSIONX_CALLBACK = bytes4(keccak256("fusionXV3SwapCallback(int256,int256,bytes)"));

    error InvalidInput(bytes32 field);
    error DuplicateFactory(address factory);
    error DeploymentVerificationFailed(bytes32 field);

    function run() external returns (DeployedPair[] memory pairs) {
        ScriptBroadcast.Signer memory signer = ScriptBroadcast.resolveUnbound(vm, "DEPLOYER_PRIVATE_KEY");
        IAdapterRegistry.QuoteMode staticMode = IAdapterRegistry.QuoteMode.STATIC;
        IAdapterRegistry.QuoteMode sandboxMode = IAdapterRegistry.QuoteMode.SANDBOX_CALL;
        pairs = new DeployedPair[](6);
        pairs[0] = _plan("moeClassic", "ADAPTER_MOE_CLASSIC_FACTORY", bytes4(0), staticMode, "MoeClassic");
        pairs[1] = _plan("moeLB", "ADAPTER_MOE_LB_FACTORY", bytes4(0), staticMode, "MoeLB");
        pairs[2] = _plan("agni", "ADAPTER_AGNI_FACTORY", AGNI_CALLBACK, sandboxMode, "V3");
        pairs[3] = _plan("fluxion", "ADAPTER_FLUXION_FACTORY", UNISWAP_V3_CALLBACK, sandboxMode, "V3");
        pairs[4] = _plan("oku", "ADAPTER_OKU_FACTORY", UNISWAP_V3_CALLBACK, sandboxMode, "V3");
        pairs[5] = _plan("fusionX", "ADAPTER_FUSIONX_FACTORY", FUSIONX_CALLBACK, sandboxMode, "V3");
        // Every source has its own factory, so a repeated address is a misplaced input, for example
        // Fluxion's factory pasted for Oku: both use the same callback, and nothing else would notice.
        for (uint256 i; i < pairs.length; ++i) {
            for (uint256 j; j < i; ++j) {
                if (pairs[i].factory == pairs[j].factory) revert DuplicateFactory(pairs[i].factory);
            }
        }

        uint64 nonce = vm.getNonce(signer.account);
        ScriptBroadcast.start(vm, signer);
        pairs[0].executor = address(new MoeClassicExecutor(pairs[0].factory));
        pairs[0].quoter = address(new MoeClassicQuoter(pairs[0].factory));
        pairs[1].executor = address(new MoeLBExecutor(pairs[1].factory));
        pairs[1].quoter = address(new MoeLBQuoter(pairs[1].factory));
        for (uint256 i = 2; i < pairs.length; ++i) {
            pairs[i].executor = address(new V3Executor(pairs[i].factory, pairs[i].callbackSelector));
            pairs[i].quoter = address(new V3Quoter(pairs[i].factory, pairs[i].callbackSelector));
        }
        vm.stopBroadcast();

        _verifyDeployment(pairs, signer.account, nonce);
        console2.log("Deployer", signer.account);
        for (uint256 i; i < pairs.length; ++i) {
            console2.log(string.concat(pairs[i].source, " executor"), pairs[i].executor);
            console2.log(string.concat(pairs[i].source, " quoter"), pairs[i].quoter);
        }
        _writeManifest(pairs, signer.account);
    }

    /// @param contractPrefix Names the deployed contracts: `<prefix>Executor` and `<prefix>Quoter`.
    function _plan(
        string memory source,
        string memory factoryVariable,
        bytes4 callbackSelector,
        IAdapterRegistry.QuoteMode quoteMode,
        string memory contractPrefix
    ) private view returns (DeployedPair memory pair) {
        pair.source = source;
        pair.factory = vm.envAddress(factoryVariable);
        // The constructors reject a factory without code too; checking first names the input.
        if (pair.factory.code.length == 0) revert InvalidInput(bytes32(bytes(factoryVariable)));
        pair.callbackSelector = callbackSelector;
        pair.quoteMode = quoteMode;
        pair.executorContract = string.concat(contractPrefix, "Executor");
        pair.quoterContract = string.concat(contractPrefix, "Quoter");
    }

    /// @notice Requires every contract to be the signer's own CREATE output, executor before quoter.
    function _verifyDeployment(DeployedPair[] memory pairs, address deployer, uint64 nonce) private pure {
        for (uint256 i; i < pairs.length; ++i) {
            if (pairs[i].executor != vm.computeCreateAddress(deployer, nonce + 2 * i)) {
                revert DeploymentVerificationFailed("executor");
            }
            if (pairs[i].quoter != vm.computeCreateAddress(deployer, nonce + 2 * i + 1)) {
                revert DeploymentVerificationFailed("quoter");
            }
        }
    }

    /// @dev Forge writes this file while simulating, before any transaction lands, so a later step must
    ///      check every address on chain rather than trust the file.
    ///      `sources` lists the per-source object keys in deployment order.
    function _writeManifest(DeployedPair[] memory pairs, address deployer) private {
        string memory root = "adapters";
        string[] memory sources = new string[](pairs.length);
        for (uint256 i; i < pairs.length; ++i) {
            sources[i] = pairs[i].source;
        }
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeAddress(root, "deployer", deployer);
        string memory json = vm.serializeString(root, "sources", sources);
        for (uint256 i; i < pairs.length; ++i) {
            json = vm.serializeString(root, pairs[i].source, _pairJson(pairs[i]));
        }
        vm.writeJson(
            json,
            string.concat(
                "deployments/adapters-", vm.toString(block.chainid), "-", vm.toString(pairs[0].executor), ".json"
            )
        );
    }

    function _pairJson(DeployedPair memory pair) private returns (string memory json) {
        string memory object = string.concat("adapters.", pair.source);
        vm.serializeAddress(object, "factory", pair.factory);
        vm.serializeAddress(object, "executor", pair.executor);
        vm.serializeString(object, "executorContract", pair.executorContract);
        vm.serializeBytes32(object, "executorCodehash", pair.executor.codehash);
        vm.serializeAddress(object, "quoter", pair.quoter);
        vm.serializeString(object, "quoterContract", pair.quoterContract);
        vm.serializeBytes32(object, "quoterCodehash", pair.quoter.codehash);
        if (pair.callbackSelector != bytes4(0)) {
            vm.serializeBytes(object, "callbackSelector", abi.encodePacked(pair.callbackSelector));
        }
        json = vm.serializeUint(object, "quoteMode", uint256(pair.quoteMode));
    }
}
