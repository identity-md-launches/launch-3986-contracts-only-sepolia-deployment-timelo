// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH14} from "../../src/TimeLockMerkleDropH14.sol";
import {MerkleTreeLib} from "./MerkleTreeLib.sol";

/// @notice Shared set-up for the drop's tests.
/// @dev The preimage of the production `MERKLE_ROOT` is the requester's and is not in this repository, so a
/// multi-leaf proof against it cannot be built here. `drop` is therefore the contract as compiled, deployed
/// by its real constructor, with one change: the 32-byte `MERKLE_ROOT` operand of each `PUSH32` in its runtime
/// code is replaced by the root of a 12-leaf test tree (`vm.etch`). Every other byte, and the storage the
/// constructor wrote, is the production contract's. `realDrop` is the contract untouched.
abstract contract DropFixture is Test {
    // Written out again on purpose: the tests check the contract against the brief, not against itself.
    uint8 internal constant DROP_HOUR = 14;
    uint256 internal constant UNLOCK_AT = 1798700400;
    uint256 internal constant EXPIRES_AT = 1798786800;
    bytes32 internal constant PRODUCTION_ROOT = 0xc33d7716fe8907bcd451116fbddf5f1b3ace1e1a9eae2b2ef54a9d4940eba865;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev Twelve leaves, one per pitch class; not a power of two, so one branch is promoted unpaired.
    uint256 internal constant TREE_SIZE = 12;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event EthReceived(address indexed from, uint256 amount);
    event SweptAfterExpiry(address indexed to, uint256 amount);

    TimeLockMerkleDropH14 internal realDrop;
    TimeLockMerkleDropH14 internal drop;
    bytes32 internal testRoot;
    bytes32[] internal leaves;

    function setUp() public virtual {
        for (uint256 i; i < TREE_SIZE; ++i) {
            leaves.push(_leafOf(i));
        }
        testRoot = MerkleTreeLib.root(leaves);
        realDrop = new TimeLockMerkleDropH14();
        drop = _deployWithRoot(testRoot);
    }

    /// @dev An example leaf encoding: index `i` and the pitch class reached after `i` steps of a fifth.
    function _leafOf(uint256 i) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(DROP_HOUR, i, (7 * i) % 12))));
    }

    function _proofOf(uint256 i) internal view returns (bytes32[] memory) {
        return MerkleTreeLib.proof(leaves, i);
    }

    function _deployWithRoot(bytes32 newRoot) internal returns (TimeLockMerkleDropH14 patched) {
        patched = new TimeLockMerkleDropH14();
        bytes memory code = address(patched).code;
        uint256 replaced;
        for (uint256 i = 1; i + 32 <= code.length; ++i) {
            if (code[i - 1] != 0x7f) continue; // PUSH32
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word != PRODUCTION_ROOT) continue;
            assembly ("memory-safe") {
                mstore(add(add(code, 32), i), newRoot)
            }
            ++replaced;
            i += 31;
        }
        require(replaced > 0, "MERKLE_ROOT not found in runtime code");
        vm.etch(address(patched), code);
        require(patched.MERKLE_ROOT() == newRoot, "root not patched");
    }

    function _assertUnclaimed(TimeLockMerkleDropH14 target, uint256 index) internal view {
        assertFalse(target.isClaimed(index), "index is claimed");
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, address(0), "claimant set");
        assertEq(leaf, bytes32(0), "leaf set");
        assertEq(claimedAt, 0, "claimedAt set");
    }

    function _assertClaimed(
        TimeLockMerkleDropH14 target,
        uint256 index,
        address expectedClaimant,
        bytes32 expectedLeaf,
        uint256 expectedAt
    ) internal view {
        assertTrue(target.isClaimed(index), "index not claimed");
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, expectedClaimant, "claimant");
        assertEq(leaf, expectedLeaf, "leaf");
        assertEq(uint256(claimedAt), expectedAt, "claimedAt");
    }
}
