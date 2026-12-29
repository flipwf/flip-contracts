// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Uniswap-V2-shaped mocks for exercising graduation in a bare VM.
/// Not for deployment.
///
/// The pair is deliberately FAITHFUL rather than permissive: `mint`, `sync`,
/// `skim` and the reserve bookkeeping follow UniswapV2Pair line for line,
/// including MINIMUM_LIQUIDITY and the min() rule once LP supply is non-zero.
/// An earlier mock accepted whatever it was handed, and a second one modelled
/// the router with `||` where Uniswap has `&&` — together they hid both ways a
/// pre-existing pair could wreck graduation. A mock that is kinder than the
/// real thing is where bugs go to hide.

interface IERC20Min {
    function transfer(address t, uint256 v) external returns (bool);
    function transferFrom(address f, address t, uint256 v) external returns (bool);
    function balanceOf(address a) external view returns (uint256);
}

interface IMintRecorder {
    function onMint(address token, uint256 tokenAmt, uint256 wethAmt, address to, uint256 lp) external;
}

contract MockWETH {
    string public constant name = "Wrapped Ether";
    string public constant symbol = "WETH";
    uint8 public constant decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function deposit() public payable {
        balanceOf[msg.sender] += msg.value;
    }

    receive() external payable {
        deposit();
    }

    /// Unwraps, like WETH9. Test exchanges deployed before this existed have
    /// no withdraw; PoolRouter pays sellers in the wrapped coin there.
    function withdraw(uint256 v) external {
        balanceOf[msg.sender] -= v;
        (bool ok,) = payable(msg.sender).call{value: v}("");
        require(ok, "withdraw failed");
    }

    function approve(address s, uint256 v) external returns (bool) {
        allowance[msg.sender][s] = v;
        return true;
    }

    function transfer(address to, uint256 v) external returns (bool) {
        balanceOf[msg.sender] -= v;
        balanceOf[to] += v;
        return true;
    }

    function transferFrom(address f, address t, uint256 v) external returns (bool) {
        allowance[f][msg.sender] -= v;
        balanceOf[f] -= v;
        balanceOf[t] += v;
        return true;
    }
}

contract MockPair {
    uint256 public constant MINIMUM_LIQUIDITY = 1000;

    address public immutable factory;
    address public token0;
    address public token1;

    uint112 private reserve0;
    uint112 private reserve1;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;

    constructor(address a, address b) {
        factory = msg.sender;
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (reserve0, reserve1, 0);
    }

    /// UniswapV2Pair.mint, unabridged except for the protocol-fee branch.
    function mint(address to) external returns (uint256 liquidity) {
        uint256 balance0 = IERC20Min(token0).balanceOf(address(this));
        uint256 balance1 = IERC20Min(token1).balanceOf(address(this));
        uint256 amount0 = balance0 - reserve0;
        uint256 amount1 = balance1 - reserve1;

        if (totalSupply == 0) {
            liquidity = _sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY;
            totalSupply += MINIMUM_LIQUIDITY;
            balanceOf[address(0)] += MINIMUM_LIQUIDITY;
        } else {
            uint256 l0 = (amount0 * totalSupply) / reserve0;
            uint256 l1 = (amount1 * totalSupply) / reserve1;
            liquidity = l0 < l1 ? l0 : l1;
        }
        require(liquidity > 0, "UniswapV2: INSUFFICIENT_LIQUIDITY_MINTED");
        totalSupply += liquidity;
        balanceOf[to] += liquidity;

        reserve0 = uint112(balance0);
        reserve1 = uint112(balance1);

        MockFactory(factory).reportMint(amount0, amount1, to, liquidity);
    }

    /// Anyone may call this on a real pair, which is what makes a donated
    /// reserve possible in the first place.
    function sync() external {
        reserve0 = uint112(IERC20Min(token0).balanceOf(address(this)));
        reserve1 = uint112(IERC20Min(token1).balanceOf(address(this)));
    }

    function _sqrt(uint256 y) private pure returns (uint256 z) {
        if (y > 3) {
            z = y;
            uint256 x = y / 2 + 1;
            while (x < z) {
                z = x;
                x = (y / x + x) / 2;
            }
        } else if (y != 0) {
            z = 1;
        }
    }
}

contract MockFactory {
    mapping(address => mapping(address => address)) public pairs;
    address public immutable recorder;
    address public immutable weth;

    constructor(address _recorder, address _weth) {
        recorder = _recorder;
        weth = _weth;
    }

    function getPair(address a, address b) external view returns (address) {
        return pairs[a][b];
    }

    /// Permissionless, as on the real factory — and reverts on a duplicate,
    /// as on the real factory, because both properties matter to the attacks.
    function createPair(address a, address b) external returns (address pair) {
        require(a != b, "UniswapV2: IDENTICAL_ADDRESSES");
        require(pairs[a][b] == address(0), "UniswapV2: PAIR_EXISTS");
        pair = address(new MockPair(a, b));
        pairs[a][b] = pair;
        pairs[b][a] = pair;
    }

    /// Pairs report their mints here so tests can assert on what graduation
    /// actually delivered, whichever side of the pair the token landed on.
    function reportMint(uint256 amount0, uint256 amount1, address to, uint256 lp) external {
        MockPair p = MockPair(msg.sender);
        require(pairs[p.token0()][p.token1()] == msg.sender, "not a pair");
        bool wethIs0 = p.token0() == weth;
        IMintRecorder(recorder).onMint(
            wethIs0 ? p.token1() : p.token0(),
            wethIs0 ? amount1 : amount0,
            wethIs0 ? amount0 : amount1,
            to,
            lp
        );
    }
}

/// Stands in for the router. The launchpad only ever asks it for `factory()`;
/// it also keeps the running record of every mint, which is the surface the
/// tests and invariants assert against.
contract MockRouter is IMintRecorder {
    MockFactory public immutable fac;
    address public immutable weth;

    uint256 public lastTokenAmount;
    uint256 public lastEthAmount;
    address public lastRecipient;
    address public lastToken;
    uint256 public lastLp;

    // Cumulative, for the invariant suite: these let an invariant check every
    // pool ever seeded rather than only the most recent one.
    uint256 public poolsCreated;
    uint256 public totalEthReceived;
    uint256 public totalTokensReceived;
    /// Counts any LP recipient that is not the burn address. Must stay zero.
    uint256 public nonBurnRecipients;

    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    constructor(address _weth) {
        weth = _weth;
        fac = new MockFactory(address(this), _weth);
    }

    function factory() external view returns (address) {
        return address(fac);
    }

    function onMint(address token, uint256 tokenAmt, uint256 wethAmt, address to, uint256 lp) external {
        require(msg.sender == address(fac), "only factory");
        lastToken = token;
        lastTokenAmount = tokenAmt;
        lastEthAmount = wethAmt;
        lastRecipient = to;
        lastLp = lp;
        poolsCreated++;
        totalEthReceived += wethAmt;
        totalTokensReceived += tokenAmt;
        if (to != DEAD) nonBurnRecipients++;
    }
}
