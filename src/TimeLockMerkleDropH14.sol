// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropH14 (TLMD14)
/// @notice Hour 14 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
/// "Hour 14 - Circle of Fifths: Stride 7 Visits Every Pitch Class Once".
/// @dev A non-token, time-locked Merkle claim vault. It mints nothing, charges nothing, cannot be paused and
/// cannot be upgraded. A claim pays nothing out: it records, once per index and only inside the 24 hour window,
/// who presented a leaf that proves against `MERKLE_ROOT`. Every parameter is a compile-time constant, so the
/// constructor takes no arguments and never reads `block.timestamp`.
///
/// The only privileged action is `sweepAfterExpiry`, which lets `OWNER` move whatever native ETH the contract
/// happens to hold, and only once `block.timestamp >= EXPIRES_AT`.
contract TimeLockMerkleDropH14 is ReentrancyGuard {
    /*//////////////////////////////////////////////////////////////
                                CONSTANTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Which of the 24 hourly drops this contract is.
    uint8 public constant DROP_HOUR = 14;

    /// @notice First second at which `claim` succeeds: 2026-12-31T07:00:00Z.
    uint256 public constant UNLOCK_AT = 1_798_700_400;

    /// @notice First second at which `claim` no longer succeeds: 2027-01-01T07:00:00Z (`UNLOCK_AT` + 86400).
    uint256 public constant EXPIRES_AT = 1_798_786_800;

    /// @notice Root of the Merkle tree the claims are proven against.
    bytes32 public constant MERKLE_ROOT = 0xc33d7716fe8907bcd451116fbddf5f1b3ace1e1a9eae2b2ef54a9d4940eba865;

    /// @notice The launch owner: the only account that may call `sweepAfterExpiry`. Fixed for good; there is no
    /// ownership transfer and no renouncing.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /*//////////////////////////////////////////////////////////////
                                 STORAGE
    //////////////////////////////////////////////////////////////*/

    /// @dev What is kept for a claimed index. `claimant` and `claimedAt` share one slot.
    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    /// @dev Packed claim bitmap: bit `index % 256` of word `index / 256` is set once `index` is claimed.
    mapping(uint256 wordIndex => uint256 word) private _claimedBitmap;

    /// @dev Claim records by index.
    mapping(uint256 index => ClaimRecord record) private _claimRecords;

    /*//////////////////////////////////////////////////////////////
                             EVENTS AND ERRORS
    //////////////////////////////////////////////////////////////*/

    /// @notice An index was claimed.
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Native ETH was sent to the contract with a plain transfer.
    event EthReceived(address indexed from, uint256 amount);

    /// @notice The owner swept the contract's native ETH balance after expiry.
    event SweptAfterExpiry(address indexed to, uint256 amount);

    /// @notice `claim` was called before `UNLOCK_AT`.
    error NotYetUnlocked();

    /// @notice `claim` was called at or after `EXPIRES_AT`.
    error DropExpired();

    /// @notice The index has already been claimed.
    error AlreadyClaimed();

    /// @notice The proof is empty, or the leaf and proof do not prove against `MERKLE_ROOT`.
    error InvalidProof();

    /// @notice The caller is not `OWNER`.
    error NotOwner();

    /// @notice `sweepAfterExpiry` was called before `EXPIRES_AT`.
    error NotYetExpired();

    /// @notice The sweep recipient is the zero address.
    error ZeroAddress();

    /// @notice The sweep recipient is this contract, so no ETH would leave it.
    error SweepToSelf();

    /// @notice The sweep recipient refused the ETH.
    error SweepFailed();

    /*//////////////////////////////////////////////////////////////
                                  VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice The drop's symbol. This is a label, not a token: there are no balances and no transfers.
    function symbol() external pure returns (string memory) {
        return "TLMD14";
    }

    /// @notice Always zero: the drop mints no token.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    /// @notice The account allowed to sweep after expiry (`OWNER`).
    function owner() external pure returns (address) {
        return OWNER;
    }

    /// @notice Whether `claim` is open right now: `UNLOCK_AT <= block.timestamp < EXPIRES_AT`.
    function isWindowOpen() public view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    /// @notice Whether `index` has been claimed.
    function isClaimed(uint256 index) public view returns (bool) {
        return _claimedBitmap[index >> 8] & (uint256(1) << (index & 0xff)) != 0;
    }

    /// @notice The record kept for `index`: all zero until it is claimed.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _claimRecords[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Whether `leaf` and `proof` prove against `MERKLE_ROOT`, by OpenZeppelin's `MerkleProof.verify`
    /// (sorted-pair keccak256). Independent of time and of what has been claimed.
    /// @dev This is the bare Merkle check, so it is true for `(MERKLE_ROOT, [])`: with an empty proof the leaf
    /// is compared with the root itself. `claim` is stricter and refuses every empty proof.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /*//////////////////////////////////////////////////////////////
                                  CLAIM
    //////////////////////////////////////////////////////////////*/

    /// @notice Claim `index` by presenting a leaf that proves against `MERKLE_ROOT`.
    /// @dev Checks run in this order: `NotYetUnlocked`, `DropExpired`, `AlreadyClaimed`, `InvalidProof`. The
    /// claimant recorded is `msg.sender`. Nothing is transferred and no other contract is called.
    ///
    /// An empty proof is always `InvalidProof`. `MerkleProof.verify` with no siblings only compares the leaf
    /// with the root, and `MERKLE_ROOT` is public, so without this rule anyone could claim any index with
    /// `claim(index, MERKLE_ROOT, [])` and no knowledge of the tree. A claim therefore needs at least one
    /// sibling hash, which means the tree behind `MERKLE_ROOT` must have two leaves or more.
    /// @param index The claim slot to mark; each index can be claimed once.
    /// @param leaf The leaf hash, as it appears in the tree.
    /// @param proof The sibling hashes from the leaf up to the root; at least one.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();

        uint256 wordIndex = index >> 8;
        uint256 mask = uint256(1) << (index & 0xff);
        uint256 word = _claimedBitmap[wordIndex];
        if (word & mask != 0) revert AlreadyClaimed();

        if (proof.length == 0 || !MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        // Casting to uint64 cannot truncate: inside the window block.timestamp < EXPIRES_AT < 2**64.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 claimedAt = uint64(block.timestamp);
        _claimedBitmap[wordIndex] = word | mask;
        _claimRecords[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});

        // No call leaves this contract anywhere in claim (MerkleProof is an inlined internal library).
        // forge-lint: disable-next-line(reentrancy-events)
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /*//////////////////////////////////////////////////////////////
                               NATIVE ETH
    //////////////////////////////////////////////////////////////*/

    /// @notice Accepts optional native ETH. Claims never pay it out; it stays here until the owner sweeps it
    /// after expiry.
    receive() external payable {
        emit EthReceived(msg.sender, msg.value);
    }

    /// @notice Send the contract's whole native ETH balance to `to`. Only `OWNER`, only once
    /// `block.timestamp >= EXPIRES_AT`.
    /// @dev Claim records are untouched. A recipient that refuses the ETH reverts the sweep and the balance
    /// stays, so the owner can sweep again to another address. The contract itself is refused as recipient:
    /// its own `receive()` would take the ETH back and the sweep would be logged without any ETH leaving.
    /// @param to The recipient of the balance.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotYetExpired();
        if (to == address(0)) revert ZeroAddress();
        if (to == address(this)) revert SweepToSelf();

        uint256 amount = address(this).balance;
        emit SweptAfterExpiry(to, amount);

        // The last step, under nonReentrant: no state of this contract is read or written after the call,
        // and the only write that follows is the guard releasing itself.
        // forge-lint: disable-next-line(reentrancy-eth)
        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert SweepFailed();
    }
}
