// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   MarketCalendar.sol                                          //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    NGX trading-calendar maths in West Africa Time (UTC+1, no daylight      //
//    saving). Knows weekends in code and public holidays from a mapping      //
//    the caller maintains. Answers "when did the last session close?" so     //
//    a Friday closing price is still fresh on Sunday, and a price only       //
//    goes stale once a session has closed (plus a grace period) without     //
//    a new one being posted.                                                 //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

/// @title MarketCalendar
/// @notice Session and freshness helpers for the Nigerian Exchange.
library MarketCalendar {
    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error MarketCalendar__InvalidConfig();
    error MarketCalendar__CalendarMisconfigured();

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             TYPE DECLARATIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @notice Session times are seconds after midnight WAT.
    /// @param sessionOpen When trading opens (e.g. 10:00 → 36000).
    /// @param sessionClose When trading closes (e.g. 14:30 → 52200).
    /// @param postCloseGrace How long after close the keeper has to post that session's price.
    /// @param tolerance How long before close a price may be posted and still count for that session.
    struct Config {
        uint32 sessionOpen;
        uint32 sessionClose;
        uint32 postCloseGrace;
        uint32 tolerance;
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    uint256 internal constant DAY = 1 days;
    /// @dev WAT is UTC+1 all year round.
    uint256 internal constant WAT_OFFSET = 1 hours;
    /// @dev 1970-01-01 (day 0) was a Thursday; with Monday = 0, Thursday = 3.
    uint256 private constant EPOCH_WEEKDAY = 3;
    uint256 private constant SATURDAY = 5;
    /// @dev Longest run of non-trading days the walk-back will tolerate (covers long holiday breaks).
    uint256 internal constant MAX_LOOKBACK_DAYS = 10;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @notice Reverts unless open < close within one day and the windows are shorter than a day.
    function validate(Config memory config) internal pure {
        if (
            config.sessionOpen >= config.sessionClose || config.sessionClose >= DAY || config.postCloseGrace >= DAY
                || config.tolerance >= DAY
        ) revert MarketCalendar__InvalidConfig();
    }

    /// @notice Time of the most recent session close at or before `timestamp`.
    /// @dev Walks back over weekends and holidays. Reverts if no trading day is found within
    ///      MAX_LOOKBACK_DAYS, which means the holiday table is wrong.
    function lastSessionClose(uint256 timestamp, Config memory config, mapping(uint256 => bool) storage holidays)
        internal
        view
        returns (uint256)
    {
        uint256 today = dayIndex(timestamp);
        if (isTradingDay(today, holidays) && secondsIntoDay(timestamp) >= config.sessionClose) {
            return _closeTime(today, config);
        }

        for (uint256 i = 1; i <= MAX_LOOKBACK_DAYS && i <= today; ++i) {
            uint256 day = today - i;
            if (isTradingDay(day, holidays)) return _closeTime(day, config);
        }
        revert MarketCalendar__CalendarMisconfigured();
    }

    /// @notice True if a price posted at `updatedAt` covers the latest session that should have a price by `now`.
    /// @dev The required session is the last one that closed at least `postCloseGrace` ago. A price
    ///      counts for it if posted no earlier than `tolerance` before that close.
    function isFresh(
        uint256 updatedAt,
        uint256 currentTime,
        Config memory config,
        mapping(uint256 => bool) storage holidays
    ) internal view returns (bool) {
        if (updatedAt == 0) return false;
        uint256 requiredClose = lastSessionClose(currentTime - config.postCloseGrace, config, holidays);
        return updatedAt + config.tolerance >= requiredClose;
    }

    /// @notice True if NGX is in session at `timestamp`.
    function isMarketOpen(uint256 timestamp, Config memory config, mapping(uint256 => bool) storage holidays)
        internal
        view
        returns (bool)
    {
        uint256 secondsToday = secondsIntoDay(timestamp);
        return isTradingDay(dayIndex(timestamp), holidays) && secondsToday >= config.sessionOpen
            && secondsToday < config.sessionClose;
    }

    /// @notice True if `day` is a weekday that is not a recorded holiday.
    function isTradingDay(uint256 day, mapping(uint256 => bool) storage holidays) internal view returns (bool) {
        return !isWeekend(day) && !holidays[day];
    }

    /// @notice True if `day` is a Saturday or Sunday.
    function isWeekend(uint256 day) internal pure returns (bool) {
        return (day + EPOCH_WEEKDAY) % 7 >= SATURDAY;
    }

    /// @notice WAT calendar day number for `timestamp` (days since 1970-01-01 WAT).
    function dayIndex(uint256 timestamp) internal pure returns (uint256) {
        return (timestamp + WAT_OFFSET) / DAY;
    }

    /// @notice Seconds since midnight WAT at `timestamp`.
    function secondsIntoDay(uint256 timestamp) internal pure returns (uint256) {
        return (timestamp + WAT_OFFSET) % DAY;
    }

    // --------------------------------- helpers ------------------------------------------ //

    /// @dev UTC timestamp of `day`'s session close.
    function _closeTime(uint256 day, Config memory config) private pure returns (uint256) {
        return day * DAY + config.sessionClose - WAT_OFFSET;
    }
}
