// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {VantaEquityToken} from "../src/VantaEquityToken.sol";

/// @dev Shared setup. Deploys the token behind a real UpgradeableBeacon + BeaconProxy from day one.
abstract contract BaseTest is Test {
    address internal admin = makeAddr("admin");
    address internal minter = makeAddr("minter");
    address internal pauser = makeAddr("pauser");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    VantaEquityToken internal implementation;
    UpgradeableBeacon internal beacon;
    VantaEquityToken internal token;

    bytes32 internal constant TRADE_REF = keccak256("NGX-TRADE-0001");

    function setUp() public virtual {
        implementation = new VantaEquityToken();
        beacon = new UpgradeableBeacon(address(implementation), admin);
        token = _deployTicker("Vanta Dangote Cement", "vDANGCEM", "DANGCEM");

        // Read role hashes into locals before pranking.
        bytes32 minterRole = token.MINTER_ROLE();
        bytes32 pauserRole = token.PAUSER_ROLE();
        vm.startPrank(admin);
        token.grantRole(minterRole, minter);
        token.grantRole(pauserRole, pauser);
        vm.stopPrank();
    }

    function _deployTicker(string memory tokenName, string memory tokenSymbol, string memory ticker)
        internal
        returns (VantaEquityToken)
    {
        bytes memory initData = abi.encodeCall(VantaEquityToken.initialize, (tokenName, tokenSymbol, ticker, admin));
        return VantaEquityToken(address(new BeaconProxy(address(beacon), initData)));
    }

    function _mintTo(address to, uint256 amount) internal {
        vm.prank(minter);
        token.mint(to, amount, TRADE_REF);
    }
}
