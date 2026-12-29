// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LaunchPadV3, CurveToken} from "contracts/v3/LaunchPadV3.sol";
import {MockRouter, MockPair} from "contracts/Mocks.sol";

/**
 * A stand-in for Arc's USDC: one balance with two views.
 *
 * Natively the coin has 18 decimals (msg.value, address.balance). Through
 * this ERC-20 interface the same balance reads with 6. `transfer` therefore
 * moves native value. A normal contract cannot debit its caller's native
 * balance, which the real thing does as a precompile, so this mock uses the
 * test VM's `deal` to do it. That makes it a faithful model of the
 * arithmetic and nothing more: it says the contract's accounting is right
 * for a coin shaped like this, not that Arc behaves like this mock. Run the
 * real thing on Arc's testnet before mainnet.
 */
contract MockNativeUSDC is Test {
    uint256 public constant SCALE = 1e12;
    uint8 public constant decimals = 6;

    function balanceOf(address a) external view returns (uint256) {
        return a.balance / SCALE;
    }

    function transfer(address to, uint256 units) external returns (bool) {
        uint256 value = units * SCALE;
        require(msg.sender.balance >= value, "insufficient");
        vm.deal(msg.sender, msg.sender.balance - value);
        vm.deal(to, to.balance + value);
        return true;
    }

    /// A wrapper would have this. The native token does not, and the pad
    /// must never call it in this mode.
    function deposit() external payable {
        revert("there is nothing to wrap on this chain");
    }
}

contract V3NativeTokenTest is Test {
    uint256 constant E = 1e18;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    LaunchPadV3 pad;
    MockRouter router;
    MockNativeUSDC usdc;
    address creator = makeAddr("creator");
    address whale = makeAddr("whale");

    function _params() internal pure returns (LaunchPadV3.Params memory) {
        return LaunchPadV3.Params({
            curveSupply: 800_000_000 * E, lpSupply: 200_000_000 * E, floorVBase: 280_000_000 * E,
            protocolFeeBps: 80, creatorFeeBps: 20, maxCreatorFeeBps: 100, referrerShareBps: 2500,
            migrationFeeBps: 150, snipeTaxBps: 1000, snipeWindow: 300, minCurveSeconds: 600,
            walletCapBps: 1000
        });
    }

    function setUp() public {
        usdc = new MockNativeUSDC();
        router = new MockRouter(address(usdc));
        // A 15,000 USDC raise; launch fee ceiling of 25 USDC.
        pad = new LaunchPadV3(address(router), address(usdc), address(this), _params(), 25 * E, 1e12);
        pad.setRaiseBounds(uint128(10_000 * E), uint128(20_000 * E));
        vm.deal(creator, 1_000 * E);
        vm.deal(whale, 1_000_000 * E);
    }

    function test_graduation_seeds_the_pool_with_the_native_token_itself() public {
        pad.setLaunchFee(5 * E);
        vm.prank(creator);
        address token = pad.launch{value: 5 * E}("Arc Coin", "ARCC", "", 15_000 * E);
        address pair = CurveToken(token).pair();

        vm.warp(block.timestamp + 700);
        // An amount with digits below one micro-USDC, to force a remainder.
        vm.prank(whale);
        pad.buy{value: 40_000 * E + 123_456_789}(token, 0, address(0));

        (,,, uint128 realQuote,,, bool graduated,,,) = pad.curves(token);
        assertTrue(graduated, "the curve closed");
        assertEq(realQuote, 0);
        assertEq(pad.stalledQuote(token), 0, "seeded on the first try");

        uint256 inPool = pair.balance; // native wei the pair now holds
        assertGt(inPool, 14_000 * E, "the raise is in the pool");
        assertEq(inPool % 1e12, 0, "a whole number of token units");
        assertEq(usdc.balanceOf(pair), inPool / 1e12, "and the token view agrees");
        assertEq(router.lastEthAmount(), inPool / 1e12, "the pair minted against exactly that");
        assertEq(router.lastTokenAmount(), 200_000_000 * E);
        assertEq(router.lastRecipient(), DEAD, "LP burned");

        // Nothing is left unowned: the sub-unit remainder went to protocol fees.
        assertEq(
            address(pad).balance,
            pad.protocolFees() + pad.creatorFees(creator),
            "every wei in the pad is owed to someone"
        );
    }

    function test_the_launch_fee_ceiling_is_set_per_deployment() public {
        assertEq(pad.MAX_LAUNCH_FEE(), 25 * E);
        pad.setLaunchFee(25 * E);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        pad.setLaunchFee(25 * E + 1);
    }

    function test_a_nonsense_scale_is_rejected_at_deploy() public {
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        new LaunchPadV3(address(router), address(usdc), address(this), _params(), 1 ether, 1);
        vm.expectRevert(LaunchPadV3.BadParams.selector);
        new LaunchPadV3(address(router), address(usdc), address(this), _params(), 1 ether, 1e19);
    }

    // There is deliberately no stalled-seeding test in this mode. The mock
    // moves native value with the VM's `deal`, and `deal` is not undone when
    // the surrounding call reverts, so a failed attempt would appear to have
    // paid the pair. That is the mock's behaviour, not the contract's: the
    // stall and retry path is the same code in both modes and is covered
    // against real transfers in Graduation.t.sol.
}
