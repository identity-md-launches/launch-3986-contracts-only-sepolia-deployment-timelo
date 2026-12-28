# TimeLockMerkleDropH14 (TLMD14)

Hour 14 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
**"Hour 14 — Circle of Fifths: Stride 7 Visits Every Pitch Class Once"**.

One standalone Solidity 0.8.24 contract, `src/TimeLockMerkleDropH14.sol`, for a contracts-only launch on
Sepolia (chain id 11155111). It is a **non-token, time-locked Merkle claim vault**:

- it mints nothing (`totalSupply()` is always 0), charges no fee and has no protocol token;
- it cannot be paused and cannot be upgraded (no proxy, no `delegatecall`, no `selfdestruct`);
- a claim pays nothing out. It records, once per index and only inside a 24 hour window, which address
  presented a leaf that proves against the fixed Merkle root, and emits `DropClaimed`;
- its only privileged action is `sweepAfterExpiry`, by which the owner collects whatever native ETH the
  contract happens to hold, and only after the window has closed.

## Deployment parameters

The constructor takes **no arguments**, is not payable, calls no other contract and never reads
`block.timestamp`, so it deploys at any time, before, during or after the window. Everything is a
compile-time constant:

| Constant      | Value                                                                | Meaning                                              |
|---------------|----------------------------------------------------------------------|------------------------------------------------------|
| `DROP_HOUR`   | `14`                                                                 | Which of the 24 hourly drops this is                 |
| `UNLOCK_AT`   | `1798700400`                                                         | 2026-12-31T07:00:00Z, first second a claim succeeds  |
| `EXPIRES_AT`  | `1798786800`                                                         | 2027-01-01T07:00:00Z, first second a claim fails     |
| `MERKLE_ROOT` | `0xc33d7716fe8907bcd451116fbddf5f1b3ace1e1a9eae2b2ef54a9d4940eba865` | Root the claims are proven against                   |
| `OWNER`       | `0x293a101C65A367263141E0F354f1c6fCD190CEf3`                         | The launch owner; the only caller of the sweep       |

`EXPIRES_AT - UNLOCK_AT` is exactly 86400 seconds. Both timestamps were checked against the ISO dates in the
brief.

For the launch manifest: one contract, Solidity name `TimeLockMerkleDropH14` (21 characters), empty
`constructorArgs`. No library is linked: the OpenZeppelin functions used are internal and are inlined.
Runtime size is about 2.5 kB.

## Interface

Views

| Function                                    | Returns                                                                 |
|---------------------------------------------|-------------------------------------------------------------------------|
| `symbol()`                                  | `"TLMD14"`                                                              |
| `totalSupply()`                             | `0`                                                                     |
| `owner()` / `OWNER()`                       | the launch owner                                                        |
| `isWindowOpen()`                            | `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT`          |
| `isClaimed(uint256 index)`                  | whether the index has been claimed (packed bitmap, 256 indices a slot)  |
| `claimRecord(uint256 index)`                | `(address claimant, bytes32 leaf, uint64 claimedAt)`, zero if unclaimed |
| `verifyLeaf(bytes32 leaf, bytes32[] proof)` | OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`             |

`claim(uint256 index, bytes32 leaf, bytes32[] calldata proof)` — checks in this order:

1. `NotYetUnlocked()` if `block.timestamp < UNLOCK_AT`
2. `DropExpired()` if `block.timestamp >= EXPIRES_AT`
3. `AlreadyClaimed()` if the index is already claimed
4. `InvalidProof()` if `proof` is empty, or if `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false

then sets the index's bit, stores `msg.sender`, the leaf and `uint64(block.timestamp)`, and emits
`DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
It is not payable, transfers nothing and calls no other contract.

`sweepAfterExpiry(address payable to)` — `nonReentrant`; reverts `NotOwner()` unless the caller is `OWNER`,
`NotYetExpired()` while `block.timestamp < EXPIRES_AT`, `ZeroAddress()` for a zero recipient,
`SweepToSelf()` if the recipient is the drop itself (its own `receive()` would take the ETH back, and the
sweep would be logged with nothing having left) and `SweepFailed()` if the recipient refuses the ETH (the balance then stays and the owner can sweep again to
another address). It sends the whole balance and emits `SweptAfterExpiry(address indexed to, uint256 amount)`.
It can be called any number of times after expiry and succeeds with an empty balance.

`receive()` accepts plain ETH transfers at any time and emits `EthReceived(address indexed from, uint256 amount)`.
There is no fallback: any other selector reverts.

### Behaviour at the boundaries

| `block.timestamp`           | `isWindowOpen` | valid `claim`      | owner `sweepAfterExpiry` |
|-----------------------------|----------------|--------------------|--------------------------|
| `UNLOCK_AT - 1` and earlier | false          | `NotYetUnlocked`   | `NotYetExpired`          |
| `UNLOCK_AT`                 | true           | succeeds           | `NotYetExpired`          |
| `EXPIRES_AT - 1`            | true           | succeeds           | `NotYetExpired`          |
| `EXPIRES_AT` and later      | false          | `DropExpired`      | succeeds                 |

## Assumptions

These are the conditions the contract is correct under. They follow from the interface the brief fixes. The
contract implements that interface and adds one check the brief does not spell out: `claim` refuses an empty
proof (see below).

### What a claim does and does not prove

`claim` is given a **leaf hash**, not the data the leaf was built from, and the brief does not say how the
leaves of this tree are encoded. So the contract proves one thing: *the caller presented a 32-byte value and
at least one sibling hash that together hash up to `MERKLE_ROOT`*.

**The public root alone claims nothing.** `MerkleProof.verify` with an empty proof only compares the leaf with
the root, and `MERKLE_ROOT` is a public constant, so the bare check passes for `(MERKLE_ROOT, [])` for anyone.
`claim` therefore reverts `InvalidProof()` for every empty proof (`test_Claim_RootWithEmptyProofReverts`,
`testFuzz_Claim_EmptyProofNeverClaims`). Two things follow:

- **The tree behind `MERKLE_ROOT` must have at least two leaves.** A tree of one leaf, whose leaf is its root,
  has no sibling to present and cannot be claimed at all (`test_Claim_SingleLeafTreeCannotBeClaimed`). The
  requester should confirm this of the production tree before launch; it cannot be checked from here.
- **`verifyLeaf` is the bare Merkle check**, exactly as the brief defines it, and still returns true for
  `(MERKLE_ROOT, [])`. A front end that uses it to pre-check a claim must also require a non-empty proof.

What the contract still cannot check, because it would need the leaf encoding:

- **that the leaf belongs to that index.** The same leaf and proof are accepted for any unclaimed index
  (`test_Documented_LeafIsNotBoundToIndexOrCaller`). Uniqueness is per index, not per leaf.
- **that the leaf belongs to the caller.** The claimant recorded is whoever sent the transaction. A proof
  becomes public the moment its transaction is broadcast, and someone who sees it can submit it first, for the
  same index or for others (`test_Documented_PendingClaimCanBeCopied`).
- **that the value is a leaf rather than an inner node.** Leaves and nodes are not told apart, so any node of
  the tree below the root is accepted with the rest of its path; every element of a broadcast proof is such a
  node (`test_Documented_InnerNodeIsAcceptedAsLeaf`).

So before any honest claim is broadcast, only someone holding a leaf (or node) and its path can claim. After
one has been broadcast, anyone can reuse what it revealed.

Consequences the operator should plan for:

- A `DropClaimed` event or a `claimRecord` is evidence of eligibility only together with an off-chain check.
  Whatever consumes them (the cee.wtf site, a later reward, a leaderboard) must recompute the expected leaf
  for the `(index, claimant)` pair from the published tree and honour the record only if it equals the `leaf`
  recorded. Records whose leaf is an inner node or another index's leaf should be ignored.
- An index can be taken by someone it was not meant for; the intended claimant then gets `AlreadyClaimed` and
  the record cannot be corrected, because there is no admin function that can. Nothing of value is lost on
  chain, since a claim moves no funds, but the on-chain record for that index is spent.
- Because no funds or tokens move on a claim, none of this puts any ETH in the contract at risk.

#### Open item for the requester: the leaf encoding

Closing the three points above on chain means `claim` computing the expected leaf itself and refusing any
other, for example `keccak256(bytes.concat(keccak256(abi.encode(index, msg.sender))))` (hashed twice to rule
out inner nodes), with the same signature, errors and event. That is only possible with the **exact encoding
of the leaves of the tree behind `MERKLE_ROOT`**, which is in neither the brief nor this repository. It was
not guessed: an encoding that differs from the real tree would make every genuine claim revert
`InvalidProof()` for the whole window, with no way to repair a deployed contract. Whether the leaves commit to
an index, to a wallet, to both or to neither (a bearer secret, where presenting the leaf is the entitlement)
is the requester's design. Until the requester supplies the encoding, the behaviour above is the behaviour of
the interface as requested, and the off-chain check is what makes a record meaningful.

### Other assumptions

- **The Merkle tree is the requester's.** This repository has the root only. Its leaves and proofs are built
  and distributed off chain, with OpenZeppelin's sorted-pair keccak256 hashing (what `MerkleProof.verify`
  checks). A tree built with unsorted pairs or another hash will not verify.
- **Time is the chain's.** The window is measured by `block.timestamp`. A claim sent in the last seconds can
  land in a block at or after `EXPIRES_AT` and revert; claimants should not leave it to the final blocks.
- **The window cannot be moved.** There is no way to extend, shorten, reopen or pause it, and no way to change
  the root. A mistake in any constant means deploying a new contract.
- **`symbol()` and `totalSupply()` are labels.** There are no balances, transfers, approvals or decimals, and
  the contract is not an ERC-20.

## Administrative powers and trust

| Who     | Can                                                                              | Cannot                                                                                         |
|---------|----------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------|
| `OWNER` | after `EXPIRES_AT`, send the contract's whole ETH balance to an address it picks | sweep earlier; claim on anyone's behalf; edit or delete a claim; change the root, the window or the owner; pause; upgrade |
| Anyone  | claim inside the window with a valid, non-empty proof; send ETH; read everything | anything else                                                                                  |
| The factory and the wallet that sends the launch transaction | nothing                                     | they have no role: the owner is a constant, not `msg.sender` or `tx.origin`                    |

The owner is the launch's owner address, written into the bytecode because the brief asks for a constructor
with no arguments. There is no ownership transfer and no renouncing. If the owner's key is lost, any ETH in
the contract stays there for good; claims are unaffected either way.

## Native ETH

The drop needs no ETH and none is sent at deployment. ETH that reaches the contract (through `receive()`, or
forced in by a `selfdestruct` elsewhere or as a block reward recipient) is never paid to claimants. It waits
until the owner sweeps it at or after `EXPIRES_AT`. Anyone sending ETH should understand it becomes the
owner's to collect after expiry and cannot be withdrawn by the sender.

## Operational responsibilities

Before `UNLOCK_AT` (the requester)

- Keep the tree behind `MERKLE_ROOT` and confirm that the root and the two timestamps above are the intended
  ones; they cannot be changed after deployment.
- Confirm that the tree has at least two leaves: `claim` refuses an empty proof, so a one-leaf tree cannot be
  claimed.
- Decide the open item above (the leaf encoding) before launch if the chain itself should enforce "this
  index, this wallet"; it cannot be added to a deployed contract.
- Publish, or hand to each participant, their `index`, `leaf` and `proof`, and state the leaf encoding so
  that records can be checked as described above.

During the window

- Participants call `claim(index, leaf, proof)`; `verifyLeaf` (together with a non-empty proof) and
  `isWindowOpen` let a front end check first without spending gas.
- Claims are first come, first served per index and a pending claim can be copied; a participant who needs
  their own address on the record should send the claim early and may prefer a private transaction route.
- Whatever consumes `DropClaimed` applies the off-chain leaf check.

After `EXPIRES_AT` (the owner)

- If the contract holds ETH, call `sweepAfterExpiry(to)` from the owner address with a recipient that can
  receive ETH (not the zero address and not the drop itself). Nothing else ever needs to be done; claim records stay readable for good.

### After launch

There is nothing to configure. The contract has no setter and no initialiser; it is complete as deployed.

## Launch notes

- The launch is made by the IMD factory from the built bytecode. Nothing in this repository deploys,
  broadcasts, signs or holds a key, and there is no `launch.json` here: that file is the manifest step's.
- `script/Deploy.s.sol` is a local rehearsal only. It reads no environment variable and does not depend on
  who runs it.
- Explorer verification of the deployed contract is the deployer's step and is open until the launch is made.
  The build is reproducible from this tree: solc 0.8.24, optimizer on with 200 runs, EVM version `cancun`,
  `bytecode_hash = "none"`.

## Build and test

```sh
forge build
forge test
forge fmt --check
```

The compiler is pinned in `foundry.toml` (`solc = "0.8.24"`, as the brief asks). No `ffi`, no file-system
permissions, no environment variables, no network: the tests pass in any order and in parallel.

### What the tests cover

| File                                         | What it shows                                                                                   |
|----------------------------------------------|-------------------------------------------------------------------------------------------------|
| `test/TimeLockMerkleDropH14.t.sol`           | Unit and `vm.warp` tests: constants; revert at `UNLOCK_AT - 1`; valid claim at `UNLOCK_AT` and at `EXPIRES_AT - 1`; duplicate claim reverts; revert at `EXPIRES_AT`; invalid proofs; the public root with an empty proof never claims; order of the errors; the packed bitmap, read straight from storage; ETH in; sweep gating by caller, time and recipient; re-entry into the sweep |
| `test/TimeLockMerkleDropH14.fuzz.t.sol`      | Fuzz tests of the same rules over arbitrary timestamps, indices, callers, leaves, proofs, tree sizes and amounts; an empty proof never claims; `claim` agrees with `verifyLeaf` for every node of the tree except the root |
| `test/TimeLockMerkleDropH14.invariant.t.sol` | Invariants under random sequences of claims, deposits, sweeps and time: ETH leaves only by the owner's sweep after expiry; claims happen only inside the window, once per index, and never change; the root alone and a sweep to the drop itself are refused throughout |
| `test/LaunchRehearsal.t.sol`                 | CREATE2 deployment from the creation code alone on chain id 11155111 at any timestamp; the owner is neither the factory nor the sender; runtime size and no `DELEGATECALL`, `CALLCODE` or `SELFDESTRUCT`; the deploy script |

How valid claims are tested: the leaves behind the production root are not in this repository, so a
multi-leaf proof against it cannot be built here. The fixture (`test/utils/DropFixture.sol`) deploys the real
contract with its real constructor and then replaces, in the deployed runtime code, the 32 bytes of
`MERKLE_ROOT` with the root of a 12-leaf test tree. Every other byte is the production contract's. The
unmodified contract is tested alongside it for the constants, the time gates, the rejection of unknown leaves
and the refusal of the production root presented with an empty proof.

Not tested, because it cannot be from here: that the production root is the root of the tree the requester
intends, and that real participants' proofs verify against it. `verifyLeaf` on the deployed contract answers
that for any leaf and proof at no cost.

## Choices the brief left open

| Choice                              | Value                                    | Why                                                                             |
|-------------------------------------|------------------------------------------|---------------------------------------------------------------------------------|
| How the owner is set                | constant `OWNER`, no transfer            | zero constructor arguments, and "no global admin beyond" the sweep               |
| Accepting ETH                       | `receive()` with an `EthReceived` event  | the brief speaks of an "optional native ETH balance" to sweep                   |
| Sweep with an empty balance         | succeeds, emits amount 0                 | harmless, and simpler for the owner than a revert                               |
| Sweep to the zero address           | reverts `ZeroAddress()`                  | it would burn the balance                                                       |
| Sweep to the drop itself            | reverts `SweepToSelf()`                  | no ETH would leave, yet `SweptAfterExpiry` would be logged                      |
| Claim with an empty proof           | reverts `InvalidProof()`                 | otherwise the public root is its own proof and anyone claims any index          |
| Extra errors and events             | `NotOwner`, `NotYetExpired`, `ZeroAddress`, `SweepToSelf`, `SweepFailed`; `EthReceived`, `SweptAfterExpiry` | the brief names the claim's errors and event only |
| Types of `UNLOCK_AT` / `EXPIRES_AT` | `uint256`                                | compared with `block.timestamp` without a cast                                  |
| Optimizer and EVM version           | 200 runs, `cancun`                       | defaults suited to Sepolia; the contract is far below the size limit            |

## Dependencies

Vendored as ordinary files under `lib/` (no submodules), each with its licence:

| Library                 | Version | Upstream commit                            | Used for                                   |
|-------------------------|---------|--------------------------------------------|--------------------------------------------|
| OpenZeppelin Contracts  | v5.1.0  | `69c8def5f222ff96f2b5beff05dfba996368aa79` | `MerkleProof`, `ReentrancyGuard` (contract) |
| forge-std               | v1.9.7  | `77041d2ce690e692d6e03cc812b57d1ddaa4d505` | tests and the rehearsal script only        |

Only `contracts/` (OpenZeppelin) and `src/` (forge-std) are kept, with the licence, README and `package.json`
of each.

## Security notes

- Checked here: `forge build`, `forge test` (unit, fuzz, invariant) and `forge fmt --check`, with the
  verifier's fuzz seed as well as the default. `forge lint` reports nothing on `src/` beyond three findings
  silenced in place with the reason beside each, and the `block-timestamp` lint, which is switched off in
  `foundry.toml` because comparing `block.timestamp` with the two constants is the requested behaviour.
- Not run here: Slither, Mythril or any other analyser. The source avoids the patterns the launch's Slither
  gate rejects (no `selfdestruct`, no `transferFrom`, no initialiser or upgrade path, no storage pointers, no
  assembly, no `abi.encodePacked`).
- Passing tests are not an audit. The contract holds other people's ETH only if someone chooses to send it
  some; an independent review before release is still the right step.
- Re-entrancy: `claim` makes no external call. `sweepAfterExpiry` is `nonReentrant`, emits before it sends,
  and touches no state after the transfer.
