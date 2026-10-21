// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   IVantaCompliance.sol                                        //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    KYC and transfer policy checks the token and redemption manager call.   //
//    EDGES_ONLY: KYC at mint and redeem only. FULL_ALLOWLIST: KYC on every   //
//    transfer as well.                                                       //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

interface IVantaCompliance {
    function canMint(address to) external view returns (bool);

    function canRedeem(address from) external view returns (bool);

    function canTransfer(address from, address to) external view returns (bool);
}
