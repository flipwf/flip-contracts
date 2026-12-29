// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {CurveToken} from "contracts/v3/LaunchPadV3.sol";
import {LaunchPadV3} from "contracts/v3/LaunchPadV3.sol";
import {MockRouter, MockWETH} from "contracts/Mocks.sol";

/**
 * What a creator can choose: the opening-window cap, locking the opening buy
 * (30 / 90 / 365 days), up to 10 fee payees, and handing the role over.
 */
contract V3OptionsTest is Test {
    LaunchPadV3 internal pad;
    MockRouter internal router;
    address internal weth;

    uint256 internal constant E18 = 1e18;
    uint256 internal constant TARGET_RAISE = 5 * E18;
    uint16 internal constant CAP_BPS = 300; // 3% of the raise
    uint256 internal constant CAP = (TARGET_RAISE * CAP_BPS) / 10_000; // 0.15 ether
    uint256 internal constant LAUNCH_FEE = 0;

    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal whale = makeAddr("whale");
    address internal feeRecipient = makeAddr("feeRecipient");

    function setUp() public {
        weth = address(new MockWETH());
        router = new MockRouter(weth);
        pad = new LaunchPadV3(
            address(router),
            weth,
            feeRecipient,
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
                walletCapBps: CAP_BPS
            }),
            0.1 ether,
            0
        );
        pad.setRaiseBounds(1, type(uint128).max);
        pad.setFeeSplitCaps(5000, 5000, 5000);
        address[6] memory a = [creator, alice, bob, carol, whale, feeRecipient];
        for (uint256 i; i < a.length; ++i) vm.deal(a[i], 10_000 ether);
        vm.warp(1_800_000_000);
    }

    // ───────────────────────────── helpers ─────────────────────────────

    function _opts(uint16 lockDays) internal pure returns (LaunchPadV3.LaunchOptions memory o) {
        o.lockDays = lockDays;
    }

    function _launch() internal returns (address t) {
        vm.prank(creator);
        t = pad.launch("Token", "TKN", "ipfs://m", TARGET_RAISE);
    }

    function _launchLocked(uint16 lockDays, uint256 devBuy) internal returns (address t) {
        vm.prank(creator);
        t = pad.launchWithOptions{value: devBuy}("Token", "TKN", "ipfs://m", TARGET_RAISE, _opts(lockDays));
    }

    function _buy(address t, address who, uint256 v) internal returns (uint256) {
        vm.prank(who);
        return pad.buy{value: v}(t, 0, address(0));
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _creatorShare(uint256 quoteIn) internal pure returns (uint256) {
        uint256 fee = (quoteIn * 100) / 10_000;
        return (fee * 20) / 100;
    }

    // ───────────────────────────── basics ─────────────────────────────

    function test_version() public view {
        assertEq(pad.VERSION(), 3);
    }

    function test_deployRejectsCapAbove100Percent() public {
        LaunchPadV3.Params memory p;
        (p.curveSupply, p.lpSupply, p.floorVBase) = (800_000_000 * E18, 200_000_000 * E18, 280_000_000 * E18);
        p.maxCreatorFeeBps = 0;
        p.walletCapBps = 10_001;
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        new LaunchPadV3(address(router), weth, feeRecipient, p, 0, 0);
    }

    // ───────────────────────────── wallet cap ─────────────────────────

    function test_capIsShareOfRaise() public {
        address t = _launch();
        _buy(t, alice, CAP);
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        _buy(t, alice, 1);
        // Every wallet has its own allowance.
        _buy(t, bob, CAP);
    }

    function test_capScalesWithTheRaise() public {
        vm.prank(creator);
        address t = pad.launch("Small", "SML", "ipfs://m", 1 ether);
        uint256 cap = (1 ether * uint256(CAP_BPS)) / 10_000; // 0.03
        _buy(t, alice, cap);
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        _buy(t, alice, 1);
    }

    function test_capEndsWithTheWindow() public {
        address t = _launch();
        _buy(t, alice, CAP);
        vm.warp(_now() + 301);
        _buy(t, alice, 1 ether);
        assertGt(CurveToken(t).balanceOf(alice), 0);
    }

    function test_creatorOpeningBuyUsesCreatorCap() public {
        vm.prank(creator);
        address t = pad.launch{value: CAP}("T", "T", "m", TARGET_RAISE);
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        _buy(t, creator, 1);
    }

    function test_openingBuyAboveCapReverts() public {
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        pad.launch{value: CAP + 1}("T", "T", "m", TARGET_RAISE);
    }

    function test_bundleCannotMultiplyTheCap() public {
        address[] memory to = new address[](2);
        (to[0], to[1]) = (alice, bob);
        uint256[] memory amt = new uint256[](2);
        (amt[0], amt[1]) = (0.1 ether, 0.1 ether); // 0.2 > 0.15 together
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        pad.launchBundled{value: 0.2 ether}("T", "T", "m", TARGET_RAISE, to, amt);

        (amt[0], amt[1]) = (0.07 ether, 0.08 ether); // exactly the cap
        vm.prank(creator);
        address t = pad.launchBundled{value: 0.15 ether}("T", "T", "m", TARGET_RAISE, to, amt);
        assertGt(CurveToken(t).balanceOf(alice), 0);
        assertGt(CurveToken(t).balanceOf(bob), 0);
        // ...and the creator has nothing left in the window.
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        _buy(t, creator, 1);
    }

    function test_ownerCanTuneOrDisableCap() public {
        vm.expectRevert(LaunchPadV3.NotOwner.selector);
        vm.prank(alice);
        pad.setWalletCapBps(0);

        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.setWalletCapBps(10_001);

        pad.setWalletCapBps(0);
        address t = _launch();
        _buy(t, alice, 1 ether); // no cap
        pad.setWalletCapBps(100); // 1% = 0.05 ether
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        _buy(t, bob, 0.05 ether + 1);
    }

    // ───────────────────────────── creator lock ───────────────────────

    function test_lockHoldsOpeningBuyUntilDate() public {
        uint256 t0 = _now();
        address t = _launchLocked(30, 0.1 ether);
        assertEq(CurveToken(t).balanceOf(creator), 0, "creator holds nothing while locked");
        (uint128 amount, uint64 unlockAt, address who) = pad.creatorLock(t);
        assertGt(amount, 0);
        assertEq(unlockAt, t0 + 30 days);
        assertEq(who, creator);

        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.StillLocked.selector);
        pad.claimLocked(t);

        vm.warp(t0 + 30 days);
        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.NotCreator.selector);
        pad.claimLocked(t);

        vm.prank(creator);
        uint256 got = pad.claimLocked(t);
        assertEq(got, amount);
        assertEq(CurveToken(t).balanceOf(creator), amount);

        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.ZeroAmount.selector);
        pad.claimLocked(t);
    }

    function test_lockPeriodsAllowed() public {
        uint16[3] memory ok = [uint16(30), 90, 365];
        for (uint256 i; i < ok.length; ++i) {
            uint256 t0 = _now();
            address t = _launchLocked(ok[i], 0.01 ether);
            (, uint64 unlockAt,) = pad.creatorLock(t);
            assertEq(unlockAt, t0 + uint256(ok[i]) * 1 days);
        }
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.BadLockPeriod.selector);
        pad.launchWithOptions{value: 0.01 ether}("T", "T", "m", TARGET_RAISE, _opts(7));
    }

    function test_lockNeedsAnOpeningBuy() public {
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.NothingToLock.selector);
        pad.launchWithOptions("T", "T", "m", TARGET_RAISE, _opts(30));
    }

    function test_lockedBuyStillUsesCreatorCap() public {
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.WalletCapExceeded.selector);
        pad.launchWithOptions{value: CAP + 1}("T", "T", "m", TARGET_RAISE, _opts(90));
    }

    function test_lockSurvivesGraduation() public {
        uint256 t0 = _now();
        address t = _launchLocked(30, 0.1 ether);
        (uint128 amount,,) = pad.creatorLock(t);
        vm.warp(t0 + 601);
        _buy(t, whale, 20 ether);
        (,,,,, , bool graduated,,,) = pad.curves(t);
        assertTrue(graduated, "graduated");
        // Locked tokens were not swept into the pool.
        assertGe(CurveToken(t).balanceOf(address(pad)), amount);
        vm.warp(t0 + 30 days);
        vm.prank(creator);
        pad.claimLocked(t);
        assertEq(CurveToken(t).balanceOf(creator), amount);
    }

    function test_launchWithOptionsAppliesSplit() public {
        LaunchPadV3.LaunchOptions memory o = _opts(0);
        o.burnBps = 5000;
        vm.prank(creator);
        address t = pad.launchWithOptions{value: 0.1 ether}("T", "T", "m", TARGET_RAISE, o);
        (, uint16 burnBps,) = pad.feeSplit(t);
        assertEq(burnBps, 5000);
        assertGt(CurveToken(t).balanceOf(creator), 0, "unlocked opening buy goes to the creator");

        o.burnBps = 5001; // above the owner's cap
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.SplitNotAllowed.selector);
        pad.launchWithOptions("T", "T", "m", TARGET_RAISE, o);
    }

    // ───────────────────────────── payees ─────────────────────────────

    function _payees(address a, uint16 ab, address b, uint16 bb)
        internal pure returns (address[] memory to, uint16[] memory bps)
    {
        to = new address[](2);
        bps = new uint16[](2);
        (to[0], to[1], bps[0], bps[1]) = (a, b, ab, bb);
    }

    function test_payeesSplitCreatorFee() public {
        address t = _launch();
        (address[] memory to, uint16[] memory bps) = _payees(alice, 7000, bob, 3000);
        vm.prank(creator);
        pad.setCreatorPayees(t, to, bps);

        _buy(t, carol, 0.1 ether);
        uint256 share = _creatorShare(0.1 ether);
        assertEq(pad.creatorFees(creator), 0, "creator gets nothing directly");
        assertEq(pad.creatorFees(alice), (share * 7000) / 10_000);
        assertEq(pad.creatorFees(alice) + pad.creatorFees(bob), share, "nothing lost to rounding");

        // Payees claim like a creator would.
        uint256 before = alice.balance;
        vm.prank(alice);
        pad.claimCreatorFees();
        assertEq(alice.balance - before, (share * 7000) / 10_000);
    }

    function test_payeesRules() public {
        address t = _launch();
        (address[] memory to, uint16[] memory bps) = _payees(alice, 7000, bob, 3000);

        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.NotCreator.selector);
        pad.setCreatorPayees(t, to, bps);

        bps[1] = 2999; // sums to 99.99%
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.BadPayees.selector);
        pad.setCreatorPayees(t, to, bps);

        (to, bps) = _payees(address(0), 5000, bob, 5000);
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.BadPayees.selector);
        pad.setCreatorPayees(t, to, bps);

        address[] memory many = new address[](11);
        uint16[] memory manyBps = new uint16[](11);
        for (uint256 i; i < 11; ++i) (many[i], manyBps[i]) = (address(uint160(i + 1)), 909);
        manyBps[10] = 910;
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.BadPayees.selector);
        pad.setCreatorPayees(t, many, manyBps);
    }

    function test_emptyPayeesResetToCreator() public {
        address t = _launch();
        (address[] memory to, uint16[] memory bps) = _payees(alice, 5000, bob, 5000);
        vm.prank(creator);
        pad.setCreatorPayees(t, to, bps);
        vm.prank(creator);
        pad.setCreatorPayees(t, new address[](0), new uint16[](0));
        assertEq(pad.payeesOf(t).length, 0);
        _buy(t, carol, 0.1 ether);
        assertEq(pad.creatorFees(creator), _creatorShare(0.1 ether));
    }

    function testFuzz_payeesNeverLoseFees(uint16 aBps, uint96 amount) public {
        aBps = uint16(bound(aBps, 1, 9999));
        uint256 v = bound(amount, 1e9, CAP);
        address t = _launch();
        (address[] memory to, uint16[] memory bps) = _payees(alice, aBps, bob, 10_000 - aBps);
        vm.prank(creator);
        pad.setCreatorPayees(t, to, bps);
        _buy(t, carol, v);

        address ref = _launch();
        _buy(ref, carol, v);
        assertEq(pad.creatorFees(alice) + pad.creatorFees(bob), pad.creatorFees(creator));
    }

    // ───────────────────────────── creator handover ───────────────────

    function test_transferCreator() public {
        address t = _launchLocked(30, 0.1 ether);
        (address[] memory to, uint16[] memory bps) = _payees(alice, 5000, bob, 5000);
        vm.prank(creator);
        pad.setCreatorPayees(t, to, bps);

        vm.prank(alice);
        vm.expectRevert(LaunchPadV3.NotCreator.selector);
        pad.transferCreator(t, alice);

        vm.prank(creator);
        pad.transferCreator(t, carol);
        assertEq(pad.payeesOf(t).length, 0, "payees reset");

        // Future fees go to the new creator.
        _buy(t, whale, 0.1 ether);
        assertEq(pad.creatorFees(carol), _creatorShare(0.1 ether));

        // The old creator has no say any more; the new one does.
        vm.prank(creator);
        vm.expectRevert(LaunchPadV3.NotCreator.selector);
        pad.setCreatorFee(t, 0);
        vm.prank(carol);
        pad.setCreatorFee(t, 0);

        // The lock stays with whoever locked.
        (,, address who) = pad.creatorLock(t);
        assertEq(who, creator);
    }

    function test_transferCreatorRejectsZeroOrSelf() public {
        address t = _launch();
        vm.startPrank(creator);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.transferCreator(t, address(0));
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.transferCreator(t, creator);
        vm.stopPrank();
    }

    // ───────────────────────────── accounting ─────────────────────────

    function test_balanceCoversEveryClaim() public {
        address t = _launchLocked(30, 0.1 ether);
        (address[] memory to, uint16[] memory bps) = _payees(alice, 6000, bob, 4000);
        vm.prank(creator);
        pad.setCreatorPayees(t, to, bps);
        _buy(t, carol, 0.1 ether);
        vm.warp(_now() + 301);
        _buy(t, whale, 1 ether);
        vm.startPrank(whale);
        CurveToken(t).approve(address(pad), type(uint256).max);
        pad.sell(t, CurveToken(t).balanceOf(whale) / 2, 0, address(0));
        vm.stopPrank();

        (,,, uint128 realQuote,,,,,,) = pad.curves(t);
        uint256 owed = uint256(realQuote) + pad.protocolFees() + pad.creatorFees(creator)
            + pad.creatorFees(alice) + pad.creatorFees(bob);
        assertGe(address(pad).balance, owed);
    }
}
