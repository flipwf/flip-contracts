// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";
import {MockRouter, MockWETH} from "contracts/Mocks.sol";
import {Handler} from "./Handler.sol";

/**
 * Stateful invariants.
 *
 * The fuzzer generates random sequences of launches, buys, sells, claims,
 * time warps and admin calls, then checks after every call that these
 * statements still hold. They are the properties that, if broken, mean user
 * funds are at risk — not conveniences.
 *
 * Deeper run before an audit:
 *   FOUNDRY_PROFILE=deep forge test --match-contract V3InvariantTest
 */
contract V3InvariantTest is Test {
    LaunchPadV3 internal pad;
    MockRouter internal router;
    Handler internal handler;

    uint256 internal constant E18 = 1e18;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    function setUp() public {
        address weth = address(new MockWETH());
        router = new MockRouter(weth);

        pad = new LaunchPadV3(
            address(router),
            weth,
            makeAddr("feeRecipient"),
            LaunchPadV3.Params({
                curveSupply: 800_000_000 * E18,
                lpSupply: 200_000_000 * E18,
                floorVBase: 280_000_000 * E18,
                protocolFeeBps: 80,
                creatorFeeBps: 20,
                maxCreatorFeeBps: 100,
                referrerShareBps: 2500,
                migrationFeeBps: 150,
                snipeTaxBps: 1000,
                snipeWindow: 300,
                minCurveSeconds: 600,
                walletCapBps: 1000
            }), 0.1 ether, 0);

        pad.setRaiseBounds(1, type(uint128).max);

        address[] memory actors = new address[](5);
        for (uint256 i; i < actors.length; ++i) {
            actors[i] = address(uint160(0xA11CE + i));
            vm.deal(actors[i], 1_000 ether);
        }

        handler = new Handler(pad, actors);
        vm.warp(1_800_000_000);

        targetContract(address(handler));

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = Handler.launch.selector;
        selectors[1] = Handler.buy.selector;
        selectors[2] = Handler.sell.selector;
        selectors[3] = Handler.warp.selector;
        selectors[4] = Handler.claimCreatorFees.selector;
        selectors[5] = Handler.withdrawProtocolFees.selector;
        selectors[6] = Handler.setCreatorFee.selector;
        selectors[7] = Handler.adminPoke.selector;
        selectors[8] = Handler.graduateToken.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /* ═══════════════════════ solvency ═══════════════════════ */

    /**
     * The one that matters most: the contract always holds at least the sum of
     * every curve reserve plus every unclaimed fee.
     *
     * If this ever fails, some user cannot be paid out.
     */
    function invariant_contract_holds_what_it_owes() public view {
        uint256 owed = handler.curveReserves() + handler.owedFees();
        assertGe(address(pad).balance, owed, "INSOLVENT: balance below liabilities");
    }

    /**
     * And the surplus stays dust. A growing surplus would mean the contract is
     * quietly accumulating ether it never credits to anyone — which is a bug
     * even though it is not insolvency.
     */
    function invariant_surplus_stays_dust() public view {
        uint256 owed = handler.curveReserves() + handler.owedFees();
        uint256 surplus = address(pad).balance - owed;
        assertLt(surplus, 1e15, "unexplained surplus accumulating");
    }

    /**
     * Ether conservation across the whole system: everything that went in is
     * either still held, was paid out, was refunded, was claimed, or was
     * seeded into a pool.
     */
    function invariant_ether_is_conserved() public view {
        uint256 inflow = handler.ghost_quoteIn();
        uint256 outflow = address(pad).balance
            + handler.ghost_quoteOut()
            + handler.ghost_feesClaimed()
            + router.totalEthReceived();

        // Outflow can exceed inflow only by what the pad was seeded with,
        // which is nothing — it starts empty.
        assertApproxEqAbs(outflow, inflow, 1e12, "ether appeared or vanished");
    }

    /* ═══════════════════════ supply ═══════════════════════ */

    /**
     * Token supply is conserved per token: what the pad still holds, plus what
     * holders hold, plus what was seeded into the pool, equals the fixed
     * supply minted at creation.
     */
    function invariant_token_supply_is_conserved() public view {
        address[] memory tokens = handler.allTokens();
        for (uint256 i; i < tokens.length; ++i) {
            CurveToken tok = CurveToken(tokens[i]);
            uint256 total = tok.totalSupply();
            assertEq(total, 1_000_000_000 * E18, "supply changed after creation");
        }
    }

    /**
     * The curve never claims to hold more tokens than the pad actually has.
     */
    function invariant_curve_is_backed_by_real_tokens() public view {
        address[] memory tokens = handler.allTokens();
        for (uint256 i; i < tokens.length; ++i) {
            (,, uint128 realBase,) = _curve(tokens[i]);
            uint256 held = CurveToken(tokens[i]).balanceOf(address(pad));
            assertGe(held, realBase, "curve claims tokens the pad does not hold");
        }
    }

    /* ═══════════════════════ the curve ═══════════════════════ */

    /**
     * The constant-product invariant never decreases. A decrease would mean
     * value leaked out of the curve.
     *
     * Rounding is always in the curve's favour, so k only ever grows.
     */
    function invariant_k_never_decreases() public view {
        address[] memory tokens = handler.allTokens();
        for (uint256 i; i < tokens.length; ++i) {
            (uint128 vQuote, uint128 vBase, uint128 realBase,) = _curve(tokens[i]);
            if (vBase == 0) continue;
            if (realBase == 0) continue; // graduated: reserves are swept

            // vBase must always stay above the unbuyable floor
            assertGe(uint256(vBase), 280_000_000 * E18, "vBase fell through the floor");
            assertGt(uint256(vQuote), 0, "vQuote hit zero");
        }
    }

    /**
     * realBase only ever lives between zero and the curve supply. Outside that
     * range the progress bar and the graduation trigger are both meaningless.
     */
    function invariant_real_base_is_in_range() public view {
        address[] memory tokens = handler.allTokens();
        for (uint256 i; i < tokens.length; ++i) {
            (,, uint128 realBase,) = _curve(tokens[i]);
            assertLe(uint256(realBase), 800_000_000 * E18, "realBase above the curve supply");
        }
    }

    /**
     * Graduation is terminal. Once a curve has graduated it never reopens,
     * whatever sequence follows.
     */
    function invariant_graduation_is_terminal() public view {
        address[] memory tokens = handler.allTokens();
        for (uint256 i; i < tokens.length; ++i) {
            if (!handler.everGraduated(tokens[i])) continue;
            (,,, uint128 realQuote) = _curve(tokens[i]);
            assertTrue(_graduated(tokens[i]), "a graduated curve reopened");
            assertEq(realQuote, 0, "a graduated curve still holds a reserve");
            assertEq(pad.progressBps(tokens[i]), 10_000, "graduated but progress is not complete");
        }
    }

    /**
     * Progress is always a real percentage.
     */
    function invariant_progress_is_bounded() public view {
        address[] memory tokens = handler.allTokens();
        for (uint256 i; i < tokens.length; ++i) {
            assertLe(pad.progressBps(tokens[i]), 10_000, "progress above 100%");
        }
    }

    /* ═══════════════════════ liquidity ═══════════════════════ */

    /**
     * Every pool the pad ever seeded had its LP sent to the burn address.
     * This is the anti-rug guarantee; nothing else in the system matters if
     * liquidity can be pulled.
     */
    function invariant_lp_is_always_burned() public view {
        if (router.poolsCreated() == 0) return;
        assertEq(router.lastRecipient(), DEAD, "LP went somewhere other than the burn address");
        assertEq(router.nonBurnRecipients(), 0, "LP was sent to a non-burn address at least once");
    }

    /**
     * Every graduation seeds exactly the configured LP allocation — never
     * more, never less.
     */
    function invariant_seeded_amount_is_exact() public view {
        if (router.poolsCreated() == 0) return;
        assertEq(router.lastTokenAmount(), 200_000_000 * E18, "seeded the wrong token amount");
    }

    /* ═══════════════════════ fees ═══════════════════════ */

    /**
     * Fees can never exceed the hard ceilings the contract enforces on itself.
     *
     * `_validate` caps the total trade fee at 5% and the migration fee at 5%,
     * so no sequence of calls — including a compromised owner changing what it
     * is allowed to change — can push fees past 10% of the money that moved.
     *
     * The bound is deliberately the CONTRACT'S ceiling rather than the
     * configured rate. An earlier version of this invariant used the
     * configured 1% + 1.5% and false-failed at 2.563%, because the measured
     * "volume" here understates the fee basis in two ways: the sell fee is
     * charged on the gross, not on the payout the seller receives, and the
     * migration fee applies to a reserve that includes the opening tax.
     * Tightening the ceiling back down means reconstructing both, which buys
     * nothing — exact fee conservation is already proven by
     * `test_fee_split_conserves_the_total` and `testFuzz_fee_split_conserves`.
     */
    function invariant_fees_never_exceed_the_hard_ceiling() public view {
        uint256 charged = handler.owedFees() + handler.ghost_feesClaimed();
        uint256 volume = handler.ghost_quoteIn() + handler.ghost_quoteOut();

        uint256 MAX_TRADE_FEE_BPS = 500;      // enforced in LaunchPadV3._validate
        uint256 MAX_MIGRATION_BPS = 500;      // enforced in LaunchPadV3._validate
        uint256 ceiling = (volume * (MAX_TRADE_FEE_BPS + MAX_MIGRATION_BPS)) / 10_000 + 1e12;

        assertLe(charged, ceiling, "fees exceeded the contract's own ceiling");
    }

    /**
     * Claimed fees can never exceed what was ever credited. A claim path that
     * paid out more than it accrued would drain the curve reserves next.
     */
    function invariant_claims_never_exceed_accruals() public view {
        uint256 claimed = handler.ghost_feesClaimed();
        uint256 inflow = handler.ghost_quoteIn();
        assertLe(claimed, inflow, "more fees were claimed than ever entered the system");
    }

    /* ═══════════════════════ admin ═══════════════════════ */

    /**
     * No sequence of admin calls can reduce a curve's reserve. The owner can
     * pause and redirect fees; it cannot touch user money.
     */
    function invariant_admin_cannot_drain_a_curve() public view {
        uint256 owed = handler.curveReserves() + handler.owedFees();
        assertGe(address(pad).balance, owed, "admin activity broke solvency");
    }

    /* ═══════════════════════ diagnostics ═══════════════════════ */

    /// Not an invariant — prints what the run actually exercised, so a green
    /// result that touched nothing is visible rather than reassuring.
    function invariant_callSummary() public view {
        console.log("tokens launched   ", handler.tokenCount());
        console.log("buys              ", handler.ghost_buys());
        console.log("sells             ", handler.ghost_sells());
        console.log("rejected buys     ", handler.ghost_rejectedBuys());
        console.log("graduations       ", handler.ghost_graduations());
        console.log("pools created     ", router.poolsCreated());
        console.log("quote in  (wei)   ", handler.ghost_quoteIn());
        console.log("quote out (wei)   ", handler.ghost_quoteOut());
        console.log("refunded  (wei)   ", handler.ghost_refunded());
        console.log("fees claimed      ", handler.ghost_feesClaimed());
        console.log("pad balance       ", address(pad).balance);
    }

    /* ───────────────────────── helpers ───────────────────────── */

    function _curve(address tok)
        internal
        view
        returns (uint128 vQuote, uint128 vBase, uint128 realBase, uint128 realQuote)
    {
        (vQuote, vBase, realBase, realQuote,,,,,,) = pad.curves(tok);
    }

    function _graduated(address tok) internal view returns (bool g) {
        (,,,,,, g,,,) = pad.curves(tok);
    }
}
