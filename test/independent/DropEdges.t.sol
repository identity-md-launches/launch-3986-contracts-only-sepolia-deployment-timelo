// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH14} from "../../src/TimeLockMerkleDropH14.sol";
import {EdgeFixture} from "./EdgeFixture.sol";
import {Bouncer, CallsBack} from "./Recipients.sol";

/// @notice Inputs the implementation's own suite leaves out: malformed calldata, reshaped proofs, recipients
/// that call back, and what each call writes and logs byte for byte.
contract DropEdgesTest is EdgeFixture {
    address internal constant ALICE = address(0xA11CEA11CE);
    address payable internal constant SINK = payable(address(0x51A4C0FFEE));

    function _expectClaimRevert(address by, uint256 slot, bytes4 reason) private {
        bytes32 leaf = _leaf(slot);
        bytes32[] memory proof = _proof(slot);
        vm.prank(by);
        vm.expectRevert(reason);
        drop.claim(indices[slot], leaf, proof);
    }

    function _claimAs(address by, uint256 slot) private {
        bytes32[] memory proof = _proof(slot);
        vm.prank(by);
        drop.claim(indices[slot], _leaf(slot), proof);
    }

    function _expectSweepRevert(bytes4 reason) private {
        vm.prank(OWNER);
        vm.expectRevert(reason);
        drop.sweepAfterExpiry(SINK);
    }

    /*//////////////////////////////////////////////////////////////
                              THE TIME LOCK
    //////////////////////////////////////////////////////////////*/

    /// @dev One deployment lived through second by second at its two edges, claims and sweep together.
    function test_Timeline_OneDeploymentThroughBothEdges() public {
        vm.deal(address(drop), 2 ether);

        vm.warp(UNLOCK_AT - 1);
        _expectClaimRevert(ALICE, 0, TimeLockMerkleDropH14.NotYetUnlocked.selector);
        _expectSweepRevert(TimeLockMerkleDropH14.NotYetExpired.selector);

        vm.warp(UNLOCK_AT);
        _claimAs(ALICE, 0);
        _expectClaimRevert(ALICE, 0, TimeLockMerkleDropH14.AlreadyClaimed.selector);
        _expectSweepRevert(TimeLockMerkleDropH14.NotYetExpired.selector);

        vm.warp(EXPIRES_AT - 1);
        _expectClaimRevert(ALICE, 0, TimeLockMerkleDropH14.AlreadyClaimed.selector);
        _claimAs(ALICE, 15);
        _expectSweepRevert(TimeLockMerkleDropH14.NotYetExpired.selector);

        vm.warp(EXPIRES_AT);
        _expectClaimRevert(ALICE, 0, TimeLockMerkleDropH14.DropExpired.selector);
        _expectClaimRevert(ALICE, 7, TimeLockMerkleDropH14.DropExpired.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(SINK);

        assertEq(SINK.balance, 2 ether);
        _assertTaken(0, ALICE, UNLOCK_AT);
        _assertTaken(15, ALICE, EXPIRES_AT - 1);
        _assertFree(indices[7]);
    }

    /// @dev 2026-12-31T07:00:00Z worked out from the calendar rather than copied from the brief's number.
    function test_Timeline_MatchesTheCalendarDatesInTheBrief() public view {
        uint256 leapDays = 14; // 1972, 1976, ... 2024
        uint256 newYear2027 = (57 * 365 + leapDays) * 1 days;
        assertEq(realDrop.UNLOCK_AT(), newYear2027 - 1 days + 7 hours);
        assertEq(realDrop.EXPIRES_AT(), newYear2027 + 7 hours);
    }

    /// @dev The constructor does not care when it runs, and the lock it sets up is the same afterwards.
    function test_Timeline_DeploysBeforeDuringAndAfterTheWindow() public {
        uint256[6] memory times = [uint256(0), UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1, EXPIRES_AT, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            drop = _deployWithTestRoot();
            vm.prank(ALICE);
            (bool ok,) = address(drop).call(_claimData(0));
            assertEq(ok, i == 2 || i == 3);
        }
    }

    /// @dev From unlock on, exactly one of claiming and sweeping is possible; before it, neither is.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_ClaimAndSweepAreNeverOpenTogether(uint256 at) public {
        at = bound(at, UNLOCK_AT - 2 days, EXPIRES_AT + 2 days);
        vm.warp(at);
        vm.deal(address(drop), 1 ether);

        vm.prank(ALICE);
        (bool claimed,) = address(drop).call(_claimData(3));
        vm.prank(OWNER);
        (bool swept,) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (SINK)));

        assertEq(claimed, at >= UNLOCK_AT && at < EXPIRES_AT, "claim");
        assertEq(swept, at >= EXPIRES_AT, "sweep");
        assertEq(SINK.balance, swept ? 1 ether : 0, "ETH moved");
    }

    /// @dev The owner has no way round the window, and no second go at a claimed index.
    function test_OwnerClaimsUnderTheSameRulesAsAnyone() public {
        vm.warp(UNLOCK_AT - 1);
        _expectClaimRevert(OWNER, 4, TimeLockMerkleDropH14.NotYetUnlocked.selector);
        vm.warp(UNLOCK_AT);
        _claimAs(ALICE, 4);
        _expectClaimRevert(OWNER, 4, TimeLockMerkleDropH14.AlreadyClaimed.selector);
        vm.warp(EXPIRES_AT);
        _expectClaimRevert(OWNER, 5, TimeLockMerkleDropH14.DropExpired.selector);
        _assertTaken(4, ALICE, UNLOCK_AT);
    }

    /*//////////////////////////////////////////////////////////////
                         WHAT A CLAIM WRITES AND LOGS
    //////////////////////////////////////////////////////////////*/

    /// @dev Every index at once: each keeps its own record, and no unclaimed neighbour is marked.
    function test_Claim_EveryEdgeIndexKeepsItsOwnRecord() public {
        for (uint256 slot; slot < LEAVES; ++slot) {
            vm.warp(UNLOCK_AT + slot);
            _claimAs(address(uint160(0xC1A100000000 + slot)), slot);
        }
        for (uint256 slot; slot < LEAVES; ++slot) {
            _assertTaken(slot, address(uint160(0xC1A100000000 + slot)), UNLOCK_AT + slot);
        }
        uint256[8] memory untouched = [uint256(3), 126, 129, 253, 258, 510, (1 << 128) + 256, type(uint256).max - 2];
        for (uint256 i; i < untouched.length; ++i) {
            _assertFree(untouched[i]);
        }
    }

    /// @dev Three storage slots for a claim, no write at all for a refused one.
    function test_Claim_WritesThreeSlotsAndARefusedOneWritesNone() public {
        vm.warp(UNLOCK_AT);
        vm.record();
        _claimAs(ALICE, 8);
        (, bytes32[] memory written) = vm.accesses(address(drop));
        // Distinct slots: the claimant and the time share one, which the compiler may write twice.
        uint256 distinct;
        for (uint256 i; i < written.length; ++i) {
            bool seen;
            for (uint256 j; j < i; ++j) {
                if (written[j] == written[i]) seen = true;
            }
            if (!seen) ++distinct;
        }
        assertEq(distinct, 3, "bitmap word, claimant with time, leaf");

        bytes32[] memory wrong = _proof(9);
        bytes32 leaf = _leaf(10);
        vm.record();
        _expectClaimRevert(ALICE, 8, TimeLockMerkleDropH14.AlreadyClaimed.selector);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(indices[10], leaf, wrong);
        vm.warp(UNLOCK_AT - 1);
        _expectClaimRevert(ALICE, 10, TimeLockMerkleDropH14.NotYetUnlocked.selector);
        vm.warp(EXPIRES_AT);
        _expectClaimRevert(ALICE, 10, TimeLockMerkleDropH14.DropExpired.selector);
        (, written) = vm.accesses(address(drop));
        assertEq(written.length, 0, "a refused claim wrote storage");
    }

    /// @dev The log as an indexer reads it: topics and data spelled out, and nothing else logged.
    function test_Claim_LogIsExactlyTheOneInTheBrief() public {
        vm.warp(EXPIRES_AT - 1);
        vm.recordLogs();
        _claimAs(ALICE, 15);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(logs[0].topics[1], bytes32(uint256(14)));
        assertEq(logs[0].topics[2], bytes32(type(uint256).max));
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(ALICE))));
        assertEq(logs[0].data, abi.encode(_leaf(15), uint256(1798786799)));
    }

    /*//////////////////////////////////////////////////////////////
                      RESHAPED PROOFS AND BAD CALLDATA
    //////////////////////////////////////////////////////////////*/

    function _expectInvalid(uint256 slot, bytes32[] memory proof) private {
        bytes32 leaf = _leaf(slot);
        assertFalse(drop.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(indices[slot], leaf, proof);
        _assertFree(indices[slot]);
    }

    /// @dev Right hashes, wrong shape: swapped levels, a level repeated, the root or a zero added, far too long.
    function test_Claim_ReshapedProofsAreRefused() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory good = _proof(5);

        bytes32[] memory swapped = _proof(5);
        (swapped[0], swapped[1]) = (good[1], good[0]);
        _expectInvalid(5, swapped);

        bytes32[3] memory extra = [good[3], nodes[1], bytes32(0)];
        for (uint256 i; i < extra.length; ++i) {
            bytes32[] memory longer = new bytes32[](5);
            for (uint256 j; j < 4; ++j) {
                longer[j] = good[j];
            }
            longer[4] = extra[i];
            _expectInvalid(5, longer);
        }

        bytes32[] memory selfPaired = new bytes32[](1);
        selfPaired[0] = _leaf(5);
        _expectInvalid(5, selfPaired);
        _expectInvalid(5, new bytes32[](1000));

        _claimAs(ALICE, 5);
        _assertTaken(5, ALICE, UNLOCK_AT);
    }

    function _rawClaim(uint256 offset, uint256 length, uint256 words) private returns (bool ok) {
        bytes32[] memory proof = _proof(2);
        bytes memory data = abi.encodePacked(drop.claim.selector, indices[2], _leaf(2), offset, length);
        for (uint256 i; i < words; ++i) {
            data = bytes.concat(data, proof[i]);
        }
        (ok,) = address(drop).call(data);
    }

    /// @dev Calldata no encoder makes: lengths and offsets that point outside it, and calls cut short.
    function test_Claim_MalformedCalldataIsRefused() public {
        vm.warp(UNLOCK_AT);
        assertFalse(_rawClaim(0x60, 4, 3), "one hash short");
        assertFalse(_rawClaim(0x60, 5, 4), "length past the end");
        assertFalse(_rawClaim(0x60, type(uint256).max, 4), "length that overflows");
        assertFalse(_rawClaim(0x60, 1 << 251, 4), "length whose byte size overflows");
        assertFalse(_rawClaim(0x10000, 4, 4), "offset past the end");
        assertFalse(_rawClaim(type(uint256).max, 4, 4), "offset that overflows");
        (bool ok,) = address(drop).call(abi.encodePacked(drop.claim.selector));
        assertFalse(ok, "selector alone");
        (ok,) = address(drop).call(abi.encodePacked(drop.claim.selector, indices[2], _leaf(2)));
        assertFalse(ok, "no proof argument");
        _assertFree(indices[2]);

        assertTrue(_rawClaim(0x60, 4, 4), "the same bytes, well formed");
        _assertTaken(2, address(this), UNLOCK_AT);
    }

    function test_Sweep_RecipientWithDirtyHighBitsIsRefused() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        uint256 dirty = (1 << 160) | uint256(uint160(address(SINK)));
        vm.prank(OWNER);
        (bool ok,) = address(drop).call(abi.encodePacked(drop.sweepAfterExpiry.selector, dirty));
        assertFalse(ok);
        assertEq(address(drop).balance, 1 ether);
    }

    /// @dev No selector outside the documented interface does anything, with or without ETH, for the owner too.
    function testFuzz_NoUndocumentedFunction(bytes4 selector, bytes32 argument, bool withEth) public {
        bytes4[14] memory known = [
            drop.DROP_HOUR.selector,
            drop.UNLOCK_AT.selector,
            drop.EXPIRES_AT.selector,
            drop.MERKLE_ROOT.selector,
            drop.OWNER.selector,
            drop.owner.selector,
            drop.symbol.selector,
            drop.totalSupply.selector,
            drop.isWindowOpen.selector,
            drop.isClaimed.selector,
            drop.claimRecord.selector,
            drop.verifyLeaf.selector,
            drop.claim.selector,
            drop.sweepAfterExpiry.selector
        ];
        for (uint256 i; i < known.length; ++i) {
            vm.assume(selector != known[i]);
        }
        vm.warp(EXPIRES_AT);
        vm.deal(OWNER, 1 ether);
        vm.prank(OWNER);
        (bool ok,) = address(drop).call{value: withEth ? 1 : 0}(abi.encodePacked(selector, argument));
        assertFalse(ok);
        assertEq(address(drop).balance, 0);
    }

    /// @dev The powers the brief rules out, by the names they usually have. A fuzzer would not find these.
    function test_NoPauseUpgradeMintOrOwnershipFunction() public {
        string[14] memory absent = [
            "pause()",
            "unpause()",
            "paused()",
            "mint(address,uint256)",
            "transfer(address,uint256)",
            "approve(address,uint256)",
            "transferOwnership(address)",
            "renounceOwnership()",
            "upgradeTo(address)",
            "upgradeToAndCall(address,bytes)",
            "initialize()",
            "setMerkleRoot(bytes32)",
            "withdraw()",
            "fee()"
        ];
        vm.warp(EXPIRES_AT);
        for (uint256 i; i < absent.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = address(realDrop)
                .call(bytes.concat(bytes4(keccak256(bytes(absent[i]))), abi.encode(ALICE, uint256(1), uint256(0))));
            assertFalse(ok, absent[i]);
        }
    }

    /*//////////////////////////////////////////////////////////////
                       RECIPIENTS THAT CALL BACK
    //////////////////////////////////////////////////////////////*/

    /// @dev ETH returned during the sweep can be swept again; the guard does not lock the drop's `receive`.
    function test_Sweep_RecipientThatReturnsHalf() public {
        Bouncer to = new Bouncer();
        vm.deal(address(drop), 4 ether);
        vm.warp(EXPIRES_AT);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(to)));
        assertEq(address(to).balance, 2 ether);
        assertEq(address(drop).balance, 2 ether);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(SINK);
        assertEq(SINK.balance, 2 ether);
        assertEq(address(drop).balance, 0);
    }

    /// @dev A recipient other than the owner that calls the sweep back meets the guard, and is paid once.
    function test_Sweep_RecipientCannotSweepAgain() public {
        CallsBack to = new CallsBack(drop, abi.encodeCall(drop.sweepAfterExpiry, (SINK)));
        vm.deal(address(drop), 4 ether);
        vm.warp(EXPIRES_AT);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(to)));

        assertTrue(to.called());
        assertFalse(to.succeeded());
        assertEq(to.returned(), abi.encodePacked(ReentrancyGuard.ReentrancyGuardReentrantCall.selector));
        assertEq(address(to).balance, 4 ether);
        assertEq(SINK.balance, 0);
    }

    /// @dev Being paid by the sweep is not a way back into the closed window.
    function test_Sweep_RecipientCannotClaim() public {
        CallsBack to = new CallsBack(drop, _claimData(1));
        vm.warp(EXPIRES_AT);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(to)));

        assertTrue(to.called());
        assertFalse(to.succeeded());
        assertEq(to.returned(), abi.encodePacked(TimeLockMerkleDropH14.DropExpired.selector));
        _assertFree(indices[1]);
    }
}
