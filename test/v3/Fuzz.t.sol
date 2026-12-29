// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base} from "./Base.t.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";

/**
 * Property-based tests.
 *
 * Each of these states something that must hold for EVERY input, not for the
 * handful a unit test happens to pick. Run deeper before an audit:
 *
 *   FOUNDRY_PROFILE=deep forge test --match-contract V3FuzzTest
 */
contract V3FuzzTest is Base {
    address internal token;

    function setUp() public override {
        super.setUp();
        token = launch("Fuzz", "FUZZ");
    }

    /// Past the opening window, so the tax and the wallet cap are both off.
    function _openMarket() internal {
        vm.warp(nowTs() + SNIPE_WINDOW + 1);
    }

    // ───────────────────── quote fidelity ─────────────────────

    /// The quote a user is shown must be exactly what the trade executes.
    /// If this ever diverges, every slippage bound in the UI is a lie.
    function testFuzz_quote_equals_execution(uint96 amount) public {
        _openMarket();
        amount = uint96(bound(amount, 1e9, 3 ether));

        (uint256 qOut,,) = pad.quoteBuy(token, amount);
        vm.assume(qOut > 0);

        uint256 got = buy(token, alice, amount);
        assertEq(got, qOut, "quote must equal execution");
    }

    function testFuzz_sell_quote_equals_execution(uint96 buyAmt, uint16 sellPct) public {
        _openMarket();
        buyAmt = uint96(bound(buyAmt, 1e12, 2 ether));
        sellPct = uint16(bound(sellPct, 1, 10_000));

        uint256 bought = buy(token, alice, buyAmt);
        uint256 toSell = (bought * sellPct) / 10_000;
        vm.assume(toSell > 0);

        (uint256 qOut,) = pad.quoteSell(token, toSell);
        uint256 got = sell(token, alice, toSell);
        assertEq(got, qOut, "sell quote must equal execution");
    }

    // ───────────────────── the core economic property ─────────────────────

    /// Buying and immediately selling must always lose money. If it ever did
    /// not, the curve would be free money for a sandwich bot.
    function testFuzz_round_trip_is_never_profitable(uint96 amount) public {
        _openMarket();
        amount = uint96(bound(amount, 1e12, 4 ether));

        uint256 bought = buy(token, alice, amount);
        vm.assume(bought > 0);
        vm.assume(!isGraduated(token));

        uint256 back = sell(token, alice, bought);
        assertLt(back, amount, "round trip must lose money");
    }

    /// And it must hold at any point along the curve, not just from empty.
    function testFuzz_round_trip_unprofitable_at_any_fill(uint96 warmup, uint96 amount) public {
        _openMarket();
        warmup = uint96(bound(warmup, 1e12, 3 ether));
        amount = uint96(bound(amount, 1e12, 1 ether));

        buy(token, bob, warmup);
        vm.assume(!isGraduated(token));

        uint256 bought = buy(token, alice, amount);
        vm.assume(bought > 0 && !isGraduated(token));

        uint256 back = sell(token, alice, bought);
        assertLt(back, amount, "round trip must lose money at any fill level");
    }

    /// A sniper pays the opening tax and cannot sell it back out: the tax
    /// raises the reserve without raising the price the curve quotes.
    function testFuzz_opening_tax_is_unrecoverable(uint96 amount, uint32 delay) public {
        amount = uint96(bound(amount, 1e12, WALLET_CAP - 1));
        delay = uint32(bound(delay, 0, SNIPE_WINDOW - 1));
        vm.warp(nowTs() + delay);

        (, , uint256 tax) = pad.quoteBuy(token, amount);
        vm.assume(tax > 0);

        uint256 bought = buy(token, alice, amount);
        vm.assume(bought > 0 && !isGraduated(token));
        uint256 back = sell(token, alice, bought);

        // Losing at least the tax, minus what rounding can hand back.
        assertLt(back + tax, amount + 1e6, "the tax must stay in the curve");
    }

    // ───────────────────── curve shape ─────────────────────

    /// Price only ever moves up on a buy and down on a sell.
    function testFuzz_price_is_monotonic(uint96 amount) public {
        _openMarket();
        amount = uint96(bound(amount, 1e12, 2 ether));

        uint256 p0 = pad.currentPrice(token);
        uint256 bought = buy(token, alice, amount);
        vm.assume(bought > 0 && !isGraduated(token));
        uint256 p1 = pad.currentPrice(token);
        assertGe(p1, p0, "a buy must not lower the price");

        sell(token, alice, bought);
        uint256 p2 = pad.currentPrice(token);
        assertLe(p2, p1, "a sell must not raise the price");
    }

    /**
     * Splitting a buy can save fee, but only through integer rounding, and
     * only by at most ONE WEI per extra part.
     *
     * Found by this fuzzer, then quantified: `fee = amount * feeBps / BPS`
     * truncates, so splitting an odd amount can floor to one wei less in
     * total. Because the curve opens near 6.2e8 base units per wei of net
     * input, that single wei shows up as a ~6e8 difference in tokens, which
     * looks alarming and is not.
     *
     * It is bounded, and the gas for the extra transaction exceeds the gain by
     * about twelve orders of magnitude, so there is nothing to extract. The
     * property worth enforcing is the BOUND, which is what this asserts — if
     * the saving per part ever exceeded one wei, the rounding would be wrong.
     */
    function testFuzz_splitting_saves_at_most_one_wei_of_fee_per_part(uint96 amount, uint8 parts)
        public
    {
        _openMarket();
        amount = uint96(bound(amount, 1e6, 2 ether));
        parts = uint8(bound(parts, 2, 8));
        vm.assume(amount / parts > 0);

        uint256 snap = vm.snapshotState();
        buy(token, alice, amount);
        uint256 feeWhole = pad.protocolFees() + pad.creatorFees(creator);
        vm.revertToState(snap);

        uint256 each = amount / parts;
        uint256 spent;
        for (uint256 i; i < parts; ++i) {
            uint256 amt = (i == parts - 1) ? amount - spent : each;
            if (amt == 0) continue;
            buy(token, bob, amt);
            spent += amt;
        }
        uint256 feeSplit = pad.protocolFees() + pad.creatorFees(creator);

        assertEq(spent, amount, "the parts must sum to the whole");
        if (feeWhole > feeSplit) {
            assertLe(
                feeWhole - feeSplit,
                parts,
                "splitting may save at most one wei of fee per part"
            );
        }
    }

    /// And the token advantage is bounded by that same handful of wei, priced
    /// at the current curve rate. This is the economic statement of the bound.
    function testFuzz_split_token_advantage_is_bounded_by_dust(uint96 amount) public {
        _openMarket();
        amount = uint96(bound(amount, 1e6, 2 ether));

        (uint128 vQuote, uint128 vBase,,) = curveOf(token);
        uint256 tokensPerWei = uint256(vBase) / uint256(vQuote);

        uint256 snap = vm.snapshotState();
        uint256 whole = buy(token, alice, amount);
        vm.revertToState(snap);

        uint256 half = amount / 2;
        uint256 a = buy(token, bob, half);
        uint256 b = buy(token, bob, amount - half);

        if (a + b > whole) {
            assertLe(
                (a + b) - whole,
                2 * tokensPerWei + 4,
                "the split advantage must stay within a couple of wei of value"
            );
        }
    }

    /// More spent must never buy fewer tokens.
    function testFuzz_more_quote_buys_more_tokens(uint96 a, uint96 b) public {
        _openMarket();
        a = uint96(bound(a, 1e12, 1 ether));
        b = uint96(bound(b, 1e12, 1 ether));
        vm.assume(a < b);

        (uint256 outA,,) = pad.quoteBuy(token, a);
        (uint256 outB,,) = pad.quoteBuy(token, b);
        assertLe(outA, outB, "a larger spend must not receive fewer tokens");
    }

    // ───────────────────── accounting ─────────────────────

    /// The fee split must conserve the fee exactly — no wei created or lost.
    function testFuzz_fee_split_conserves(uint96 amount, bool withReferrer) public {
        _openMarket();
        amount = uint96(bound(amount, 1e12, 3 ether));

        uint256 p0 = pad.protocolFees();
        uint256 c0 = pad.creatorFees(creator);
        uint256 r0 = pad.referrerFees(referrer);

        vm.prank(alice);
        try pad.buy{value: amount}(token, 0, withReferrer ? referrer : address(0)) {
            uint256 fee = (amount * TOTAL_FEE_BPS) / BPS;
            uint256 moved = (pad.protocolFees() - p0)
                + (pad.creatorFees(creator) - c0)
                + (pad.referrerFees(referrer) - r0);
            // The final buy refunds part of the input and recomputes the fee
            // on the reduced amount, so the split can be smaller — never larger.
            assertLe(moved, fee, "the split must never exceed the fee charged");
            if (!isGraduated(token)) assertEq(moved, fee, "and must equal it on a normal buy");
        } catch {
            // caps and gates are tested elsewhere
        }
    }

    /// The contract always holds at least what it owes.
    function testFuzz_contract_stays_solvent(uint96 a, uint96 b, uint16 sellPct) public {
        _openMarket();
        a = uint96(bound(a, 1e12, 2 ether));
        b = uint96(bound(b, 1e12, 2 ether));
        sellPct = uint16(bound(sellPct, 0, 10_000));

        buy(token, alice, a);
        if (!isGraduated(token)) buy(token, bob, b);

        if (!isGraduated(token) && sellPct > 0) {
            uint256 bal = CurveToken(token).balanceOf(alice);
            uint256 amt = (bal * sellPct) / 10_000;
            if (amt > 0) sell(token, alice, amt);
        }

        address[] memory tokens = new address[](1);
        tokens[0] = token;
        assertGe(address(pad).balance, liabilities(tokens), "must hold what it owes");
    }

    // ───────────────────── the final buy ─────────────────────

    /// However far a buy overshoots, it clamps to the remaining supply and
    /// refunds the rest. The curve must still collect what the constant
    /// product requires.
    function testFuzz_final_buy_clamps_and_refunds(uint96 overshoot) public {
        _openMarket();
        vm.warp(nowTs() + MIN_CURVE_SECONDS + 1);

        // fill most of the curve first
        buy(token, bob, 4 ether);
        vm.assume(!isGraduated(token));

        (,, uint128 remaining,) = curveOf(token);
        vm.assume(remaining > 0);

        uint256 send = bound(overshoot, TARGET_RAISE, 100 ether);
        uint256 balBefore = whale.balance;

        vm.prank(whale);
        uint256 got = pad.buy{value: send}(token, 0, address(0));

        assertEq(got, remaining, "must clamp to the remaining supply");
        assertTrue(isGraduated(token), "and graduate");
        assertLt(balBefore - whale.balance, send, "the excess must be refunded");
    }

    // ───────────────────── guards ─────────────────────

    /// Inside the window, no wallet can exceed the cap however it splits.
    function testFuzz_wallet_cap_cannot_be_split_around(uint8 parts, uint96 total) public {
        parts = uint8(bound(parts, 1, 8));
        total = uint96(bound(total, WALLET_CAP + 1, 5 ether));
        uint256 each = total / parts;
        vm.assume(each > 0);

        uint256 spent;
        for (uint256 i; i < parts; ++i) {
            vm.prank(alice);
            try pad.buy{value: each}(token, 0, address(0)) {
                spent += each;
            } catch {
                break;
            }
        }
        assertLe(spent, WALLET_CAP, "cumulative spend cannot exceed the cap");
    }

    /// A slippage bound is always respected: either the trade delivers at
    /// least minOut, or it reverts.
    function testFuzz_slippage_bound_holds(uint96 amount, uint16 slack) public {
        _openMarket();
        amount = uint96(bound(amount, 1e12, 2 ether));
        slack = uint16(bound(slack, 0, 20_000));

        (uint256 expected,,) = pad.quoteBuy(token, amount);
        vm.assume(expected > 0);
        uint256 minOut = (expected * slack) / 10_000;

        vm.prank(alice);
        try pad.buy{value: amount}(token, minOut, address(0)) returns (uint256 got) {
            assertGe(got, minOut, "delivered less than the bound");
        } catch {
            assertGt(minOut, expected, "only an unreachable bound may revert");
        }
    }

    /// Graduation is terminal: nothing reopens a graduated curve.
    function testFuzz_graduation_is_terminal(uint96 amount) public {
        _openMarket();
        vm.warp(nowTs() + MIN_CURVE_SECONDS + 1);
        buy(token, whale, 50 ether);
        assertTrue(isGraduated(token));

        amount = uint96(bound(amount, 1, 10 ether));

        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.AlreadyGraduated.selector);
        pad.buy{value: amount}(token, 0, address(0));

        uint256 held = CurveToken(token).balanceOf(bob);
        if (held > 0) {
            vm.startPrank(bob);
            CurveToken(token).approve(address(pad), held);
            vm.expectRevert(LaunchPadV3.AlreadyGraduated.selector);
            pad.sell(token, held, 0, address(0));
            vm.stopPrank();
        }
    }

    // ───────────────────── parameters ─────────────────────

    /// The constructor must reject any configuration that could turn the pad
    /// into a honeypot, whatever combination is thrown at it.
    function testFuzz_constructor_rejects_abusive_fees(
        uint16 protocolFee,
        uint16 creatorFee,
        uint16 snipeTax,
        uint16 migrationFee
    ) public {
        protocolFee = uint16(bound(protocolFee, 0, 10_000));
        creatorFee = uint16(bound(creatorFee, 0, 10_000));
        snipeTax = uint16(bound(snipeTax, 0, 10_000));
        migrationFee = uint16(bound(migrationFee, 0, 10_000));

        bool shouldRevert = uint256(protocolFee) + creatorFee > 500
            || creatorFee > MAX_CREATOR_FEE_BPS
            || uint256(protocolFee) + MAX_CREATOR_FEE_BPS > 500
            || snipeTax > 2500
            || migrationFee > 500;

        LaunchPadV3.Params memory p = LaunchPadV3.Params({
            curveSupply: CURVE_SUPPLY,
            lpSupply: LP_SUPPLY,
            floorVBase: FLOOR_V_BASE,
            protocolFeeBps: protocolFee,
            creatorFeeBps: creatorFee,
            maxCreatorFeeBps: MAX_CREATOR_FEE_BPS,
            referrerShareBps: REFERRER_SHARE_BPS,
            migrationFeeBps: migrationFee,
            snipeTaxBps: snipeTax,
            snipeWindow: SNIPE_WINDOW,
            minCurveSeconds: MIN_CURVE_SECONDS,
            walletCapBps: 1000
        });

        if (shouldRevert) {
            vm.expectRevert(LaunchPadV3.BadParams.selector);
            new LaunchPadV3(address(router), weth, feeRecipient, p, 0.1 ether, 0);
        } else {
            LaunchPadV3 fresh = new LaunchPadV3(address(router), weth, feeRecipient, p, 0.1 ether, 0);
            (,,, uint16 pf, uint16 cf,,,,,,,) = fresh.params();
            assertEq(pf, protocolFee);
            assertEq(cf, creatorFee);
        }
    }

    /// Whatever the target raise, the opening reserve satisfies vQuote·S = R·L
    /// and graduation lands on the target.
    function testFuzz_opening_reserve_matches_the_formula(uint96 target) public {
        target = uint96(bound(target, 1e15, 100 ether));

        vm.prank(creator);
        address t = pad.launch("T", "T", "", target);

        (uint128 vQuote, uint128 vBase, uint128 realBase,) = curveOf(t);
        assertEq(uint256(vQuote), (uint256(target) * FLOOR_V_BASE) / CURVE_SUPPLY, "vQuote");
        assertEq(uint256(vBase), CURVE_SUPPLY + FLOOR_V_BASE, "vBase");
        assertEq(uint256(realBase), CURVE_SUPPLY, "realBase");
    }

    /// A creator can only ever lower their fee within the ceiling, once.
    function testFuzz_creator_fee_is_bounded(uint16 newFee) public {
        newFee = uint16(bound(newFee, 0, 10_000));

        vm.prank(creator);
        if (newFee > MAX_CREATOR_FEE_BPS) {
            vm.expectRevert(LaunchPadV3.BadParams.selector);
            pad.setCreatorFee(token, newFee);
        } else {
            pad.setCreatorFee(token, newFee);
            assertEq(creatorFeeBpsOf(token), newFee);
            vm.prank(creator);
            vm.expectRevert(LaunchPadV3.FeeAlreadyEdited.selector);
            pad.setCreatorFee(token, 0);
        }
    }
}
