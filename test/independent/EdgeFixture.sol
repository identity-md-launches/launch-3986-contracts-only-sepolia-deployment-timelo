// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH14} from "../../src/TimeLockMerkleDropH14.sol";

/// @notice A 16-leaf tree whose leaves each name one index, chosen at the edges of the packed bitmap.
/// @dev Kept as a binary heap (root at 1, leaves at 16..31), so it shares no code with `MerkleTreeLib`. These
/// tests only ever expect success for a leaf at its own index: whether the contract should accept it at another
/// one is an open question for the requester, reported as a finding and not asserted here.
abstract contract EdgeTree {
    uint256 internal constant UNLOCK_AT = 1798700400;
    uint256 internal constant EXPIRES_AT = 1798786800;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint256 internal constant LEAVES = 16;

    bytes32[32] internal nodes;
    uint256[16] internal indices = [
        uint256(0),
        1,
        2,
        127,
        128,
        254,
        255,
        256,
        257,
        511,
        512,
        65535,
        1 << 128,
        1 << 255,
        type(uint256).max - 1,
        type(uint256).max
    ];

    constructor() {
        for (uint256 i; i < LEAVES; ++i) {
            nodes[LEAVES + i] = keccak256(bytes.concat(keccak256(abi.encode("TLMD14 test leaf", indices[i]))));
        }
        for (uint256 i = LEAVES - 1; i > 0; --i) {
            (bytes32 a, bytes32 b) = (nodes[2 * i], nodes[2 * i + 1]);
            nodes[i] = a < b ? keccak256(bytes.concat(a, b)) : keccak256(bytes.concat(b, a));
        }
    }

    function _leaf(uint256 slot) internal view returns (bytes32) {
        return nodes[LEAVES + slot];
    }

    function _proof(uint256 slot) internal view returns (bytes32[] memory path) {
        path = new bytes32[](4);
        uint256 node = LEAVES + slot;
        for (uint256 i; i < 4; ++i) {
            path[i] = nodes[node ^ 1];
            node >>= 1;
        }
    }

    function _claimData(uint256 slot) internal view returns (bytes memory) {
        return abi.encodeCall(TimeLockMerkleDropH14.claim, (indices[slot], _leaf(slot), _proof(slot)));
    }
}

/// @notice `drop` is the production creation code, its constructor run for real, with the one root the tests can
/// build proofs for; `realDrop` is the production contract untouched.
abstract contract EdgeFixture is EdgeTree, Test {
    bytes32 internal constant PRODUCTION_ROOT = 0xc33d7716fe8907bcd451116fbddf5f1b3ace1e1a9eae2b2ef54a9d4940eba865;

    TimeLockMerkleDropH14 internal realDrop;
    TimeLockMerkleDropH14 internal drop;

    function setUp() public virtual {
        realDrop = new TimeLockMerkleDropH14();
        drop = _deployWithTestRoot();
    }

    function _deployWithTestRoot() internal returns (TimeLockMerkleDropH14 deployed) {
        bytes memory code = type(TimeLockMerkleDropH14).creationCode;
        bytes32 testRoot = nodes[1];
        uint256 replaced;
        for (uint256 at = 32; at <= code.length; ++at) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(code, at))
            }
            if (word != PRODUCTION_ROOT) continue;
            assembly ("memory-safe") {
                mstore(add(code, at), testRoot)
            }
            ++replaced;
        }
        require(replaced != 0, "root not found in the creation code");
        assembly ("memory-safe") {
            deployed := create(0, add(code, 32), mload(code))
        }
        require(address(deployed) != address(0), "deployment failed");
        require(deployed.MERKLE_ROOT() == testRoot, "root not replaced");
    }

    function _assertFree(uint256 index) internal view {
        assertFalse(drop.isClaimed(index), "index is marked");
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, address(0), "claimant kept");
        assertEq(leaf, bytes32(0), "leaf kept");
        assertEq(claimedAt, 0, "time kept");
    }

    function _assertTaken(uint256 slot, address by, uint256 at) internal view {
        assertTrue(drop.isClaimed(indices[slot]), "index is not marked");
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(indices[slot]);
        assertEq(claimant, by, "claimant");
        assertEq(leaf, _leaf(slot), "leaf");
        assertEq(claimedAt, at, "time");
    }
}
