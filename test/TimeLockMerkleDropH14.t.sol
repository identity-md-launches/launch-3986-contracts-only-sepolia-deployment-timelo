// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH14} from "../src/TimeLockMerkleDropH14.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Stands in for an owner wallet that is a contract: it sweeps to itself and tries to sweep again from
/// inside the ETH transfer.
contract ReenteringOwner {
    TimeLockMerkleDropH14 public drop;
    bool public bubble;
    bool public reentered;
    bytes public innerRevert;

    function arm(TimeLockMerkleDropH14 drop_, bool bubble_) external {
        drop = drop_;
        bubble = bubble_;
    }

    function sweep() external {
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        reentered = true;
        try drop.sweepAfterExpiry(payable(address(this))) {}
        catch (bytes memory reason) {
            innerRevert = reason;
            if (bubble) revert("refused");
        }
    }
}

contract RefusesEth {
    receive() external payable {
        revert("no thanks");
    }
}

contract TimeLockMerkleDropH14Test is DropFixture {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    /*//////////////////////////////////////////////////////////////
                          CONSTANTS AND VIEWS
    //////////////////////////////////////////////////////////////*/

    function test_Constants_MatchTheBrief() public view {
        assertEq(realDrop.DROP_HOUR(), 14);
        assertEq(realDrop.UNLOCK_AT(), 1798700400);
        assertEq(realDrop.EXPIRES_AT(), 1798786800);
        assertEq(realDrop.EXPIRES_AT() - realDrop.UNLOCK_AT(), 86400);
        assertEq(realDrop.EXPIRES_AT() - realDrop.UNLOCK_AT(), 24 hours);
        assertEq(realDrop.MERKLE_ROOT(), 0xc33d7716fe8907bcd451116fbddf5f1b3ace1e1a9eae2b2ef54a9d4940eba865);
        assertEq(realDrop.OWNER(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
        assertEq(realDrop.owner(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
    }

    function test_SymbolAndTotalSupply() public view {
        assertEq(realDrop.symbol(), "TLMD14");
        assertEq(realDrop.totalSupply(), 0);
    }

    function test_PatchedFixture_DiffersOnlyInRoot() public view {
        assertEq(drop.MERKLE_ROOT(), testRoot);
        assertEq(address(drop).code.length, address(realDrop).code.length);
        assertEq(drop.DROP_HOUR(), DROP_HOUR);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
        assertEq(drop.owner(), OWNER);
        assertEq(drop.symbol(), "TLMD14");
    }

    function test_Constructor_NeverRevertsOnTimestamp() public {
        uint256[7] memory times =
            [uint256(0), 1, UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT, EXPIRES_AT + 365 days, type(uint64).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            TimeLockMerkleDropH14 fresh = new TimeLockMerkleDropH14();
            assertEq(fresh.totalSupply(), 0);
            assertEq(fresh.isWindowOpen(), times[i] >= UNLOCK_AT && times[i] < EXPIRES_AT);
        }
    }

    function test_IsWindowOpen_Boundaries() public {
        vm.warp(0);
        assertFalse(realDrop.isWindowOpen());
        vm.warp(UNLOCK_AT - 1);
        assertFalse(realDrop.isWindowOpen());
        vm.warp(UNLOCK_AT);
        assertTrue(realDrop.isWindowOpen());
        vm.warp(UNLOCK_AT + 12 hours);
        assertTrue(realDrop.isWindowOpen());
        vm.warp(EXPIRES_AT - 1);
        assertTrue(realDrop.isWindowOpen());
        vm.warp(EXPIRES_AT);
        assertFalse(realDrop.isWindowOpen());
        vm.warp(EXPIRES_AT + 1);
        assertFalse(realDrop.isWindowOpen());
    }

    function test_ClaimRecord_IsEmptyUntilClaimed() public view {
        _assertUnclaimed(drop, 0);
        _assertUnclaimed(drop, 255);
        _assertUnclaimed(drop, 256);
        _assertUnclaimed(drop, type(uint256).max);
    }

    function test_VerifyLeaf_AcceptsEveryLeafOfTheTree() public view {
        for (uint256 i; i < TREE_SIZE; ++i) {
            assertTrue(drop.verifyLeaf(leaves[i], _proofOf(i)));
        }
    }

    function test_VerifyLeaf_RejectsWrongLeafWrongProofAndTruncatedProof() public view {
        bytes32[] memory proof = _proofOf(3);
        assertFalse(drop.verifyLeaf(leaves[4], proof), "another leaf's proof");
        assertFalse(drop.verifyLeaf(keccak256("not a leaf"), proof), "unknown leaf");
        assertFalse(drop.verifyLeaf(leaves[3], new bytes32[](0)), "empty proof");

        bytes32[] memory truncated = new bytes32[](proof.length - 1);
        for (uint256 i; i < truncated.length; ++i) {
            truncated[i] = proof[i];
        }
        assertFalse(drop.verifyLeaf(leaves[3], truncated), "truncated proof");

        proof[0] = bytes32(uint256(proof[0]) ^ 1);
        assertFalse(drop.verifyLeaf(leaves[3], proof), "tampered proof");
    }

    function test_VerifyLeaf_IgnoresTheClock() public {
        bytes32[] memory proof = _proofOf(5);
        vm.warp(0);
        assertTrue(drop.verifyLeaf(leaves[5], proof));
        vm.warp(EXPIRES_AT + 1);
        assertTrue(drop.verifyLeaf(leaves[5], proof));
    }

    function test_VerifyLeaf_ProductionRootRejectsTestLeaves() public view {
        for (uint256 i; i < TREE_SIZE; ++i) {
            assertFalse(realDrop.verifyLeaf(leaves[i], _proofOf(i)));
        }
    }

    /*//////////////////////////////////////////////////////////////
                           CLAIM: TIME WINDOW
    //////////////////////////////////////////////////////////////*/

    function test_Claim_RevertsOneSecondBeforeUnlock() public {
        vm.warp(UNLOCK_AT - 1);
        bytes32[] memory proof = _proofOf(0);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH14.NotYetUnlocked.selector);
        drop.claim(0, leaves[0], proof);
        _assertUnclaimed(drop, 0);
    }

    function test_Claim_RevertsLongBeforeUnlock() public {
        vm.warp(1);
        bytes32[] memory proof = _proofOf(0);
        vm.expectRevert(TimeLockMerkleDropH14.NotYetUnlocked.selector);
        drop.claim(0, leaves[0], proof);
    }

    function test_Claim_SucceedsExactlyAtUnlock() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(0);

        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(DROP_HOUR, 0, alice, leaves[0], uint64(UNLOCK_AT));
        vm.prank(alice);
        drop.claim(0, leaves[0], proof);

        _assertClaimed(drop, 0, alice, leaves[0], UNLOCK_AT);
    }

    function test_Claim_SucceedsOneSecondBeforeExpiry() public {
        vm.warp(EXPIRES_AT - 1);
        bytes32[] memory proof = _proofOf(11);

        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(DROP_HOUR, 11, bob, leaves[11], uint64(EXPIRES_AT - 1));
        vm.prank(bob);
        drop.claim(11, leaves[11], proof);

        _assertClaimed(drop, 11, bob, leaves[11], EXPIRES_AT - 1);
    }

    function test_Claim_RevertsExactlyAtExpiry() public {
        vm.warp(EXPIRES_AT);
        bytes32[] memory proof = _proofOf(0);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH14.DropExpired.selector);
        drop.claim(0, leaves[0], proof);
        _assertUnclaimed(drop, 0);
    }

    function test_Claim_RevertsAfterExpiry() public {
        vm.warp(EXPIRES_AT + 30 days);
        bytes32[] memory proof = _proofOf(0);
        vm.expectRevert(TimeLockMerkleDropH14.DropExpired.selector);
        drop.claim(0, leaves[0], proof);
    }

    function test_Claim_EveryLeafOfTheTreeAcrossTheWindow() public {
        for (uint256 i; i < TREE_SIZE; ++i) {
            uint256 when = UNLOCK_AT + i * 7199; // spreads the twelve claims over the whole window
            vm.warp(when);
            address claimant = address(uint160(0xC0FFEE00 + i));
            bytes32[] memory proof = _proofOf(i);
            vm.prank(claimant);
            drop.claim(i, leaves[i], proof);
            _assertClaimed(drop, i, claimant, leaves[i], when);
        }
        _assertUnclaimed(drop, TREE_SIZE);
    }

    /*//////////////////////////////////////////////////////////////
                    CLAIM: DUPLICATES AND BAD PROOFS
    //////////////////////////////////////////////////////////////*/

    function test_Claim_DuplicateReverts() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(2);
        vm.prank(alice);
        drop.claim(2, leaves[2], proof);

        // The same caller again, a second later.
        vm.warp(UNLOCK_AT + 1);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH14.AlreadyClaimed.selector);
        drop.claim(2, leaves[2], proof);

        // Somebody else, with the same leaf.
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH14.AlreadyClaimed.selector);
        drop.claim(2, leaves[2], proof);

        // Somebody else, with another valid leaf.
        bytes32[] memory otherProof = _proofOf(3);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH14.AlreadyClaimed.selector);
        drop.claim(2, leaves[3], otherProof);

        // The first record stands.
        _assertClaimed(drop, 2, alice, leaves[2], UNLOCK_AT);
    }

    function test_Claim_DuplicateRevertsAtTheLastSecond() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(7);
        vm.prank(alice);
        drop.claim(7, leaves[7], proof);

        vm.warp(EXPIRES_AT - 1);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH14.AlreadyClaimed.selector);
        drop.claim(7, leaves[7], proof);
    }

    function test_Claim_InvalidProofReverts() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(4);

        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(4, leaves[5], proof);

        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(4, keccak256("forged"), proof);

        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(4, leaves[4], new bytes32[](0));

        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(4, bytes32(0), new bytes32[](0));

        proof[proof.length - 1] = bytes32(uint256(proof[proof.length - 1]) ^ 1);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(4, leaves[4], proof);

        // A failed claim leaves nothing behind, and the real one still goes through.
        _assertUnclaimed(drop, 4);
        vm.prank(alice);
        drop.claim(4, leaves[4], _proofOf(4));
        _assertClaimed(drop, 4, alice, leaves[4], UNLOCK_AT);
    }

    function test_Claim_ProductionRootRejectsUnknownLeaves() public {
        vm.warp(UNLOCK_AT);
        for (uint256 i; i < TREE_SIZE; ++i) {
            bytes32[] memory proof = _proofOf(i);
            vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
            realDrop.claim(i, leaves[i], proof);
            _assertUnclaimed(realDrop, i);
        }
    }

    function test_Claim_ErrorPrecedence() public {
        bytes32[] memory proof = _proofOf(1);
        bytes32[] memory none = new bytes32[](0);

        // Before unlock the clock is reported first, whatever the proof.
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH14.NotYetUnlocked.selector);
        drop.claim(1, bytes32(0), none);

        // Inside the window a claimed index is reported before a bad proof.
        vm.warp(UNLOCK_AT);
        drop.claim(1, leaves[1], proof);
        vm.expectRevert(TimeLockMerkleDropH14.AlreadyClaimed.selector);
        drop.claim(1, bytes32(0), none);

        // After expiry the clock is reported first: for a claimed index, a bad proof and a good one.
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH14.DropExpired.selector);
        drop.claim(1, leaves[1], proof);
        vm.expectRevert(TimeLockMerkleDropH14.DropExpired.selector);
        drop.claim(9, bytes32(0), none);
        bytes32[] memory proofNine = _proofOf(9);
        vm.expectRevert(TimeLockMerkleDropH14.DropExpired.selector);
        drop.claim(9, leaves[9], proofNine);
    }

    function test_Claim_IsNotPayable() public {
        vm.warp(UNLOCK_AT);
        vm.deal(alice, 1 ether);
        bytes memory data = abi.encodeCall(TimeLockMerkleDropH14.claim, (0, leaves[0], _proofOf(0)));
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 1}(data);
        assertFalse(ok, "claim took ETH");
        assertEq(address(drop).balance, 0);
        _assertUnclaimed(drop, 0);
    }

    function test_Claim_RecordsSurviveExpiry() public {
        vm.warp(UNLOCK_AT + 100);
        vm.prank(alice);
        drop.claim(6, leaves[6], _proofOf(6));
        vm.warp(EXPIRES_AT + 365 days);
        _assertClaimed(drop, 6, alice, leaves[6], UNLOCK_AT + 100);
        assertTrue(drop.verifyLeaf(leaves[6], _proofOf(6)));
    }

    /*//////////////////////////////////////////////////////////////
                              PACKED BITMAP
    //////////////////////////////////////////////////////////////*/

    /// @dev `_claimedBitmap` is storage slot 1 (slot 0 is ReentrancyGuard's status).
    function _bitmapWord(uint256 wordIndex) internal view returns (uint256) {
        return uint256(vm.load(address(drop), keccak256(abi.encode(wordIndex, uint256(1)))));
    }

    function test_Bitmap_PacksTwoHundredFiftySixIndicesPerWord() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(0);

        drop.claim(0, leaves[0], proof);
        assertEq(_bitmapWord(0), 1);

        drop.claim(255, leaves[0], proof);
        assertEq(_bitmapWord(0), (uint256(1) << 255) | 1);
        assertEq(_bitmapWord(1), 0);

        drop.claim(256, leaves[0], proof);
        assertEq(_bitmapWord(1), 1);

        drop.claim(type(uint256).max, leaves[0], proof);
        assertEq(_bitmapWord(type(uint256).max >> 8), uint256(1) << 255);

        assertTrue(drop.isClaimed(0));
        assertFalse(drop.isClaimed(1));
        assertFalse(drop.isClaimed(254));
        assertTrue(drop.isClaimed(255));
        assertTrue(drop.isClaimed(256));
        assertFalse(drop.isClaimed(257));
        assertFalse(drop.isClaimed(type(uint256).max - 1));
        assertTrue(drop.isClaimed(type(uint256).max));
    }

    /*//////////////////////////////////////////////////////////////
          DOCUMENTED PROPERTIES OF THE REQUESTED INTERFACE
    //////////////////////////////////////////////////////////////*/

    /// @dev README, "What a claim does and does not prove": the contract is given a leaf hash, not its
    /// preimage, so it cannot tie the leaf to the index or to the caller.
    function test_Documented_LeafIsNotBoundToIndexOrCaller() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(0);
        vm.prank(alice);
        drop.claim(0, leaves[0], proof);
        vm.prank(bob);
        drop.claim(1, leaves[0], proof);
        _assertClaimed(drop, 0, alice, leaves[0], UNLOCK_AT);
        _assertClaimed(drop, 1, bob, leaves[0], UNLOCK_AT);
    }

    /// @dev README, same section: nothing separates a leaf from an inner node, so each element of a broadcast
    /// proof is itself accepted as a `leaf`, with the rest of the path. Here the tree is four leaves:
    /// n01 = pair(l0, l1), n23 = pair(l2, l3), root = pair(n01, n23).
    function test_Documented_InnerNodeIsAcceptedAsLeaf() public {
        bytes32[] memory four = new bytes32[](4);
        for (uint256 i; i < 4; ++i) {
            four[i] = _leafOf(i);
        }
        TimeLockMerkleDropH14 small = _deployWithRoot(MerkleTreeLib.root(four));
        bytes32[] memory proofTwo = MerkleTreeLib.proof(four, 2); // [l3, n01]
        assertEq(proofTwo.length, 2);
        bytes32 n01 = proofTwo[1];
        bytes32[] memory proofOfN01 = new bytes32[](1);
        proofOfN01[0] = MerkleTreeLib.hashPair(four[2], four[3]); // n23

        vm.warp(UNLOCK_AT);
        vm.prank(bob);
        small.claim(77, n01, proofOfN01);
        _assertClaimed(small, 77, bob, n01, UNLOCK_AT);
    }

    /// @dev README, same section: the caller is not part of what is proven, so a copy of a pending claim that
    /// lands first takes the index and the original reverts.
    function test_Documented_PendingClaimCanBeCopied() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proofOf(2);
        vm.prank(bob); // bob saw alice's transaction and sent the same calldata first
        drop.claim(2, leaves[2], proof);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH14.AlreadyClaimed.selector);
        drop.claim(2, leaves[2], proof);
        _assertClaimed(drop, 2, bob, leaves[2], UNLOCK_AT);
    }

    /*//////////////////////////////////////////////////////////////
                    CLAIM: AN EMPTY PROOF NEVER CLAIMS
    //////////////////////////////////////////////////////////////*/

    /// @dev `MERKLE_ROOT` is public and `MerkleProof.verify([], root, root)` is true. The bare check
    /// (`verifyLeaf`) keeps saying so, as the brief defines it; `claim` refuses it, so knowing the root alone
    /// claims nothing.
    function test_Claim_RootWithEmptyProofReverts() public {
        bytes32[] memory none = new bytes32[](0);
        assertTrue(realDrop.verifyLeaf(PRODUCTION_ROOT, none));
        assertTrue(MerkleProof.verify(none, PRODUCTION_ROOT, PRODUCTION_ROOT));

        uint256[5] memory indices = [uint256(0), 1, 11, 256, type(uint256).max];
        uint256[3] memory times = [UNLOCK_AT, UNLOCK_AT + 12 hours, EXPIRES_AT - 1];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 i; i < indices.length; ++i) {
                vm.prank(alice);
                vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
                realDrop.claim(indices[i], PRODUCTION_ROOT, none);
                _assertUnclaimed(realDrop, indices[i]);
            }
        }
    }

    /// @dev The same on the patched fixture, whose root has a known tree behind it: the root alone claims
    /// nothing, and the indices stay free for the real leaves.
    function test_Claim_RootWithEmptyProofReverts_KnownTree() public {
        bytes32[] memory none = new bytes32[](0);
        vm.warp(UNLOCK_AT);
        for (uint256 i; i < TREE_SIZE; ++i) {
            vm.prank(bob);
            vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
            drop.claim(i, testRoot, none);
        }
        for (uint256 i; i < TREE_SIZE; ++i) {
            vm.prank(alice);
            drop.claim(i, leaves[i], _proofOf(i));
            _assertClaimed(drop, i, alice, leaves[i], UNLOCK_AT);
        }
    }

    /// @dev The clock and a claimed index are still reported before the empty proof.
    function test_Claim_EmptyProofErrorPrecedence() public {
        bytes32[] memory none = new bytes32[](0);

        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH14.NotYetUnlocked.selector);
        realDrop.claim(0, PRODUCTION_ROOT, none);

        vm.warp(UNLOCK_AT);
        drop.claim(3, leaves[3], _proofOf(3));
        vm.expectRevert(TimeLockMerkleDropH14.AlreadyClaimed.selector);
        drop.claim(3, testRoot, none);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(4, testRoot, none);

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH14.DropExpired.selector);
        realDrop.claim(1, PRODUCTION_ROOT, none);
    }

    /// @dev What the rule costs: a tree of one leaf, whose leaf is its root, cannot be claimed at all.
    function test_Claim_SingleLeafTreeCannotBeClaimed() public {
        bytes32 only = _leafOf(0);
        TimeLockMerkleDropH14 single = _deployWithRoot(only);
        bytes32[] memory none = new bytes32[](0);
        assertTrue(single.verifyLeaf(only, none));
        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        single.claim(0, only, none);
        _assertUnclaimed(single, 0);
    }

    /*//////////////////////////////////////////////////////////////
                         NATIVE ETH AND THE SWEEP
    //////////////////////////////////////////////////////////////*/

    function _fund(uint256 amount) internal {
        vm.deal(alice, amount);
        vm.expectEmit(true, true, true, true, address(drop));
        emit EthReceived(alice, amount);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok, "deposit refused");
    }

    function test_Receive_AcceptsEthAtAnyTime() public {
        vm.warp(1);
        _fund(1 ether);
        vm.warp(UNLOCK_AT);
        _fund(2 ether);
        vm.warp(EXPIRES_AT + 1);
        _fund(3 ether);
        assertEq(address(drop).balance, 6 ether);
    }

    function test_UnknownSelector_Reverts() public {
        (bool ok,) = address(drop).call(abi.encodeWithSignature("pause()"));
        assertFalse(ok);
        (ok,) = address(drop).call(abi.encodeWithSignature("transferOwnership(address)", alice));
        assertFalse(ok);
        (ok,) = address(drop).call(abi.encodeWithSignature("mint(address,uint256)", alice, 1));
        assertFalse(ok);
        (ok,) = address(drop).call{value: 0}(hex"deadbeef");
        assertFalse(ok);
    }

    function test_Sweep_OnlyOwner() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);

        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH14.NotOwner.selector);
        drop.sweepAfterExpiry(payable(alice));

        // The deployer has no power either.
        vm.expectRevert(TimeLockMerkleDropH14.NotOwner.selector);
        drop.sweepAfterExpiry(payable(address(this)));

        assertEq(address(drop).balance, 1 ether);
    }

    function test_Sweep_NonOwnerIsRefusedBeforeExpiryToo() public {
        vm.warp(UNLOCK_AT);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH14.NotOwner.selector);
        drop.sweepAfterExpiry(payable(alice));
    }

    function test_Sweep_RevertsBeforeExpiry() public {
        _fund(1 ether);
        uint256[4] memory times = [uint256(1), UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.prank(OWNER);
            vm.expectRevert(TimeLockMerkleDropH14.NotYetExpired.selector);
            drop.sweepAfterExpiry(payable(bob));
        }
        assertEq(address(drop).balance, 1 ether);
        assertEq(bob.balance, 0);
    }

    function test_Sweep_SucceedsExactlyAtExpiry() public {
        _fund(5 ether);
        vm.warp(EXPIRES_AT);

        vm.expectEmit(true, true, true, true, address(drop));
        emit SweptAfterExpiry(bob, 5 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));

        assertEq(address(drop).balance, 0);
        assertEq(bob.balance, 5 ether);
    }

    function test_Sweep_RevertsForZeroAddress() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH14.ZeroAddress.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        assertEq(address(drop).balance, 1 ether);
    }

    /// @dev The drop's own `receive()` would take the ETH back: the sweep would succeed and be logged while
    /// nothing left the contract.
    function test_Sweep_RevertsForTheDropItself() public {
        _fund(5 ether);
        vm.warp(EXPIRES_AT);

        vm.recordLogs();
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH14.SweepToSelf.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        assertEq(vm.getRecordedLogs().length, 0, "a refused sweep left a log");
        assertEq(address(drop).balance, 5 ether);

        // The owner and the clock are still checked first.
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH14.NotOwner.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        vm.warp(EXPIRES_AT - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH14.NotYetExpired.selector);
        drop.sweepAfterExpiry(payable(address(drop)));

        // And the balance is still there for a real recipient.
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 5 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_Sweep_RefusingRecipientRevertsAndOwnerCanRetry() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT + 1);
        RefusesEth refuser = new RefusesEth();

        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH14.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(refuser)));
        assertEq(address(drop).balance, 1 ether);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 1 ether);
    }

    function test_Sweep_EmptyBalanceAndRepeatedSweeps() public {
        vm.warp(EXPIRES_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit SweptAfterExpiry(bob, 0);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 0);

        // ETH that arrives after a sweep can be swept as well.
        _fund(2 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 2 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_Sweep_CoversForceFedEth() public {
        vm.deal(address(drop), 7 ether); // as a selfdestruct or a block reward would leave it
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 7 ether);
    }

    function test_Sweep_LeavesClaimRecordsAlone() public {
        vm.warp(UNLOCK_AT);
        vm.prank(alice);
        drop.claim(8, leaves[8], _proofOf(8));
        vm.deal(address(drop), 1 ether);

        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));

        _assertClaimed(drop, 8, alice, leaves[8], UNLOCK_AT);
        _assertUnclaimed(drop, 9);
    }

    function test_Claim_NeverMovesEth() public {
        vm.deal(address(drop), 3 ether);
        vm.warp(UNLOCK_AT);
        uint256 before = alice.balance;
        vm.prank(alice);
        drop.claim(0, leaves[0], _proofOf(0));
        assertEq(address(drop).balance, 3 ether);
        assertEq(alice.balance, before);
    }

    function test_Sweep_ReentrancyIsBlocked_InnerCallSwallowed() public {
        ReenteringOwner attacker = _ownerAsContract(false);
        vm.deal(address(drop), 4 ether);
        vm.warp(EXPIRES_AT);

        attacker.sweep();

        assertTrue(attacker.reentered(), "receive hook did not run");
        assertEq(bytes4(attacker.innerRevert()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 4 ether, "swept more or less than the balance");
        assertEq(address(drop).balance, 0);

        // The guard is released afterwards.
        vm.deal(address(drop), 1 ether);
        attacker.sweep();
        assertEq(OWNER.balance, 5 ether);
    }

    function test_Sweep_ReentrancyIsBlocked_InnerCallBubbles() public {
        ReenteringOwner attacker = _ownerAsContract(true);
        vm.deal(address(drop), 4 ether);
        vm.warp(EXPIRES_AT);

        vm.expectRevert(TimeLockMerkleDropH14.SweepFailed.selector);
        attacker.sweep();

        assertEq(OWNER.balance, 0);
        assertEq(address(drop).balance, 4 ether);
    }

    function _ownerAsContract(bool bubble) internal returns (ReenteringOwner attacker) {
        vm.etch(OWNER, address(new ReenteringOwner()).code);
        attacker = ReenteringOwner(payable(OWNER));
        attacker.arm(drop, bubble);
    }
}
