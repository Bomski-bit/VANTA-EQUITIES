// SPDX-License-Identifier: MIT

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//    PROJECT:    Vanta Equities                                              //
//    CONTRACT:   VantaEquityToken.sol                                        //
//    AUTHOR:     Bomski-bit                                                  //
//    DATE:       2026                                                        //
//                                                                            //
//    DESCRIPTION:                                                            //
//    Per-ticker ERC-20 representing NGX shares held by a custodian,          //
//    deployed behind a BeaconProxy (one per ticker).                         //
//    - Mints only against a fresh attestation covering the new supply        //
//    - KYC via a pluggable compliance module (mint, redeem, transfers)       //
//    - Burns only through the redemption manager                             //
//    - Splits change sharesPerToken; balances never rebase                   //
//    - Dividends in xNGN: entitlement recorded at the qualification date,    //
//      funded on payment day, net of withholding tax, claimable per holder   //
//    - Protocol-held balances can route their dividends to a treasury        //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

pragma solidity 0.8.35;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IVantaAttestation} from "./interfaces/IVantaAttestation.sol";
import {IVantaCompliance} from "./interfaces/IVantaCompliance.sol";

/// @title VantaEquityToken
/// @notice ERC-20 representing custodian-held shares of a single NGX-listed company.
/// @dev Beacon implementation. All Vanta-specific state lives in an ERC-7201 namespace so the
///      layout can grow safely across beacon upgrades. Only append fields to the storage struct.
contract VantaEquityToken is ERC20Upgradeable, AccessControlUpgradeable, PausableUpgradeable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 ERRORS
    //////////////////////////////////////////////////////////////////////////////////////////

    error VantaEquityToken__ZeroAddress();
    error VantaEquityToken__ZeroAmount();
    error VantaEquityToken__EmptyTicker();
    error VantaEquityToken__StaleAttestation(uint256 asOf);
    error VantaEquityToken__ExceedsAttestedReserve(uint256 requiredShares, uint256 attestedShares);
    error VantaEquityToken__RecipientNotVerified(address account);
    error VantaEquityToken__MinterIsAttestor(address account);
    error VantaEquityToken__TransferNotAllowed(address from, address to);
    error VantaEquityToken__NotRedemptionManager(address caller);
    error VantaEquityToken__InvalidSplitRatio(uint256 numerator, uint256 denominator);
    error VantaEquityToken__UnfundedDividendExists(uint256 dividendId);
    error VantaEquityToken__InvalidWithholdingTax(uint256 whtBps);
    error VantaEquityToken__InvalidFundingDeadline(uint256 fundingDeadline);
    error VantaEquityToken__NoSupply();
    error VantaEquityToken__DividendTooSmall();
    error VantaEquityToken__NotTheUnfundedDividend(uint256 dividendId);
    error VantaEquityToken__DividendNotOverdue(uint256 dividendId);
    error VantaEquityToken__NothingToClaim();

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             TYPE DECLARATIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @notice Everything a new ticker token needs at deployment.
    struct TokenConfig {
        string name;
        string symbol;
        string ticker;
        address admin;
        address attestationRegistry;
        address compliance;
        address redemptionManager;
        address xNgn;
    }

    /// @notice One dividend declaration. Amounts are in xNGN (18 decimals).
    struct Dividend {
        uint128 grossPerShare;
        uint128 netPerToken;
        uint256 netTotal;
        uint128 sharesPerTokenAtRecord;
        uint64 recordedAt;
        uint64 fundingDeadline;
        uint16 whtBps;
        bool funded;
    }

    /// @notice Per-account dividend bookkeeping.
    /// @dev `owedPending` belongs to `pendingDividendId` and becomes claimable once that dividend is funded.
    struct AccountDividends {
        uint256 rewardPerTokenPaid;
        uint256 owedFunded;
        uint256 owedPending;
        uint256 pendingDividendId;
    }

    /// @custom:storage-location erc7201:vanta.storage.VantaEquityToken
    struct VantaEquityTokenStorage {
        string ticker;
        IVantaAttestation attestationRegistry;
        IVantaCompliance compliance;
        address redemptionManager;
        IERC20 xNgn;
        uint256 sharesPerToken;
        uint256 rewardPerToken;
        uint256 rewardPerTokenBeforeUnfunded;
        uint256 unfundedDividendId;
        uint256 dividendCount;
        mapping(uint256 dividendId => Dividend) dividends;
        mapping(address account => AccountDividends) accounts;
        mapping(address holder => address recipient) dividendRecipient;
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              STATE VARIABLES
    //////////////////////////////////////////////////////////////////////////////////////////

    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant DISTRIBUTOR_ROLE = keccak256("DISTRIBUTOR_ROLE");
    bytes32 public constant CORPORATE_ACTIONS_ROLE = keccak256("CORPORATE_ACTIONS_ROLE");

    /// @dev Fixed-point base for shares and sharesPerToken.
    uint256 private constant SHARE_PRECISION = 1e18;
    /// @dev Fixed-point base for the dividend accumulator.
    uint256 private constant ACCUMULATOR_PRECISION = 1e27;
    uint256 private constant BPS = 10_000;
    /// @dev Upper bound on withholding tax a dividend can declare (Nigerian WHT is 10%).
    uint256 private constant MAX_WHT_BPS = 3_000;
    /// @dev A single split or reverse split may change the ratio by at most this factor.
    uint256 private constant MAX_SPLIT_FACTOR = 100;

    /// @dev keccak256(abi.encode(uint256(keccak256("vanta.storage.VantaEquityToken")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VANTA_EQUITY_TOKEN_STORAGE_LOCATION =
        0x6387908986d0ef985e33f49a7f79cc74e50988456cea6ee9d443b116f9cc1d00;

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 EVENTS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @notice `tradeRef` links the mint to the custodian's NGX purchase.
    event Minted(address indexed to, uint256 amount, bytes32 indexed tradeRef);
    event RedemptionBurned(uint256 amount, uint256 shares);
    event SplitExecuted(uint256 oldSharesPerToken, uint256 newSharesPerToken, uint256 numerator, uint256 denominator);
    event DividendRecorded(
        uint256 indexed dividendId,
        uint256 grossPerShare,
        uint256 whtBps,
        uint256 netPerToken,
        uint256 netTotal,
        uint256 fundingDeadline
    );
    event DividendFunded(uint256 indexed dividendId, uint256 netTotal);
    event DividendFundingOverdue(uint256 indexed dividendId, uint256 fundingDeadline);
    event DividendClaimed(address indexed account, uint256 amount);
    event DividendRecipientSet(address indexed holder, address indexed recipient);
    event AttestationRegistrySet(address indexed attestationRegistry);
    event ComplianceSet(address indexed compliance);
    event RedemptionManagerSet(address indexed redemptionManager);

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                 FUNCTIONS
    //////////////////////////////////////////////////////////////////////////////////////////

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes a ticker's token. Called once, through the BeaconProxy.
    /// @param config Name, symbol, ticker, admin and the addresses of the contracts the token uses.
    function initialize(TokenConfig calldata config) external initializer {
        _revertIfZeroAddress(config.admin);
        _revertIfZeroAddress(config.attestationRegistry);
        _revertIfZeroAddress(config.compliance);
        _revertIfZeroAddress(config.redemptionManager);
        _revertIfZeroAddress(config.xNgn);
        if (bytes(config.ticker).length == 0) revert VantaEquityToken__EmptyTicker();

        __ERC20_init(config.name, config.symbol);
        __AccessControl_init();
        __Pausable_init();

        VantaEquityTokenStorage storage $ = _getVantaStorage();
        $.ticker = config.ticker;
        $.attestationRegistry = IVantaAttestation(config.attestationRegistry);
        $.compliance = IVantaCompliance(config.compliance);
        $.redemptionManager = config.redemptionManager;
        $.xNgn = IERC20(config.xNgn);
        $.sharesPerToken = SHARE_PRECISION;

        _grantRole(DEFAULT_ADMIN_ROLE, config.admin);
    }

    // ---------------------------------- external ---------------------------------------- //

    // ── Supply ── //

    /// @notice Mints tokens against shares the custodian has bought on NGX.
    /// @dev Reverts unless the recipient passes compliance, the caller cannot attest, and the latest
    ///      attestation is fresh and covers the shares the new supply represents.
    /// @param to Recipient (must be KYC-verified).
    /// @param amount Token amount (18 decimals).
    /// @param tradeRef Off-chain reference to the custodian's purchase.
    function mint(address to, uint256 amount, bytes32 tradeRef) external onlyRole(MINTER_ROLE) {
        _revertIfZeroAddress(to);
        if (amount == 0) revert VantaEquityToken__ZeroAmount();

        VantaEquityTokenStorage storage $ = _getVantaStorage();
        if (!$.compliance.canMint(to)) revert VantaEquityToken__RecipientNotVerified(to);

        IVantaAttestation registry = $.attestationRegistry;
        if (registry.hasRole(registry.ATTESTOR_ROLE(), msg.sender)) {
            revert VantaEquityToken__MinterIsAttestor(msg.sender);
        }

        (uint256 attestedShares, uint256 asOf, bool isFresh) = registry.getLatest(address(this));
        if (!isFresh) revert VantaEquityToken__StaleAttestation(asOf);

        uint256 requiredShares =
            Math.mulDiv(totalSupply() + amount, $.sharesPerToken, SHARE_PRECISION, Math.Rounding.Ceil);
        uint256 maxShares = attestedShares * SHARE_PRECISION;
        if (requiredShares > maxShares) revert VantaEquityToken__ExceedsAttestedReserve(requiredShares, maxShares);

        _mint(to, amount);
        emit Minted(to, amount, tradeRef);
    }

    /// @notice Burns tokens the redemption manager holds in escrow once the custodian has settled.
    function burnFromRedemption(uint256 amount) external {
        VantaEquityTokenStorage storage $ = _getVantaStorage();
        if (msg.sender != $.redemptionManager) revert VantaEquityToken__NotRedemptionManager(msg.sender);
        if (amount == 0) revert VantaEquityToken__ZeroAmount();

        _burn(msg.sender, amount);
        emit RedemptionBurned(amount, toShares(amount));
    }

    // ── Pausing ──

    /// @notice Halts all token movement for this ticker (used around corporate actions).
    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    /// @notice Resumes token movement.
    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    // ── Corporate actions ──

    /// @notice Applies a stock split (e.g. 2:1) or reverse split (e.g. 1:10) to the share multiplier.
    /// @dev Balances never change. The ticker must be paused so the oracle can be updated with the
    ///      post-split price before trading resumes.
    function executeSplit(uint256 numerator, uint256 denominator) external onlyRole(CORPORATE_ACTIONS_ROLE) whenPaused {
        if (
            numerator == 0 || denominator == 0 || numerator > denominator * MAX_SPLIT_FACTOR
                || denominator > numerator * MAX_SPLIT_FACTOR
        ) revert VantaEquityToken__InvalidSplitRatio(numerator, denominator);

        VantaEquityTokenStorage storage $ = _getVantaStorage();
        uint256 oldSharesPerToken = $.sharesPerToken;
        uint256 newSharesPerToken = Math.mulDiv(oldSharesPerToken, numerator, denominator);
        if (newSharesPerToken == 0) revert VantaEquityToken__InvalidSplitRatio(numerator, denominator);

        $.sharesPerToken = newSharesPerToken;
        emit SplitExecuted(oldSharesPerToken, newSharesPerToken, numerator, denominator);
    }

    /// @notice Routes `holder`'s future dividends to `recipient` (e.g. a pool or vault to its treasury).
    /// @dev Settles the holder first, so dividends accrued so far go to the previous recipient.
    ///      Pass address(0) as `recipient` to stop routing.
    function setDividendRecipient(address holder, address recipient) external onlyRole(CORPORATE_ACTIONS_ROLE) {
        _revertIfZeroAddress(holder);

        VantaEquityTokenStorage storage $ = _getVantaStorage();
        _settle($, holder);
        $.dividendRecipient[holder] = recipient;
        emit DividendRecipientSet(holder, recipient);
    }

    // ── Dividends ──

    /// @notice Fixes dividend entitlement for current holders at the qualification date.
    /// @dev Holders at this moment are entitled; anyone who acquires tokens afterwards is not.
    ///      Only one dividend may be unfunded at a time. Pause the ticker around this call to close
    ///      the front-running window.
    /// @param grossPerShare Declared dividend per share before tax, in xNGN (18 decimals).
    /// @param whtBps Withholding tax deducted at source, in basis points (1000 = 10%).
    /// @param fundingDeadline Latest time the custodian is expected to fund the dividend.
    /// @return dividendId The new dividend's id.
    function recordEntitlement(uint128 grossPerShare, uint16 whtBps, uint64 fundingDeadline)
        external
        onlyRole(DISTRIBUTOR_ROLE)
        returns (uint256 dividendId)
    {
        VantaEquityTokenStorage storage $ = _getVantaStorage();
        if ($.unfundedDividendId != 0) revert VantaEquityToken__UnfundedDividendExists($.unfundedDividendId);
        if (grossPerShare == 0) revert VantaEquityToken__ZeroAmount();
        if (whtBps > MAX_WHT_BPS) revert VantaEquityToken__InvalidWithholdingTax(whtBps);
        if (fundingDeadline <= block.timestamp) revert VantaEquityToken__InvalidFundingDeadline(fundingDeadline);

        uint256 supply = totalSupply();
        if (supply == 0) revert VantaEquityToken__NoSupply();

        uint256 netPerShare = uint256(grossPerShare) * (BPS - whtBps) / BPS;
        uint256 netPerToken = Math.mulDiv(netPerShare, $.sharesPerToken, SHARE_PRECISION);
        if (netPerToken == 0) revert VantaEquityToken__DividendTooSmall();

        // Rounded up so the funded amount always covers every holder's rounded-down claim.
        uint256 netTotal = Math.mulDiv(netPerToken, supply, SHARE_PRECISION, Math.Rounding.Ceil);

        dividendId = ++$.dividendCount;
        $.dividends[dividendId] = Dividend({
            grossPerShare: grossPerShare,
            netPerToken: SafeCast.toUint128(netPerToken),
            netTotal: netTotal,
            sharesPerTokenAtRecord: SafeCast.toUint128($.sharesPerToken),
            recordedAt: uint64(block.timestamp),
            fundingDeadline: fundingDeadline,
            whtBps: whtBps,
            funded: false
        });

        $.rewardPerTokenBeforeUnfunded = $.rewardPerToken;
        $.rewardPerToken += netPerToken * (ACCUMULATOR_PRECISION / SHARE_PRECISION);
        $.unfundedDividendId = dividendId;

        emit DividendRecorded(dividendId, grossPerShare, whtBps, netPerToken, netTotal, fundingDeadline);
    }

    /// @notice Pulls the dividend's net total in xNGN from the caller and makes it claimable.
    function fundDividend(uint256 dividendId) external onlyRole(DISTRIBUTOR_ROLE) nonReentrant {
        VantaEquityTokenStorage storage $ = _getVantaStorage();
        if (dividendId == 0 || dividendId != $.unfundedDividendId) {
            revert VantaEquityToken__NotTheUnfundedDividend(dividendId);
        }

        Dividend storage dividend = $.dividends[dividendId];
        dividend.funded = true;
        $.unfundedDividendId = 0;

        $.xNgn.safeTransferFrom(msg.sender, address(this), dividend.netTotal);
        emit DividendFunded(dividendId, dividend.netTotal);
    }

    /// @notice Emits `DividendFundingOverdue` if the unfunded dividend has passed its deadline.
    /// @dev Anyone can call it, so monitoring does not depend on the distributor.
    function checkOverdue(uint256 dividendId) external {
        Dividend storage dividend = _getVantaStorage().dividends[dividendId];
        if (dividend.recordedAt == 0 || dividend.funded || block.timestamp <= dividend.fundingDeadline) {
            revert VantaEquityToken__DividendNotOverdue(dividendId);
        }
        emit DividendFundingOverdue(dividendId, dividend.fundingDeadline);
    }

    /// @notice Claims the caller's funded dividends in xNGN.
    /// @dev Works while paused, so holders can always collect what they are owed.
    function claim() external nonReentrant returns (uint256 amount) {
        VantaEquityTokenStorage storage $ = _getVantaStorage();
        _settle($, msg.sender);

        AccountDividends storage account = $.accounts[msg.sender];
        amount = account.owedFunded;
        if (amount == 0) revert VantaEquityToken__NothingToClaim();

        account.owedFunded = 0;
        $.xNgn.safeTransfer(msg.sender, amount);
        emit DividendClaimed(msg.sender, amount);
    }

    /// @notice Claims `account`'s funded dividends in xNGN. Anyone can call it.
    /// @dev Claims the funded dividends for a specific account.
    function claimFor(address account) external nonReentrant {
        VantaEquityTokenStorage storage $ = _getVantaStorage();
        _settle($, account);

        uint256 amount = $.accounts[account].owedFunded;
        if (amount == 0) revert VantaEquityToken__NothingToClaim();

        $.accounts[account].owedFunded = 0;
        $.xNgn.safeTransfer(account, amount); // always sent to `account`, never to msg.sender
        emit DividendClaimed(account, amount);
    }

    /// @notice Checkpoints `account`'s accrued dividends. Anyone can call it.
    /// @dev Lets a treasury pull in dividends routed from holders that have not moved tokens recently.
    function settle(address account) external {
        _settle(_getVantaStorage(), account);
    }

    // ── Configuration ──

    function setAttestationRegistry(address newAttestationRegistry) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _revertIfZeroAddress(newAttestationRegistry);
        _getVantaStorage().attestationRegistry = IVantaAttestation(newAttestationRegistry);
        emit AttestationRegistrySet(newAttestationRegistry);
    }

    function setCompliance(address newCompliance) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _revertIfZeroAddress(newCompliance);
        _getVantaStorage().compliance = IVantaCompliance(newCompliance);
        emit ComplianceSet(newCompliance);
    }

    /// @dev Tokens escrowed in the previous manager can no longer be burned by it.
    function setRedemptionManager(address newRedemptionManager) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _revertIfZeroAddress(newRedemptionManager);
        _getVantaStorage().redemptionManager = newRedemptionManager;
        emit RedemptionManagerSet(newRedemptionManager);
    }

    // ---------------------------------- public ------------------------------------------ //

    /// @notice Shares (18 decimals) represented by `tokens`, rounded down.
    function toShares(uint256 tokens) public view returns (uint256) {
        return Math.mulDiv(tokens, _getVantaStorage().sharesPerToken, SHARE_PRECISION);
    }

    // ---------------------------------- internal ---------------------------------------- //

    /// @dev Single choke point for every balance change. Order matters:
    ///      pause check → transfer compliance → dividend settlement for both sides → balances.
    function _update(address from, address to, uint256 value) internal override {
        _requireNotPaused();

        VantaEquityTokenStorage storage $ = _getVantaStorage();
        if (from != address(0) && to != address(0) && !$.compliance.canTransfer(from, to)) {
            revert VantaEquityToken__TransferNotAllowed(from, to);
        }

        if (from != address(0)) _settle($, from);
        if (to != address(0)) _settle($, to);

        super._update(from, to, value);
    }

    // ---------------------------------- private ----------------------------------------- //

    /// @dev Moves everything `account` has accrued since its last checkpoint into its (or its
    ///      routed recipient's) owed balances. Accrual from the single unfunded dividend goes to
    ///      `owedPending`; everything else is immediately claimable.
    function _settle(VantaEquityTokenStorage storage $, address account) private {
        AccountDividends storage accountDividends = $.accounts[account];
        _promotePending($, accountDividends);

        uint256 currentRewardPerToken = $.rewardPerToken;
        uint256 paid = accountDividends.rewardPerTokenPaid;
        if (paid == currentRewardPerToken) return;

        accountDividends.rewardPerTokenPaid = currentRewardPerToken;

        uint256 balance = balanceOf(account);
        if (balance == 0) return;

        uint256 currentUnfundedId = $.unfundedDividendId;
        uint256 fundedPart;
        uint256 pendingPart;
        if (currentUnfundedId == 0) {
            fundedPart = Math.mulDiv(balance, currentRewardPerToken - paid, ACCUMULATOR_PRECISION);
        } else {
            // paid < currentRewardPerToken here, and only the latest dividend can be unfunded, so the
            // account's checkpoint is at or before the unfunded dividend.
            uint256 beforeUnfunded = $.rewardPerTokenBeforeUnfunded;
            fundedPart = Math.mulDiv(balance, beforeUnfunded - paid, ACCUMULATOR_PRECISION);
            pendingPart = Math.mulDiv(balance, currentRewardPerToken - beforeUnfunded, ACCUMULATOR_PRECISION);
        }

        address recipient = $.dividendRecipient[account];
        AccountDividends storage target = accountDividends;
        if (recipient != address(0)) {
            target = $.accounts[recipient];
            _promotePending($, target);
        }

        target.owedFunded += fundedPart;
        if (pendingPart != 0) {
            target.owedPending += pendingPart;
            target.pendingDividendId = currentUnfundedId;
        }
    }

    /// @dev Pending entitlement becomes claimable once its dividend has been funded.
    function _promotePending(VantaEquityTokenStorage storage $, AccountDividends storage accountDividends) private {
        uint256 pendingDividendId = accountDividends.pendingDividendId;
        if (pendingDividendId == 0 || !$.dividends[pendingDividendId].funded) return;

        accountDividends.owedFunded += accountDividends.owedPending;
        accountDividends.owedPending = 0;
        accountDividends.pendingDividendId = 0;
    }

    // ------------------------------- view & pure ---------------------------------------- //

    /// @notice Funded xNGN `account` could claim right now.
    /// @dev For a treasury receiving routed dividends, this only includes holders already settled.
    function claimable(address account) external view returns (uint256 amount) {
        VantaEquityTokenStorage storage $ = _getVantaStorage();
        AccountDividends storage accountDividends = $.accounts[account];

        amount = accountDividends.owedFunded;
        uint256 pendingDividendId = accountDividends.pendingDividendId;
        if (pendingDividendId != 0 && $.dividends[pendingDividendId].funded) amount += accountDividends.owedPending;

        if ($.dividendRecipient[account] != address(0)) return amount;

        uint256 fundedRewardPerToken = $.unfundedDividendId == 0 ? $.rewardPerToken : $.rewardPerTokenBeforeUnfunded;
        uint256 paid = accountDividends.rewardPerTokenPaid;
        if (fundedRewardPerToken > paid) {
            amount += Math.mulDiv(balanceOf(account), fundedRewardPerToken - paid, ACCUMULATOR_PRECISION);
        }
    }

    /// @notice xNGN `account` is entitled to from the unfunded dividend (claimable once funded).
    function pendingEntitlement(address account) external view returns (uint256 amount) {
        VantaEquityTokenStorage storage $ = _getVantaStorage();
        AccountDividends storage accountDividends = $.accounts[account];

        uint256 pendingDividendId = accountDividends.pendingDividendId;
        if (pendingDividendId != 0 && !$.dividends[pendingDividendId].funded) amount = accountDividends.owedPending;

        if ($.unfundedDividendId == 0 || $.dividendRecipient[account] != address(0)) return amount;

        uint256 beforeUnfunded = $.rewardPerTokenBeforeUnfunded;
        if (accountDividends.rewardPerTokenPaid <= beforeUnfunded) {
            amount += Math.mulDiv(balanceOf(account), $.rewardPerToken - beforeUnfunded, ACCUMULATOR_PRECISION);
        }
    }

    /// @notice Tokens needed to represent `shares` (18 decimals), rounded down.
    function toTokens(uint256 shares) external view returns (uint256) {
        return Math.mulDiv(shares, SHARE_PRECISION, _getVantaStorage().sharesPerToken);
    }

    /// @notice Shares (18 decimals) the whole supply represents, rounded up.
    function totalShares() external view returns (uint256) {
        return Math.mulDiv(totalSupply(), _getVantaStorage().sharesPerToken, SHARE_PRECISION, Math.Rounding.Ceil);
    }

    /// @notice True if `tokens` converts to a whole number of shares (required for redemption).
    function isWholeShares(uint256 tokens) external view returns (bool) {
        return mulmod(tokens, _getVantaStorage().sharesPerToken, SHARE_PRECISION * SHARE_PRECISION) == 0;
    }

    function sharesPerToken() external view returns (uint256) {
        return _getVantaStorage().sharesPerToken;
    }

    function ticker() external view returns (string memory) {
        return _getVantaStorage().ticker;
    }

    function attestationRegistry() external view returns (address) {
        return address(_getVantaStorage().attestationRegistry);
    }

    function compliance() external view returns (address) {
        return address(_getVantaStorage().compliance);
    }

    function redemptionManager() external view returns (address) {
        return _getVantaStorage().redemptionManager;
    }

    function xNgn() external view returns (address) {
        return address(_getVantaStorage().xNgn);
    }

    function getDividend(uint256 dividendId) external view returns (Dividend memory) {
        return _getVantaStorage().dividends[dividendId];
    }

    function dividendCount() external view returns (uint256) {
        return _getVantaStorage().dividendCount;
    }

    /// @notice The dividend awaiting funding, or 0 if none.
    function unfundedDividendId() external view returns (uint256) {
        return _getVantaStorage().unfundedDividendId;
    }

    function rewardPerToken() external view returns (uint256) {
        return _getVantaStorage().rewardPerToken;
    }

    function dividendRecipient(address holder) external view returns (address) {
        return _getVantaStorage().dividendRecipient[holder];
    }

    function getAccountDividends(address account) external view returns (AccountDividends memory) {
        return _getVantaStorage().accounts[account];
    }

    // --------------------------------- helpers ------------------------------------------ //

    function _revertIfZeroAddress(address account) private pure {
        if (account == address(0)) revert VantaEquityToken__ZeroAddress();
    }

    function _getVantaStorage() private pure returns (VantaEquityTokenStorage storage $) {
        assembly {
            $.slot := VANTA_EQUITY_TOKEN_STORAGE_LOCATION
        }
    }
}
