// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaOracle.sol                                             //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    NGN price per share for every Vanta token, posted by a keeper after     //
//    each NGX session. Freshness follows the NGX calendar (weekends and      //
//    recorded holidays) via MarketCalendar instead of a fixed heartbeat.     //
//    Each update must stay within a maximum deviation from the previous      //
//    price; larger moves (e.g. after a split) need the circuit breaker.      //
//    Consumers decide what a stale price means for them.                     //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {MarketCalendar} from "./libraries/MarketCalendar.sol";
import {IVantaOracle} from "./interfaces/IVantaOracle.sol";

/// @title VantaOracle
/// @notice Market-calendar-aware NGN share prices for Vanta tokens.
/// @dev UUPS proxy. State lives in an ERC-7201 namespace.
contract VantaOracle is Initializable, AccessControlUpgradeable, UUPSUpgradeable, IVantaOracle {
    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaOracle__ZeroAddress();
    error VantaOracle__ZeroPrice();
    error VantaOracle__PriceTooLarge(uint256 price);
    error VantaOracle__InvalidMaxDeviation(uint256 maxDeviationBps);
    error VantaOracle__DeviationTooLarge(uint256 previousPrice, uint256 newPrice, uint256 maxDeviationBps);
    error VantaOracle__RoundNotFound(address token, uint256 roundId);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             TYPE DECLARATIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    struct PriceRound {
        uint128 price;
        uint64 updatedAt;
    }

    /// @custom:storage-location erc7201:vanta.storage.VantaOracle
    struct VantaOracleStorage {
        MarketCalendar.Config calendar;
        uint256 maxDeviationBps;
        mapping(uint256 day => bool isHoliday) holidays;
        mapping(address token => uint80 roundId) latestRoundId;
        mapping(address token => mapping(uint80 roundId => PriceRound)) rounds;
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    bytes32 public constant PRICE_UPDATER_ROLE = keccak256("PRICE_UPDATER_ROLE");
    bytes32 public constant CIRCUIT_BREAKER_ROLE = keccak256("CIRCUIT_BREAKER_ROLE");
    bytes32 public constant CALENDAR_ADMIN_ROLE = keccak256("CALENDAR_ADMIN_ROLE");

    uint256 private constant BPS = 10_000;

    /// @dev keccak256(abi.encode(uint256(keccak256("vanta.storage.VantaOracle")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VANTA_ORACLE_STORAGE_LOCATION =
        0xab873e7de4ef837b2a4efa5ad8644c072719677343103a953cb61b264d748d00;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 EVENTS
    //////////////////////////////////////////////////////////////////////////////////////////

    event PriceUpdated(address indexed token, uint80 indexed roundId, uint256 price);
    event PriceForced(address indexed token, uint80 indexed roundId, uint256 price, bytes32 reason);
    event HolidaySet(uint256 indexed day, bool isHoliday);
    event CalendarSet(uint32 sessionOpen, uint32 sessionClose, uint32 postCloseGrace, uint32 tolerance);
    event MaxDeviationSet(uint256 maxDeviationBps);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @param admin Receives DEFAULT_ADMIN_ROLE (deviation bound, role management, upgrades).
    /// @param newCalendar NGX session times and freshness windows.
    /// @param newMaxDeviationBps Largest move allowed per normal update (e.g. 1000 = 10%).
    function initialize(address admin, MarketCalendar.Config calldata newCalendar, uint256 newMaxDeviationBps)
        external
        initializer
    {
        if (admin == address(0)) revert VantaOracle__ZeroAddress();

        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _setCalendar(newCalendar);
        _setMaxDeviationBps(newMaxDeviationBps);
    }

    // ---------------------------------- external ---------------------------------------- //

    /// @notice Posts a new NGN price per share (18 decimals) for `token`.
    /// @dev Reverts if the price moves more than `maxDeviationBps` from the previous round.
    function updatePrice(address token, uint256 price) external onlyRole(PRICE_UPDATER_ROLE) {
        VantaOracleStorage storage $ = _getOracleStorage();
        uint256 previousPrice = $.rounds[token][$.latestRoundId[token]].price;

        if (previousPrice != 0) {
            uint256 difference = price > previousPrice ? price - previousPrice : previousPrice - price;
            if (difference * BPS > previousPrice * $.maxDeviationBps) {
                revert VantaOracle__DeviationTooLarge(previousPrice, price, $.maxDeviationBps);
            }
        }

        uint80 roundId = _recordPrice($, token, price);
        emit PriceUpdated(token, roundId, price);
    }

    /// @notice Posts a price without the deviation check (after a split or a genuine large move).
    function forceUpdatePrice(address token, uint256 price, bytes32 reason) external onlyRole(CIRCUIT_BREAKER_ROLE) {
        uint80 roundId = _recordPrice(_getOracleStorage(), token, price);
        emit PriceForced(token, roundId, price, reason);
    }

    /// @notice Marks or unmarks a WAT calendar day (see `dayIndexOf`) as an NGX holiday.
    function setHoliday(uint256 day, bool holidayStatus) external onlyRole(CALENDAR_ADMIN_ROLE) {
        _setHoliday(_getOracleStorage(), day, holidayStatus);
    }

    /// @notice Marks or unmarks several days at once (e.g. a year's public holidays).
    function setHolidays(uint256[] calldata holidayDays, bool holidayStatus) external onlyRole(CALENDAR_ADMIN_ROLE) {
        VantaOracleStorage storage $ = _getOracleStorage();
        for (uint256 i; i < holidayDays.length; ++i) {
            _setHoliday($, holidayDays[i], holidayStatus);
        }
    }

    function setCalendar(MarketCalendar.Config calldata newCalendar) external onlyRole(CALENDAR_ADMIN_ROLE) {
        _setCalendar(newCalendar);
    }

    function setMaxDeviationBps(uint256 newMaxDeviationBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setMaxDeviationBps(newMaxDeviationBps);
    }

    // ---------------------------------- public ------------------------------------------ //

    /// @notice A historical round in AggregatorV3 shape. `answer` is NGN per share (18 decimals).
    function getRoundData(address token, uint80 roundId)
        public
        view
        returns (uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        PriceRound storage round = _getOracleStorage().rounds[token][roundId];
        if (round.updatedAt == 0) revert VantaOracle__RoundNotFound(token, roundId);

        return (roundId, int256(uint256(round.price)), round.updatedAt, round.updatedAt, roundId);
    }

    // ---------------------------------- internal ---------------------------------------- //

    function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    // ---------------------------------- private ----------------------------------------- //

    function _recordPrice(VantaOracleStorage storage $, address token, uint256 price) private returns (uint80 roundId) {
        if (token == address(0)) revert VantaOracle__ZeroAddress();
        if (price == 0) revert VantaOracle__ZeroPrice();
        if (price > type(uint128).max) revert VantaOracle__PriceTooLarge(price);

        roundId = $.latestRoundId[token] + 1;
        $.latestRoundId[token] = roundId;
        // forge-lint: disable-next-line(unsafe-typecast)
        $.rounds[token][roundId] = PriceRound({price: uint128(price), updatedAt: uint64(block.timestamp)}); // bounded above
    }

    function _setHoliday(VantaOracleStorage storage $, uint256 day, bool holidayStatus) private {
        $.holidays[day] = holidayStatus;
        emit HolidaySet(day, holidayStatus);
    }

    function _setCalendar(MarketCalendar.Config calldata newCalendar) private {
        MarketCalendar.validate(newCalendar);
        _getOracleStorage().calendar = newCalendar;
        emit CalendarSet(
            newCalendar.sessionOpen, newCalendar.sessionClose, newCalendar.postCloseGrace, newCalendar.tolerance
        );
    }

    function _setMaxDeviationBps(uint256 newMaxDeviationBps) private {
        if (newMaxDeviationBps == 0 || newMaxDeviationBps > BPS) {
            revert VantaOracle__InvalidMaxDeviation(newMaxDeviationBps);
        }
        _getOracleStorage().maxDeviationBps = newMaxDeviationBps;
        emit MaxDeviationSet(newMaxDeviationBps);
    }

    // ------------------------------- view & pure ---------------------------------------- //

    /// @inheritdoc IVantaOracle
    function getPrice(address token)
        external
        view
        returns (uint256 price, uint256 updatedAt, uint80 roundId, bool isFresh)
    {
        VantaOracleStorage storage $ = _getOracleStorage();
        roundId = $.latestRoundId[token];
        PriceRound storage round = $.rounds[token][roundId];

        price = round.price;
        updatedAt = round.updatedAt;
        isFresh = MarketCalendar.isFresh(updatedAt, block.timestamp, $.calendar, $.holidays);
    }

    /// @notice Latest round in AggregatorV3 shape. `answer` is NGN per share (18 decimals).
    function latestRoundData(address token)
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        return getRoundData(token, _getOracleStorage().latestRoundId[token]);
    }

    /// @notice True if NGX is in session right now.
    function isMarketOpen() external view returns (bool) {
        VantaOracleStorage storage $ = _getOracleStorage();
        return MarketCalendar.isMarketOpen(block.timestamp, $.calendar, $.holidays);
    }

    /// @notice Time of the most recent NGX session close.
    function lastSessionClose() external view returns (uint256) {
        VantaOracleStorage storage $ = _getOracleStorage();
        return MarketCalendar.lastSessionClose(block.timestamp, $.calendar, $.holidays);
    }

    /// @notice WAT calendar day number for a timestamp, for use with `setHoliday`.
    function dayIndexOf(uint256 timestamp) external pure returns (uint256) {
        return MarketCalendar.dayIndex(timestamp);
    }

    function isHoliday(uint256 day) external view returns (bool) {
        return _getOracleStorage().holidays[day];
    }

    function calendar() external view returns (MarketCalendar.Config memory) {
        return _getOracleStorage().calendar;
    }

    function maxDeviationBps() external view returns (uint256) {
        return _getOracleStorage().maxDeviationBps;
    }

    function latestRoundId(address token) external view returns (uint80) {
        return _getOracleStorage().latestRoundId[token];
    }

    // --------------------------------- helpers ------------------------------------------ //

    function _getOracleStorage() private pure returns (VantaOracleStorage storage $) {
        assembly {
            $.slot := VANTA_ORACLE_STORAGE_LOCATION
        }
    }
}
