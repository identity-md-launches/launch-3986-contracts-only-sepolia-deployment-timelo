// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Test-only Merkle tree builder using the sorted-pair keccak256 that OpenZeppelin's `MerkleProof`
/// verifies. A node without a sibling is promoted to the next layer unchanged.
library MerkleTreeLib {
    function hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        require(leaves.length > 0, "empty tree");
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            layer = _nextLayer(layer);
        }
        return layer[0];
    }

    function proof(bytes32[] memory leaves, uint256 index) internal pure returns (bytes32[] memory out) {
        require(index < leaves.length, "no such leaf");
        bytes32[] memory layer = leaves;
        bytes32[] memory path = new bytes32[](256);
        uint256 length;
        while (layer.length > 1) {
            uint256 sibling = index ^ 1;
            if (sibling < layer.length) path[length++] = layer[sibling];
            layer = _nextLayer(layer);
            index >>= 1;
        }
        out = new bytes32[](length);
        for (uint256 i; i < length; ++i) {
            out[i] = path[i];
        }
    }

    function _nextLayer(bytes32[] memory layer) private pure returns (bytes32[] memory next) {
        next = new bytes32[]((layer.length + 1) / 2);
        for (uint256 i; i < next.length; ++i) {
            bytes32 left = layer[2 * i];
            next[i] = 2 * i + 1 < layer.length ? hashPair(left, layer[2 * i + 1]) : left;
        }
    }
}
