// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script} from "forge-std/Script.sol";
import {TimeLockMerkleDropH14} from "../src/TimeLockMerkleDropH14.sol";

/// @notice Local rehearsal of the deployment. The launch itself is made by the IMD factory from the built
/// bytecode; this script reads no environment, takes no configuration and does not depend on its caller,
/// because the contract has no constructor arguments and its owner is a constant.
contract Deploy is Script {
    function run() external returns (TimeLockMerkleDropH14 drop) {
        vm.startBroadcast();
        drop = deploy();
        vm.stopBroadcast();
    }

    /// @notice Deploys the drop. Tests call this directly.
    function deploy() public returns (TimeLockMerkleDropH14) {
        return new TimeLockMerkleDropH14();
    }
}
