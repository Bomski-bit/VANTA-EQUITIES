// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaFactory.sol                                            //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    Lists NGX tickers on Vanta. Owns the UpgradeableBeacon setup and        //
//    deploys one BeaconProxy per ticker with CREATE2, so each address is     //
//    known in advance (salt = normalized ticker + version). On deployment    //
//    it initializes the token, wires its roles, routes the redemption        //
//    escrow's dividends to the treasury, then hands admin to the timelock    //
//    and keeps no power over the token. Keeps the ticker registry and        //
//    allows only one active token per ticker.                                //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {VantaEquityToken} from "./VantaEquityToken.sol";

/// @title VantaFactory
/// @notice Deploys and registers per-ticker Vanta tokens behind a shared beacon.
/// @dev UUPS proxy. State lives in an ERC-7201 namespace. Token upgrades go through the beacon
///      owner (the timelock), never through this factory.
contract VantaFactory is Initializable, AccessControlUpgradeable, UUPSUpgradeable {
    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaFactory__ZeroAddress();
    error VantaFactory__InvalidTicker(string ticker);
    error VantaFactory__EmptyCompanyName();
    error VantaFactory__TickerAlreadyActive(string ticker, address token);
    error VantaFactory__TickerNotActive(string ticker);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             TYPE DECLARATIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @notice Contracts every new token is wired to.
    struct SharedContracts {
        address attestationRegistry;
        address compliance;
        address redemptionManager;
        address xNgn;
        address treasury;
    }

    /// @notice Who receives each role on every new token. Zero addresses are skipped, except admin.
    struct TokenRoles {
        address admin;
        address minter;
        address pauser;
        address distributor;
        address corporateActions;
    }

    struct TickerInfo {
        address activeToken;
        uint32 latestVersion;
    }

    /// @custom:storage-location erc7201:vanta.storage.VantaFactory
    struct VantaFactoryStorage {
        UpgradeableBeacon beacon;
        SharedContracts sharedContracts;
        TokenRoles tokenRoles;
        string[] tickers;
        mapping(bytes32 tickerHash => TickerInfo) tickerInfo;
        mapping(bytes32 tickerHash => mapping(uint32 version => address token)) tokenByVersion;
        mapping(address token => bool) isVantaToken;
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    bytes32 public constant DEPLOYER_ROLE = keccak256("DEPLOYER_ROLE");

    uint256 private constant MAX_TICKER_LENGTH = 12;

    /// @dev keccak256(abi.encode(uint256(keccak256("vanta.storage.VantaFactory")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VANTA_FACTORY_STORAGE_LOCATION =
        0xa4691ff279763f42010b5ee9eb979d4328fa97b130b92a6d09c5b6cb5ceac600;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 EVENTS
    //////////////////////////////////////////////////////////////////////////////////////////

    event TokenDeployed(string ticker, address indexed token, uint32 indexed version);
    event TokenDelisted(string ticker, address indexed token);
    event SharedContractsSet(SharedContracts sharedContracts);
    event TokenRolesSet(TokenRoles tokenRoles);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @param admin Receives DEFAULT_ADMIN_ROLE (config, delisting, role management, upgrades).
    /// @param initialTokenImplementation The VantaEquityToken implementation the beacon starts on.
    /// @param beaconOwner Owner of the beacon, i.e. who can upgrade every token (the timelock).
    /// @param newSharedContracts Contracts new tokens are wired to.
    /// @param newTokenRoles Role holders for new tokens.
    function initialize(
        address admin,
        address initialTokenImplementation,
        address beaconOwner,
        SharedContracts calldata newSharedContracts,
        TokenRoles calldata newTokenRoles
    ) external initializer {
        _revertIfZeroAddress(admin);
        _revertIfZeroAddress(initialTokenImplementation);
        _revertIfZeroAddress(beaconOwner);

        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _getFactoryStorage().beacon = new UpgradeableBeacon(initialTokenImplementation, beaconOwner);
        _setSharedContracts(newSharedContracts);
        _setTokenRoles(newTokenRoles);
    }

    // ---------------------------------- external ---------------------------------------- //

    /// @notice Lists a ticker: deploys, initializes and wires its token.
    /// @param ticker NGX ticker; lowercase is uppercased, only A-Z and 0-9 allowed (e.g. "dangcem" → "DANGCEM").
    /// @param companyName Used for the token name, e.g. "Dangote Cement" → "Vanta Dangote Cement".
    /// @return token The new token (equal to `predictAddress(ticker, version)`).
    function deployToken(string calldata ticker, string calldata companyName)
        external
        onlyRole(DEPLOYER_ROLE)
        returns (address token)
    {
        if (bytes(companyName).length == 0) revert VantaFactory__EmptyCompanyName();

        string memory normalizedTicker = _normalizeTicker(ticker);
        bytes32 tickerHash = keccak256(bytes(normalizedTicker));

        VantaFactoryStorage storage $ = _getFactoryStorage();
        TickerInfo storage info = $.tickerInfo[tickerHash];
        if (info.activeToken != address(0)) {
            revert VantaFactory__TickerAlreadyActive(normalizedTicker, info.activeToken);
        }

        uint32 version = info.latestVersion + 1;
        // Empty init data keeps the address independent of config; initialize runs in this same transaction.
        token = address(new BeaconProxy{salt: _salt(normalizedTicker, version)}(address($.beacon), ""));

        _initializeToken($, VantaEquityToken(token), normalizedTicker, companyName);

        info.activeToken = token;
        info.latestVersion = version;
        $.tokenByVersion[tickerHash][version] = token;
        $.isVantaToken[token] = true;
        if (version == 1) $.tickers.push(normalizedTicker);

        emit TokenDeployed(normalizedTicker, token, version);
    }

    /// @notice Marks a ticker's token inactive so a new version can be listed.
    /// @dev Does not touch the token itself; pause or wind it down separately.
    function delistToken(string calldata ticker) external onlyRole(DEFAULT_ADMIN_ROLE) {
        string memory normalizedTicker = _normalizeTicker(ticker);
        TickerInfo storage info = _getFactoryStorage().tickerInfo[keccak256(bytes(normalizedTicker))];

        address token = info.activeToken;
        if (token == address(0)) revert VantaFactory__TickerNotActive(normalizedTicker);

        info.activeToken = address(0);
        emit TokenDelisted(normalizedTicker, token);
    }

    function setSharedContracts(SharedContracts calldata newSharedContracts) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setSharedContracts(newSharedContracts);
    }

    function setTokenRoles(TokenRoles calldata newTokenRoles) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setTokenRoles(newTokenRoles);
    }

    // ---------------------------------- internal ---------------------------------------- //

    function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    // ---------------------------------- private ----------------------------------------- //

    /// @dev The factory is the token's admin only for the duration of this function.
    function _initializeToken(
        VantaFactoryStorage storage $,
        VantaEquityToken token,
        string memory normalizedTicker,
        string calldata companyName
    ) private {
        SharedContracts memory shared = $.sharedContracts;
        TokenRoles memory roles = $.tokenRoles;

        token.initialize(
            VantaEquityToken.TokenConfig({
                name: string.concat("Vanta ", companyName),
                symbol: string.concat("v", normalizedTicker),
                ticker: normalizedTicker,
                admin: address(this),
                attestationRegistry: shared.attestationRegistry,
                compliance: shared.compliance,
                redemptionManager: shared.redemptionManager,
                xNgn: shared.xNgn
            })
        );

        // Role hashes are read from the token, never retyped.
        bytes32 adminRole = token.DEFAULT_ADMIN_ROLE();
        bytes32 corporateActionsRole = token.CORPORATE_ACTIONS_ROLE();

        _grantIfSet(token, token.MINTER_ROLE(), roles.minter);
        _grantIfSet(token, token.PAUSER_ROLE(), roles.pauser);
        _grantIfSet(token, token.DISTRIBUTOR_ROLE(), roles.distributor);
        _grantIfSet(token, corporateActionsRole, roles.corporateActions);

        // Route the redemption escrow's dividends to the treasury, then give up the temporary role.
        token.grantRole(corporateActionsRole, address(this));
        token.setDividendRecipient(shared.redemptionManager, shared.treasury);
        token.renounceRole(corporateActionsRole, address(this));

        token.grantRole(adminRole, roles.admin);
        token.renounceRole(adminRole, address(this));
    }

    function _grantIfSet(VantaEquityToken token, bytes32 role, address account) private {
        if (account != address(0)) token.grantRole(role, account);
    }

    function _setSharedContracts(SharedContracts calldata newSharedContracts) private {
        _revertIfZeroAddress(newSharedContracts.attestationRegistry);
        _revertIfZeroAddress(newSharedContracts.compliance);
        _revertIfZeroAddress(newSharedContracts.redemptionManager);
        _revertIfZeroAddress(newSharedContracts.xNgn);
        _revertIfZeroAddress(newSharedContracts.treasury);

        _getFactoryStorage().sharedContracts = newSharedContracts;
        emit SharedContractsSet(newSharedContracts);
    }

    function _setTokenRoles(TokenRoles calldata newTokenRoles) private {
        _revertIfZeroAddress(newTokenRoles.admin);

        _getFactoryStorage().tokenRoles = newTokenRoles;
        emit TokenRolesSet(newTokenRoles);
    }

    // ------------------------------- view & pure ---------------------------------------- //

    /// @notice Address `deployToken` will produce for `ticker` at `version`.
    function predictAddress(string calldata ticker, uint32 version) external view returns (address) {
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(type(BeaconProxy).creationCode, abi.encode(address(_getFactoryStorage().beacon), ""))
        );
        return Create2.computeAddress(_salt(_normalizeTicker(ticker), version), initCodeHash);
    }

    /// @notice The active token for `ticker`, or address(0).
    function tokenOf(string calldata ticker) external view returns (address) {
        return _getFactoryStorage().tickerInfo[keccak256(bytes(_normalizeTicker(ticker)))].activeToken;
    }

    function tokenOfVersion(string calldata ticker, uint32 version) external view returns (address) {
        return _getFactoryStorage().tokenByVersion[keccak256(bytes(_normalizeTicker(ticker)))][version];
    }

    function latestVersion(string calldata ticker) external view returns (uint32) {
        return _getFactoryStorage().tickerInfo[keccak256(bytes(_normalizeTicker(ticker)))].latestVersion;
    }

    function isVantaToken(address token) external view returns (bool) {
        return _getFactoryStorage().isVantaToken[token];
    }

    /// @notice Every ticker ever listed (normalized), in listing order.
    function allTickers() external view returns (string[] memory) {
        return _getFactoryStorage().tickers;
    }

    function beacon() external view returns (address) {
        return address(_getFactoryStorage().beacon);
    }

    /// @notice The token implementation every ticker currently runs.
    function tokenImplementation() external view returns (address) {
        return _getFactoryStorage().beacon.implementation();
    }

    function sharedContracts() external view returns (SharedContracts memory) {
        return _getFactoryStorage().sharedContracts;
    }

    function tokenRoles() external view returns (TokenRoles memory) {
        return _getFactoryStorage().tokenRoles;
    }

    // --------------------------------- helpers ------------------------------------------ //

    /// @dev Uppercases a-z; rejects anything other than A-Z and 0-9, and lengths outside 1–12.
    function _normalizeTicker(string calldata ticker) private pure returns (string memory) {
        bytes calldata raw = bytes(ticker);
        if (raw.length == 0 || raw.length > MAX_TICKER_LENGTH) revert VantaFactory__InvalidTicker(ticker);

        bytes memory normalized = new bytes(raw.length);
        for (uint256 i; i < raw.length; ++i) {
            bytes1 char = raw[i];
            if (char >= "a" && char <= "z") {
                char = bytes1(uint8(char) - 32);
            } else if (!((char >= "A" && char <= "Z") || (char >= "0" && char <= "9"))) {
                revert VantaFactory__InvalidTicker(ticker);
            }
            normalized[i] = char;
        }
        return string(normalized);
    }

    function _salt(string memory normalizedTicker, uint32 version) private pure returns (bytes32) {
        return keccak256(abi.encode(normalizedTicker, version));
    }

    function _revertIfZeroAddress(address account) private pure {
        if (account == address(0)) revert VantaFactory__ZeroAddress();
    }

    function _getFactoryStorage() private pure returns (VantaFactoryStorage storage $) {
        assembly {
            $.slot := VANTA_FACTORY_STORAGE_LOCATION
        }
    }
}
