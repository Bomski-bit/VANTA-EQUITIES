// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaCollateralAdapter.sol                                  //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    Chainlink-style NGN price feed for ONE Vanta token, so Nexus can use    //
//    it as collateral through the AggregatorV3Interface it already reads.    //
//    Converts the oracle's price per share into price per token using the    //
//    token's live sharesPerToken, so the value stays continuous across       //
//    splits. Staleness is reported honestly (updatedAt + isFresh()), and     //
//    the consumer decides what to do with a stale price.                     //
//    Immutable: deploy one adapter per ticker.                               //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IVantaOracle} from "./interfaces/IVantaOracle.sol";
import {IVantaEquityToken} from "./interfaces/IVantaEquityToken.sol";

/// @title VantaCollateralAdapter
/// @notice Per-token NGN price feed in AggregatorV3 shape.
contract VantaCollateralAdapter is AggregatorV3Interface {
    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaCollateralAdapter__ZeroAddress();
    error VantaCollateralAdapter__InvalidDecimals(uint8 feedDecimals);
    error VantaCollateralAdapter__NoPrice();
    error VantaCollateralAdapter__HistoricalRoundUnavailable(uint80 roundId);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    uint256 private constant SOURCE_DECIMALS = 18;
    uint256 private constant SHARE_PRECISION = 1e18;
    uint256 private constant ADAPTER_VERSION = 1;

    IVantaOracle public immutable ORACLE;
    IVantaEquityToken public immutable TOKEN;
    uint8 private immutable FEED_DECIMALS;

    string private feedDescription;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @param newOracle VantaOracle proxy.
    /// @param newToken The Vanta token this feed prices.
    /// @param newFeedDecimals Decimals the consumer expects (≤ 18; Chainlink fiat feeds use 8).
    /// @param newDescription e.g. "VANTA-DANGCEM / NGN".
    constructor(address newOracle, address newToken, uint8 newFeedDecimals, string memory newDescription) {
        if (newOracle == address(0) || newToken == address(0)) revert VantaCollateralAdapter__ZeroAddress();
        if (newFeedDecimals > SOURCE_DECIMALS) revert VantaCollateralAdapter__InvalidDecimals(newFeedDecimals);

        ORACLE = IVantaOracle(newOracle);
        TOKEN = IVantaEquityToken(newToken);
        FEED_DECIMALS = newFeedDecimals;
        feedDescription = newDescription;
    }

    // ------------------------------- view & pure ---------------------------------------- //

    /// @notice Latest NGN value of ONE token, in `decimals()` precision.
    /// @dev answer = pricePerShare × sharesPerToken. `startedAt` and `updatedAt` are the oracle's
    ///      posting time; check `isFresh()` for the market-calendar view of staleness.
    function latestRoundData()
        public
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        uint256 pricePerShare;
        (pricePerShare, updatedAt, roundId,) = ORACLE.getPrice(address(TOKEN));
        if (pricePerShare == 0) revert VantaCollateralAdapter__NoPrice();

        uint256 pricePerToken = pricePerShare * TOKEN.sharesPerToken() / SHARE_PRECISION;
        answer = SafeCast.toInt256(pricePerToken / 10 ** (SOURCE_DECIMALS - FEED_DECIMALS));
        startedAt = updatedAt;
        answeredInRound = roundId;
    }

    /// @notice Only the latest round is served.
    /// @dev Historical per-share prices can't be converted reliably: the share multiplier may have
    ///      changed since (a split), so older rounds revert rather than return a wrong value.
    function getRoundData(uint80 roundId)
        external
        view
        returns (uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        uint80 latestRoundId;
        (latestRoundId, answer, startedAt, updatedAt, answeredInRound) = latestRoundData();
        if (roundId != latestRoundId) revert VantaCollateralAdapter__HistoricalRoundUnavailable(roundId);
        return (latestRoundId, answer, startedAt, updatedAt, answeredInRound);
    }

    /// @notice True if the underlying price covers the latest closed NGX session.
    function isFresh() external view returns (bool fresh) {
        (,,, fresh) = ORACLE.getPrice(address(TOKEN));
    }

    function decimals() external view returns (uint8) {
        return FEED_DECIMALS;
    }

    function description() external view returns (string memory) {
        return feedDescription;
    }

    function version() external pure returns (uint256) {
        return ADAPTER_VERSION;
    }
}
