// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {VantaAttestationRegistry} from "../../src/VantaAttestationRegistry.sol";

/// @dev Used only to prove a UUPS upgrade keeps state and adds behaviour.
contract VantaAttestationRegistryV2Mock is VantaAttestationRegistry {
    function version() external pure returns (uint256) {
        return 2;
    }
}
