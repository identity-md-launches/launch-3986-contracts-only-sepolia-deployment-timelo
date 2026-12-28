// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH14} from "../src/TimeLockMerkleDropH14.sol";
import {Deploy} from "../script/Deploy.s.sol";

/// @dev Deploys from init code alone with CREATE2, as a factory does.
contract FactoryProbe {
    function deploy(bytes memory code, bytes32 salt) external returns (address created) {
        assembly ("memory-safe") {
            created := create2(0, add(code, 32), mload(code), salt)
        }
        require(created != address(0) && created.code.length > 0, "constructor failed");
    }
}

/// @notice Rehearses what the launch does with the built bytecode: a factory deploys it with no constructor
/// arguments and no ETH, on Sepolia, and neither the factory nor the wallet that sent the transaction ends up
/// with any power over it.
contract LaunchRehearsalTest is Test {
    uint256 internal constant SEPOLIA_CHAIN_ID = 11155111;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    FactoryProbe internal factory;

    function setUp() public {
        vm.chainId(SEPOLIA_CHAIN_ID);
        factory = new FactoryProbe();
    }

    function _launch(bytes32 salt) internal returns (TimeLockMerkleDropH14) {
        return TimeLockMerkleDropH14(payable(factory.deploy(type(TimeLockMerkleDropH14).creationCode, salt)));
    }

    function test_DeploysFromCreationCodeWithNoArguments() public {
        bytes memory initCode = type(TimeLockMerkleDropH14).creationCode;
        bytes32 salt = keccak256("hour-14");
        address predicted = vm.computeCreate2Address(salt, keccak256(initCode), address(factory));

        TimeLockMerkleDropH14 drop = _launch(salt);

        assertEq(address(drop), predicted);
        assertEq(drop.symbol(), "TLMD14");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.DROP_HOUR(), 14);
        assertEq(address(drop).balance, 0);
    }

    function test_DeploysAtAnyTimestamp(uint256 timestamp, bytes32 salt) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH14 drop = _launch(salt);
        assertEq(drop.owner(), OWNER);
    }

    function test_OwnerIsTheLaunchOwner_NotTheFactoryNorTheSender() public {
        address launchWallet = makeAddr("launch wallet");
        vm.prank(launchWallet, launchWallet);
        TimeLockMerkleDropH14 drop = _launch(bytes32(uint256(1)));

        assertEq(drop.owner(), OWNER);
        assertTrue(drop.owner() != address(factory));
        assertTrue(drop.owner() != launchWallet);
        assertTrue(drop.owner() != address(this));

        vm.warp(drop.EXPIRES_AT());
        vm.prank(address(factory));
        vm.expectRevert(TimeLockMerkleDropH14.NotOwner.selector);
        drop.sweepAfterExpiry(payable(address(factory)));

        vm.prank(launchWallet, launchWallet);
        vm.expectRevert(TimeLockMerkleDropH14.NotOwner.selector);
        drop.sweepAfterExpiry(payable(launchWallet));
    }

    function test_ConstructorIsNotPayable() public {
        bytes memory initCode = type(TimeLockMerkleDropH14).creationCode;
        address created;
        assembly ("memory-safe") {
            created := create(1, add(initCode, 32), mload(initCode))
        }
        assertEq(created, address(0));
    }

    /// @dev The same walk the launch's protected check makes: only bytes execution can reach are opcodes.
    function test_RuntimeIsBoundedAndHasNoDelegatecallCallcodeOrSelfdestruct() public {
        bytes memory code = address(_launch(bytes32(0))).code;
        assertGt(code.length, 0);
        assertLe(code.length, 24_576);
        bool reachable = true;
        for (uint256 j; j < code.length; ++j) {
            uint8 op = uint8(code[j]);
            if (op == 0x5b) reachable = true;
            if (op >= 0x60 && op <= 0x7f) {
                j += op - 0x5f;
                continue;
            }
            if (reachable) assertTrue(op != 0xf4 && op != 0xf2 && op != 0xff, "forbidden opcode");
            if (op == 0x00 || op == 0x56 || op == 0xf3 || op == 0xfd || op == 0xfe || op == 0xff) reachable = false;
        }
    }

    function test_DeployScriptFunction() public {
        TimeLockMerkleDropH14 drop = new Deploy().deploy();
        assertEq(drop.owner(), OWNER);
        assertEq(drop.MERKLE_ROOT(), 0xc33d7716fe8907bcd451116fbddf5f1b3ace1e1a9eae2b2ef54a9d4940eba865);
        assertEq(address(drop).code, address(_launch(bytes32(uint256(2)))).code);
    }
}
