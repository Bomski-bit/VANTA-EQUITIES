// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaRedemptionManager.sol                                  //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    The way out of Vanta: holders turn tokens back into real NGX shares.    //
//      1. A KYC-verified holder requests redemption of whole shares; the     //
//         tokens move into escrow here.                                      //
//      2. The custodian delivers the shares to the holder's CSCS account     //
//         (or sells them and pays out) off-chain.                            //
//      3. The processor burns the escrowed tokens, or rejects the request    //
//         and returns them. Holders can cancel requests left unprocessed     //
//         past the cancel timeout.                                           //
//    Escrowed tokens' dividends route to VantaTreasury (configured on        //
//    each token), and this contract must be protocol-allowlisted.            //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IVantaEquityToken} from "./interfaces/IVantaEquityToken.sol";
import {IVantaCompliance} from "./interfaces/IVantaCompliance.sol";

/// @title VantaRedemptionManager
/// @notice Escrow and lifecycle for redeeming Vanta tokens into custodian-held shares.
/// @dev UUPS proxy. One manager serves every ticker; a token is accepted only if it names this
///      contract as its redemption manager.
contract VantaRedemptionManager is Initializable, AccessControlUpgradeable, UUPSUpgradeable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaRedemptionManager__ZeroAddress();
    error VantaRedemptionManager__ZeroAmount();
    error VantaRedemptionManager__ZeroCancelTimeout();
    error VantaRedemptionManager__AmountTooLarge(uint256 amount);
    error VantaRedemptionManager__UnsupportedToken(address token);
    error VantaRedemptionManager__HolderNotVerified(address holder);
    error VantaRedemptionManager__NotWholeShares(address token, uint256 amount);
    error VantaRedemptionManager__RequestNotPending(uint256 requestId);
    error VantaRedemptionManager__NotRequestHolder(uint256 requestId, address caller);
    error VantaRedemptionManager__CancelTooEarly(uint256 requestId, uint256 cancellableAt);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             TYPE DECLARATIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    enum Status {
        NONE,
        PENDING,
        PROCESSED,
        REJECTED,
        CANCELLED
    }

    /// @dev `settlementRef` identifies where the shares go off-chain (e.g. a hashed CSCS account).
    struct Request {
        address holder;
        uint64 createdAt;
        Status status;
        address token;
        uint128 amount;
        bytes32 settlementRef;
    }

    /// @custom:storage-location erc7201:vanta.storage.VantaRedemptionManager
    struct VantaRedemptionManagerStorage {
        IVantaCompliance compliance;
        uint256 cancelTimeout;
        uint256 requestCount;
        mapping(uint256 requestId => Request) requests;
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    bytes32 public constant REDEMPTION_PROCESSOR_ROLE = keccak256("REDEMPTION_PROCESSOR_ROLE");

    uint256 private constant SHARE_PRECISION = 1e18;

    /// @dev keccak256(abi.encode(uint256(keccak256("vanta.storage.VantaRedemptionManager")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VANTA_REDEMPTION_MANAGER_STORAGE_LOCATION =
        0xd8a01065328d9ee4d822ddda8bc89975eac938bd5fcf9c4b53a8d5e903ed7a00;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 EVENTS
    //////////////////////////////////////////////////////////////////////////////////////////

    event RedemptionRequested(
        uint256 indexed requestId,
        address indexed holder,
        address indexed token,
        uint256 amount,
        uint256 shares,
        bytes32 settlementRef
    );
    event RedemptionProcessed(uint256 indexed requestId, uint256 sharesDelivered);
    event RedemptionRejected(uint256 indexed requestId, bytes32 reason);
    event RedemptionCancelled(uint256 indexed requestId);
    event ComplianceSet(address indexed compliance);
    event CancelTimeoutSet(uint256 cancelTimeout);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @param admin Receives DEFAULT_ADMIN_ROLE (config, role management, upgrades).
    /// @param processor Receives REDEMPTION_PROCESSOR_ROLE (the custodian's settlement key).
    /// @param newCompliance Compliance module that decides who may redeem.
    /// @param newCancelTimeout Seconds after which a holder may cancel an unprocessed request.
    function initialize(address admin, address processor, address newCompliance, uint256 newCancelTimeout)
        external
        initializer
    {
        _revertIfZeroAddress(admin);
        _revertIfZeroAddress(processor);

        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(REDEMPTION_PROCESSOR_ROLE, processor);
        _setCompliance(newCompliance);
        _setCancelTimeout(newCancelTimeout);
    }

    // ---------------------------------- external ---------------------------------------- //

    /// @notice Escrows `amount` of `token` and opens a redemption request.
    /// @dev Caller must have approved this contract. `amount` must convert to whole shares.
    /// @param token The Vanta token to redeem.
    /// @param amount Token amount (18 decimals).
    /// @param settlementRef Off-chain settlement reference (e.g. hashed CSCS account number).
    /// @return requestId The new request's id.
    function requestRedemption(address token, uint256 amount, bytes32 settlementRef)
        external
        nonReentrant
        returns (uint256 requestId)
    {
        if (amount == 0) revert VantaRedemptionManager__ZeroAmount();
        if (amount > type(uint128).max) revert VantaRedemptionManager__AmountTooLarge(amount);

        IVantaEquityToken vantaToken = IVantaEquityToken(token);
        if (token.code.length == 0 || vantaToken.redemptionManager() != address(this)) {
            revert VantaRedemptionManager__UnsupportedToken(token);
        }

        VantaRedemptionManagerStorage storage $ = _getRedemptionStorage();
        if (!$.compliance.canRedeem(msg.sender)) revert VantaRedemptionManager__HolderNotVerified(msg.sender);
        if (!vantaToken.isWholeShares(amount)) revert VantaRedemptionManager__NotWholeShares(token, amount);

        requestId = ++$.requestCount;
        $.requests[requestId] = Request({
            holder: msg.sender,
            createdAt: uint64(block.timestamp),
            status: Status.PENDING,
            token: token,
            // forge-lint: disable-next-line(unsafe-typecast)
            amount: uint128(amount), // bounded above
            settlementRef: settlementRef
        });

        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        emit RedemptionRequested(
            requestId, msg.sender, token, amount, vantaToken.toShares(amount) / SHARE_PRECISION, settlementRef
        );
    }

    /// @notice Burns the escrowed tokens once the custodian has delivered the shares.
    /// @dev Shares delivered are computed now, so a split between request and processing is reflected.
    function processRedemption(uint256 requestId) external onlyRole(REDEMPTION_PROCESSOR_ROLE) nonReentrant {
        Request storage request = _pendingRequest(requestId);
        request.status = Status.PROCESSED;

        IVantaEquityToken vantaToken = IVantaEquityToken(request.token);
        uint256 sharesDelivered = vantaToken.toShares(request.amount) / SHARE_PRECISION;

        vantaToken.burnFromRedemption(request.amount);
        emit RedemptionProcessed(requestId, sharesDelivered);
    }

    /// @notice Rejects a request and returns the escrowed tokens to the holder.
    function rejectRedemption(uint256 requestId, bytes32 reason)
        external
        onlyRole(REDEMPTION_PROCESSOR_ROLE)
        nonReentrant
    {
        Request storage request = _pendingRequest(requestId);
        request.status = Status.REJECTED;

        IERC20(request.token).safeTransfer(request.holder, request.amount);
        emit RedemptionRejected(requestId, reason);
    }

    /// @notice Lets the holder reclaim tokens from a request left unprocessed past the cancel timeout.
    function cancelRedemption(uint256 requestId) external nonReentrant {
        Request storage request = _pendingRequest(requestId);
        if (msg.sender != request.holder) revert VantaRedemptionManager__NotRequestHolder(requestId, msg.sender);

        uint256 cancellableAt = request.createdAt + _getRedemptionStorage().cancelTimeout;
        if (block.timestamp < cancellableAt) revert VantaRedemptionManager__CancelTooEarly(requestId, cancellableAt);

        request.status = Status.CANCELLED;

        IERC20(request.token).safeTransfer(request.holder, request.amount);
        emit RedemptionCancelled(requestId);
    }

    function setCompliance(address newCompliance) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setCompliance(newCompliance);
    }

    function setCancelTimeout(uint256 newCancelTimeout) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setCancelTimeout(newCancelTimeout);
    }

    // ---------------------------------- internal ---------------------------------------- //

    function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    // ---------------------------------- private ----------------------------------------- //

    function _setCompliance(address newCompliance) private {
        _revertIfZeroAddress(newCompliance);
        _getRedemptionStorage().compliance = IVantaCompliance(newCompliance);
        emit ComplianceSet(newCompliance);
    }

    function _setCancelTimeout(uint256 newCancelTimeout) private {
        if (newCancelTimeout == 0) revert VantaRedemptionManager__ZeroCancelTimeout();
        _getRedemptionStorage().cancelTimeout = newCancelTimeout;
        emit CancelTimeoutSet(newCancelTimeout);
    }

    // ------------------------------- view & pure ---------------------------------------- //

    function getRequest(uint256 requestId) external view returns (Request memory) {
        return _getRedemptionStorage().requests[requestId];
    }

    function requestCount() external view returns (uint256) {
        return _getRedemptionStorage().requestCount;
    }

    function compliance() external view returns (address) {
        return address(_getRedemptionStorage().compliance);
    }

    function cancelTimeout() external view returns (uint256) {
        return _getRedemptionStorage().cancelTimeout;
    }

    // --------------------------------- helpers ------------------------------------------ //

    function _pendingRequest(uint256 requestId) private view returns (Request storage request) {
        request = _getRedemptionStorage().requests[requestId];
        if (request.status != Status.PENDING) revert VantaRedemptionManager__RequestNotPending(requestId);
    }

    function _revertIfZeroAddress(address account) private pure {
        if (account == address(0)) revert VantaRedemptionManager__ZeroAddress();
    }

    function _getRedemptionStorage() private pure returns (VantaRedemptionManagerStorage storage $) {
        assembly {
            $.slot := VANTA_REDEMPTION_MANAGER_STORAGE_LOCATION
        }
    }
}
