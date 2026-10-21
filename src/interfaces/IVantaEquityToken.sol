// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   IVantaEquityToken.sol                                       //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    What other Vanta contracts need from a ticker token: roles, the share   //
//    multiplier, redemption burn and dividend settlement/claims.             //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

interface IVantaEquityToken is IERC20, IAccessControl {
    function MINTER_ROLE() external view returns (bytes32);

    /// @notice Shares represented by one token, 18-decimal fixed point (1e18 = 1 share per token).
    function sharesPerToken() external view returns (uint256);

    /// @notice Shares (18 decimals) represented by `tokens`, rounded down.
    function toShares(uint256 tokens) external view returns (uint256);

    /// @notice Shares (18 decimals) represented by the whole supply, rounded up.
    function totalShares() external view returns (uint256);

    /// @notice True if `tokens` converts to a whole number of shares.
    function isWholeShares(uint256 tokens) external view returns (bool);

    /// @notice The only address allowed to burn for redemptions.
    function redemptionManager() external view returns (address);

    /// @notice Burns `amount` of the caller's tokens. Callable only by the redemption manager.
    function burnFromRedemption(uint256 amount) external;

    /// @notice Checkpoints `account`'s dividend accrual.
    function settle(address account) external;

    /// @notice Claims the caller's funded dividends in xNGN.
    function claim() external returns (uint256 amount);
}
