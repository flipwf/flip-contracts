// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";
import {MockRouter, MockFactory, MockPair, MockWETH} from "contracts/Mocks.sol";

/**
 * Shared fixture.
 *
 * Deploys a mock Uniswap-V2-shaped router and a LaunchPadV3 configured with the
 * shipped parameters, and gives the test actors funded balances. Every test
 * file in this suite extends this so they all exercise the same configuration
 * the product actually deploys.
 */
abstract contract Base is Test {
    LaunchPadV3 internal pad;
    MockRouter internal router;

    // ── shipped parameters ──
    uint256 internal constant E18 = 1e18;
    uint256 internal constant CURVE_SUPPLY = 800_000_000 * E18;
    uint256 internal constant LP_SUPPLY = 200_000_000 * E18;
    uint256 internal constant FLOOR_V_BASE = 280_000_000 * E18;

    uint16 internal constant PROTOCOL_FEE_BPS = 80;
    uint16 internal constant CREATOR_FEE_BPS = 20;
    uint16 internal constant MAX_CREATOR_FEE_BPS = 100;
    uint16 internal constant REFERRER_SHARE_BPS = 2500;
    uint16 internal constant MIGRATION_FEE_BPS = 150;
    uint16 internal constant SNIPE_TAX_BPS = 1000;
    uint32 internal constant SNIPE_WINDOW = 300;
    // Deliberately longer than the snipe window: inside the window the wallet
    // cap already makes insta-graduation impossible, so a shorter minimum
    // would be dead code.
    uint32 internal constant MIN_CURVE_SECONDS = 600;
    uint256 internal constant WALLET_CAP = E18 / 2;

    uint256 internal constant TARGET_RAISE = 5 * E18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant TOTAL_FEE_BPS = PROTOCOL_FEE_BPS + CREATOR_FEE_BPS;

    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal whale = makeAddr("whale");
    address internal referrer = makeAddr("referrer");
    address internal feeRecipient = makeAddr("feeRecipient");
    // A real contract: graduation wraps the raise and hands it to the pair.
    address internal weth;

    function setUp() public virtual {
        weth = address(new MockWETH());
        router = new MockRouter(weth);

        pad = new LaunchPadV3(
            address(router),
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
            }), 0.1 ether, 0);

        // A fresh pad accepts no launches until the owner sets the raise band.
        // The suite opens it wide; RaiseBounds tests narrow it.
        pad.setRaiseBounds(1, type(uint128).max);
        pad.setReferrerApproved(referrer, true);

        for (uint256 i; i < actors().length; ++i) {
            vm.deal(actors()[i], 10_000 ether);
        }
        // Start well past block zero so time arithmetic has room to move back.
        vm.warp(1_800_000_000);
    }

    /**
     * Reads the current block timestamp in a way the IR optimizer cannot
     * fold away.
     *
     * Under `via_ir`, `uint256 t = block.timestamp` in a test body gets
     * rematerialized as a fresh `block.timestamp` read at each use, because
     * nothing in the compiled code writes to it. `vm.warp` mutates the
     * timestamp through a cheatcode the compiler cannot see, so the captured
     * value silently tracks the clock and relative warps start accumulating:
     * a sequence of `warp(t0 + 75)`, `warp(t0 + 150)` lands at +75 then +225.
     *
     * Routing the read through the cheatcode defeats it — the result of a
     * staticcall to an opaque address cannot be rematerialized. Storage does
     * NOT help here, because the compiler inlines the helper and folds the
     * write away too.
     *
     * Any test in this suite that captures a timestamp must use this.
     */
    function nowTs() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function actors() internal view returns (address[] memory a) {
        a = new address[](6);
        a[0] = creator;
        a[1] = alice;
        a[2] = bob;
        a[3] = carol;
        a[4] = whale;
        a[5] = referrer;
    }

    // ───────────────────────────── helpers ─────────────────────────────

    function launch(string memory name, string memory sym) internal returns (address token) {
        vm.prank(creator);
        token = pad.launch(name, sym, "ipfs://meta", TARGET_RAISE);
    }

    function launchAged(uint256 age) internal returns (address token) {
        token = launch("Aged", "AGED");
        vm.warp(block.timestamp + age);
    }

    function buy(address token, address who, uint256 amount) internal returns (uint256 out) {
        vm.prank(who);
        out = pad.buy{value: amount}(token, 0, address(0));
    }

    function sell(address token, address who, uint256 amount) internal returns (uint256 out) {
        vm.startPrank(who);
        CurveToken(token).approve(address(pad), amount);
        out = pad.sell(token, amount, 0, address(0));
        vm.stopPrank();
    }

    function curveOf(address token)
        internal
        view
        returns (uint128 vQuote, uint128 vBase, uint128 realBase, uint128 realQuote)
    {
        (vQuote, vBase, realBase, realQuote,,,,,,) = pad.curves(token);
    }

    function isGraduated(address token) internal view returns (bool g) {
        (,,,,,, g,,,) = pad.curves(token);
    }

    function creatorFeeBpsOf(address token) internal view returns (uint16 b) {
        (,,,,,,,, b,) = pad.curves(token);
    }

    /// Drives a token all the way to graduation, past both time gates.
    function graduate(address token) internal {
        vm.warp(block.timestamp + MIN_CURVE_SECONDS + 1);
        buy(token, whale, 50 ether);
    }

    /// Total the protocol owes: every curve reserve plus every accrued fee.
    function liabilities(address[] memory tokens) internal view returns (uint256 total) {
        for (uint256 i; i < tokens.length; ++i) {
            (,,, uint128 realQuote) = curveOf(tokens[i]);
            total += realQuote;
        }
        total += pad.protocolFees();
        address[] memory a = actors();
        for (uint256 i; i < a.length; ++i) {
            total += pad.creatorFees(a[i]);
            total += pad.referrerFees(a[i]);
        }
    }
}
