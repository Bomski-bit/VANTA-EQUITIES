// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Stand-in for Nexus xNGN (18 decimals) with an open mint, for tests only.
contract MockXNGN is ERC20 {
    constructor() ERC20("Mock xNGN", "xNGN") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
