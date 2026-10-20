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

    function testInitializeCalledTwiceReverts() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        token.initialize("X", "X", "X", admin);
    }

    function testInitializeOnImplementationReverts() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize("X", "X", "X", admin);
    }

    function testInitializeZeroAdminReverts() public {
        bytes memory initData = abi.encodeCall(VantaEquityToken.initialize, ("X", "X", "X", address(0)));
        vm.expectRevert(VantaEquityToken.VantaEquityToken__ZeroAddress.selector);
        new BeaconProxy(address(beacon), initData);
    }

    function testInitializeEmptyTickerReverts() public {
        bytes memory initData = abi.encodeCall(VantaEquityToken.initialize, ("X", "X", "", admin));
        vm.expectRevert(VantaEquityToken.VantaEquityToken__EmptyTicker.selector);
        new BeaconProxy(address(beacon), initData);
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

    function testFuzzMintAnyAmountTracksSupply(uint256 amountA, uint256 amountB) public {
        amountA = bound(amountA, 1, type(uint128).max);
        amountB = bound(amountB, 1, type(uint128).max);
        _mintTo(alice, amountA);
        _mintTo(bob, amountB);
        assertEq(token.totalSupply(), amountA + amountB);
        assertEq(token.balanceOf(alice) + token.balanceOf(bob), token.totalSupply());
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
        assertTrue(token.hasRole(token.MINTER_ROLE(), minter));
    }

    function testUpgradeBeaconByNonOwnerReverts() public {
        VantaEquityTokenV2Mock v2 = new VantaEquityTokenV2Mock();
        vm.expectRevert();
        vm.prank(alice);
        beacon.upgradeTo(address(v2));
    }
}
