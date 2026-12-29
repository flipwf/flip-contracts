// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LaunchPad, LaunchToken} from "./LaunchPad.sol";

/// @dev The curve record is laid out the same in LaunchPad and LaunchPadV2;
///      only the creator (5th field) is read.
interface ICurves {
    function curves(address token) external view returns (
        uint128, uint128, uint128, uint128, address creator, uint64, bool, bool, uint16, uint256
    );
}

interface IPoolPair {
    function token0() external view returns (address);
    function getReserves() external view returns (uint112 r0, uint112 r1, uint32 t);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IPoolWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
    function transfer(address to, uint256 value) external returns (bool);
    function balanceOf(address a) external view returns (uint256);
}

/**
 * Trading a graduated token on the site, after its curve has closed. (v2)
 *
 * New in v2: one router serves several launchpads (v1 and v2), and a share
 * of the platform fee on every trade goes to the token's creator, so a
 * creator keeps earning after graduation. The share is owner-set, at most
 * 100% of the platform fee; the fee itself keeps its 3% ceiling. Creator
 * money is credited here and claimed with `claimCreatorFees`; nobody else
 * can move it.
 *
 * A token that finished its curve lives in its Uniswap V2 (or PancakeSwap V2)
 * pair. This contract lets the site keep its buy and sell box for that token:
 * it trades straight against the token's own pair, the one the launchpad
 * seeded, and takes a platform fee on the way.
 *
 * What it can and cannot do:
 *
 *  - It only trades tokens launched by an allowed launchpad whose pair is open. It
 *    never holds anyone's tokens or coins between transactions, except the
 *    platform fees it has collected, which only `claimFees` moves, and only
 *    to `feeRecipient`.
 *  - The fee is the owner's to set, never above MAX_FEE_BPS (3%). That cap is
 *    in the code and nobody can raise it.
 *  - The pool's own 0.3% fee is assumed. A pair that charges less (PancakeSwap
 *    V2 charges 0.25%) simply pays slightly less than it could; it never pays
 *    more than the pair allows, which is what would make the swap revert.
 *  - Anyone can still trade the same pair on Uniswap or PancakeSwap directly,
 *    without this fee. The fee is for the convenience of trading here.
 */
contract PoolRouterV2 {
    uint8 public constant VERSION = 2;
    /// @notice The ceiling for `feeBps`, fixed in the code: 3%.
    uint16 public constant MAX_FEE_BPS = 300;
    uint256 private constant BPS = 10_000;

    /// @notice Launchpads whose tokens this router trades.
    mapping(address => bool) public launchpads;
    address public immutable weth;
    /// @notice Copied from the launchpad. Zero when the native coin is wrapped
    ///         through `weth`; on Arc, where the gas coin is USDC, the ratio
    ///         between its native and ERC-20 units (see LaunchPad).
    uint256 public immutable nativeTokenScale;

    address public owner;
    address public feeRecipient;
    uint16 public feeBps;
    /// @notice Platform fees collected and not yet sent to `feeRecipient`.
    uint256 public fees;
    /// @notice Share of each platform fee paid to the token's creator, in bps.
    uint16 public creatorShareBps;
    /// @notice creator => coins earned and not yet claimed.
    mapping(address => uint256) public creatorFees;

    uint256 private _lock = 1;

    event PoolTrade(
        address indexed token,
        address indexed trader,
        bool isBuy,
        uint256 quoteAmount, // buy: paid in, before the fee. sell: received, after the fee
        uint256 tokenAmount,
        uint256 fee
    );
    event FeeSet(uint16 previousBps, uint16 newBps);
    event FeeRecipientChanged(address indexed previousRecipient, address indexed newRecipient);
    event FeesClaimed(address indexed to, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event LaunchpadSet(address indexed launchpad, bool allowed);
    event CreatorShareSet(uint16 previousBps, uint16 newBps);
    event CreatorFeeCredited(address indexed token, address indexed creator, uint256 amount);
    event CreatorFeesClaimed(address indexed creator, uint256 amount);

    error NotOwner();
    error BadParams();
    error Reentrancy();
    error Expired();
    error NotPooled();
    error ZeroAmount();
    error Slippage();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(address[] memory _launchpads, address _feeRecipient, uint16 _feeBps, uint16 _creatorShareBps) {
        if (_launchpads.length == 0 || _feeRecipient == address(0) || _feeBps > MAX_FEE_BPS) revert BadParams();
        if (_creatorShareBps > BPS) revert BadParams();
        weth = LaunchPad(payable(_launchpads[0])).weth();
        nativeTokenScale = LaunchPad(payable(_launchpads[0])).nativeTokenScale();
        for (uint256 i; i < _launchpads.length; ++i) _allow(_launchpads[i]);
        creatorShareBps = _creatorShareBps;
        emit CreatorShareSet(0, _creatorShareBps);
        owner = msg.sender;
        feeRecipient = _feeRecipient;
        feeBps = _feeBps;
        emit OwnershipTransferred(address(0), msg.sender);
        emit FeeSet(0, _feeBps);
        emit FeeRecipientChanged(address(0), _feeRecipient);
    }

    /// @dev Only the wrapped-coin contract sends coins here, when unwrapping.
    receive() external payable {
        if (msg.sender != weth) revert TransferFailed();
    }

    // ───────────────────────────── trading ─────────────────────────────

    /**
     * @notice Buy `token` with the coins sent. The fee is taken from them
     *         first; the rest is swapped in the token's pool.
     * @param minOut   fewest tokens to accept, or the whole thing reverts
     * @param deadline unix time after which the trade is refused
     */
    function buy(address token, uint256 minOut, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 out)
    {
        if (block.timestamp > deadline) revert Expired();
        if (msg.value == 0) revert ZeroAmount();
        address pair = _pairOf(token);

        uint256 fee = (msg.value * feeBps) / BPS;
        uint256 rest = msg.value - fee;
        uint256 units = rest;
        uint256 scale = nativeTokenScale;
        if (scale == 0) {
            IPoolWETH(weth).deposit{value: rest}();
        } else {
            // The coin is its own ERC-20: send whole units of it, and keep
            // the part below one unit with the fee rather than lose it.
            units = rest / scale;
            fee += rest - units * scale;
        }
        if (units == 0) revert ZeroAmount();

        (uint256 rQ, uint256 rT, bool quoteFirst) = _reserves(pair, token);
        if (!IPoolWETH(weth).transfer(pair, units)) revert TransferFailed();
        // What actually arrived, so a coin donated to the pair beforehand
        // cannot be counted twice.
        uint256 amountIn = IPoolWETH(weth).balanceOf(pair) - rQ;
        out = _amountOut(amountIn, rQ, rT);
        if (out == 0) revert ZeroAmount();
        if (out < minOut) revert Slippage();

        if (quoteFirst) IPoolPair(pair).swap(0, out, msg.sender, "");
        else IPoolPair(pair).swap(out, 0, msg.sender, "");

        _takeFee(token, fee);
        emit PoolTrade(token, msg.sender, true, msg.value, out, fee);
    }

    /**
     * @notice Sell `amount` of `token`. Needs an allowance for this contract.
     *         The fee is taken from the coins the pool pays out.
     * @param minOut fewest coins to receive after the fee
     */
    function sell(address token, uint256 amount, uint256 minOut, uint256 deadline)
        external
        nonReentrant
        returns (uint256 received)
    {
        if (block.timestamp > deadline) revert Expired();
        if (amount == 0) revert ZeroAmount();
        address pair = _pairOf(token);

        (uint256 rQ, uint256 rT, bool quoteFirst) = _reserves(pair, token);
        if (!LaunchToken(token).transferFrom(msg.sender, pair, amount)) revert TransferFailed();
        uint256 amountIn = LaunchToken(token).balanceOf(pair) - rT;
        uint256 outUnits = _amountOut(amountIn, rT, rQ);
        if (outUnits == 0) revert ZeroAmount();

        if (quoteFirst) IPoolPair(pair).swap(outUnits, 0, address(this), "");
        else IPoolPair(pair).swap(0, outUnits, address(this), "");

        uint256 scale = nativeTokenScale;
        uint256 gross = scale == 0 ? outUnits : outUnits * scale;
        uint256 fee = (gross * feeBps) / BPS;
        received = gross - fee;
        if (received < minOut) revert Slippage();

        if (scale == 0) {
            // A wrapped coin without `withdraw` exists on test networks (the
            // stand-in exchange of DeployTestDex). Pay in the wrapped coin
            // there rather than trap the seller.
            try IPoolWETH(weth).withdraw(outUnits) {
                _takeFee(token, fee);
                _send(msg.sender, received);
            } catch {
                if (!IPoolWETH(weth).transfer(msg.sender, received)) revert TransferFailed();
                if (fee > 0 && !IPoolWETH(weth).transfer(feeRecipient, fee)) revert TransferFailed();
            }
        } else {
            // On Arc the pair paid this contract in the coin itself.
            _takeFee(token, fee);
            _send(msg.sender, received);
        }
        emit PoolTrade(token, msg.sender, false, received, amount, fee);
    }

    // ───────────────────────────── quotes ─────────────────────────────

    /// @return out tokens a buy with `value` coins would get now
    /// @return fee the platform fee taken from `value`
    function quoteBuy(address token, uint256 value) external view returns (uint256 out, uint256 fee) {
        address pair = _pairOf(token);
        fee = (value * feeBps) / BPS;
        uint256 units = value - fee;
        if (nativeTokenScale != 0) {
            units = units / nativeTokenScale;
            fee = value - units * nativeTokenScale;
        }
        (uint256 rQ, uint256 rT,) = _reserves(pair, token);
        out = _amountOut(units, rQ, rT);
    }

    /// @return received coins a sale of `amount` tokens would pay out now, after the fee
    /// @return fee the platform fee
    function quoteSell(address token, uint256 amount) external view returns (uint256 received, uint256 fee) {
        address pair = _pairOf(token);
        (uint256 rQ, uint256 rT,) = _reserves(pair, token);
        uint256 out = _amountOut(amount, rT, rQ);
        if (nativeTokenScale != 0) out *= nativeTokenScale;
        fee = (out * feeBps) / BPS;
        received = out - fee;
    }

    // ───────────────────────────── owner ─────────────────────────────

    function setFeeBps(uint16 bps) external onlyOwner {
        if (bps > MAX_FEE_BPS) revert BadParams();
        emit FeeSet(feeBps, bps);
        feeBps = bps;
    }

    /// @notice Share of the platform fee paid to each token's creator.
    function setCreatorShareBps(uint16 bps) external onlyOwner {
        if (bps > BPS) revert BadParams();
        emit CreatorShareSet(creatorShareBps, bps);
        creatorShareBps = bps;
    }

    /// @notice Add or remove a launchpad whose tokens can be traded here.
    ///         It must use the same wrapped coin. Removing one only stops new
    ///         trades; creator money already earned stays claimable.
    function setLaunchpad(address lp, bool allowed) external onlyOwner {
        if (allowed) _allow(lp);
        else {
            launchpads[lp] = false;
            emit LaunchpadSet(lp, false);
        }
    }

    /// @notice A creator collects what trades after graduation earned them.
    function claimCreatorFees() external nonReentrant returns (uint256 amount) {
        amount = creatorFees[msg.sender];
        if (amount == 0) revert ZeroAmount();
        creatorFees[msg.sender] = 0;
        _send(msg.sender, amount);
        emit CreatorFeesClaimed(msg.sender, amount);
    }

    function setFeeRecipient(address a) external onlyOwner {
        if (a == address(0)) revert BadParams();
        emit FeeRecipientChanged(feeRecipient, a);
        feeRecipient = a;
    }

    function transferOwnership(address a) external onlyOwner {
        if (a == address(0)) revert BadParams();
        emit OwnershipTransferred(owner, a);
        owner = a;
    }

    /// @notice Sends the collected fees to `feeRecipient`. Anyone may call it;
    ///         the coins can only go to that one address.
    function claimFees() external nonReentrant {
        uint256 amount = fees;
        if (amount == 0) revert ZeroAmount();
        fees = 0;
        _send(feeRecipient, amount);
        emit FeesClaimed(feeRecipient, amount);
    }

    // ───────────────────────────── internals ─────────────────────────────

    function _allow(address lp) private {
        if (lp == address(0)) revert BadParams();
        if (LaunchPad(payable(lp)).weth() != weth) revert BadParams();
        if (LaunchPad(payable(lp)).nativeTokenScale() != nativeTokenScale) revert BadParams();
        launchpads[lp] = true;
        emit LaunchpadSet(lp, true);
    }

    /// @dev Splits a platform fee between the token's creator and the platform.
    function _takeFee(address token, uint256 fee) private {
        if (fee == 0) return;
        uint256 toCreator = (fee * creatorShareBps) / BPS;
        if (toCreator > 0) {
            (,,,, address creator,,,,,) = ICurves(LaunchToken(token).launchpad()).curves(token);
            if (creator == address(0)) {
                toCreator = 0;
            } else {
                creatorFees[creator] += toCreator;
                emit CreatorFeeCredited(token, creator, toCreator);
            }
        }
        fees += fee - toCreator;
    }

    function _pairOf(address token) private view returns (address pair) {
        // The launchpad check first: an arbitrary contract could claim any
        // pair and any state.
        if (token.code.length == 0 || !launchpads[LaunchToken(token).launchpad()]) revert NotPooled();
        if (!LaunchToken(token).pairOpen()) revert NotPooled();
        pair = LaunchToken(token).pair();
    }

    function _reserves(address pair, address token) private view returns (uint256 rQ, uint256 rT, bool quoteFirst) {
        (uint112 r0, uint112 r1,) = IPoolPair(pair).getReserves();
        quoteFirst = weth < token;
        (rQ, rT) = quoteFirst ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        if (rQ == 0 || rT == 0) revert NotPooled();
    }

    /// @dev Uniswap V2's getAmountOut, with its 0.3% pool fee.
    function _amountOut(uint256 amountIn, uint256 rIn, uint256 rOut) private pure returns (uint256) {
        uint256 inWithFee = amountIn * 997;
        return (inWithFee * rOut) / (rIn * 1000 + inWithFee);
    }

    function _send(address to, uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
