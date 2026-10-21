// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaAttestationRegistry.sol                                //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    Proof of reserve for Vanta tokens. An attestor (separate from the       //
//    minter) posts how many shares the custodian holds behind each token.    //
//    Rounds are stored per token and exposed in an AggregatorV3-style        //
//    shape. VantaEquityToken refuses to mint unless the latest round is      //
//    fresh and covers the new supply.                                        //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IVantaAttestation} from "./interfaces/IVantaAttestation.sol";
import {IVantaEquityToken} from "./interfaces/IVantaEquityToken.sol";

/// @title VantaAttestationRegistry
/// @notice Custodian proof-of-reserve rounds for every Vanta token, keyed by token address.
/// @dev UUPS proxy. State lives in an ERC-7201 namespace.
contract VantaAttestationRegistry is Initializable, AccessControlUpgradeable, UUPSUpgradeable, IVantaAttestation {
    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaAttestationRegistry__ZeroAddress();
    error VantaAttestationRegistry__ZeroMaxAge();
    error VantaAttestationRegistry__AsOfNotIncreasing(uint256 previousAsOf, uint256 newAsOf);
    error VantaAttestationRegistry__AsOfInFuture(uint256 asOf, uint256 currentTime);
    error VantaAttestationRegistry__AttestorIsMinter(address account);
    error VantaAttestationRegistry__RoundNotFound(address token, uint256 roundId);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             TYPE DECLARATIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @dev Packs into one slot (128 + 64 + 64) plus the report hash.
    struct Attestation {
        uint128 shares;
        uint64 asOf;
        uint64 postedAt;
        bytes32 reportHash;
    }

    /// @custom:storage-location erc7201:vanta.storage.VantaAttestationRegistry
    struct VantaAttestationRegistryStorage {
        uint256 maxAttestationAge;
        mapping(address token => uint80 roundId) latestRoundId;
        mapping(address token => mapping(uint80 roundId => Attestation)) rounds;
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    bytes32 public constant ATTESTOR_ROLE = keccak256("ATTESTOR_ROLE");

    /// @dev keccak256(abi.encode(uint256(keccak256("vanta.storage.VantaAttestationRegistry")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VANTA_ATTESTATION_REGISTRY_STORAGE_LOCATION =
        0xbb6931210453adae3812c659c760a38f99c533f4324363c947fa618b72f51300;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 EVENTS
    //////////////////////////////////////////////////////////////////////////////////////////

    event AttestationPosted(
        address indexed token, uint80 indexed roundId, uint256 shares, uint256 asOf, bytes32 reportHash
    );
    event ReserveShortfall(address indexed token, uint256 requiredShares, uint256 attestedShares);
    event MaxAttestationAgeSet(uint256 maxAttestationAge);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @param admin Receives DEFAULT_ADMIN_ROLE (role management, config, upgrades).
    /// @param newMaxAttestationAge Seconds after `asOf` that an attestation stays fresh.
    function initialize(address admin, uint256 newMaxAttestationAge) external initializer {
        if (admin == address(0)) revert VantaAttestationRegistry__ZeroAddress();

        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _setMaxAttestationAge(newMaxAttestationAge);
    }

    // ---------------------------------- external ---------------------------------------- //

    /// @notice Records a new proof-of-reserve round for `token`.
    /// @dev The attestation is always recorded, even below current supply: the registry must
    ///      reflect reality. A shortfall emits `ReserveShortfall` and blocks further minting.
    /// @param token The Vanta token the shares back.
    /// @param shares Whole shares held by the custodian for this token.
    /// @param asOf Timestamp of the custody statement (not the posting time).
    /// @param reportHash Hash/CID of the custodian or auditor report.
    function postAttestation(address token, uint128 shares, uint64 asOf, bytes32 reportHash)
        external
        onlyRole(ATTESTOR_ROLE)
    {
        if (token == address(0)) revert VantaAttestationRegistry__ZeroAddress();

        // Key separation: whoever can mint must never be able to attest.
        IVantaEquityToken vantaToken = IVantaEquityToken(token);
        if (vantaToken.hasRole(vantaToken.MINTER_ROLE(), msg.sender)) {
            revert VantaAttestationRegistry__AttestorIsMinter(msg.sender);
        }

        VantaAttestationRegistryStorage storage $ = _getRegistryStorage();
        uint80 previousRoundId = $.latestRoundId[token];
        uint64 previousAsOf = $.rounds[token][previousRoundId].asOf;

        if (asOf <= previousAsOf) revert VantaAttestationRegistry__AsOfNotIncreasing(previousAsOf, asOf);
        if (asOf > block.timestamp) revert VantaAttestationRegistry__AsOfInFuture(asOf, block.timestamp);

        uint80 roundId = previousRoundId + 1;
        $.latestRoundId[token] = roundId;
        $.rounds[token][roundId] =
            Attestation({shares: shares, asOf: asOf, postedAt: uint64(block.timestamp), reportHash: reportHash});

        emit AttestationPosted(token, roundId, shares, asOf, reportHash);

        uint256 requiredShares = _requiredShares(vantaToken);
        if (uint256(shares) < requiredShares) emit ReserveShortfall(token, requiredShares, shares);
    }

    /// @notice Updates how long an attestation stays fresh.
    function setMaxAttestationAge(uint256 newMaxAttestationAge) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setMaxAttestationAge(newMaxAttestationAge);
    }

    // ---------------------------------- internal ---------------------------------------- //

    function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    // ---------------------------------- private ----------------------------------------- //

    function _setMaxAttestationAge(uint256 newMaxAttestationAge) private {
        if (newMaxAttestationAge == 0) revert VantaAttestationRegistry__ZeroMaxAge();
        _getRegistryStorage().maxAttestationAge = newMaxAttestationAge;
        emit MaxAttestationAgeSet(newMaxAttestationAge);
    }

    // ------------------------------- view & pure ---------------------------------------- //

    /// @inheritdoc IVantaAttestation
    function getLatest(address token) external view returns (uint256 shares, uint256 asOf, bool isFresh) {
        VantaAttestationRegistryStorage storage $ = _getRegistryStorage();
        Attestation storage latest = $.rounds[token][$.latestRoundId[token]];

        shares = latest.shares;
        asOf = latest.asOf;
        isFresh = asOf != 0 && block.timestamp - asOf <= $.maxAttestationAge;
    }

    /// @notice Latest round in AggregatorV3 shape. `answer` is attested whole shares.
    function latestRoundData(address token)
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        return getRoundData(token, _getRegistryStorage().latestRoundId[token]);
    }

    /// @notice A historical round in AggregatorV3 shape.
    /// @dev `startedAt` is the custody statement time; `updatedAt` is when it was posted on-chain.
    function getRoundData(address token, uint80 roundId)
        public
        view
        returns (uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        Attestation storage round = _getRegistryStorage().rounds[token][roundId];
        if (round.postedAt == 0) revert VantaAttestationRegistry__RoundNotFound(token, roundId);

        return (roundId, int256(uint256(round.shares)), round.asOf, round.postedAt, roundId);
    }

    /// @notice Full attestation record, including the report hash.
    function getAttestation(address token, uint80 roundId) external view returns (Attestation memory) {
        return _getRegistryStorage().rounds[token][roundId];
    }

    /// @notice True if the latest attested shares no longer cover the token's supply.
    function isShortfall(address token) external view returns (bool) {
        VantaAttestationRegistryStorage storage $ = _getRegistryStorage();
        uint256 attested = $.rounds[token][$.latestRoundId[token]].shares;
        return attested < _requiredShares(IVantaEquityToken(token));
    }

    function latestRoundId(address token) external view returns (uint80) {
        return _getRegistryStorage().latestRoundId[token];
    }

    function maxAttestationAge() external view returns (uint256) {
        return _getRegistryStorage().maxAttestationAge;
    }

    // --------------------------------- helpers ------------------------------------------ //

    /// @dev Whole shares needed to back the token's supply (applies the split multiplier), rounded up.
    function _requiredShares(IVantaEquityToken token) private view returns (uint256) {
        uint256 shares = token.totalShares();
        return shares / 1e18 + (shares % 1e18 == 0 ? 0 : 1);
    }

    function _getRegistryStorage() private pure returns (VantaAttestationRegistryStorage storage $) {
        assembly {
            $.slot := VANTA_ATTESTATION_REGISTRY_STORAGE_LOCATION
        }
    }
}
