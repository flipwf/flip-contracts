// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base} from "./Base.t.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";
import {MockPair, MockWETH, MockFactory} from "contracts/Mocks.sol";

/**
 * Graduation against a pair that does the real Uniswap V2 arithmetic.
 *
 * Every test here is an attack that worked against an earlier design:
 *
 *   - seed the token's pair at an absurd ratio before graduation, so the
 *     launchpad's liquidity is added at the attacker's price;
 *   - donate one wei of WETH and call sync(), so the router's add reverts
 *     forever at any slippage setting;
 *   - wait for the operator to "accept a worse ratio" on the recovery path,
 *     and collect the whole raise.
 *
 * The design that closes them: the pair exists from launch, the token refuses
 * to be sent to it until graduation, and graduation mints directly on the pair.
 */
contract V3GraduationTest is Base {
    address internal griefer = makeAddr("griefer");

    event GraduationStalled(address indexed token, uint256 quoteHeld, uint256 tokensOwed);

    function setUp() public override {
        super.setUp();
        vm.deal(griefer, 10_000 ether);
    }

    function _pair(address token) internal view returns (MockPair) {
        return MockPair(CurveToken(token).pair());
    }

    function _expectedToPool() internal pure returns (uint256) {
        return TARGET_RAISE - (TARGET_RAISE * MIGRATION_FEE_BPS) / BPS;
    }

    /* ────────────────────────── the happy path ────────────────────────── */

    function test_clean_graduation_seeds_the_pool_and_burns_the_lp() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        MockPair pair = _pair(token);
        assertEq(address(pair), router.fac().getPair(token, weth), "pair registered at launch");
        assertFalse(CurveToken(token).pairOpen(), "locked while on the curve");

        graduate(token);

        assertTrue(isGraduated(token));
        assertTrue(CurveToken(token).pairOpen(), "opened by graduation");
        assertEq(pad.stalledQuote(token), 0, "nothing held back");
        assertEq(router.poolsCreated(), 1);
        assertEq(router.lastRecipient(), DEAD, "LP must go to the burn address");
        assertEq(router.lastTokenAmount(), LP_SUPPLY, "full LP allocation seeded");
        assertApproxEqAbs(router.lastEthAmount(), _expectedToPool(), 1e9, "the raise, less the fee");
        assertEq(CurveToken(token).balanceOf(address(pad)), 0, "pad keeps no tokens");
        assertEq(CurveToken(token).balanceOf(address(pair)), LP_SUPPLY);
        assertEq(MockWETH(payable(weth)).balanceOf(address(pair)), router.lastEthAmount());
        // Every LP unit is either burned or the pair's own permanent minimum.
        assertEq(pair.totalSupply(), pair.balanceOf(DEAD) + pair.MINIMUM_LIQUIDITY());
        assertEq(pair.balanceOf(address(pad)), 0);
    }

    /* ─────────────────── gas: no silent half-graduation ─────────────────── */

    /// Seen on Sepolia: the wallet's gas estimate let the buy succeed while
    /// the seeding inside the try/catch ran out of gas, leaving the pool
    /// unseeded. A graduating buy with too little gas must now fail whole.
    function test_a_graduating_buy_with_too_little_gas_reverts_whole() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        vm.warp(block.timestamp + MIN_CURVE_SECONDS + 1);
        // Enough for the buy itself, not for the buy plus the seeding.
        vm.prank(whale);
        (bool ok, bytes memory ret) = address(pad).call{value: 50 ether, gas: 700_000}(
            abi.encodeCall(LaunchPadV3.buy, (token, 0, address(0))));
        assertFalse(ok, "must revert, not half-graduate");
        assertEq(bytes4(ret), LaunchPadV3.GasTooLowToGraduate.selector);
        assertFalse(isGraduated(token), "the curve stays open");
        assertEq(pad.stalledQuote(token), 0);
    }

    /// The smallest limit at which a graduating buy succeeds also seeds the
    /// pool: there is no limit that closes the curve and skips the pool.
    function test_no_gas_limit_closes_the_curve_without_seeding() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        vm.warp(block.timestamp + MIN_CURVE_SECONDS + 1);
        uint256 lo = 200_000;
        uint256 hi = 3_000_000;
        // Binary search for the smallest succeeding limit, as a wallet does.
        while (lo + 1_000 < hi) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshot();
            vm.prank(whale);
            (bool ok,) = address(pad).call{value: 50 ether, gas: mid}(
                abi.encodeCall(LaunchPadV3.buy, (token, 0, address(0))));
            vm.revertTo(snap);
            if (ok) hi = mid; else lo = mid;
        }
        vm.prank(whale);
        (bool done,) = address(pad).call{value: 50 ether, gas: hi}(
            abi.encodeCall(LaunchPadV3.buy, (token, 0, address(0))));
        assertTrue(done);
        assertTrue(isGraduated(token));
        assertEq(pad.stalledQuote(token), 0, "seeded, not stalled, at the wallet's estimate");
        assertEq(router.poolsCreated(), 1);
    }

    /* ────────────────── nothing reaches the pair early ────────────────── */

    function test_tokens_cannot_be_sent_to_the_pair_before_graduation() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        address pair = address(_pair(token));
        buy(token, griefer, 1 ether);

        vm.startPrank(griefer);
        vm.expectRevert(CurveToken.PairLocked.selector);
        CurveToken(token).transfer(pair, 1);

        // transferFrom is the same door.
        CurveToken(token).approve(alice, type(uint256).max);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(CurveToken.PairLocked.selector);
        CurveToken(token).transferFrom(griefer, pair, 1);

        // Wallet-to-wallet transfers are untouched.
        vm.prank(griefer);
        CurveToken(token).transfer(alice, 1);
        assertEq(CurveToken(token).balanceOf(alice), 1);
    }

    /// The bundled launch delivers tokens to caller-chosen recipients; naming
    /// the pair as one of them must not be a way around the lock.
    function test_a_bundled_launch_cannot_deliver_to_the_pair() public {
        // The clone's address, and therefore its pair, is predictable.
        address predicted = vm.computeCreateAddress(address(pad.tokenMaker()), vm.getNonce(address(pad.tokenMaker())));
        vm.prank(griefer);
        address pair = router.fac().createPair(predicted, weth);

        address[] memory to = new address[](1);
        uint256[] memory amt = new uint256[](1);
        to[0] = pair;
        amt[0] = 0.1 ether;

        vm.prank(griefer);
        vm.expectRevert(CurveToken.PairLocked.selector);
        pad.launchBundled{value: 0.1 ether}("B", "B", "", TARGET_RAISE, to, amt);
    }

    function test_only_the_launchpad_can_open_the_pair() public {
        address token = launch("Lock", "LOCK");
        vm.prank(griefer);
        vm.expectRevert(CurveToken.NotLaunchpad.selector);
        CurveToken(token).openPair();
    }

    function test_seedPool_is_not_callable_from_outside() public {
        address token = launch("Self", "SELF");
        vm.prank(pad.owner());
        vm.expectRevert(LaunchPadV3.OnlySelf.selector);
        pad.seedPool(token, 1);
    }

    /* ─────────────────────── the pre-created pair ─────────────────────── */

    /// Creating the pair first used to be step one of the attack. It is now a
    /// no-op: the launch adopts the empty pair instead of reverting on it.
    function test_a_pre_created_pair_is_adopted_not_fatal() public {
        address predicted = vm.computeCreateAddress(address(pad.tokenMaker()), vm.getNonce(address(pad.tokenMaker())));
        vm.prank(griefer);
        address pre = router.fac().createPair(predicted, weth);

        address token = launchAged(SNIPE_WINDOW + 1);
        assertEq(token, predicted);
        assertEq(CurveToken(token).pair(), pre, "the existing pair is the pair");

        graduate(token);
        assertEq(pad.stalledQuote(token), 0);
        assertEq(router.lastTokenAmount(), LP_SUPPLY);
    }

    /* ─────────────────────── the WETH donation ─────────────────────── */

    /**
     * One wei of WETH plus sync() leaves the pair with exactly one non-zero
     * reserve. UniswapV2Router02.addLiquidity then calls quote(), which
     * requires BOTH reserves non-zero, and reverts — forever, whatever the
     * minimums. Minting on the pair directly does not care.
     */
    function test_a_weth_donation_and_sync_does_not_stall_graduation() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        MockPair pair = _pair(token);

        vm.startPrank(griefer);
        MockWETH(payable(weth)).deposit{value: 1}();
        MockWETH(payable(weth)).transfer(address(pair), 1);
        pair.sync();
        vm.stopPrank();

        graduate(token);

        assertEq(pad.stalledQuote(token), 0, "must seed on the first try");
        assertEq(router.lastTokenAmount(), LP_SUPPLY);
        assertApproxEqAbs(router.lastEthAmount(), _expectedToPool(), 1e9);
        assertEq(router.lastRecipient(), DEAD);
    }

    /// A donor cannot turn a donation into LP: with no tokens in the pair
    /// there is nothing to mint against.
    function test_a_donor_cannot_mint_lp_before_graduation() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        MockPair pair = _pair(token);

        vm.startPrank(griefer);
        MockWETH(payable(weth)).deposit{value: 10 ether}();
        MockWETH(payable(weth)).transfer(address(pair), 10 ether);
        vm.expectRevert();
        pair.mint(griefer);
        vm.stopPrank();

        assertEq(pair.totalSupply(), 0, "no LP exists before graduation");
    }

    /// Whatever is donated, with or without a sync, the pool opens holding the
    /// full token allocation and at least the raise, and the donor owns none
    /// of it.
    function testFuzz_no_donation_changes_what_graduation_delivers(uint96 dust, bool doSync) public {
        uint256 d = bound(dust, 1, 5_000 ether);
        address token = launchAged(SNIPE_WINDOW + 1);
        MockPair pair = _pair(token);

        vm.startPrank(griefer);
        MockWETH(payable(weth)).deposit{value: d}();
        MockWETH(payable(weth)).transfer(address(pair), d);
        if (doSync) pair.sync();
        vm.stopPrank();

        graduate(token);

        assertTrue(isGraduated(token));
        assertEq(pad.stalledQuote(token), 0);
        assertEq(CurveToken(token).balanceOf(address(pair)), LP_SUPPLY);
        assertGe(MockWETH(payable(weth)).balanceOf(address(pair)), _expectedToPool());
        assertEq(pair.balanceOf(griefer), 0, "the donor holds no LP");
        assertEq(pair.totalSupply(), pair.balanceOf(DEAD) + pair.MINIMUM_LIQUIDITY());
        assertEq(
            address(pad).balance,
            pad.protocolFees() + pad.creatorFees(creator),
            "every wei left in the pad is owed to someone"
        );
    }

    /* ─────────────────────── the stall fallback ─────────────────────── */

    /// Nothing known makes the seeding fail, so the failure is injected: the
    /// pair's mint is made to revert for the duration of the graduating buy.
    function _stall(address token) internal {
        address pair = address(_pair(token));
        vm.mockCallRevert(pair, abi.encodeWithSelector(MockPair.mint.selector), "boom");
        graduate(token);
        vm.clearMockedCalls();
    }

    function test_a_failed_seeding_closes_the_curve_and_holds_the_reserve() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        address pair = address(_pair(token));

        vm.mockCallRevert(pair, abi.encodeWithSelector(MockPair.mint.selector), "boom");
        vm.expectEmit(true, false, false, false);
        emit GraduationStalled(token, 0, 0);
        graduate(token); // must not revert
        vm.clearMockedCalls();

        assertTrue(isGraduated(token), "curve must still close");
        uint256 held = pad.stalledQuote(token);
        assertApproxEqAbs(held, _expectedToPool(), 1e9, "the reserve is held, not lost");
        assertEq(
            address(pad).balance,
            held + pad.protocolFees() + pad.creatorFees(creator),
            "balance equals the sum of what is owed"
        );
        // The whole attempt was rolled back: tokens here, pair still locked.
        assertEq(CurveToken(token).balanceOf(address(pad)), LP_SUPPLY);
        assertEq(CurveToken(token).balanceOf(pair), 0);
        assertEq(MockWETH(payable(weth)).balanceOf(pair), 0);
        assertFalse(CurveToken(token).pairOpen(), "a failed seeding must not leave the pair open");
        assertEq(router.poolsCreated(), 0);
    }

    function test_other_tokens_keep_working_after_a_stall() public {
        address stalled = launchAged(SNIPE_WINDOW + 1);
        _stall(stalled);
        assertGt(pad.stalledQuote(stalled), 0);

        address healthy = launchAged(SNIPE_WINDOW + 1);
        graduate(healthy);
        assertTrue(isGraduated(healthy));
        assertEq(pad.stalledQuote(healthy), 0);
        assertEq(router.poolsCreated(), 1);
    }

    /// The retry delivers exactly what the automatic path would have: the same
    /// quote, the same tokens, the same burn. It has no ratio to "accept".
    function test_the_retry_seeds_the_same_pool_the_first_try_would_have() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        _stall(token);
        uint256 held = pad.stalledQuote(token);
        uint256 feesBefore = pad.protocolFees();

        // Between the stall and the retry an attacker has all the time in the
        // world. The pair is still locked, so all they can do is donate.
        MockPair pair = _pair(token);
        vm.startPrank(griefer);
        MockWETH(payable(weth)).deposit{value: 1}();
        MockWETH(payable(weth)).transfer(address(pair), 1);
        pair.sync();
        vm.stopPrank();

        vm.prank(pad.owner());
        pad.migrateStalled(token);

        assertEq(pad.stalledQuote(token), 0);
        assertEq(router.lastEthAmount(), held, "all of the held quote, not a fraction");
        assertEq(router.lastTokenAmount(), LP_SUPPLY, "all of the tokens, not four of them");
        assertEq(router.lastRecipient(), DEAD);
        assertEq(pad.protocolFees(), feesBefore, "nothing is skimmed into fees");
        assertEq(address(pad).balance, pad.protocolFees() + pad.creatorFees(creator));
    }

    function test_a_stalled_reserve_cannot_be_spent_twice() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        _stall(token);
        vm.startPrank(pad.owner());
        pad.migrateStalled(token);
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.migrateStalled(token);
        vm.stopPrank();
    }

    function test_a_retry_that_fails_leaves_the_stall_intact() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        _stall(token);
        uint256 held = pad.stalledQuote(token);

        vm.mockCallRevert(address(_pair(token)), abi.encodeWithSelector(MockPair.mint.selector), "boom");
        vm.prank(pad.owner());
        vm.expectRevert();
        pad.migrateStalled(token);
        vm.clearMockedCalls();

        assertEq(pad.stalledQuote(token), held);
        assertFalse(CurveToken(token).pairOpen());
    }

    function test_migrateStalled_is_owner_only() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        _stall(token);
        vm.prank(griefer);
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        pad.migrateStalled(token);
    }

    function test_migrateStalled_rejects_tokens_with_no_stall() public {
        address live = launch("Live", "LIVE");
        vm.startPrank(pad.owner());
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.migrateStalled(live);
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.migrateStalled(address(0xdead1));
        vm.stopPrank();

        address clean = launchAged(SNIPE_WINDOW + 1);
        graduate(clean);
        vm.prank(pad.owner());
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.migrateStalled(clean);
    }

    /* ───────────────────────── the raise band ───────────────────────── */

    function test_a_fresh_pad_accepts_no_launches_until_the_band_is_set() public {
        LaunchPadV3 fresh = new LaunchPadV3(address(router), weth, feeRecipient, _shipped(), 0.1 ether, 0);
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        fresh.launch("X", "X", "", TARGET_RAISE);
    }

    /// The dust-raise launch: buy the whole curve for a thousand wei and be
    /// listed as a fair launch. Rejected at the contract, not the frontend.
    function test_a_launch_outside_the_band_is_rejected() public {
        pad.setRaiseBounds(4 ether, 6 ether);

        vm.startPrank(creator);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.launch("Dust", "DUST", "", 1000);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.launch("Low", "LOW", "", 4 ether - 1);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.launch("High", "HIGH", "", 6 ether + 1);

        pad.launch("Min", "MIN", "", 4 ether);
        pad.launch("Max", "MAX", "", 6 ether);
        vm.stopPrank();
    }

    function test_the_band_is_owner_only_and_must_be_sane() public {
        vm.prank(griefer);
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        pad.setRaiseBounds(1, 2);

        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.setRaiseBounds(0, 2);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.setRaiseBounds(3, 2);
    }

    /* ──────────────────────── referrer approval ──────────────────────── */

    /// An open referral field is a fee discount for anyone with a second
    /// address. An unapproved referrer earns nothing; the protocol keeps it.
    function test_an_unapproved_referrer_earns_nothing() public {
        address token = launchAged(SNIPE_WINDOW + 1);
        address sock = makeAddr("sock");

        uint256 before = pad.protocolFees();
        vm.prank(griefer);
        pad.buy{value: 1 ether}(token, 0, sock);

        assertEq(pad.referrerFees(sock), 0);
        uint256 fee = (1 ether * TOTAL_FEE_BPS) / BPS;
        uint256 toCreator = (fee * CREATOR_FEE_BPS) / TOTAL_FEE_BPS;
        assertEq(pad.protocolFees() - before, fee - toCreator, "protocol keeps its whole share");

        pad.setReferrerApproved(sock, true);
        vm.prank(griefer);
        pad.buy{value: 1 ether}(token, 0, sock);
        assertGt(pad.referrerFees(sock), 0, "approved partners are paid");

        pad.setReferrerApproved(sock, false);
        uint256 earned = pad.referrerFees(sock);
        vm.prank(griefer);
        pad.buy{value: 1 ether}(token, 0, sock);
        assertEq(pad.referrerFees(sock), earned, "and stop being paid when removed");
    }

    function test_referrer_approval_is_owner_only() public {
        vm.prank(griefer);
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        pad.setReferrerApproved(griefer, true);
    }

    /* ─────────────────────────── the launch fee ─────────────────────────── */

    event LaunchFeePaid(address indexed token, address indexed creator, uint256 amount);

    function test_launch_fee_is_charged_once_and_goes_to_the_protocol() public {
        pad.setLaunchFee(0.01 ether);
        uint256 before = pad.protocolFees();

        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.LaunchFeeNotPaid.selector);
        pad.launch("Free", "FREE", "", TARGET_RAISE);

        vm.expectEmit(false, true, false, true);
        emit LaunchFeePaid(address(0), creator, 0.01 ether);
        vm.prank(creator);
        address t = pad.launch{value: 0.01 ether}("Paid", "PAID", "", TARGET_RAISE);

        assertEq(pad.protocolFees() - before, 0.01 ether, "the whole fee is protocol revenue");
        (,,, uint128 reserve) = curveOf(t);
        assertEq(reserve, 0, "none of it touches the curve");
        assertEq(CurveToken(t).balanceOf(creator), 0, "a fee alone buys nothing");
        assertEq(address(pad).balance, pad.protocolFees() + pad.creatorFees(creator));
    }

    /// Anything sent beyond the fee is the opening buy, priced exactly as the
    /// same buy would be with no fee configured.
    function test_value_beyond_the_fee_is_the_opening_buy() public {
        vm.prank(creator);
        address plain = pad.launch{value: 0.3 ether}("A", "A", "", TARGET_RAISE);
        uint256 plainOut = CurveToken(plain).balanceOf(creator);

        pad.setLaunchFee(0.02 ether);
        vm.prank(alice);
        address paid = pad.launch{value: 0.32 ether}("B", "B", "", TARGET_RAISE);
        assertEq(CurveToken(paid).balanceOf(alice), plainOut, "0.32 - 0.02 fee buys what 0.30 bought");
    }

    function test_bundled_launch_pays_the_fee_on_top_of_its_amounts() public {
        pad.setLaunchFee(0.01 ether);
        address[] memory to = new address[](2);
        uint256[] memory amt = new uint256[](2);
        to[0] = alice; to[1] = bob;
        amt[0] = 0.1 ether; amt[1] = 0.2 ether;

        vm.startPrank(creator);
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.launchBundled{value: 0.3 ether}("N", "N", "", TARGET_RAISE, to, amt);
        uint256 before = pad.protocolFees();
        address t = pad.launchBundled{value: 0.31 ether}("Y", "Y", "", TARGET_RAISE, to, amt);
        vm.stopPrank();

        assertGt(CurveToken(t).balanceOf(alice), 0);
        assertGt(CurveToken(t).balanceOf(bob), 0);
        assertGe(pad.protocolFees() - before, 0.01 ether);
    }

    function test_launch_fee_is_owner_only_and_capped() public {
        vm.prank(griefer);
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        pad.setLaunchFee(1);

        uint256 max = pad.MAX_LAUNCH_FEE();
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.setLaunchFee(max + 1);
        pad.setLaunchFee(max);
        pad.setLaunchFee(0);
        assertEq(pad.launchFee(), 0);
    }

    /// The fee must not open a hole in the books: after a full life cycle the
    /// contract holds exactly what it owes.
    function test_launch_fee_keeps_the_accounting_exact_through_graduation() public {
        pad.setLaunchFee(0.05 ether);
        vm.prank(creator);
        address t = pad.launch{value: 0.05 ether}("G", "G", "", TARGET_RAISE);
        vm.warp(block.timestamp + SNIPE_WINDOW + 1);
        graduate(t);
        assertTrue(isGraduated(t));
        assertEq(address(pad).balance, pad.protocolFees() + pad.creatorFees(creator));
    }

    /* ─────────────────────────── the fee cap ─────────────────────────── */

    /// protocol 4% + creator default 1% passed the old check, and the
    /// creator's one edit then took the total to 7%.
    function test_the_fee_cap_holds_after_the_creator_edit() public {
        LaunchPadV3.Params memory p = _shipped();
        p.protocolFeeBps = 400;
        p.creatorFeeBps = 100;
        p.maxCreatorFeeBps = 300;
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        new LaunchPadV3(address(router), weth, feeRecipient, p, 0.1 ether, 0);

        p.maxCreatorFeeBps = 100;
        new LaunchPadV3(address(router), weth, feeRecipient, p, 0.1 ether, 0);
    }

    /// A router that cannot name its factory is a deploy-time mistake.
    function test_a_router_without_a_factory_is_rejected_at_deploy() public {
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        new LaunchPadV3(makeAddr("notARouter"), weth, feeRecipient, _shipped(), 0.1 ether, 0);
    }

    function _shipped() internal pure returns (LaunchPadV3.Params memory) {
        return LaunchPadV3.Params({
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
        });
    }
}
