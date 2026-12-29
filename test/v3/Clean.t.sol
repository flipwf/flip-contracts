// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base} from "./Base.t.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";
import {PoolLauncherV3} from "contracts/v3/PoolLauncherV3.sol";
import {PlainToken} from "contracts/v3/PlainToken.sol";
import {TaxToken} from "contracts/v3/TaxToken.sol";
import {LaunchPad} from "contracts/LaunchPad.sol";
import {PoolRouterV2} from "contracts/PoolRouterV2.sol";
import {RouterShim} from "../Shims.sol";

/**
 * What V3 is for: nothing on it can be stopped by its owner, a token is only
 * a token, and the site's router for finished tokens accepts it.
 */
contract V3CleanTest is Base {
    PoolLauncherV3 internal L;
    address internal shim;
    address internal owner = address(this);

    function setUp() public override {
        super.setUp();
        bytes memory init = abi.encodePacked(
            vm.parseBytes(vm.readFile("test/fixtures/UniswapV2Factory.hex")), abi.encode(address(0)));
        address f;
        assembly { f := create(0, add(init, 0x20), mload(init)) }
        shim = address(new RouterShim(f));
        LaunchPadV3.Params memory p = LaunchPadV3.Params({
            curveSupply: CURVE_SUPPLY, lpSupply: LP_SUPPLY, floorVBase: FLOOR_V_BASE,
            protocolFeeBps: PROTOCOL_FEE_BPS, creatorFeeBps: CREATOR_FEE_BPS,
            maxCreatorFeeBps: MAX_CREATOR_FEE_BPS, referrerShareBps: REFERRER_SHARE_BPS,
            migrationFeeBps: MIGRATION_FEE_BPS, snipeTaxBps: SNIPE_TAX_BPS, snipeWindow: SNIPE_WINDOW,
            minCurveSeconds: MIN_CURVE_SECONDS, walletCapBps: 300
        });
        pad = new LaunchPadV3(shim, weth, feeRecipient, p, 0.1 ether, 0);
        pad.setRaiseBounds(1, type(uint128).max);
        L = new PoolLauncherV3(f, weth, feeRecipient, 0.01 ether, 50, owner);
    }

    function _has(address c, string memory sig) internal returns (bool ok) {
        (ok,) = c.call(abi.encodePacked(bytes4(keccak256(bytes(sig))), uint256(1), uint256(1)));
    }

    /// The code has no such function at all: not for the owner either.
    function test_nothing_can_be_paused() public {
        address c = launch("A", "A");
        L.setTax(100, 5000);
        address x = L.launch{value: 1 ether}("B", "B", "", 0, 0);
        L.setTax(0, 5000);
        address pl = L.launch{value: 1 ether}("C", "C", "", 0, 0);
        address[5] memory all = [address(pad), address(L), c, x, pl];
        string[10] memory sigs = ["setPaused(bool)", "paused()", "pause()", "unpause()", "setBlacklist(address,bool)",
            "blacklist(address)", "mint(address,uint256)", "enableTrading()", "setTradingEnabled(bool)", "setMaxTxAmount(uint256)"];
        for (uint256 i; i < all.length; ++i) {
            for (uint256 k; k < sigs.length; ++k) assertFalse(_has(all[i], sigs[k]), sigs[k]);
        }
        for (uint256 i = 2; i < all.length; ++i) {
            assertFalse(_has(all[i], "owner()"), "a token has no owner");
            assertFalse(_has(all[i], "transferOwnership(address)"), "a token has no owner");
            assertFalse(_has(all[i], "initialize(string,string,uint256,address)"), "set up in the constructor");
        }
    }

    /// Every token is a complete contract, and all of one kind carry the very
    /// same code: once one is verified, explorers match the rest to it.
    function test_tokens_are_full_and_identical_contracts() public {
        address a = launch("Alpha", "A");
        address b = launch("A much longer name than the first one had", "LONGER");
        assertEq(a.codehash, b.codehash);
        _sameCode(a.code, address(new CurveToken("T", "T", 1, alice, pad.factory(), weth)).code);
        address p = L.launch{value: 1 ether}("Pool", "PL", "", 0, 0);
        address q = L.launch{value: 2 ether}("Another pool coin with a longer name", "PL2", "", 0, 0);
        assertEq(p.codehash, q.codehash);
        _sameCode(p.code, address(new PlainToken("T", "T", 1, alice)).code);
    }

    /// Equal but for the 53-byte metadata tail, which names the source file's
    /// path and so differs between how this test and the launchpad import it.
    function _sameCode(bytes memory a, bytes memory b) internal pure {
        assertEq(a.length, b.length, "same size");
        for (uint256 i; i < a.length - 53; ++i) assertEq(a[i], b[i]);
    }

    /// Opening is one way: called again, by the only one who can, it stays open.
    function test_pair_opens_for_good() public {
        address t = launch("Open", "OPEN");
        vm.expectRevert(CurveToken.NotLaunchpad.selector);
        CurveToken(t).openPair();
        vm.expectRevert(CurveToken.NotLaunchpad.selector);
        CurveToken(t).openPairWithSnapshot();
        graduate(t);
        assertTrue(CurveToken(t).pairOpen());
        vm.startPrank(address(pad));
        CurveToken(t).openPair();
        CurveToken(t).openPairWithSnapshot();
        vm.stopPrank();
        assertTrue(CurveToken(t).pairOpen());
        address pair = CurveToken(t).pair();
        uint256 bal = CurveToken(t).balanceOf(whale);
        vm.prank(whale);
        assertTrue(CurveToken(t).transfer(pair, bal));
    }

    /// Whatever the owner sets, a holder on the curve gets out in full.
    function testFuzz_owner_cannot_stop_a_sell(uint256 seed, uint96 v) public {
        address t = launchAged(SNIPE_WINDOW + 1);
        uint256 got = buy(t, alice, bound(v, 1e12, 1 ether));
        pad.setLaunchFee(seed % 0.1 ether);
        pad.setRaiseBounds(uint128(seed % 1e30) + 1, type(uint128).max);
        pad.setWalletCapBps(uint16(seed % 10_001));
        pad.setMinCurveSeconds(uint32(seed % 1 days));
        pad.setFeeRecipient(address(pad));
        pad.setFeeSplitCaps(0, 0, 0);
        pad.transferOwnership(DEAD);
        assertGt(sell(t, alice, got), 0);
        assertEq(CurveToken(t).balanceOf(alice), 0);
    }

    function testFuzz_owner_cannot_stop_a_pool_sell(uint256 seed, uint96 v) public {
        vm.prank(creator);
        address t = L.launch{value: 1 ether}("Pool", "PL", "", 0, 0);
        vm.prank(alice);
        uint256 got = L.buy{value: bound(v, 1e12, 5 ether)}(t, 0, block.timestamp);
        L.setTax(uint16(seed % 1001), 5000);
        L.setTradeFeeBps(uint16(seed % 101));
        L.setLaunchFee(seed % 1 ether, seed % 5 ether);
        L.setFeeRecipient(address(L));
        L.setKeeper(alice);
        vm.startPrank(alice);
        PlainToken(t).approve(address(L), got);
        assertGt(L.sell(t, got, 0, block.timestamp), 0);
        vm.stopPrank();
    }

    /// With no tax set, a launch is the plain ERC-20 and behaves like one.
    function test_untaxed_launch_is_a_plain_token() public {
        vm.prank(creator);
        address t = L.launch{value: 1 ether}("Pool", "PL", "", 0, 0);
        assertEq(L.taxOf(t), 0);
        assertTrue(L.isPoolToken(t));
        assertFalse(_has(t, "taxBps()"));
        vm.expectRevert(PoolLauncherV3.NotPoolToken.selector);
        L.distributeTax(t, 0);
        L.setTax(1000, 5000); // later settings never reach it
        vm.prank(alice);
        uint256 got = L.buy{value: 0.1 ether}(t, 0, block.timestamp);
        assertEq(PlainToken(t).balanceOf(alice), got);
        address pairAddr = L.pairOf(t);
        vm.prank(alice);
        PlainToken(t).transfer(pairAddr, got);
        assertEq(PlainToken(t).balanceOf(address(t)), 0, "nothing is taken on the way to the pool");
        vm.prank(creator);
        address x = L.launch{value: 1 ether}("Tax", "TX", "", 0, 0);
        assertEq(TaxToken(x).taxBps(), 1000);
        assertEq(L.taxOf(x), 1000);
    }

    function testFuzz_plain_token_moves_exact_amounts(uint256 supply, uint256 a, uint256 b) public {
        PlainToken t = new PlainToken("P", "P", supply, alice);
        a = bound(a, 0, supply);
        vm.prank(alice); t.transfer(bob, a);
        b = bound(b, 0, a);
        vm.prank(bob); t.approve(carol, b);
        vm.prank(carol); t.transferFrom(bob, whale, b);
        assertEq(t.balanceOf(alice), supply - a);
        assertEq(t.balanceOf(bob), a - b);
        assertEq(t.balanceOf(whale), b);
        assertEq(t.totalSupply(), supply);
        vm.prank(whale); t.transfer(whale, b);
        assertEq(t.balanceOf(whale), b, "sending to yourself changes nothing");
        vm.prank(bob);
        vm.expectRevert(PlainToken.InsufficientBalance.selector);
        t.transfer(alice, a - b + 1);
        vm.prank(carol);
        vm.expectRevert(PlainToken.InsufficientAllowance.selector);
        t.transferFrom(bob, carol, 1);
    }

    function test_launcher_checks_what_it_is_deployed_with() public {
        address f = L.factory();
        vm.expectRevert(PoolLauncherV3.BadParams.selector);
        new PoolLauncherV3(f, weth, feeRecipient, 0, 101, owner);
        vm.expectRevert(PoolLauncherV3.BadParams.selector);
        new PoolLauncherV3(f, weth, feeRecipient, 0, 50, address(0));
        assertEq(L.owner(), owner);
        assertEq(L.tradeFeeBps(), 50);
        assertEq(L.VERSION(), 3);
    }

    /// The live PoolRouterV2 trades finished V3 tokens once its owner adds the
    /// launchpad, and keeps trading the ones it had.
    function test_live_router_accepts_v3() public {
        LaunchPad v1 = new LaunchPad(shim, weth, feeRecipient, LaunchPad.Params({
            curveSupply: CURVE_SUPPLY, lpSupply: LP_SUPPLY, floorVBase: FLOOR_V_BASE, protocolFeeBps: 80, creatorFeeBps: 20,
            maxCreatorFeeBps: 100, referrerShareBps: 2500, migrationFeeBps: 150, snipeTaxBps: 1000, snipeWindow: 300,
            minCurveSeconds: 600, walletCapDuringWindow: 1 ether}), 0.1 ether, 0);
        address[] memory lps = new address[](1);
        lps[0] = address(v1);
        PoolRouterV2 r = new PoolRouterV2(lps, feeRecipient, 50, 2000);
        address t = launch("Done", "DONE");
        graduate(t);
        assertTrue(isGraduated(t));
        vm.prank(alice);
        vm.expectRevert(PoolRouterV2.NotPooled.selector);
        r.buy{value: 1 ether}(t, 0, block.timestamp);
        r.setLaunchpad(address(pad), true);
        vm.prank(alice);
        uint256 got = r.buy{value: 1 ether}(t, 0, block.timestamp);
        assertEq(r.creatorFees(creator), (1 ether * 50 / 10_000) * 2000 / 10_000, "the creator earns a share");
        vm.startPrank(alice);
        CurveToken(t).approve(address(r), got);
        assertGt(r.sell(t, got, 0, block.timestamp), 0);
        vm.stopPrank();
    }
}
