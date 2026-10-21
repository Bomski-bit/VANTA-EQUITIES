// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaCompliance.sol                                         //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    KYC registry and transfer policy shared by every Vanta token.           //
//    KYC itself happens off-chain (BVN/NIN); the compliance admin records    //
//    each verified address with an expiry. Protocol contracts (vaults,       //
//    pools, treasuries, the redemption manager) are allowlisted              //
//    permanently so switching modes never strands them.                      //
//      EDGES_ONLY      KYC required to mint and redeem; transfers free       //
//      FULL_ALLOWLIST  KYC also required on both sides of every transfer     //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IVantaCompliance} from "./interfaces/IVantaCompliance.sol";

/// @title VantaCompliance
/// @notice KYC status and transfer policy for Vanta tokens.
/// @dev UUPS proxy. State lives in an ERC-7201 namespace.
contract VantaCompliance is Initializable, AccessControlUpgradeable, UUPSUpgradeable, IVantaCompliance {
    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaCompliance__ZeroAddress();
    error VantaCompliance__ExpiryInPast(address account, uint256 expiry);
    error VantaCompliance__LengthMismatch(uint256 accountsLength, uint256 expiriesLength);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             TYPE DECLARATIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    enum Mode {
        EDGES_ONLY,
        FULL_ALLOWLIST
    }

    /// @custom:storage-location erc7201:vanta.storage.VantaCompliance
    struct VantaComplianceStorage {
        Mode mode;
        mapping(address account => uint64 expiry) kycExpiry;
        mapping(address account => bool allowed) protocolAllowed;
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    bytes32 public constant COMPLIANCE_ADMIN_ROLE = keccak256("COMPLIANCE_ADMIN_ROLE");

    /// @dev keccak256(abi.encode(uint256(keccak256("vanta.storage.VantaCompliance")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VANTA_COMPLIANCE_STORAGE_LOCATION =
        0xfb6dc933ac7d622d1d2178000551b380992187963d85207dee110baef4475700;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 EVENTS
    //////////////////////////////////////////////////////////////////////////////////////////

    event VerificationSet(address indexed account, uint256 expiry);
    event VerificationRevoked(address indexed account);
    event ProtocolAllowedSet(address indexed account, bool allowed);
    event ComplianceModeChanged(Mode previousMode, Mode newMode);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @param admin Receives DEFAULT_ADMIN_ROLE (mode switch, role management, upgrades).
    /// @param complianceAdmin Receives COMPLIANCE_ADMIN_ROLE (records KYC results, protocol allowlist).
    function initialize(address admin, address complianceAdmin) external initializer {
        _revertIfZeroAddress(admin);
        _revertIfZeroAddress(complianceAdmin);

        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(COMPLIANCE_ADMIN_ROLE, complianceAdmin);
        // mode defaults to EDGES_ONLY
    }

    // ---------------------------------- external ---------------------------------------- //

    /// @notice Records a passed off-chain KYC check for `account`, valid until `expiry`.
    function setVerified(address account, uint64 expiry) external onlyRole(COMPLIANCE_ADMIN_ROLE) {
        _setVerified(account, expiry);
    }

    /// @notice Records several KYC results in one call.
    function batchSetVerified(address[] calldata accounts, uint64[] calldata expiries)
        external
        onlyRole(COMPLIANCE_ADMIN_ROLE)
    {
        if (accounts.length != expiries.length) {
            revert VantaCompliance__LengthMismatch(accounts.length, expiries.length);
        }
        for (uint256 i; i < accounts.length; ++i) {
            _setVerified(accounts[i], expiries[i]);
        }
    }

    /// @notice Removes `account`'s KYC status immediately (e.g. failed re-check, sanctions hit).
    function revokeVerified(address account) external onlyRole(COMPLIANCE_ADMIN_ROLE) {
        delete _getComplianceStorage().kycExpiry[account];
        emit VerificationRevoked(account);
    }

    /// @notice Permanently allowlists a protocol contract (vault, pool, treasury, redemption manager).
    function setProtocolAllowed(address account, bool allowed) external onlyRole(COMPLIANCE_ADMIN_ROLE) {
        _revertIfZeroAddress(account);
        _getComplianceStorage().protocolAllowed[account] = allowed;
        emit ProtocolAllowedSet(account, allowed);
    }

    /// @notice Switches between EDGES_ONLY and FULL_ALLOWLIST.
    /// @dev Before switching to FULL_ALLOWLIST, allowlist every protocol contract and liquidator path.
    function setMode(Mode newMode) external onlyRole(DEFAULT_ADMIN_ROLE) {
        VantaComplianceStorage storage $ = _getComplianceStorage();
        Mode previousMode = $.mode;
        $.mode = newMode;
        emit ComplianceModeChanged(previousMode, newMode);
    }

    // ---------------------------------- public ------------------------------------------ //

    /// @notice True if `account` has unexpired KYC or is an allowlisted protocol contract.
    function isVerified(address account) public view returns (bool) {
        VantaComplianceStorage storage $ = _getComplianceStorage();
        return $.protocolAllowed[account] || $.kycExpiry[account] > block.timestamp;
    }

    // ---------------------------------- internal ---------------------------------------- //

    function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    // ---------------------------------- private ----------------------------------------- //

    function _setVerified(address account, uint64 expiry) private {
        _revertIfZeroAddress(account);
        if (expiry <= block.timestamp) revert VantaCompliance__ExpiryInPast(account, expiry);

        _getComplianceStorage().kycExpiry[account] = expiry;
        emit VerificationSet(account, expiry);
    }

    // ------------------------------- view & pure ---------------------------------------- //

    /// @inheritdoc IVantaCompliance
    function canMint(address to) external view returns (bool) {
        return isVerified(to);
    }

    /// @inheritdoc IVantaCompliance
    function canRedeem(address from) external view returns (bool) {
        return isVerified(from);
    }

    /// @inheritdoc IVantaCompliance
    function canTransfer(address from, address to) external view returns (bool) {
        if (_getComplianceStorage().mode == Mode.EDGES_ONLY) return true;
        return isVerified(from) && isVerified(to);
    }

    function mode() external view returns (Mode) {
        return _getComplianceStorage().mode;
    }

    function kycExpiry(address account) external view returns (uint64) {
        return _getComplianceStorage().kycExpiry[account];
    }

    function isProtocolAllowed(address account) external view returns (bool) {
        return _getComplianceStorage().protocolAllowed[account];
    }

    // --------------------------------- helpers ------------------------------------------ //

    function _revertIfZeroAddress(address account) private pure {
        if (account == address(0)) revert VantaCompliance__ZeroAddress();
    }

    function _getComplianceStorage() private pure returns (VantaComplianceStorage storage $) {
        assembly {
            $.slot := VANTA_COMPLIANCE_STORAGE_LOCATION
        }
    }
}
