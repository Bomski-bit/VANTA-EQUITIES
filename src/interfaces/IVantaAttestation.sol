// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   IVantaAttestation.sol                                       //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    What VantaEquityToken needs from the attestation registry: the          //
//    latest custodian-attested share count for a token and whether it        //
//    is still fresh, plus the attestor role for key separation.              //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

interface IVantaAttestation is IAccessControl {
    /// @notice Role allowed to post custodian attestations.
    function ATTESTOR_ROLE() external view returns (bytes32);

    /// @notice Latest attestation for `token`.
    /// @return shares Whole shares the custodian attests to holding.
    /// @return asOf Timestamp of the custody statement the attestation is based on.
    /// @return isFresh True if `asOf` is within the maximum attestation age.
    function getLatest(address token) external view returns (uint256 shares, uint256 asOf, bool isFresh);
}
