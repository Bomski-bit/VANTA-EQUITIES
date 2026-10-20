// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaEquityToken.sol                                        //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    Per-ticker ERC-20 representing NGX shares held by a custodian.          //
//    Deployed behind a BeaconProxy, one per ticker. 1 token = 1 share        //
//    until a split changes the ratio.                                        //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

/// @title VantaEquityToken
/// @notice ERC-20 representing custodian-held shares of a single NGX-listed company.
/// @dev Beacon implementation. All Vanta-specific state lives in an ERC-7201 namespace so the
///      layout can grow safely across beacon upgrades.
contract VantaEquityToken is ERC20Upgradeable, AccessControlUpgradeable, PausableUpgradeable {
    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaEquityToken__ZeroAddress();
    error VantaEquityToken__ZeroAmount();
    error VantaEquityToken__EmptyTicker();

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             TYPE DECLARATIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @custom:storage-location erc7201:vanta.storage.VantaEquityToken
    struct VantaEquityTokenStorage {
        string ticker;
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    /// @dev keccak256(abi.encode(uint256(keccak256("vanta.storage.VantaEquityToken")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VANTA_EQUITY_TOKEN_STORAGE_LOCATION =
        0x6387908986d0ef985e33f49a7f79cc74e50988456cea6ee9d443b116f9cc1d00;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 EVENTS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @notice Emitted on every mint. `tradeRef` links the mint to the custodian's NGX purchase.
    event Minted(address indexed to, uint256 amount, bytes32 indexed tradeRef);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes a ticker's token. Called once, through the BeaconProxy.
    /// @param tokenName ERC-20 name, e.g. "Vanta Dangote Cement".
    /// @param tokenSymbol ERC-20 symbol, e.g. "vDANGCEM".
    /// @param newTicker NGX ticker, e.g. "DANGCEM".
    /// @param admin Receives DEFAULT_ADMIN_ROLE; grants every other role.
    function initialize(
        string calldata tokenName,
        string calldata tokenSymbol,
        string calldata newTicker,
        address admin
    ) external initializer {
        if (admin == address(0)) revert VantaEquityToken__ZeroAddress();
        if (bytes(newTicker).length == 0) revert VantaEquityToken__EmptyTicker();

        __ERC20_init(tokenName, tokenSymbol);
        __AccessControl_init();
        __Pausable_init();

        _getVantaStorage().ticker = newTicker;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ---------------------------------- external ---------------------------------------- //

    /// @notice Mints tokens against shares the custodian has bought on NGX.
    /// @param to Recipient.
    /// @param amount Token amount (18 decimals).
    /// @param tradeRef Off-chain reference to the custodian's purchase.
    function mint(address to, uint256 amount, bytes32 tradeRef) external onlyRole(MINTER_ROLE) whenNotPaused {
        if (to == address(0)) revert VantaEquityToken__ZeroAddress();
        if (amount == 0) revert VantaEquityToken__ZeroAmount();

        _mint(to, amount);
        emit Minted(to, amount, tradeRef);
    }

    /// @notice Halts all token movement for this ticker (used around corporate actions).
    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    /// @notice Resumes token movement.
    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    // ---------------------------------- internal ---------------------------------------- //

    /// @dev Single choke point for every balance change (mint, burn, transfer).
    ///      Later steps add compliance checks and dividend settlement here, before super._update.
    function _update(address from, address to, uint256 value) internal override {
        _requireNotPaused();
        super._update(from, to, value);
    }

    // ------------------------------- view & pure ---------------------------------------- //

    /// @notice The NGX ticker this token represents.
    function ticker() external view returns (string memory) {
        return _getVantaStorage().ticker;
    }

    // --------------------------------- helpers ------------------------------------------ //

    function _getVantaStorage() private pure returns (VantaEquityTokenStorage storage $) {
        assembly {
            $.slot := VANTA_EQUITY_TOKEN_STORAGE_LOCATION
        }
    }
}
