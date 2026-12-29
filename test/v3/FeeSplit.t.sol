// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base} from "./Base.t.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";
import {MockWETH} from "contracts/Mocks.sol";
import {RouterShim, IRealFactory, IRealPair} from "../Shims.sol";

/**
 * A creator's choice of what happens to their share of the trading fee.
 *
 * Runs against the official Uniswap V2 pair (fixtures/README.md), because the
 * burn pot is spent by swapping on the pool the graduation has just seeded
 * and a mock pair would only confirm what the test already assumes.
 */
contract V3FeeSplitTest is Base {
    IRealFactory internal factory;

    event FeeSplitSet(address indexed token, uint16 liquidityBps, uint16 burnBps, uint16 holdersBps);
    event GraduationStalled(address indexed token, uint256 quoteHeld, uint256 tokensOwed);

    function setUp() public override {
        super.setUp();
        bytes memory code = vm.parseBytes(vm.readFile("test/fixtures/UniswapV2Factory.hex"));
        bytes memory init = abi.encodePacked(code, abi.encode(address(0)));
        address f;
        assembly {
            f := create(0, add(init, 0x20), mload(init))
        }
        require(f != address(0), "factory deploy failed");
        factory = IRealFactory(f);
        pad = new LaunchPadV3(
            address(new RouterShim(f)),
            weth,
            feeRecipient,
            LaunchPadV3.Params({
                curveSupply: CURVE_SUPPLY,
                lpSupply: LP_SUPPLY,
                floorVBase: FLOOR_V_BASE,
                protocolFeeBps: PROTOCOL_FEE_BPS,
                creatorFeeBps: CREATOR_FEE_BPS,
                maxCreatorFeeBps: MAX_CREATOR_FEE_BPS,
                referrerShareBps: REFERRER_SHARE_BPS,
                migrationFeeBps: MIGRATION_FEE_BPS,
                snipeTaxBps: SNIPE_TAX_BPS,
                snipeWindow: SNIPE_WINDOW,
                minCurveSeconds: MIN_CURVE_SECONDS,
                walletCapBps: 1000
            }),
            0.1 ether,
            0
        );
        pad.setRaiseBounds(1, type(uint128).max);
        pad.setFeeSplitCaps(10_000, 10_000, 10_000);
    }

    function _launchSplit(address who, uint16 l, uint16 b, uint16 h) internal returns (address token) {
        vm.prank(who);
        token = pad.launchWithSplit("Split", "SPL", "ipfs://meta", TARGET_RAISE, l, b, h);
    }

    function _pots(address token) internal view returns (uint256 l, uint256 b, uint256 h) {
        (uint128 l_, uint128 b_, uint128 h_) = pad.pots(token);
        (l, b, h) = (l_, b_, h_);
    }

    function _pool(address token) internal view returns (IRealPair p, uint256 rW, uint256 rT) {
        p = IRealPair(factory.getPair(token, weth));
        (uint112 r0, uint112 r1,) = p.getReserves();
        (rW, rT) = p.token0() == weth ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    /// Past the opening window, three holders buy, then the whale finishes the curve.
    function _tradeAndGraduate(address token) internal {
        vm.warp(nowTs() + MIN_CURVE_SECONDS + 1);
        buy(token, alice, 1 ether);
        buy(token, bob, 0.5 ether);
        buy(token, carol, 0.25 ether);
        buy(token, whale, 50 ether);
        assertTrue(isGraduated(token));
    }

    // ───────────────────────── what the owner allows ─────────────────────────

    function test_NothingIsOfferedUntilTheOwnerSetsCaps() public {
        pad.setFeeSplitCaps(0, 0, 0);
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.SplitNotAllowed.selector);
        pad.launchWithSplit("S", "S", "u", TARGET_RAISE, 1, 0, 0);
        // An all-zero split is an ordinary launch and is always allowed.
        address t = _launchSplit(creator, 0, 0, 0);
        (uint16 l, uint16 b, uint16 h) = pad.feeSplit(t);
        assertEq(uint256(l) + b + h, 0);
    }

    function test_EachOptionHasItsOwnCap() public {
        pad.setFeeSplitCaps(5000, 0, 2500);
        vm.startPrank(creator);
        vm.expectRevert(LaunchPadV3.SplitNotAllowed.selector);
        pad.launchWithSplit("S", "S", "u", TARGET_RAISE, 5001, 0, 0);
        vm.expectRevert(LaunchPadV3.SplitNotAllowed.selector);
        pad.launchWithSplit("S", "S", "u", TARGET_RAISE, 0, 1, 0);
        vm.expectRevert(LaunchPadV3.SplitNotAllowed.selector);
        pad.launchWithSplit("S", "S", "u", TARGET_RAISE, 0, 0, 2501);
        pad.launchWithSplit("S", "S", "u", TARGET_RAISE, 5000, 0, 2500);
        vm.stopPrank();
    }

    function test_PartsCannotAddUpToMoreThanEverything() public {
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.SplitNotAllowed.selector);
        pad.launchWithSplit("S", "S", "u", TARGET_RAISE, 5000, 5000, 1);
    }

    function test_OnlyTheOwnerSetsCaps() public {
        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        pad.setFeeSplitCaps(1, 1, 1);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.setFeeSplitCaps(10_001, 0, 0);
    }

    function test_LoweringCapsLeavesExistingTokensAlone() public {
        address t = _launchSplit(creator, 3000, 3000, 3000);
        pad.setFeeSplitCaps(0, 0, 0);
        (uint16 l, uint16 b, uint16 h) = pad.feeSplit(t);
        assertEq(l, 3000);
        assertEq(b, 3000);
        assertEq(h, 3000);
        vm.warp(nowTs() + SNIPE_WINDOW + 1);
        buy(t, alice, 1 ether);
        (uint256 pl,,) = _pots(t);
        assertGt(pl, 0, "the token keeps the split it launched with");
    }

    function test_TheChoiceIsAnnounced() public {
        vm.expectEmit(false, false, false, true);
        emit FeeSplitSet(address(0), 1000, 2000, 3000);
        _launchSplit(creator, 1000, 2000, 3000);
    }

    // ───────────────────────── accrual ─────────────────────────

    /// The split divides the creator's share and nothing else: the same
    /// trades on a token without a split pay the creator the same total.
    function test_SplitDividesExactlyTheCreatorShare() public {
        address plain = _launchSplit(alice, 0, 0, 0);
        address split = _launchSplit(bob, 5000, 2500, 1500);
        vm.warp(nowTs() + SNIPE_WINDOW + 1);
        uint256 protoBefore = pad.protocolFees();
        buy(plain, carol, 1 ether);
        uint256 protoPlain = pad.protocolFees() - protoBefore;
        buy(split, carol, 1 ether);
        uint256 protoSplit = pad.protocolFees() - protoBefore - protoPlain;

        uint256 whole = pad.creatorFees(alice);
        (uint256 l, uint256 b, uint256 h) = _pots(split);
        assertEq(l, (whole * 5000) / 10_000);
        assertEq(b, (whole * 2500) / 10_000);
        assertEq(h, (whole * 1500) / 10_000);
        assertEq(pad.creatorFees(bob) + l + b + h, whole, "nothing lost, nothing invented");
        assertEq(protoSplit, protoPlain, "the platform's share is untouched");
    }

    function test_EverythingToHoldersLeavesTheCreatorNothing() public {
        address t = _launchSplit(bob, 0, 0, 10_000);
        vm.warp(nowTs() + SNIPE_WINDOW + 1);
        buy(t, alice, 1 ether);
        assertEq(pad.creatorFees(bob), 0);
        (,, uint256 h) = _pots(t);
        assertGt(h, 0);
    }

    function test_TheOpeningBuyIsAlreadySplit() public {
        vm.prank(bob);
        address t = pad.launchWithSplit{value: 0.2 ether}("S", "S", "u", TARGET_RAISE, 10_000, 0, 0);
        (uint256 l,,) = _pots(t);
        assertGt(l, 0);
        assertEq(pad.creatorFees(bob), 0);
    }

    function test_SellsFeedThePotsToo() public {
        address t = _launchSplit(bob, 0, 10_000, 0);
        vm.warp(nowTs() + SNIPE_WINDOW + 1);
        uint256 got = buy(t, alice, 1 ether);
        (, uint256 b0,) = _pots(t);
        sell(t, alice, got / 2);
        (, uint256 b1,) = _pots(t);
        assertGt(b1, b0);
    }

    // ───────────────────────── graduation ─────────────────────────

    function test_GraduationSettlesAllThreePots() public {
        address t = _launchSplit(creator, 4000, 3000, 3000);
        // The last buy adds to the pots too, so measure the plain raise
        // against an identical token with no split.
        address twin = _launchSplit(referrer, 0, 0, 0);
        vm.warp(nowTs() + MIN_CURVE_SECONDS + 1);
        buy(t, alice, 1 ether);
        buy(t, bob, 0.5 ether);

        buy(twin, alice, 1 ether);
        buy(twin, bob, 0.5 ether);
        buy(twin, whale, 50 ether);
        (, uint256 twinW,) = _pool(twin);
        uint256 creatorWhole = pad.creatorFees(referrer);

        uint256 deadBefore = CurveToken(t).balanceOf(DEAD);
        buy(t, whale, 50 ether);
        assertTrue(isGraduated(t));

        (uint256 l, uint256 b, uint256 h) = _pots(t);
        assertEq(l + b + h, 0, "all three pots are emptied");

        (IRealPair p, uint256 rW, uint256 rT) = _pool(t);
        uint256 liq = (creatorWhole * 4000) / 10_000;
        uint256 burn = (creatorWhole * 3000) / 10_000;
        uint256 hold = (creatorWhole * 3000) / 10_000;
        assertApproxEqAbs(rW, twinW + liq + burn, 10, "the pool holds the raise plus the liquidity and burn pots");
        uint256 burned = CurveToken(t).balanceOf(DEAD) - deadBefore;
        assertGt(burned, 0, "the burn pot bought tokens and destroyed them");
        assertEq(rT, LP_SUPPLY - burned, "they came out of the pool");
        assertEq(p.balanceOf(DEAD) + 1000, p.totalSupply(), "all liquidity is still burned");

        assertApproxEqAbs(pad.holderPot(t), hold, 10, "the holder pot is set aside");
        assertEq(pad.holderEligible(t), CURVE_SUPPLY, "divided over everything that was sold");
        assertEq(pad.creatorFees(creator), creatorWhole - liq - burn - hold, "the creator keeps the rest");
    }

    function test_ATokenWithoutASplitGraduatesExactlyAsBefore() public {
        address t = _launchSplit(creator, 0, 0, 0);
        _tradeAndGraduate(t);
        assertFalse(CurveToken(t).snapshotOn(), "no snapshot, so no extra cost per transfer");
        assertEq(pad.holderPot(t), 0);
        (,, uint256 rT) = _pool(t);
        assertEq(rT, LP_SUPPLY);
    }

    // ───────────────────────── paying holders ─────────────────────────

    function test_HoldersClaimByWhatTheyHeldWhenThePoolOpened() public {
        address t = _launchSplit(creator, 0, 0, 10_000);
        _tradeAndGraduate(t);
        uint256 pot = pad.holderPot(t);
        assertGt(pot, 0);

        uint256 paid;
        address[4] memory who = [alice, bob, carol, whale];
        for (uint256 i; i < 4; ++i) {
            uint256 bal = CurveToken(t).balanceOf(who[i]);
            uint256 expected = (pot * bal) / CURVE_SUPPLY;
            assertEq(pad.holderShareOf(t, who[i]), expected);
            uint256 before = who[i].balance;
            vm.prank(who[i]);
            pad.claimHolderShare(t);
            assertEq(who[i].balance - before, expected);
            paid += expected;
        }
        assertLe(paid, pot, "never more than the pot");
        assertLt(pot - paid, 4, "only rounding dust is left");
        assertEq(pad.holderPaid(t), paid);
    }

    function test_AShareCanBeClaimedOnce() public {
        address t = _launchSplit(creator, 0, 0, 10_000);
        _tradeAndGraduate(t);
        vm.startPrank(alice);
        pad.claimHolderShare(t);
        vm.expectRevert(LaunchPadV3.AlreadyClaimed.selector);
        pad.claimHolderShare(t);
        vm.stopPrank();
    }

    /// The share belongs to whoever held at the snapshot. Moving or buying
    /// tokens afterwards neither carries a share away nor creates one.
    function test_TokensMovedAfterwardsCarryNoShare() public {
        address t = _launchSplit(creator, 0, 0, 10_000);
        _tradeAndGraduate(t);
        uint256 aliceShare = pad.holderShareOf(t, alice);
        address late = makeAddr("late");

        vm.startPrank(alice);
        CurveToken(t).transfer(late, CurveToken(t).balanceOf(alice));
        vm.stopPrank();

        assertEq(pad.holderShareOf(t, late), 0, "a later holder has no share");
        vm.prank(late);
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.claimHolderShare(t);

        assertEq(pad.holderShareOf(t, alice), aliceShare, "the seller keeps theirs");
        vm.prank(alice);
        pad.claimHolderShare(t);

        // Passing the same tokens on again changes nothing either.
        address later = makeAddr("later");
        vm.prank(late);
        CurveToken(t).transfer(later, 1 ether);
        assertEq(pad.holderShareOf(t, later), 0);
    }

    function test_ThePoolTheLaunchpadAndTheBurnAddressHaveNoShare() public {
        address t = _launchSplit(creator, 0, 5000, 5000);
        _tradeAndGraduate(t);
        (IRealPair p,,) = _pool(t);
        assertEq(pad.holderShareOf(t, address(p)), 0);
        assertEq(pad.holderShareOf(t, address(pad)), 0);
        assertEq(pad.holderShareOf(t, DEAD), 0);
        assertEq(CurveToken(t).balanceAtSnapshot(address(p)), 0);
    }

    function test_NoPayoutBeforeGraduation() public {
        address t = _launchSplit(creator, 0, 0, 10_000);
        vm.warp(nowTs() + SNIPE_WINDOW + 1);
        buy(t, alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.claimHolderShare(t);
    }

    // ───────────────────────── a stalled graduation ─────────────────────────

    function test_AStalledGraduationKeepsEveryPotAndSettlesOnRetry() public {
        address t = _launchSplit(creator, 4000, 3000, 3000);
        vm.warp(nowTs() + MIN_CURVE_SECONDS + 1);
        buy(t, alice, 1 ether);
        (IRealPair p,,) = _pool(t);

        vm.mockCallRevert(address(p), abi.encodeWithSignature("mint(address)"), "boom");
        buy(t, whale, 50 ether);
        vm.clearMockedCalls();

        assertTrue(isGraduated(t));
        (uint256 l, uint256 b, uint256 h) = _pots(t);
        assertEq(l, 0, "the liquidity pot is inside the held amount");
        assertGt(b, 0, "the burn pot is still waiting");
        assertGt(h, 0, "the holder pot is still waiting");
        assertEq(pad.holderPot(t), 0);
        assertFalse(CurveToken(t).pairOpen());
        assertFalse(CurveToken(t).snapshotOn(), "no snapshot was left behind");
        assertEq(
            address(pad).balance,
            pad.stalledQuote(t) + b + h + pad.protocolFees() + pad.creatorFees(creator),
            "everything held is accounted for"
        );

        pad.migrateStalled(t);
        (l, b, h) = _pots(t);
        assertEq(l + b + h, 0);
        assertGt(pad.holderPot(t), 0);
        assertGt(CurveToken(t).balanceOf(DEAD), 0);
        vm.prank(alice);
        pad.claimHolderShare(t);
    }

    // ───────────────────────── nothing leaks ─────────────────────────

    function testFuzz_EveryWeiIsOwedToSomeone(uint16 l, uint16 b, uint16 h, uint96 a1, uint96 a2, bool sellSome) public {
        l = uint16(bound(l, 0, 10_000));
        b = uint16(bound(b, 0, 10_000 - l));
        h = uint16(bound(h, 0, 10_000 - l - b));
        address t = _launchSplit(creator, l, b, h);
        vm.warp(nowTs() + MIN_CURVE_SECONDS + 1);
        uint256 got = buy(t, alice, bound(a1, 1e12, 2 ether));
        buy(t, bob, bound(a2, 1e12, 2 ether));
        if (sellSome) sell(t, alice, got / 3);

        (,,, uint128 realQuote) = curveOf(t);
        (uint256 pl, uint256 pb, uint256 ph) = _pots(t);
        assertEq(
            address(pad).balance,
            uint256(realQuote) + pad.protocolFees() + pad.creatorFees(creator) + pl + pb + ph,
            "on the curve"
        );

        buy(t, whale, 60 ether);
        assertTrue(isGraduated(t));
        (pl, pb, ph) = _pots(t);
        assertEq(pl + pb + ph, 0);
        assertEq(
            address(pad).balance,
            pad.protocolFees() + pad.creatorFees(creator) + pad.holderPot(t),
            "after graduation"
        );

        address[3] memory who = [alice, bob, whale];
        for (uint256 i; i < 3; ++i) {
            if (pad.holderShareOf(t, who[i]) > 0) {
                vm.prank(who[i]);
                pad.claimHolderShare(t);
            }
        }
        assertEq(
            address(pad).balance,
            pad.protocolFees() + pad.creatorFees(creator) + pad.holderPot(t) - pad.holderPaid(t),
            "after claims"
        );
        assertLe(pad.holderPaid(t), pad.holderPot(t));
    }
}
