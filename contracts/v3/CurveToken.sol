// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address);
    function createPair(address tokenA, address tokenB) external returns (address);
}

/**
 * @title  FLIP curve token
 * @notice An ERC-20 with a fixed supply, launched on a flip.wf bonding curve.
 *
 *         - The whole supply is created once, in the constructor. There is
 *           no mint function.
 *         - There is no owner, no fee or tax on transfers, no blocklist and
 *           no way to change a balance.
 *         - Until graduation it cannot be sent to its own DEX pair, so that
 *           nobody can set the pool's price early; holders sell on the curve.
 *           Every other transfer is always open.
 */
contract CurveToken {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    address public launchpad;
    /// @notice The DEX pair this token graduates into. Created at launch.
    address public pair;
    /// @notice False until graduation. While false, NOTHING can be sent to
    ///         `pair` — see `_move`.
    bool public pairOpen;

    /// @notice True when balances were frozen for a holder payout at the
    ///         moment the pair opened. Off for most tokens, which then pay
    ///         nothing extra per transfer.
    bool public snapshotOn;
    /// @notice Supply in holders' hands at the snapshot: everything except
    ///         what the launchpad still held and what was already burned.
    uint256 public snapshotEligible;
    mapping(address => uint256) private _snapBal;
    mapping(address => bool) private _snapped;
    address private constant _DEAD = 0x000000000000000000000000000000000000dEaD;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    error InsufficientBalance();
    error InsufficientAllowance();
    error ZeroLaunchpad();
    error PairLocked();
    error NotLaunchpad();

    /**
     * Mints the whole supply to the launchpad and finds this token's DEX pair.
     * getPair first: a token's address is predictable, and anyone who created
     * the pair ahead of us would otherwise make createPair revert and block
     * the launch. An empty pre-created pair is exactly as good as ours.
     */
    constructor(
        string memory _name,
        string memory _symbol,
        uint256 _supply,
        address _launchpad,
        address _factory,
        address _weth
    ) {
        // A zero launchpad would put the entire supply out of reach for good.
        if (_launchpad == address(0)) revert ZeroLaunchpad();
        name = _name;
        symbol = _symbol;
        launchpad = _launchpad;
        address p = IUniswapV2Factory(_factory).getPair(address(this), _weth);
        if (p == address(0)) p = IUniswapV2Factory(_factory).createPair(address(this), _weth);
        pair = p;
        totalSupply = _supply;
        balanceOf[_launchpad] = _supply;
        emit Transfer(address(0), _launchpad, _supply);
    }

    function transfer(address to, uint256 v) external returns (bool) {
        _move(msg.sender, to, v);
        return true;
    }

    function approve(address s, uint256 v) external returns (bool) {
        allowance[msg.sender][s] = v;
        emit Approval(msg.sender, s, v);
        return true;
    }

    function transferFrom(address f, address t, uint256 v) external returns (bool) {
        uint256 a = allowance[f][msg.sender];
        if (a != type(uint256).max) {
            if (a < v) revert InsufficientAllowance();
            allowance[f][msg.sender] = a - v;
        }
        _move(f, t, v);
        return true;
    }

    /// @notice Opens the pair, for good: nothing in this contract can close it
    ///         again. Called by the launchpad in the graduation transaction,
    ///         immediately before it seeds the pair.
    function openPair() external {
        _openPair();
    }

    /// @notice The same, and freezes balances as of now for a payout to holders.
    function openPairWithSnapshot() external {
        _openPair();
        if (!snapshotOn) {
            snapshotOn = true;
            snapshotEligible = totalSupply - balanceOf[launchpad] - balanceOf[_DEAD];
        }
    }

    function _openPair() private {
        if (msg.sender != launchpad) revert NotLaunchpad();
        pairOpen = true;
    }

    /// @notice What `a` held when the pair opened. Zero if no snapshot was
    ///         taken, and always zero for the launchpad and the burn address.
    /// @dev Recorded lazily: an address's balance is copied the first time it
    ///      moves after the snapshot, so until then its live balance IS its
    ///      snapshot balance.
    function balanceAtSnapshot(address a) external view returns (uint256) {
        if (!snapshotOn || a == launchpad || a == _DEAD) return 0;
        return _snapped[a] ? _snapBal[a] : balanceOf[a];
    }

    /**
     * Wallets can send the token to each other from the first block. The one
     * place it cannot go before graduation is its own DEX pair: whoever put
     * tokens there first could set the opening price of the pool that the
     * whole raise is about to be paired with. While the curve runs, holders
     * sell to the curve instead. The launchpad opens the pair for good in the
     * graduation transaction, and nothing can close it again.
     */
    function _move(address f, address t, uint256 v) private {
        if (t == pair && !pairOpen) revert PairLocked();
        uint256 b = balanceOf[f];
        if (b < v) revert InsufficientBalance();
        if (snapshotOn) {
            if (!_snapped[f]) {
                _snapped[f] = true;
                _snapBal[f] = b;
            }
            if (!_snapped[t]) {
                _snapped[t] = true;
                _snapBal[t] = balanceOf[t];
            }
        }
        unchecked {
            balanceOf[f] = b - v;
            balanceOf[t] += v;
        }
        emit Transfer(f, t, v);
    }
}
