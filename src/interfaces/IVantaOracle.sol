// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   IVantaOracle.sol                                            //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    Per-token NGN price per share with market-calendar-aware freshness,     //
//    read by the collateral adapter.                                         //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

interface IVantaOracle {
    /// @notice Latest NGN price per share (18 decimals) for `token`.
    /// @return price NGN per share, 18 decimals.
    /// @return updatedAt When the price was posted.
    /// @return roundId Round the price belongs to.
    /// @return isFresh True if the price covers the most recent closed NGX session.
    function getPrice(address token)
        external
        view
        returns (uint256 price, uint256 updatedAt, uint80 roundId, bool isFresh);
}
