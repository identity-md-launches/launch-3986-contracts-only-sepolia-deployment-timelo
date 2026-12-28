// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TimeLockMerkleDropH14} from "../../src/TimeLockMerkleDropH14.sol";
import {EdgeFixture} from "./EdgeFixture.sol";
import {Bookkeeper} from "./Recipients.sol";
import {WalletGas} from "./WalletGas.sol";

/// @notice `sweepAfterExpiry` catches a failed call. At the least gas that does not revert, it and every other
/// call a person sends must do exactly what they do with gas to spare.
contract DropWalletGasTest is EdgeFixture, WalletGas {
    address internal constant ANYONE = address(0xB0B0B0B0);

    function _sweepData(address to) private pure returns (bytes memory) {
        return abi.encodeCall(TimeLockMerkleDropH14.sweepAfterExpiry, (payable(to)));
    }

    function test_WalletGas_SweepToAFreshAccount() public {
        vm.deal(address(realDrop), 3 ether);
        vm.warp(EXPIRES_AT);
        assertSameAtWalletGas(OWNER, address(realDrop), _sweepData(address(0xFEE1600D)));
    }

    function test_WalletGas_SweepToAContractThatWorksForItsEth() public {
        vm.deal(address(realDrop), 3 ether);
        vm.warp(EXPIRES_AT);
        assertSameAtWalletGas(OWNER, address(realDrop), _sweepData(address(new Bookkeeper())));
    }

    function test_WalletGas_SweepOfNothing() public {
        vm.warp(EXPIRES_AT);
        assertSameAtWalletGas(OWNER, address(realDrop), _sweepData(address(0xFEE1600D)));
    }

    function test_WalletGas_ClaimInAnEmptyAndInAUsedWord() public {
        vm.warp(UNLOCK_AT);
        assertSameAtWalletGas(ANYONE, address(drop), _claimData(0));
        drop.claim(indices[1], _leaf(1), _proof(1));
        assertSameAtWalletGas(ANYONE, address(drop), _claimData(0));
    }

    function test_WalletGas_PlainTransfer() public {
        vm.deal(ANYONE, 1 ether);
        assertSameAtWalletGas(ANYONE, address(realDrop), 1 ether, "");
    }

    /// @dev Not only at the wallet's limit: at any gas the balance moves whole and is booked, or stays whole.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_AnyGas_SweepIsAllOrNothing(uint256 gasLimit) public {
        gasLimit = bound(gasLimit, 0, 200_000);
        Bookkeeper to = new Bookkeeper();
        vm.deal(address(realDrop), 3 ether);
        vm.warp(EXPIRES_AT);

        vm.prank(OWNER);
        (bool ok,) = address(realDrop).call{gas: gasLimit}(_sweepData(address(to)));

        assertEq(address(realDrop).balance, ok ? 0 : 3 ether);
        assertEq(address(to).balance, ok ? 3 ether : 0);
        assertEq(to.total(), ok ? 3 ether : 0);
        assertEq(to.payments(), ok ? 1 : 0);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_AnyGas_ClaimIsAllOrNothing(uint256 gasLimit) public {
        gasLimit = bound(gasLimit, 0, 200_000);
        vm.warp(UNLOCK_AT);
        bytes memory data = _claimData(6);

        vm.prank(ANYONE);
        (bool ok,) = address(drop).call{gas: gasLimit}(data);

        if (ok) _assertTaken(6, ANYONE, UNLOCK_AT);
        else _assertFree(indices[6]);
    }
}
