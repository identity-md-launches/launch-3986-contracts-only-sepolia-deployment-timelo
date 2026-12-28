// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH14} from "../src/TimeLockMerkleDropH14.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Drives the drop with claims, deposits, sweeps and the passage of time, and keeps its own account of
/// what must have happened. Calls that the drop must refuse are made on purpose and their refusal asserted.
contract DropHandler is Test {
    uint256 internal constant UNLOCK_AT = 1798700400;
    uint256 internal constant EXPIRES_AT = 1798786800;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH14 public immutable drop;
    bytes32[] internal leaves;

    uint256 public currentTime;
    uint256 public deposited;
    uint256 public swept;
    uint256 public sweptBeforeExpiry;
    uint256 public claimsOutsideWindow;
    uint256 public overwrittenClaims;

    uint256[] public claimedIndices;
    mapping(uint256 index => address claimant) public ghostClaimant;
    mapping(uint256 index => bytes32 leaf) public ghostLeaf;
    mapping(uint256 index => uint256 claimedAt) public ghostClaimedAt;

    constructor(TimeLockMerkleDropH14 drop_, bytes32[] memory leaves_) {
        drop = drop_;
        leaves = leaves_;
        currentTime = UNLOCK_AT - 2 hours;
    }

    modifier atCurrentTime() {
        vm.warp(currentTime);
        _;
    }

    function claimedCount() external view returns (uint256) {
        return claimedIndices.length;
    }

    function advanceTime(uint256 step) external {
        currentTime += bound(step, 1, 8 hours);
        vm.warp(currentTime);
    }

    function claim(uint256 indexSeed, uint256 leafSeed, uint256 actorSeed) external atCurrentTime {
        uint256 index = bound(indexSeed, 0, 600);
        uint256 leafIndex = bound(leafSeed, 0, leaves.length - 1);
        address actor = address(uint160(bound(actorSeed, 1 << 100, type(uint160).max)));
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, leafIndex);
        bool wasClaimed = drop.isClaimed(index);

        vm.prank(actor);
        try drop.claim(index, leaves[leafIndex], proof) {
            if (currentTime < UNLOCK_AT || currentTime >= EXPIRES_AT) ++claimsOutsideWindow;
            if (wasClaimed) ++overwrittenClaims;
            claimedIndices.push(index);
            ghostClaimant[index] = actor;
            ghostLeaf[index] = leaves[leafIndex];
            ghostClaimedAt[index] = currentTime;
        } catch (bytes memory reason) {
            bytes4 expected = currentTime < UNLOCK_AT
                ? TimeLockMerkleDropH14.NotYetUnlocked.selector
                : currentTime >= EXPIRES_AT
                    ? TimeLockMerkleDropH14.DropExpired.selector
                    : TimeLockMerkleDropH14.AlreadyClaimed.selector;
            assertEq(bytes4(reason), expected, "unexpected claim revert");
            if (expected == TimeLockMerkleDropH14.AlreadyClaimed.selector) assertTrue(wasClaimed, "index was free");
        }
    }

    function claimWithBadProof(uint256 indexSeed, bytes32 leaf) external atCurrentTime {
        uint256 index = bound(indexSeed, 0, 600);
        if (currentTime < UNLOCK_AT || currentTime >= EXPIRES_AT || drop.isClaimed(index)) return;
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = leaf;
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(index, keccak256(abi.encode(leaf)), proof);
    }

    /// @dev The public root with an empty proof, from anyone, for any index: never a claim.
    function claimWithRootOnly(uint256 indexSeed, address actor) external atCurrentTime {
        uint256 index = bound(indexSeed, 0, 600);
        if (currentTime < UNLOCK_AT || currentTime >= EXPIRES_AT || drop.isClaimed(index)) return;
        bytes32 root = drop.MERKLE_ROOT();
        vm.prank(actor);
        vm.expectRevert(TimeLockMerkleDropH14.InvalidProof.selector);
        drop.claim(index, root, new bytes32[](0));
    }

    function deposit(uint256 amount) external atCurrentTime {
        amount = bound(amount, 0, 100 ether);
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok, "deposit refused");
        deposited += amount;
    }

    function sweepAsOwner(uint256 toSeed) external atCurrentTime {
        address payable to = payable(address(uint160(bound(toSeed, 1 << 100, type(uint160).max))));
        if (to.code.length != 0 || to == address(drop)) return;
        uint256 balance = address(drop).balance;
        if (currentTime < EXPIRES_AT) vm.expectRevert(TimeLockMerkleDropH14.NotYetExpired.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(to);
        if (currentTime >= EXPIRES_AT) swept += balance;
    }

    /// @dev The owner naming the drop itself as recipient: refused, so `SweptAfterExpiry` is never logged for
    /// ETH that stayed.
    function sweepToTheDropItself() external atCurrentTime {
        vm.prank(OWNER);
        vm.expectRevert(
            currentTime < EXPIRES_AT
                ? TimeLockMerkleDropH14.NotYetExpired.selector
                : TimeLockMerkleDropH14.SweepToSelf.selector
        );
        drop.sweepAfterExpiry(payable(address(drop)));
    }

    function sweepAsStranger(address caller, address payable to) external atCurrentTime {
        if (caller == OWNER) return;
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH14.NotOwner.selector);
        drop.sweepAfterExpiry(to);
    }
}

contract TimeLockMerkleDropH14InvariantTest is DropFixture {
    DropHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new DropHandler(drop, leaves);
        targetContract(address(handler));
    }

    /// @dev ETH leaves only through the owner's sweep, and the sweep takes exactly the balance.
    function invariant_BalanceIsDepositsMinusSweeps() public view {
        assertEq(address(drop).balance, handler.deposited() - handler.swept());
    }

    /// @dev Nothing can be swept before expiry: until then the vault holds every wei it was sent.
    function invariant_NoEthLeavesBeforeExpiry() public view {
        if (handler.currentTime() < EXPIRES_AT) assertEq(handler.swept(), 0);
    }

    function invariant_ClaimsHappenOnlyInsideTheWindowAndOnlyOnce() public view {
        assertEq(handler.claimsOutsideWindow(), 0);
        assertEq(handler.overwrittenClaims(), 0);
        if (handler.currentTime() < UNLOCK_AT) assertEq(handler.claimedCount(), 0);
    }

    /// @dev A claim record never changes once written, and its time lies inside the window.
    function invariant_ClaimRecordsArePermanent() public view {
        uint256 count = handler.claimedCount();
        for (uint256 i; i < count; ++i) {
            uint256 index = handler.claimedIndices(i);
            uint256 at = handler.ghostClaimedAt(index);
            _assertClaimed(drop, index, handler.ghostClaimant(index), handler.ghostLeaf(index), at);
            assertGe(at, UNLOCK_AT);
            assertLt(at, EXPIRES_AT);
        }
    }

    function invariant_ConstantsNeverChange() public view {
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD14");
        assertEq(drop.owner(), OWNER);
        assertEq(drop.MERKLE_ROOT(), testRoot);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
    }
}
