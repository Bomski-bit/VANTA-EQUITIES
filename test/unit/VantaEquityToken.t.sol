// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {BaseTest} from "../BaseTest.sol";
import {VantaEquityToken} from "../../src/VantaEquityToken.sol";
import {VantaEquityTokenV2Mock} from "../mocks/VantaEquityTokenV2Mock.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";

contract VantaEquityTokenTest is BaseTest {
    //////////////////////////////////////////////////////////////////////////////////////////
    //                               INITIALIZE
    //////////////////////////////////////////////////////////////////////////////////////////

    function testInitializeThroughProxySetsMetadataAndAdmin() public view {
        assertEq(token.name(), "Vanta Dangote Cement");
        assertEq(token.symbol(), "vDANGCEM");
        assertEq(token.ticker(), "DANGCEM");
        assertEq(token.decimals(), 18);
        assertTrue(token.hasRole(token.DEFAULT_ADMIN_ROLE(), admin));
    }

    function testInitializeThroughProxySetsLinkedContracts() public view {
        assertEq(token.attestationRegistry(), address(registry));
        assertEq(token.compliance(), address(compliance));
        assertEq(token.redemptionManager(), address(redemptionManager));
        assertEq(token.xNgn(), address(xNgn));
        assertEq(token.sharesPerToken(), 1e18);
    }

    function testInitializeCalledTwiceReverts() public {
        VantaEquityToken.TokenConfig memory config = _tokenConfig("X", "X", "X");
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        token.initialize(config);
    }

    function testInitializeOnImplementationReverts() public {
        VantaEquityToken.TokenConfig memory config = _tokenConfig("X", "X", "X");
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(config);
    }

    function testInitializeZeroAdminReverts() public {
        VantaEquityToken.TokenConfig memory config = _tokenConfig("X", "X", "X");
        config.admin = address(0);
        _expectInitializeRevert(config, VantaEquityToken.VantaEquityToken__ZeroAddress.selector);
    }

    function testInitializeZeroAttestationRegistryReverts() public {
        VantaEquityToken.TokenConfig memory config = _tokenConfig("X", "X", "X");
        config.attestationRegistry = address(0);
        _expectInitializeRevert(config, VantaEquityToken.VantaEquityToken__ZeroAddress.selector);
    }

    function testInitializeZeroComplianceReverts() public {
        VantaEquityToken.TokenConfig memory config = _tokenConfig("X", "X", "X");
        config.compliance = address(0);
        _expectInitializeRevert(config, VantaEquityToken.VantaEquityToken__ZeroAddress.selector);
    }

    function testInitializeZeroRedemptionManagerReverts() public {
        VantaEquityToken.TokenConfig memory config = _tokenConfig("X", "X", "X");
        config.redemptionManager = address(0);
        _expectInitializeRevert(config, VantaEquityToken.VantaEquityToken__ZeroAddress.selector);
    }

    function testInitializeZeroXNgnReverts() public {
        VantaEquityToken.TokenConfig memory config = _tokenConfig("X", "X", "X");
        config.xNgn = address(0);
        _expectInitializeRevert(config, VantaEquityToken.VantaEquityToken__ZeroAddress.selector);
    }

    function testInitializeEmptyTickerReverts() public {
        VantaEquityToken.TokenConfig memory config = _tokenConfig("X", "X", "");
        _expectInitializeRevert(config, VantaEquityToken.VantaEquityToken__EmptyTicker.selector);
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                  MINT
    //////////////////////////////////////////////////////////////////////////////////////////

    function testMintByMinterIncreasesBalanceAndSupply() public {
        _mintTo(alice, 100e18);
        assertEq(token.balanceOf(alice), 100e18);
        assertEq(token.totalSupply(), 100e18);
    }

    function testMintByMinterEmitsMinted() public {
        vm.expectEmit(true, true, false, true, address(token));
        emit VantaEquityToken.Minted(alice, 100e18, TRADE_REF);
        _mintTo(alice, 100e18);
    }

    function testMintByNonMinterReverts() public {
        bytes32 minterRole = token.MINTER_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, minterRole)
        );
        vm.prank(alice);
        token.mint(alice, 100e18, TRADE_REF);
    }

    function testMintToZeroAddressReverts() public {
        vm.expectRevert(VantaEquityToken.VantaEquityToken__ZeroAddress.selector);
        _mintTo(address(0), 100e18);
    }

    function testMintZeroAmountReverts() public {
        vm.expectRevert(VantaEquityToken.VantaEquityToken__ZeroAmount.selector);
        _mintTo(alice, 0);
    }

    function testMintWhilePausedReverts() public {
        vm.prank(pauser);
        token.pause();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        _mintTo(alice, 100e18);
    }

    function testMintToUnverifiedRecipientReverts() public {
        address stranger = makeAddr("stranger");
        vm.expectRevert(
            abi.encodeWithSelector(VantaEquityToken.VantaEquityToken__RecipientNotVerified.selector, stranger)
        );
        _mintTo(stranger, 100e18);
    }

    function testMintToRecipientWithExpiredKycReverts() public {
        vm.warp(KYC_EXPIRY);
        _attest(address(token), INITIAL_ATTESTED_SHARES); // keep the attestation fresh so only KYC fails
        vm.expectRevert(abi.encodeWithSelector(VantaEquityToken.VantaEquityToken__RecipientNotVerified.selector, alice));
        _mintTo(alice, 100e18);
    }

    function testFuzzMintAnyAmountTracksSupply(uint256 amountA, uint256 amountB) public {
        amountA = bound(amountA, 1, type(uint128).max);
        amountB = bound(amountB, 1, type(uint128).max);
        _attest(address(token), type(uint128).max);
        _mintTo(alice, amountA);
        _mintTo(bob, amountB);
        assertEq(token.totalSupply(), amountA + amountB);
        assertEq(token.balanceOf(alice) + token.balanceOf(bob), token.totalSupply());
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                          MINT: PROOF OF RESERVE
    //////////////////////////////////////////////////////////////////////////////////////////

    function testMintUpToAttestedReserveSucceeds() public {
        uint256 maxSupply = uint256(INITIAL_ATTESTED_SHARES) * 1e18;
        _mintTo(alice, maxSupply);
        assertEq(token.totalSupply(), maxSupply);
    }

    function testMintAboveAttestedReserveReverts() public {
        uint256 maxShares = uint256(INITIAL_ATTESTED_SHARES) * 1e18;
        vm.expectRevert(
            abi.encodeWithSelector(
                VantaEquityToken.VantaEquityToken__ExceedsAttestedReserve.selector, maxShares + 1, maxShares
            )
        );
        _mintTo(alice, maxShares + 1);
    }

    function testMintCumulativeSupplyAboveReserveReverts() public {
        uint256 maxShares = uint256(INITIAL_ATTESTED_SHARES) * 1e18;
        _mintTo(alice, maxShares - 10e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                VantaEquityToken.VantaEquityToken__ExceedsAttestedReserve.selector, maxShares + 1e18, maxShares
            )
        );
        _mintTo(bob, 11e18);
    }

    function testMintAfterAttestationExpiresReverts() public {
        (, uint256 asOf,) = registry.getLatest(address(token));
        vm.warp(asOf + MAX_ATTESTATION_AGE + 1);
        vm.expectRevert(abi.encodeWithSelector(VantaEquityToken.VantaEquityToken__StaleAttestation.selector, asOf));
        _mintTo(alice, 1e18);
    }

    function testMintAtExactMaxAttestationAgeSucceeds() public {
        (, uint256 asOf,) = registry.getLatest(address(token));
        vm.warp(asOf + MAX_ATTESTATION_AGE);
        _mintTo(alice, 1e18);
        assertEq(token.balanceOf(alice), 1e18);
    }

    function testMintWithNoAttestationReverts() public {
        VantaEquityToken unattested = _deployTicker("Vanta MTN Nigeria", "vMTNN", "MTNN");
        _grantTokenRoles(unattested);

        vm.expectRevert(abi.encodeWithSelector(VantaEquityToken.VantaEquityToken__StaleAttestation.selector, 0));
        vm.prank(minter);
        unattested.mint(alice, 1e18, TRADE_REF);
    }

    function testMintAfterReattestationAllowsMoreSupply() public {
        uint256 maxSupply = uint256(INITIAL_ATTESTED_SHARES) * 1e18;
        _mintTo(alice, maxSupply);
        _attest(address(token), INITIAL_ATTESTED_SHARES + 500);
        _mintTo(bob, 500e18);
        assertEq(token.totalSupply(), maxSupply + 500e18);
    }

    function testMintAfterReserveShortfallReverts() public {
        _mintTo(alice, 600_000e18);
        _attest(address(token), 500_000); // custodian now holds less than supply
        vm.expectRevert(
            abi.encodeWithSelector(
                VantaEquityToken.VantaEquityToken__ExceedsAttestedReserve.selector, 600_001e18, 500_000e18
            )
        );
        _mintTo(bob, 1e18);
    }

    function testMintByMinterWhoIsAlsoAttestorReverts() public {
        bytes32 attestorRole = registry.ATTESTOR_ROLE();
        vm.prank(admin);
        registry.grantRole(attestorRole, minter);

        vm.expectRevert(abi.encodeWithSelector(VantaEquityToken.VantaEquityToken__MinterIsAttestor.selector, minter));
        _mintTo(alice, 1e18);
    }

    function testFuzzMintAgainstAttestedReserveNeverExceedsIt(uint128 attestedShares, uint256 amount) public {
        attestedShares = uint128(bound(attestedShares, 1, type(uint64).max));
        amount = bound(amount, 1, type(uint128).max);
        _attest(address(token), attestedShares);

        uint256 maxShares = uint256(attestedShares) * 1e18;
        if (amount > maxShares) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    VantaEquityToken.VantaEquityToken__ExceedsAttestedReserve.selector, amount, maxShares
                )
            );
        }
        _mintTo(alice, amount);
        assertLe(token.totalSupply(), maxShares);
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                              PAUSE / UNPAUSE
    //////////////////////////////////////////////////////////////////////////////////////////

    function testPauseByPauserSetsPaused() public {
        vm.prank(pauser);
        token.pause();
        assertTrue(token.paused());
    }

    function testPauseByNonPauserReverts() public {
        bytes32 pauserRole = token.PAUSER_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, pauserRole)
        );
        vm.prank(alice);
        token.pause();
    }

    function testUnpauseByNonPauserReverts() public {
        vm.prank(pauser);
        token.pause();
        bytes32 pauserRole = token.PAUSER_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, pauserRole)
        );
        vm.prank(alice);
        token.unpause();
    }

    function testUnpauseAfterPauseRestoresTransfers() public {
        _mintTo(alice, 100e18);
        vm.startPrank(pauser);
        token.pause();
        token.unpause();
        vm.stopPrank();

        vm.prank(alice);
        assertTrue(token.transfer(bob, 40e18));
        assertEq(token.balanceOf(bob), 40e18);
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                                TRANSFERS
    //////////////////////////////////////////////////////////////////////////////////////////

    function testTransferWhenUnpausedMovesBalance() public {
        _mintTo(alice, 100e18);
        vm.prank(alice);
        assertTrue(token.transfer(bob, 30e18));
        assertEq(token.balanceOf(alice), 70e18);
        assertEq(token.balanceOf(bob), 30e18);
    }

    function testTransferWhilePausedReverts() public {
        _mintTo(alice, 100e18);
        vm.prank(pauser);
        token.pause();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vm.prank(alice);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        token.transfer(bob, 30e18);
    }

    function testTransferFromWhilePausedReverts() public {
        _mintTo(alice, 100e18);
        vm.prank(alice);
        token.approve(bob, 30e18);
        vm.prank(pauser);
        token.pause();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vm.prank(bob);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        token.transferFrom(alice, bob, 30e18);
    }

    //////////////////////////////////////////////////////////////////////////////////////////
    //                             BEACON UPGRADE
    //////////////////////////////////////////////////////////////////////////////////////////

    function testUpgradeBeaconToV2KeepsStateAndAddsBehaviour() public {
        _mintTo(alice, 100e18);
        VantaEquityToken second = _deployTicker("Vanta MTN Nigeria", "vMTNN", "MTNN");

        VantaEquityTokenV2Mock v2 = new VantaEquityTokenV2Mock();
        vm.prank(admin);
        beacon.upgradeTo(address(v2));

        // One upgrade reaches every ticker, and existing state survives.
        assertEq(VantaEquityTokenV2Mock(address(token)).version(), 2);
        assertEq(VantaEquityTokenV2Mock(address(second)).version(), 2);
        assertEq(token.balanceOf(alice), 100e18);
        assertEq(token.ticker(), "DANGCEM");
        assertEq(second.ticker(), "MTNN");
        assertEq(token.attestationRegistry(), address(registry));
        assertTrue(token.hasRole(token.MINTER_ROLE(), minter));
    }

    function testUpgradeBeaconByNonOwnerReverts() public {
        VantaEquityTokenV2Mock v2 = new VantaEquityTokenV2Mock();
        vm.expectRevert();
        vm.prank(alice);
        beacon.upgradeTo(address(v2));
    }

    // --------------------------------- helpers ------------------------------------------ //

    function _expectInitializeRevert(VantaEquityToken.TokenConfig memory config, bytes4 selector) internal {
        bytes memory initData = abi.encodeCall(VantaEquityToken.initialize, (config));
        vm.expectRevert(selector);
        new BeaconProxy(address(beacon), initData);
    }
}
