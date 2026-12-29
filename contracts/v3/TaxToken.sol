// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address);
    function createPair(address tokenA, address tokenB) external returns (address);
}

/**
 * @title  FLIP tax token
 * @notice An ERC-20 with a fixed supply and a tax on pool buys and sells,
 *         launched on flip.wf straight into a pool while a tax is set there.
 *
 *         The tax is written once, at launch, and nobody can change it.
 *         Transfers between wallets are free. There is no mint function, no
 *         owner, no blocklist and no way to stop transfers.
 */
contract TaxToken {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    address public launcher;
    address public pair;
    address public weth;
    address public creator;
    /// @notice Tax on buys and sells against `pair`, in basis points. Fixed.
    uint16 public taxBps;
    /// @notice Share of the tax paid to the creator, in basis points. Fixed.
    uint16 public creatorTaxShareBps;

    uint256 private constant BPS = 10_000;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event CreatorTransferred(address indexed from, address indexed to);

    error InsufficientBalance();
    error InsufficientAllowance();
    error NotAllowed();
    error NothingToDistribute();
    error ZeroAddress();

    constructor(
        string memory _name,
        string memory _symbol,
        uint256 _supply,
        address _launcher,
        address _factory,
        address _weth,
        address _creator,
        uint16 _taxBps,
        uint16 _creatorTaxShareBps
    ) {
        if (_launcher == address(0) || _creator == address(0)) revert ZeroAddress();
        name = _name;
        symbol = _symbol;
        launcher = _launcher;
        address p = IUniswapV2Factory(_factory).getPair(address(this), _weth);
        if (p == address(0)) p = IUniswapV2Factory(_factory).createPair(address(this), _weth);
        pair = p;
        weth = _weth;
        creator = _creator;
        taxBps = _taxBps;
        creatorTaxShareBps = _creatorTaxShareBps;
        totalSupply = _supply;
        balanceOf[_launcher] = _supply;
        emit Transfer(address(0), _launcher, _supply);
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

    /// @notice Tokens collected as tax and not yet distributed.
    function pendingTax() external view returns (uint256) {
        return balanceOf[address(this)];
    }

    /**
     * A transfer into or out of the pair is a sell or a buy, and pays the
     * tax. Transfers between wallets never do. The launcher (seeding the pool
     * and the creator's opening buy) and this contract (selling its own tax)
     * are exempt.
     */
    function _move(address f, address t, uint256 v) private {
        uint256 b = balanceOf[f];
        if (b < v) revert InsufficientBalance();
        uint256 tax;
        if (taxBps != 0 && (f == pair || t == pair) && f != launcher && t != launcher && f != address(this)) {
            tax = (v * taxBps) / BPS;
        }
        unchecked {
            balanceOf[f] = b - v;
            balanceOf[t] += v - tax;
        }
        emit Transfer(f, t, v - tax);
        if (tax != 0) {
            balanceOf[address(this)] += tax;
            emit Transfer(f, address(this), tax);
        }
    }

    /**
     * Move the collected tax into the pair, for the launcher to sell in the
     * same transaction (PoolLauncherV3.distributeTax). The pair cannot pay a
     * swap out to the token itself, which is why the selling happens there.
     */
    function sendTaxToPair() external returns (uint256 amount) {
        if (msg.sender != launcher) revert NotAllowed();
        amount = balanceOf[address(this)];
        if (amount == 0) revert NothingToDistribute();
        _move(address(this), pair, amount); // exempt: from this contract
    }

    /// @notice Hand the creator's share of future tax to another address.
    function transferCreator(address to) external {
        if (msg.sender != creator) revert NotAllowed();
        if (to == address(0)) revert ZeroAddress();
        emit CreatorTransferred(creator, to);
        creator = to;
    }
}
