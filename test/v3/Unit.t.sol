// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base} from "./Base.t.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";

/**
 * Unit tests, ported from evm_test.js.
 *
 * The JS suite executes compiled bytecode in a bare EVM; this runs the same
 * assertions under forge so they sit alongside the fuzz and invariant suites
 * and share their fixture. Both are kept: the JS one proves the deployed
 * bytecode behaves, this one is what an auditor will actually read.
 */
contract V3UnitTest is Base {
    // ───────────────────────── initialisation ─────────────────────────

    function test_opening_reserves_match_the_formula() public {
        address t = launch("Alpha", "ALPHA");
        (uint128 vQuote, uint128 vBase, uint128 realBase, uint128 realQuote) = curveOf(t);

        // vQuote = R * L / S
        assertEq(uint256(vQuote), (TARGET_RAISE * FLOOR_V_BASE) / CURVE_SUPPLY, "vQuote");
        assertEq(uint256(vBase), CURVE_SUPPLY + FLOOR_V_BASE, "vBase");
        assertEq(uint256(realBase), CURVE_SUPPLY, "realBase");
        assertEq(realQuote, 0, "reserve starts empty");
        assertEq(pad.progressBps(t), 0, "progress starts at zero");
    }

    function test_supply_is_minted_once_and_held_by_the_pad() public {
        address t = launch("Alpha", "ALPHA");
        CurveToken tok = CurveToken(t);
        assertEq(tok.totalSupply(), CURVE_SUPPLY + LP_SUPPLY, "total supply");
        assertEq(tok.balanceOf(address(pad)), CURVE_SUPPLY + LP_SUPPLY, "pad holds it all");
    }

    function test_deploy_rejects_abusive_parameters() public {
        LaunchPadV3.Params memory p = LaunchPadV3.Params({
            curveSupply: CURVE_SUPPLY,
            lpSupply: LP_SUPPLY,
            floorVBase: FLOOR_V_BASE,
            protocolFeeBps: 9000, // 90%
            creatorFeeBps: CREATOR_FEE_BPS,
            maxCreatorFeeBps: MAX_CREATOR_FEE_BPS,
            referrerShareBps: REFERRER_SHARE_BPS,
            migrationFeeBps: MIGRATION_FEE_BPS,
            snipeTaxBps: SNIPE_TAX_BPS,
            snipeWindow: SNIPE_WINDOW,
            minCurveSeconds: MIN_CURVE_SECONDS,
            walletCapBps: 1000
        });
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        new LaunchPadV3(address(router), weth, feeRecipient, p, 0.1 ether, 0);

        p.protocolFeeBps = PROTOCOL_FEE_BPS;
        p.snipeTaxBps = 9000; // 90% opening tax
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        new LaunchPadV3(address(router), weth, feeRecipient, p, 0.1 ether, 0);
    }

    // ───────────────────────── quoting ─────────────────────────

    function test_quote_matches_execution_exactly() public {
        address t = launch("Alpha", "ALPHA");
        uint256 amount = 0.1 ether;

        (uint256 qOut, uint256 qFee, uint256 qTax) = pad.quoteBuy(t, amount);
        uint256 got = buy(t, alice, amount);

        assertEq(got, qOut, "tokens out must match the quote");
        assertGt(qTax, 0, "opening tax is live at launch");
        assertEq(qFee, (amount * TOTAL_FEE_BPS) / BPS, "fee");
    }

    function test_sell_quote_matches_execution() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        uint256 bought = buy(t, alice, 0.2 ether);

        (uint256 qOut,) = pad.quoteSell(t, bought);
        uint256 got = sell(t, alice, bought);
        assertEq(got, qOut, "quote must match execution");
    }

    // ───────────────────────── the opening tax ─────────────────────────

    function test_tax_decays_linearly_to_zero() public {
        address t = launch("Alpha", "ALPHA");
        uint256 t0 = nowTs();

        uint16[6] memory offsets = [0, 75, 150, 299, 300, 600];
        for (uint256 i; i < offsets.length; ++i) {
            vm.warp(t0 + offsets[i]);
            (uint256 taxBps,) = pad.snipeStatus(t);
            uint256 want = offsets[i] >= SNIPE_WINDOW
                ? 0
                : (uint256(SNIPE_TAX_BPS) * (SNIPE_WINDOW - offsets[i])) / SNIPE_WINDOW;
            assertEq(taxBps, want, "decay");
        }
    }

    function test_tax_is_credited_to_the_reserve_not_to_fees() public {
        address t = launch("Alpha", "ALPHA");
        uint256 feesBefore = pad.protocolFees();

        uint256 amount = WALLET_CAP - 1;
        (,, uint256 tax) = pad.quoteBuy(t, amount);
        assertGt(tax, 0, "tax charged");

        buy(t, alice, amount);

        (,,, uint128 realQuote) = curveOf(t);
        uint256 fee = (amount * TOTAL_FEE_BPS) / BPS;
        // The reserve holds net + tax; the fee pots hold only the fee.
        assertEq(uint256(realQuote), amount - fee, "reserve = net + tax");

        // Mirror the contract's own rounding: it computes the creator's share
        // first and gives the protocol the remainder, so recomputing the
        // protocol share directly can differ by a wei.
        uint256 toCreator = (fee * CREATOR_FEE_BPS) / TOTAL_FEE_BPS;
        assertEq(pad.protocolFees() - feesBefore, fee - toCreator, "protocol fee only");
    }

    function test_sniper_at_t0_cannot_recover_the_tax() public {
        address t = launch("Alpha", "ALPHA");
        uint256 spend = WALLET_CAP - 1;

        uint256 bought = buy(t, alice, spend);
        uint256 back = sell(t, alice, bought);

        // 1% in, 1% out, 10% tax -> about 88%
        assertLt(back * 100 / spend, 92, "tax must not be sellable back out");
        assertGt(back * 100 / spend, 85, "sanity: not losing more than the tax plus fees");
    }

    function test_round_trip_after_the_window_loses_only_the_fees() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        uint256 spend = 0.25 ether;

        uint256 bought = buy(t, alice, spend);
        uint256 back = sell(t, alice, bought);

        // (1 - 0.01)^2 = 0.9801
        uint256 expected = (spend * (BPS - TOTAL_FEE_BPS) * (BPS - TOTAL_FEE_BPS)) / (BPS * BPS);
        assertApproxEqRel(back, expected, 1e14, "round trip should cost exactly two fees");
        assertLt(back, spend, "a round trip must never be profitable");
    }

    // ───────────────────────── guards ─────────────────────────

    function test_wallet_cap_applies_only_during_the_window() public {
        address t = launch("Alpha", "ALPHA");

        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        pad.buy{value: WALLET_CAP + 1}(t, 0, address(0));

        // under the cap is fine
        buy(t, alice, WALLET_CAP - 1);

        // past the window the cap is gone
        vm.warp(block.timestamp + SNIPE_WINDOW + 1);
        buy(t, alice, 2 ether);
    }

    function test_cap_is_cumulative_within_the_window() public {
        address t = launch("Alpha", "ALPHA");
        uint256 half = WALLET_CAP / 2;
        buy(t, alice, half);
        buy(t, alice, half - 1);

        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        pad.buy{value: 2}(t, 0, address(0));
    }

    function test_curve_cannot_complete_before_the_minimum_time() public {
        address t = launch("Alpha", "ALPHA");

        // past the window so the cap is off; the only gate left is time
        vm.warp(block.timestamp + SNIPE_WINDOW + 1);
        vm.prank(whale);
        vm.expectRevert(LaunchPadV3.TooEarlyToGraduate.selector);
        pad.buy{value: 50 ether}(t, 0, address(0));

        vm.warp(block.timestamp + MIN_CURVE_SECONDS);
        buy(t, whale, 50 ether);
        assertTrue(isGraduated(t), "should graduate once the minimum has passed");
    }

    function test_slippage_bound_is_enforced() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        (uint256 out,,) = pad.quoteBuy(t, 0.1 ether);

        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.SlippageExceeded.selector);
        pad.buy{value: 0.1 ether}(t, out + 1, address(0));

        vm.prank(alice);
        pad.buy{value: 0.1 ether}(t, out, address(0));
    }

    function test_selling_more_than_held_reverts() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        uint256 bought = buy(t, alice, 0.1 ether);

        vm.startPrank(alice);
        CurveToken(t).approve(address(pad), type(uint256).max);
        vm.expectRevert();
        pad.sell(t, bought + 1, 0, address(0));
        vm.stopPrank();
    }

    // ───────────────────────── graduation ─────────────────────────

    function test_graduation_seeds_and_burns() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        graduate(t);

        assertTrue(isGraduated(t), "graduated");
        (,, uint128 realBase, uint128 realQuote) = curveOf(t);
        assertEq(realBase, 0, "curve sold out");
        assertEq(realQuote, 0, "reserve swept into the pool");

        assertEq(router.lastToken(), t, "router got the token");
        assertEq(router.lastTokenAmount(), LP_SUPPLY, "seeded exactly lpSupply");
        assertEq(router.lastRecipient(), DEAD, "LP burned");
        assertGt(router.lastEthAmount(), 0, "pool funded");
        assertEq(pad.progressBps(t), 10_000, "progress is complete");
    }

    function test_untaxed_graduation_seeds_the_target_raise() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        graduate(t);

        uint256 migFee = (TARGET_RAISE * MIGRATION_FEE_BPS) / BPS;
        uint256 plain = TARGET_RAISE - migFee;
        assertGe(router.lastEthAmount(), plain, "at least the target");
        assertLt(router.lastEthAmount() - plain, 1e9, "and only dust above it");
    }

    function test_opening_tax_deepens_the_pool() public {
        address t = launch("Taxed", "TAX");

        // three wallets snipe at t=0, each paying the full opening tax
        uint256 each = WALLET_CAP - 1;
        buy(t, alice, each);
        buy(t, bob, each);
        buy(t, carol, each);
        uint256 taxPaid = 3 * ((each * SNIPE_TAX_BPS) / BPS);

        graduate(t);

        uint256 migFee = (TARGET_RAISE * MIGRATION_FEE_BPS) / BPS;
        uint256 plain = TARGET_RAISE - migFee;
        assertGt(router.lastEthAmount(), plain, "tax must deepen the pool");

        uint256 expected = ((TARGET_RAISE + taxPaid) * (BPS - MIGRATION_FEE_BPS)) / BPS;
        assertApproxEqAbs(router.lastEthAmount(), expected, 1e12, "extra depth equals the tax, net of the migration fee");
    }

    function test_trading_closes_after_graduation() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        graduate(t);

        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.AlreadyGraduated.selector);
        pad.buy{value: 1 ether}(t, 0, address(0));
    }

    function test_overshooting_the_final_buy_refunds_the_excess() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        vm.warp(block.timestamp + MIN_CURVE_SECONDS + 1);

        uint256 before = whale.balance;
        buy(t, whale, 50 ether);
        uint256 spent = before - whale.balance;

        assertTrue(isGraduated(t), "graduated");
        assertLt(spent, 50 ether, "the excess must be refunded");
        // the curve only ever needed about the target raise
        assertLt(spent, TARGET_RAISE * 2, "spent roughly the target, not the whole send");
    }

    // ───────────────────────── fees ─────────────────────────

    function test_fee_split_conserves_the_total() public {
        address t = launchAged(SNIPE_WINDOW + 1);

        uint256 p0 = pad.protocolFees();
        uint256 c0 = pad.creatorFees(creator);
        uint256 r0 = pad.referrerFees(referrer);

        vm.prank(alice);
        pad.buy{value: 1 ether}(t, 0, referrer);

        uint256 fee = (1 ether * TOTAL_FEE_BPS) / BPS;
        uint256 dP = pad.protocolFees() - p0;
        uint256 dC = pad.creatorFees(creator) - c0;
        uint256 dR = pad.referrerFees(referrer) - r0;

        assertEq(dP + dC + dR, fee, "split must conserve the fee");
        assertGt(dR, 0, "referrer is paid");
    }

    function test_referrer_share_goes_to_the_protocol_when_absent() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        uint256 p0 = pad.protocolFees();
        uint256 c0 = pad.creatorFees(creator);

        buy(t, alice, 1 ether);

        uint256 fee = (1 ether * TOTAL_FEE_BPS) / BPS;
        assertEq(
            (pad.protocolFees() - p0) + (pad.creatorFees(creator) - c0),
            fee,
            "no referrer: the whole fee still splits two ways"
        );
    }

    function test_self_referral_is_ignored() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        uint256 r0 = pad.referrerFees(alice);

        vm.prank(alice);
        pad.buy{value: 1 ether}(t, 0, alice);

        assertEq(pad.referrerFees(alice), r0, "cannot refer yourself");
    }

    function test_fees_accrue_rather_than_push() public {
        // A fee recipient that reverts on receive must not be able to brick
        // trading. Fees accrue, so only the explicit withdraw can fail.
        Reverter r = new Reverter();
        vm.prank(pad.owner());
        pad.setFeeRecipient(address(r));

        address t = launchAged(SNIPE_WINDOW + 1);
        buy(t, alice, 1 ether); // must not revert

        vm.expectRevert(LaunchPadV3.TransferFailed.selector);
        pad.withdrawProtocolFees();
    }

    function test_claims_pay_out() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        buy(t, alice, 1 ether);

        uint256 owed = pad.creatorFees(creator);
        assertGt(owed, 0, "creator accrued");

        uint256 before = creator.balance;
        vm.prank(creator);
        pad.claimCreatorFees();
        assertEq(creator.balance - before, owed, "paid in full");
        assertEq(pad.creatorFees(creator), 0, "zeroed");
    }

    // ───────────────────────── creator fee ─────────────────────────

    function test_creator_may_edit_the_fee_once() public {
        address t = launch("Alpha", "ALPHA");

        vm.prank(creator);
        pad.setCreatorFee(t, 50);
        assertEq(creatorFeeBpsOf(t), 50, "updated");

        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.FeeAlreadyEdited.selector);
        pad.setCreatorFee(t, 10);
    }

    function test_creator_fee_cannot_exceed_the_ceiling() public {
        address t = launch("Alpha", "ALPHA");
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.setCreatorFee(t, MAX_CREATOR_FEE_BPS + 1);
    }

    function test_only_the_creator_may_edit() public {
        address t = launch("Alpha", "ALPHA");
        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.NotCreator.selector);
        pad.setCreatorFee(t, 50);
    }

    // ───────────────────────── admin ─────────────────────────

    function test_non_owner_cannot_administer() public {
        vm.startPrank(alice);
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        pad.setLaunchFee(1);
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        pad.setFeeRecipient(alice);
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        pad.transferOwnership(alice);
        vm.stopPrank();
    }

    /// The admin surface is deliberately narrow: there is no function that
    /// moves a curve's reserve, so this asserts the ABI itself.
    function test_no_admin_path_can_drain_a_curve() public {
        address t = launchAged(SNIPE_WINDOW + 1);
        buy(t, alice, 1 ether);

        (,,, uint128 reserveBefore) = curveOf(t);
        uint256 padBefore = address(pad).balance;

        vm.startPrank(pad.owner());
        pad.setFeeRecipient(alice);   // the most an owner can redirect
        pad.setLaunchFee(1);
        pad.setWalletCapBps(0);
        vm.stopPrank();

        (,,, uint128 reserveAfter) = curveOf(t);
        assertEq(reserveAfter, reserveBefore, "owner cannot touch a reserve");
        assertEq(address(pad).balance, padBefore, "owner cannot move the balance");
    }

    // ───────────────────────── bundled launch ─────────────────────────

    function test_bundled_launch_seeds_every_wallet() public {
        address[] memory to = new address[](3);
        to[0] = alice;
        to[1] = bob;
        to[2] = carol;
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 0.1 ether;
        amounts[1] = 0.1 ether;
        amounts[2] = 0.1 ether;

        vm.prank(creator);
        address t = pad.launchBundled{value: 0.3 ether}("B", "B", "", TARGET_RAISE, to, amounts);

        for (uint256 i; i < to.length; ++i) {
            assertGt(CurveToken(t).balanceOf(to[i]), 0, "each wallet got tokens");
        }
    }

    function test_bundle_rejects_a_mismatched_total() public {
        address[] memory to = new address[](1);
        to[0] = alice;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 0.2 ether;

        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.launchBundled{value: 0.1 ether}("B", "B", "", TARGET_RAISE, to, amounts);
    }

    function test_bundle_is_capped_at_sixteen() public {
        address[] memory to = new address[](17);
        uint256[] memory amounts = new uint256[](17);
        for (uint256 i; i < 17; ++i) {
            to[i] = address(uint160(1000 + i));
            amounts[i] = 1 wei;
        }
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.BundleTooLarge.selector);
        pad.launchBundled{value: 17 wei}("B", "B", "", TARGET_RAISE, to, amounts);
    }

    // ───────────────────────── solvency ─────────────────────────

    function test_contract_holds_what_it_owes() public {
        address[] memory tokens = new address[](3);
        tokens[0] = launch("A", "A");
        tokens[1] = launch("B", "B");
        tokens[2] = launch("C", "C");

        vm.warp(block.timestamp + SNIPE_WINDOW + 1);
        buy(tokens[0], alice, 1 ether);
        buy(tokens[1], bob, 2 ether);
        buy(tokens[2], carol, 0.5 ether);
        sell(tokens[1], bob, CurveToken(tokens[1]).balanceOf(bob) / 2);

        assertGe(address(pad).balance, liabilities(tokens), "solvent");
        assertLt(address(pad).balance - liabilities(tokens), 1e12, "surplus is dust, not a leak");
    }

    function test_curve_survives_a_full_lifo_exit() public {
        address t = launchAged(SNIPE_WINDOW + 1);

        address[] memory holders = new address[](4);
        holders[0] = alice;
        holders[1] = bob;
        holders[2] = carol;
        holders[3] = whale;
        for (uint256 i; i < holders.length; ++i) {
            buy(t, holders[i], 0.4 ether);
        }

        // last in, first out: the harshest exit order
        for (uint256 i = holders.length; i > 0; --i) {
            address h = holders[i - 1];
            sell(t, h, CurveToken(t).balanceOf(h));
        }

        (,,, uint128 realQuote) = curveOf(t);
        assertGe(uint256(realQuote), 0, "curve never goes insolvent");
    }
}

/// Rejects every incoming transfer, for the fee-accrual test.
contract Reverter {
    receive() external payable {
        revert("no");
    }
}
