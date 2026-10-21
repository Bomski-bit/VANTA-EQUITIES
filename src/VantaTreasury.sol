// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaTreasury.sol                                           //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    Receives xNGN dividends routed from protocol-held Vanta balances        //
//    (redemption escrow for Vanta; vaults and pools for Nexus and Strata,    //
//    which deploy their own instance). Anyone can trigger a collection,      //
//    since funds can only land here; only the owner can move them out.      //
//    Owned through Ownable2Step so ownership can't be sent to a typo.        //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IVantaEquityToken} from "./interfaces/IVantaEquityToken.sol";

/// @title VantaTreasury
/// @notice Collects dividends routed to it by Vanta tokens and holds them for the owner.
contract VantaTreasury is Ownable2Step {
    using SafeERC20 for IERC20;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaTreasury__ZeroAddress();
    error VantaTreasury__ZeroAmount();

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 EVENTS
    //////////////////////////////////////////////////////////////////////////////////////////

    event DividendsCollected(address indexed token, uint256 amount);
    event Withdrawn(address indexed asset, address indexed to, uint256 amount);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    constructor(address initialOwner) Ownable(initialOwner) {}

    // ---------------------------------- external ---------------------------------------- //

    /// @notice Settles each routed holder on `token`, then claims everything owed to this treasury.
    /// @dev Pass the protocol addresses whose dividends route here (e.g. the redemption manager).
    ///      Settling first picks up accrual from holders that haven't moved tokens recently.
    /// @return amount xNGN collected.
    function collect(address token, address[] calldata routedHolders) external returns (uint256 amount) {
        IVantaEquityToken vantaToken = IVantaEquityToken(token);
        for (uint256 i; i < routedHolders.length; ++i) {
            vantaToken.settle(routedHolders[i]);
        }

        amount = vantaToken.claim();
        emit DividendsCollected(token, amount);
    }

    /// @notice Moves `amount` of `asset` out of the treasury.
    function withdraw(address asset, address to, uint256 amount) external onlyOwner {
        if (asset == address(0) || to == address(0)) revert VantaTreasury__ZeroAddress();
        if (amount == 0) revert VantaTreasury__ZeroAmount();

        IERC20(asset).safeTransfer(to, amount);
        emit Withdrawn(asset, to, amount);
    }
}
