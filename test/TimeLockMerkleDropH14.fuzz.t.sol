// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH14} from "../src/TimeLockMerkleDropH14.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

contract TimeLockMerkleDropH14FuzzTest is DropFixture {
    function _recipient(uint256 seed) internal view returns (address payable to) {
        to = payable(address(uint160(bound(seed, 1 << 100, type(uint160).max))));
        vm.assume(to.code.length == 0 && to != address(drop) && to != OWNER);
    }

    /*//////////////////////////////////////////////////////////////
                               TIME WINDOW
    //////////////////////////////////////////////////////////////*/

    function testFuzz_IsWindowOpen_MatchesItsDefinition(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(realDrop.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    function testFuzz_Constructor_NeverRevertsOnTimestamp(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH14 fresh = new TimeLockMerkleDropH14();
        assertEq(fresh.MERKLE_ROOT(), PRODUCTION_ROOT);
        assertEq(fresh.owner(), OWNER);
    }

    function testFuzz_Claim_RevertsBeforeUnlock(uint256 timestamp, uint256 index, uint256 leafSeed, address caller)
        public
    {
        timestamp = bound(timestamp, 0, UNLOCK_AT - 1);
        uint256 leafIndex = bound(leafSeed, 0, TREE_SIZE - 1);
        bytes32[] memory proof = _proofOf(leafIndex);

        vm.warp(timestamp);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH14.NotYetUnlocked.selector);
        drop.claim(index, leaves[leafIndex], proof);
        _assertUnclaimed(drop, index);
    }

    function testFuzz_Claim_RevertsAtOrAfterExpiry(uint256 timestamp, uint256 index, uint256 leafSeed, address caller)
        public
    {
        timestamp = bound(timestamp, EXPIRES_AT, type(uint256).max);
        uint256 leafIndex = bound(leafSeed, 0, TREE_SIZE - 1);
        bytes32[] memory proof = _proofOf(leafIndex);

        vm.warp(timestamp);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH14.DropExpired.selector);
        drop.claim(index, leaves[leafIndex], proof);
        _assertUnclaimed(drop, index);
    }

    function testFuzz_Claim_SucceedsAnywhereInsideTheWindow(
        uint256 timestamp,
        uint256 index,
        uint256 leafSeed,
        address caller
    ) public {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        uint256 leafIndex = bound(leafSeed, 0, TREE_SIZE - 1);
        bytes32[] memory proof = _proofOf(leafIndex);

        vm.warp(timestamp);
        assertTrue(drop.isWindowOpen());

        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(DROP_HOUR, index, caller, leaves[leafIndex], uint64(timestamp));
        vm.prank(caller);
        drop.claim(index, leaves[leafIndex], proof);

        _assertClaimed(drop, index, caller, leaves[leafIndex], timestamp);
    }

    /*//////////////////////////////////////////////////////////////
                        DUPLICATES AND THE BITMAP
    //////////////////////////////////////////////////////////////*/

    function testFuzz_Claim_DuplicateAlwaysReverts(
        uint256 index,
        uint256 firstAt,
        uint256 secondAt,
        uint256 leafSeedA,
        uint256 leafSeedB,
        address first,
        address second
    ) public {
        firstAt = bound(firstAt, UNLOCK_AT, EXPIRES_AT - 1);
        secondAt = bound(secondAt, firstAt, EXPIRES_AT - 1);
        uint256 a = bound(leafSeedA, 0, TREE_SIZE - 1);
        uint256 b = bound(leafSeedB, 0, TREE_SIZE - 1);
        bytes32[] memory proofA = _proofOf(a);
        bytes32[] memory proofB = _proofOf(b);

        vm.warp(firstAt);
        vm.prank(first);
        drop.claim(index, leaves[a], proofA);

        vm.warp(secondAt);
        vm.prank(second);
        vm.expectRevert(TimeLockMerkleDropH14.AlreadyClaimed.selector);
        drop.claim(index, leaves[b], proofB);

        _assertClaimed(drop, index, first, leaves[a], firstAt);
    }

    function testFuzz_Bitmap_ClaimingOneIndexLeavesTheOthersAlone(uint256 claimed, uint256 other) public {
        vm.assume(claimed != other);
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(0);

        drop.claim(claimed, leaves[0], proof);

        assertTrue(drop.isClaimed(claimed));
        _assertUnclaimed(drop, other);
        // Its neighbours in the same word and the same bit of the neighbouring words stay clear.
        unchecked {
            assertFalse(drop.isClaimed(claimed + 1));
            assertFalse(drop.isClaimed(claimed - 1));
            assertFalse(drop.isClaimed(claimed + 256));
            assertFalse(drop.isClaimed(claimed - 256));
        }

        drop.claim(other, leaves[0], proof);
        assertTrue(drop.isClaimed(claimed));
        assertTrue(drop.isClaimed(other));
    }

    function testFuzz_Bitmap_EveryBitOfAWord(uint256 wordIndex, uint8 bitA, uint8 bitB) public {
        vm.assume(bitA != bitB);
        wordIndex = bound(wordIndex, 0, type(uint256).max >> 8);
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(1);

        drop.claim((wordIndex << 8) | bitA, leaves[1], proof);
        drop.claim((wordIndex << 8) | bitB, leaves[1], proof);

        uint256 word = uint256(vm.load(address(drop), keccak256(abi.encode(wordIndex, uint256(1)))));
        assertEq(word, (uint256(1) << bitA) | (uint256(1) << bitB));
    }

    /*//////////////////////////////////////////////////////////////
                                 PROOFS
    //////////////////////////////////////////////////////////////*/

    function testFuzz_Claim_ArbitraryLeafAndProofAreRejected(uint256 index, bytes32 leaf, bytes32[] memory proof)
        public
    {
        // Leaves out nothing reachable: a random input that verified would be a keccak256 preimage.
        vm.assume(!MerkleProof.verify(proof, PRODUCTION_ROOT, leaf));
        vm.warp(UNLOCK_AT);

        assertFalse(realDrop.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        realDrop.claim(index, leaf, proof);
        _assertUnclaimed(realDrop, index);
    }

    function testFuzz_Claim_TamperedProofIsRejected(uint256 leafSeed, uint256 position, uint256 flip) public {
        uint256 leafIndex = bound(leafSeed, 0, TREE_SIZE - 1);
        bytes32[] memory proof = _proofOf(leafIndex);
        position = bound(position, 0, proof.length - 1);
        flip = bound(flip, 1, type(uint256).max);
        proof[position] = bytes32(uint256(proof[position]) ^ flip);

        vm.warp(UNLOCK_AT);
        assertFalse(drop.verifyLeaf(leaves[leafIndex], proof));
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(leafIndex, leaves[leafIndex], proof);
    }

    function testFuzz_VerifyLeaf_AgreesWithOpenZeppelin(bytes32 leaf, bytes32[] memory proof) public view {
        assertEq(realDrop.verifyLeaf(leaf, proof), MerkleProof.verify(proof, PRODUCTION_ROOT, leaf));
        assertEq(drop.verifyLeaf(leaf, proof), MerkleProof.verify(proof, testRoot, leaf));
    }

    /// @dev `claim` never accepts an empty proof, whatever the leaf: the root itself (the one value for which
    /// the bare Merkle check passes), a real leaf, or anything else; at any index, time and caller.
    function testFuzz_Claim_EmptyProofNeverClaims(
        uint256 timestamp,
        uint256 index,
        bytes32 leaf,
        uint256 leafSeed,
        address caller
    ) public {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        bytes32[] memory none = new bytes32[](0);
        vm.warp(timestamp);

        vm.startPrank(caller);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        realDrop.claim(index, PRODUCTION_ROOT, none);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        realDrop.claim(index, leaf, none);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(index, testRoot, none);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(index, leaves[bound(leafSeed, 0, TREE_SIZE - 1)], none);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(index, leaf, none);
        vm.stopPrank();

        _assertUnclaimed(realDrop, index);
        _assertUnclaimed(drop, index);
    }

    /// @dev `claim` succeeds exactly when the proof is not empty and the bare Merkle check passes.
    function testFuzz_Claim_AgreesWithVerifyLeafExceptForEmptyProofs(uint256 leafSeed, uint256 cut, uint256 index)
        public
    {
        uint256 leafIndex = bound(leafSeed, 0, TREE_SIZE - 1);
        bytes32[] memory full = _proofOf(leafIndex);
        // Walk `cut` steps up the tree: the node reached and the rest of the path. cut == full.length is the
        // root with an empty proof.
        cut = bound(cut, 0, full.length);
        bytes32 node = leaves[leafIndex];
        for (uint256 i; i < cut; ++i) {
            node = MerkleTreeLib.hashPair(node, full[i]);
        }
        bytes32[] memory rest = new bytes32[](full.length - cut);
        for (uint256 i; i < rest.length; ++i) {
            rest[i] = full[cut + i];
        }

        vm.warp(UNLOCK_AT);
        assertTrue(drop.verifyLeaf(node, rest));
        if (rest.length == 0) {
            assertEq(node, testRoot);
            vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
            drop.claim(index, node, rest);
            _assertUnclaimed(drop, index);
        } else {
            drop.claim(index, node, rest);
            _assertClaimed(drop, index, address(this), node, UNLOCK_AT);
        }
    }

    /// @dev Trees of any size from 2 to 40 leaves: every leaf claims against its own root. (A tree of one
    /// leaf has no sibling to present and cannot be claimed: `test_Claim_SingleLeafTreeCannotBeClaimed`.)
    function testFuzz_Claim_TreesOfAnySize(uint256 size, uint256 salt, uint256 pick) public {
        size = bound(size, 2, 40);
        pick = bound(pick, 0, size - 1);
        bytes32[] memory tree = new bytes32[](size);
        for (uint256 i; i < size; ++i) {
            tree[i] = keccak256(abi.encode(salt, i));
        }
        TimeLockMerkleDropH14 other = _deployWithRoot(MerkleTreeLib.root(tree));
        bytes32[] memory proof = MerkleTreeLib.proof(tree, pick);

        vm.warp(UNLOCK_AT);
        other.claim(pick, tree[pick], proof);
        _assertClaimed(other, pick, address(this), tree[pick], UNLOCK_AT);
    }

    /*//////////////////////////////////////////////////////////////
                                  SWEEP
    //////////////////////////////////////////////////////////////*/

    function testFuzz_Sweep_NonOwnerAlwaysReverts(address caller, uint256 timestamp, uint256 amount, uint256 toSeed)
        public
    {
        vm.assume(caller != OWNER);
        address payable to = _recipient(toSeed);
        amount = bound(amount, 0, 1_000_000 ether);
        vm.deal(address(drop), amount);
        vm.warp(timestamp);

        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH14.NotOwner.selector);
        drop.sweepAfterExpiry(to);
        assertEq(address(drop).balance, amount);
    }

    function testFuzz_Sweep_OwnerRevertsBeforeExpiry(uint256 timestamp, uint256 amount, uint256 toSeed) public {
        timestamp = bound(timestamp, 0, EXPIRES_AT - 1);
        address payable to = _recipient(toSeed);
        amount = bound(amount, 0, 1_000_000 ether);
        vm.deal(address(drop), amount);
        vm.warp(timestamp);

        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH14.NotYetExpired.selector);
        drop.sweepAfterExpiry(to);
        assertEq(address(drop).balance, amount);
    }

    function testFuzz_Sweep_OwnerMovesTheWholeBalanceAfterExpiry(uint256 timestamp, uint256 amount, uint256 toSeed)
        public
    {
        timestamp = bound(timestamp, EXPIRES_AT, type(uint256).max);
        address payable to = _recipient(toSeed);
        amount = bound(amount, 0, 1_000_000 ether);
        vm.deal(address(drop), amount);
        uint256 before = to.balance;
        vm.warp(timestamp);

        vm.expectEmit(true, true, true, true, address(drop));
        emit SweptAfterExpiry(to, amount);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(to);

        assertEq(address(drop).balance, 0);
        assertEq(to.balance, before + amount);
    }

    /// @dev The drop is never a valid recipient of its own sweep, at any time and with any balance.
    function testFuzz_Sweep_ToTheDropItselfAlwaysReverts(uint256 timestamp, uint256 amount) public {
        amount = bound(amount, 0, 1_000_000 ether);
        vm.deal(address(drop), amount);
        vm.warp(timestamp);

        vm.prank(OWNER);
        vm.expectRevert(
            timestamp < EXPIRES_AT
                ? TimeLockMerkleDropH14.NotYetExpired.selector
                : TimeLockMerkleDropH14.SweepToSelf.selector
        );
        drop.sweepAfterExpiry(payable(address(drop)));
        assertEq(address(drop).balance, amount);
    }

    function testFuzz_Receive_AnyoneCanFundAtAnyTime(address from, uint256 amount, uint256 timestamp) public {
        vm.assume(from != address(drop));
        amount = bound(amount, 0, 1_000_000 ether);
        vm.deal(from, amount);
        vm.warp(timestamp);

        vm.expectEmit(true, true, true, true, address(drop));
        emit EthReceived(from, amount);
        vm.prank(from);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
        assertEq(address(drop).balance, amount);
    }
}
