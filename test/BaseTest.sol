// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {VantaEquityToken} from "../src/VantaEquityToken.sol";
import {VantaAttestationRegistry} from "../src/VantaAttestationRegistry.sol";
import {VantaCompliance} from "../src/VantaCompliance.sol";
import {VantaRedemptionManager} from "../src/VantaRedemptionManager.sol";
import {MockXNGN} from "./mocks/MockXNGN.sol";

/// @dev Shared setup for unit tests.
///      - Token behind a real UpgradeableBeacon + BeaconProxy.
///      - Attestation registry, compliance and redemption manager behind ERC1967 (UUPS) proxies.
///      - MockXNGN stands in for Nexus xNGN.
///      - alice and bob are KYC-verified; the token starts with a fresh 1,000,000-share attestation.
abstract contract BaseTest is Test {
    address internal admin = makeAddr("admin");
    address internal minter = makeAddr("minter");
    address internal pauser = makeAddr("pauser");
    address internal attestor = makeAddr("attestor");
    address internal distributor = makeAddr("distributor");
    address internal corporateActions = makeAddr("corporateActions");
    address internal complianceAdmin = makeAddr("complianceAdmin");
    address internal processor = makeAddr("processor");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    VantaEquityToken internal implementation;
    UpgradeableBeacon internal beacon;
    VantaEquityToken internal token;

    VantaAttestationRegistry internal registryImplementation;
    VantaAttestationRegistry internal registry;
    VantaCompliance internal compliance;
    VantaRedemptionManager internal redemptionManager;
    MockXNGN internal xNgn;

    bytes32 internal constant TRADE_REF = keccak256("NGX-TRADE-0001");
    bytes32 internal constant REPORT_HASH = keccak256("CUSTODY-REPORT-0001");
    uint256 internal constant MAX_ATTESTATION_AGE = 3 days;
    uint256 internal constant CANCEL_TIMEOUT = 7 days;
    uint128 internal constant INITIAL_ATTESTED_SHARES = 1_000_000;
    uint256 internal constant START_TIME = 1_792_400_000; // Oct 2026
    uint64 internal constant KYC_EXPIRY = 1_823_936_000; // START_TIME + 365 days

    function setUp() public virtual {
        vm.warp(START_TIME);

        _deploySharedContracts();

        implementation = new VantaEquityToken();
        beacon = new UpgradeableBeacon(address(implementation), admin);
        token = _deployTicker("Vanta Dangote Cement", "vDANGCEM", "DANGCEM");

        _grantTokenRoles(token);
        _setUpCompliance();

        _attest(address(token), INITIAL_ATTESTED_SHARES);
    }

    // ---------------------------------- setup ------------------------------------------- //

    function _deploySharedContracts() internal {
        registryImplementation = new VantaAttestationRegistry();
        registry = VantaAttestationRegistry(
            address(
                new ERC1967Proxy(
                    address(registryImplementation),
                    abi.encodeCall(VantaAttestationRegistry.initialize, (admin, MAX_ATTESTATION_AGE))
                )
            )
        );

        compliance = VantaCompliance(
            address(
                new ERC1967Proxy(
                    address(new VantaCompliance()), abi.encodeCall(VantaCompliance.initialize, (admin, complianceAdmin))
                )
            )
        );

        redemptionManager = VantaRedemptionManager(
            address(
                new ERC1967Proxy(
                    address(new VantaRedemptionManager()),
                    abi.encodeCall(
                        VantaRedemptionManager.initialize, (admin, processor, address(compliance), CANCEL_TIMEOUT)
                    )
                )
            )
        );

        xNgn = new MockXNGN();

        bytes32 attestorRole = registry.ATTESTOR_ROLE();
        vm.prank(admin);
        registry.grantRole(attestorRole, attestor);
    }

    /// @dev Read role hashes into locals before pranking (prank is consumed by intermediate calls).
    function _grantTokenRoles(VantaEquityToken target) internal {
        bytes32 minterRole = target.MINTER_ROLE();
        bytes32 pauserRole = target.PAUSER_ROLE();
        bytes32 distributorRole = target.DISTRIBUTOR_ROLE();
        bytes32 corporateActionsRole = target.CORPORATE_ACTIONS_ROLE();

        vm.startPrank(admin);
        target.grantRole(minterRole, minter);
        target.grantRole(pauserRole, pauser);
        target.grantRole(distributorRole, distributor);
        target.grantRole(corporateActionsRole, corporateActions);
        vm.stopPrank();
    }

    function _setUpCompliance() internal {
        vm.startPrank(complianceAdmin);
        compliance.setVerified(alice, KYC_EXPIRY);
        compliance.setVerified(bob, KYC_EXPIRY);
        compliance.setProtocolAllowed(address(redemptionManager), true);
        vm.stopPrank();
    }

    // --------------------------------- helpers ------------------------------------------ //

    function _tokenConfig(string memory tokenName, string memory tokenSymbol, string memory ticker)
        internal
        view
        returns (VantaEquityToken.TokenConfig memory)
    {
        return VantaEquityToken.TokenConfig({
            name: tokenName,
            symbol: tokenSymbol,
            ticker: ticker,
            admin: admin,
            attestationRegistry: address(registry),
            compliance: address(compliance),
            redemptionManager: address(redemptionManager),
            xNgn: address(xNgn)
        });
    }

    function _deployTicker(string memory tokenName, string memory tokenSymbol, string memory ticker)
        internal
        returns (VantaEquityToken)
    {
        bytes memory initData =
            abi.encodeCall(VantaEquityToken.initialize, (_tokenConfig(tokenName, tokenSymbol, ticker)));
        return VantaEquityToken(address(new BeaconProxy(address(beacon), initData)));
    }

    function _mintTo(address to, uint256 amount) internal {
        vm.prank(minter);
        token.mint(to, amount, TRADE_REF);
    }

    /// @dev Posts an attestation dated "now". Advances time by 1s first so asOf always increases.
    function _attest(address forToken, uint128 shares) internal {
        vm.warp(block.timestamp + 1);
        vm.prank(attestor);
        registry.postAttestation(forToken, shares, uint64(block.timestamp), REPORT_HASH);
    }
}
