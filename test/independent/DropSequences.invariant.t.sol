// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH14} from "../../src/TimeLockMerkleDropH14.sol";
import {EdgeFixture, EdgeTree} from "./EdgeFixture.sol";
import {Bookkeeper, Bouncer, Refuser} from "./Recipients.sol";

/// @notice Calls the drop in random order, says beforehand what each call must do, and notes the first one that
/// does something else.
contract SequenceHandler is EdgeTree, Test {
    struct Claimed {
        address by;
        uint256 at;
    }

    TimeLockMerkleDropH14 private immutable drop;

    /// @dev Recipients that keep ETH come first, then those a sweep must refuse.
    address[] public recipients;
    uint256 private constant ACCEPTING = 4;

    /// @dev The clock lives here: every call and every invariant sets it before looking at the drop.
    uint256 public clock = UNLOCK_AT - 1;
    uint256 public totalIn;
    string public surprise;
    uint256 public lastSlot;

    mapping(uint256 slot => Claimed) private claimed;

    constructor(TimeLockMerkleDropH14 drop_) {
        drop = drop_;
        recipients = [
            address(0x51A4000000000001),
            address(0x51A4000000000002),
            address(new Bookkeeper()),
            address(new Bouncer()),
            address(new Refuser()),
            address(drop_),
            address(0)
        ];
    }

    function claimOf(uint256 slot) external view returns (address by, uint256 at) {
        return (claimed[slot].by, claimed[slot].at);
    }

    function paidOut() external view returns (uint256 sum) {
        for (uint256 i; i < ACCEPTING; ++i) {
            sum += recipients[i].balance;
        }
    }

    /// @dev Sends the call and checks it against the error expected, or success when `expected` is zero.
    function _send(address from, bytes memory data, bytes4 expected, string memory what) private returns (bool ok) {
        vm.warp(clock);
        vm.prank(from);
        bytes memory returned;
        (ok, returned) = address(drop).call(data);
        bool asExpected = expected == bytes4(0) ? ok : !ok && returned.length == 4 && bytes4(returned) == expected;
        if (!asExpected && bytes(surprise).length == 0) surprise = what;
    }

    function _expectedClaimError(uint256 slot, bool proofIsGood) private view returns (bytes4) {
        if (clock < UNLOCK_AT) return TimeLockMerkleDropH14.NotYetUnlocked.selector;
        if (clock >= EXPIRES_AT) return TimeLockMerkleDropH14.DropExpired.selector;
        if (claimed[slot].by != address(0)) return TimeLockMerkleDropH14.AlreadyClaimed.selector;
        return proofIsGood ? bytes4(0) : TimeLockMerkleDropH14.InvalidProof.selector;
    }

    /*//////////////////////////////////////////////////////////////
                                 ACTIONS
    //////////////////////////////////////////////////////////////*/

    function passTime(uint256 step) external {
        clock += bound(step, 1, 6 hours);
    }

    /// @dev Lands on the exact seconds where the rules change, which random steps all but never hit.
    function jumpToNextEdge() external {
        if (clock < UNLOCK_AT) clock = UNLOCK_AT;
        else if (clock < EXPIRES_AT - 1) clock = EXPIRES_AT - 1;
        else if (clock < EXPIRES_AT) clock = EXPIRES_AT;
    }

    function claim(uint256 slot, uint256 who) external {
        slot = bound(slot, 0, LEAVES - 1);
        lastSlot = slot;
        address by = who % 5 == 0 ? OWNER : address(uint160(0xAC70A0000000 + who % 5));
        if (_send(by, _claimData(slot), _expectedClaimError(slot, true), "claim")) claimed[slot] = Claimed(by, clock);
    }

    function claimWithABrokenProof(uint256 slot, uint256 level, uint256 flip) external {
        slot = bound(slot, 0, LEAVES - 1);
        lastSlot = slot;
        bytes32[] memory proof = _proof(slot);
        level = bound(level, 0, 3);
        proof[level] ^= bytes32(bound(flip, 1, type(uint256).max));
        bytes memory data = abi.encodeCall(drop.claim, (indices[slot], _leaf(slot), proof));
        _send(address(this), data, _expectedClaimError(slot, false), "claim with a broken proof");
    }

    function sendEth(uint256 amount) external {
        amount = bound(amount, 0, 1000 ether);
        vm.deal(address(this), amount);
        vm.warp(clock);
        (bool ok,) = address(drop).call{value: amount}("");
        if (ok) totalIn += amount;
        else surprise = "plain transfer refused";
    }

    /// @dev ETH that arrives without a call, as from a `selfdestruct` or a block reward.
    function forceEth(uint256 amount) external {
        amount = bound(amount, 1, 1000 ether);
        vm.deal(address(drop), address(drop).balance + amount);
        totalIn += amount;
    }

    function sweep(uint256 pick) external {
        pick = bound(pick, 0, recipients.length - 1);
        bytes4 expected;
        if (clock < EXPIRES_AT) expected = TimeLockMerkleDropH14.NotYetExpired.selector;
        else if (pick == 4) expected = TimeLockMerkleDropH14.SweepFailed.selector;
        else if (pick == 5) expected = TimeLockMerkleDropH14.SweepToSelf.selector;
        else if (pick == 6) expected = TimeLockMerkleDropH14.ZeroAddress.selector;
        bytes memory data = abi.encodeCall(drop.sweepAfterExpiry, (payable(recipients[pick])));
        uint256 held = address(drop).balance;
        // Half of what the bouncer gets comes back; everybody else keeps it all.
        uint256 left = expected != bytes4(0) ? held : pick == 3 ? held / 2 : 0;
        _send(OWNER, data, expected, "sweep by the owner");
        if (address(drop).balance != left && bytes(surprise).length == 0) surprise = "sweep left a wrong balance";
    }

    function sweepAsStranger(address by, uint256 pick) external {
        if (by == OWNER) by = address(this);
        bytes memory data =
            abi.encodeCall(drop.sweepAfterExpiry, (payable(recipients[bound(pick, 0, recipients.length - 1)])));
        _send(by, data, TimeLockMerkleDropH14.NotOwner.selector, "sweep by a stranger");
    }
}

contract DropSequencesInvariantTest is EdgeFixture {
    SequenceHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new SequenceHandler(drop);
        targetContract(address(handler));
    }

    /// @dev Every call did what the rules say, with the error the rules name.
    /// forge-config: default.invariant.runs = 256
    function invariant_NoCallSurprises() public view {
        assertEq(handler.surprise(), "");
    }

    /// @dev No wei is made, lost or paid to anyone but a recipient the owner named.
    /// forge-config: default.invariant.runs = 256
    function invariant_EveryWeiIsHeldOrPaidOut() public view {
        assertEq(address(drop).balance + handler.paidOut(), handler.totalIn());
    }

    /// @dev Up to the last second of the window the drop holds all it was ever sent.
    /// forge-config: default.invariant.runs = 256
    function invariant_NothingLeavesBeforeExpiry() public view {
        if (handler.clock() < EXPIRES_AT) assertEq(address(drop).balance, handler.totalIn());
    }

    /// @dev The index the last claim aimed at is marked and recorded if, and only if, a claim on it succeeded.
    /// `afterInvariant` compares every index at the end of each sequence: a record spoilt by another call stays
    /// spoilt until then, or lets the index be claimed again, which is a surprise.
    /// forge-config: default.invariant.runs = 256
    function invariant_LastIndexMatchesTheClaimsMade() public view {
        _assertSlotMatches(handler.lastSlot());
    }

    function _assertSlotMatches(uint256 slot) private view {
        (address by, uint256 at) = handler.claimOf(slot);
        if (by == address(0)) _assertFree(indices[slot]);
        else _assertTaken(slot, by, at);
    }

    /// @dev The window follows the clock alone, and once shut it stays shut.
    /// forge-config: default.invariant.runs = 256
    function invariant_WindowFollowsTheClock() public {
        uint256 clock = handler.clock();
        vm.warp(clock);
        assertEq(drop.isWindowOpen(), clock >= UNLOCK_AT && clock < EXPIRES_AT);
        assertEq(drop.totalSupply(), 0);
    }

    /// @dev At the end of each sequence the records are exactly the claims made, and after expiry the owner can
    /// always collect the whole balance.
    function afterInvariant() public {
        for (uint256 slot; slot < LEAVES; ++slot) {
            _assertSlotMatches(slot);
        }
        _assertFree(3);
        _assertFree(253);
        _assertFree(258);
        _assertFree(type(uint256).max - 2);

        vm.warp(handler.clock() < EXPIRES_AT ? EXPIRES_AT : handler.clock());
        address payable last = payable(address(0x1A570000000000));
        uint256 held = address(drop).balance;
        vm.prank(OWNER);
        drop.sweepAfterExpiry(last);
        assertEq(last.balance, held);
        assertEq(address(drop).balance, 0);
    }
}
