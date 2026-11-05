// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RouterTestBase, IAdapterRegistry, B} from "../helpers/RouterTestBase.sol";
import {IProtocolQuoter} from "../../src/interfaces/IProtocolAdapter.sol";

/// @dev Violates the adapter admission rule on purpose: its quote depends on the gas it receives.
contract GasSensitiveQuoter is IProtocolQuoter {
    function quoteExactIn(address, address, uint256 amount, bytes calldata) external view returns (uint256) {
        return gasleft() > 1_000_000 ? amount / 2 : amount * 2;
    }
}

/// Since 68943dc the baseline quote forwards the transaction's remaining gas, while an optional candidate
/// still receives exactly its registered budget. A Quoter that breaks the admission rule therefore lets the
/// transaction gas limit change the winner only when it sits in the baseline slot.
contract GasDependentQuoteTest is RouterTestBase {
    uint16 private constant SENSITIVE = 5;

    function setUp() public override {
        super.setUp();
        GasSensitiveQuoter q = new GasSensitiveQuoter();
        registry.set(
            SENSITIVE,
            IAdapterRegistry.AdapterEntry(
                address(executor),
                address(q),
                IAdapterRegistry.QuoteMode.STATIC,
                300_000,
                true,
                address(executor).codehash,
                address(q).codehash,
                bytes32(uint256(1))
            )
        );
    }

    function testGasLimitChangesTheWinnerWhenTheSensitiveQuoterIsTheBaseline() public {
        bytes memory route = _jit(SENSITIVE, address(v), 1, address(v2));
        // Low gas: the baseline sees < 1M and quotes 2x, beating the 1x candidate, so `v` executes.
        this.swapWithGas{gas: 900_000}(route);
        assertEq(v.calls(), 1);
        assertEq(v2.calls(), 0);
        // High gas: the same calldata, the baseline now quotes 0.5x and the candidate wins.
        this.swapWithGas{gas: 5_000_000}(route);
        assertEq(v.calls(), 1);
        assertEq(v2.calls(), 1, "the winner changed with the transaction gas limit");
    }

    function testOptionalSlotIsDeterministicBecauseItsForwardIsFixed() public {
        bytes memory route = _jit(1, address(v), SENSITIVE, address(v2));
        // As an optional candidate the Quoter always receives exactly 300,000 gas, so it always quotes 2x.
        this.swapWithGas{gas: 900_000}(route);
        this.swapWithGas{gas: 5_000_000}(route);
        assertEq(v.calls(), 0);
        assertEq(v2.calls(), 2, "same winner at both gas limits");
    }

    function swapWithGas(bytes calldata route) external {
        run(route, 1e18, 1);
    }

    function _jit(uint16 baseline, address baselineVenue, uint16 candidate, address candidateVenue)
        private
        view
        returns (bytes memory)
    {
        bytes memory payload = abi.encodePacked(
            B.candidate(baseline, baselineVenue, 1), uint8(1), B.candidate(candidate, candidateVenue, 1), uint16(0)
        );
        return routeFor(address(a), address(b), payload, 1);
    }
}
