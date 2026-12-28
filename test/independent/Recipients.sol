// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TimeLockMerkleDropH14} from "../../src/TimeLockMerkleDropH14.sol";

/// @dev Takes ETH and does some work for it, as a contract wallet or a treasury does.
contract Bookkeeper {
    uint256 public total;
    uint256 public payments;

    event Booked(address indexed from, uint256 amount);

    receive() external payable {
        total += msg.value;
        ++payments;
        emit Booked(msg.sender, msg.value);
    }
}

contract Refuser {
    receive() external payable {
        revert("refused");
    }
}

/// @dev Sends half of what it receives straight back to the sender.
contract Bouncer {
    receive() external payable {
        (bool ok,) = msg.sender.call{value: msg.value / 2}("");
        require(ok, "bounce refused");
    }
}

/// @dev Makes one call back into the drop while it is being paid, and keeps the ETH.
contract CallsBack {
    TimeLockMerkleDropH14 private immutable drop;
    bytes private payload;

    bool public called;
    bool public succeeded;
    bytes public returned;

    constructor(TimeLockMerkleDropH14 drop_, bytes memory payload_) {
        drop = drop_;
        payload = payload_;
    }

    receive() external payable {
        called = true;
        (succeeded, returned) = address(drop).call(payload);
    }
}
