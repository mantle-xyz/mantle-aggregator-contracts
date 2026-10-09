// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {RouterGovernance} from "./RouterGovernance.sol";
import {FeePolicy, FeeBinding, FeeProduct} from "./interfaces/IM5Types.sol";

abstract contract RouterFees is RouterGovernance {
    bytes32 public constant FEE_POLICY_TYPEHASH =
        keccak256("FeePolicy(uint256 chainId,address router,uint8 product,uint16 feeBps,address feeRecipient)");

    struct FeePolicyRecord {
        FeePolicy terms;
        bool exists;
        bool enabled;
    }

    /// @custom:storage-location erc7201:mantle.aggregator.m5.fees
    struct FeeStorage {
        mapping(bytes32 => FeePolicyRecord) policies;
        mapping(FeeProduct => bytes32) current;
        mapping(address => bool) recipients;
    }
    bytes32 private constant FEE_SLOT = 0x447c8489ec2e98f63cc35da582b3d7a11d9d0da63f46e8706a0fad7668962d00;
    error InvalidFeePolicy();
    error FeePolicyUnavailable(bytes32 policyHash);
    error FeePolicyMismatch();
    event FeePolicyRegistered(
        bytes32 indexed policyHash, FeeProduct indexed product, uint16 feeBps, address feeRecipient
    );
    event CurrentFeePolicySet(FeeProduct indexed product, bytes32 indexed policyHash);
    event FeePolicyEnabled(bytes32 indexed policyHash, FeeProduct indexed product, bool enabled);

    function _feeStorage() private pure returns (FeeStorage storage s) {
        bytes32 slot = FEE_SLOT;
        assembly ("memory-safe") { s.slot := slot }
    }
    function engine() public view virtual returns (address);
    function orderManagerAllowed(address manager) public view virtual returns (bool);

    function _isFeeRecipient(address account) internal view returns (bool) {
        return _feeStorage().recipients[account];
    }

    function hashFeePolicy(FeePolicy memory terms) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                FEE_POLICY_TYPEHASH,
                block.chainid,
                address(this),
                uint8(terms.product),
                terms.feeBps,
                terms.feeRecipient
            )
        );
    }

    function registerFeePolicy(FeePolicy calldata terms) external nonReentrant returns (bytes32 policyHash) {
        _requireGovernance();
        if (
            terms.product == FeeProduct.NONE || terms.feeBps >= 10_000
                || (terms.product == FeeProduct.SPOT && terms.feeBps != 0) || terms.feeRecipient == address(0)
                || terms.feeRecipient == address(this) || terms.feeRecipient == engine()
                || orderManagerAllowed(terms.feeRecipient)
        ) revert InvalidFeePolicy();
        policyHash = hashFeePolicy(terms);
        FeeStorage storage s = _feeStorage();
        if (s.policies[policyHash].exists) revert InvalidFeePolicy();
        s.policies[policyHash] = FeePolicyRecord(terms, true, true);
        s.recipients[terms.feeRecipient] = true;
        emit FeePolicyRegistered(policyHash, terms.product, terms.feeBps, terms.feeRecipient);
    }

    function currentFeePolicy(FeeProduct product) public view returns (bytes32) {
        return _feeStorage().current[product];
    }

    function getFeePolicy(bytes32 policyHash) public view returns (FeePolicy memory terms, bool enabled) {
        FeePolicyRecord storage r = _feeStorage().policies[policyHash];
        if (!r.exists) revert FeePolicyUnavailable(policyHash);
        return (r.terms, r.enabled);
    }

    function setCurrentFeePolicy(FeeProduct product, bytes32 policyHash) external nonReentrant {
        _requireGovernance();
        (FeePolicy memory terms, bool enabled) = getFeePolicy(policyHash);
        if (!enabled || product == FeeProduct.NONE || terms.product != product) revert InvalidFeePolicy();
        _feeStorage().current[product] = policyHash;
        emit CurrentFeePolicySet(product, policyHash);
    }

    function setFeePolicyEnabled(bytes32 policyHash, bool enabled) external nonReentrant {
        if (enabled) _requireGovernance();
        else _requireEmergency();
        (FeePolicy memory terms,) = getFeePolicy(policyHash);
        _feeStorage().policies[policyHash].enabled = enabled;
        emit FeePolicyEnabled(policyHash, terms.product, enabled);
    }

    function _loadPolicy(bytes32 policyHash, FeeProduct product, address recipient)
        internal
        view
        returns (FeePolicy memory terms)
    {
        bool enabled;
        (terms, enabled) = getFeePolicy(policyHash);
        if (!enabled) revert FeePolicyUnavailable(policyHash);
        if (
            terms.product != product || terms.feeRecipient == recipient || terms.feeRecipient == engine()
                || terms.feeRecipient == msg.sender || terms.feeRecipient == address(this)
                || orderManagerAllowed(terms.feeRecipient)
        ) revert FeePolicyMismatch();
    }

    function _spotPolicy(bytes32 expected, address recipient) internal view returns (FeePolicy memory) {
        if (currentFeePolicy(FeeProduct.SPOT) != expected) revert FeePolicyMismatch();
        return _loadPolicy(expected, FeeProduct.SPOT, recipient);
    }

    function _orderPolicy(FeeBinding memory binding, address recipient) internal view returns (FeePolicy memory terms) {
        terms = _loadPolicy(binding.policyHash, FeeProduct.STRATEGY, recipient);
        if (terms.feeBps != binding.feeBps || terms.feeRecipient != binding.feeRecipient) revert FeePolicyMismatch();
    }
}
