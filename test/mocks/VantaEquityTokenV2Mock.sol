// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {VantaEquityToken} from "../../src/VantaEquityToken.sol";

/// @dev Used only to prove a beacon upgrade keeps state and changes behaviour for every proxy.
contract VantaEquityTokenV2Mock is VantaEquityToken {
    function version() external pure returns (uint256) {
        return 2;
    }
}
