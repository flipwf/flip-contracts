// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/**
 * @title  FLIP plain token
 * @notice An ERC-20 with a fixed supply, launched on flip.wf straight into a
 *         Uniswap V2 (or PancakeSwap V2) pool.
 *
 *         - The whole supply is created once, in the constructor. There is
 *           no mint function.
 *         - There is no owner, no fee or tax on transfers, no blocklist and
 *           no way to stop transfers or change a balance.
 */
contract PlainToken {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    error InsufficientBalance();
    error InsufficientAllowance();
    error ZeroAddress();

    /// @param _to receives the whole supply: the launcher, which puts all of it
    ///            into the pool in the same transaction.
    constructor(string memory _name, string memory _symbol, uint256 _supply, address _to) {
        if (_to == address(0)) revert ZeroAddress();
        name = _name;
        symbol = _symbol;
        totalSupply = _supply;
        balanceOf[_to] = _supply;
        emit Transfer(address(0), _to, _supply);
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

    function _move(address f, address t, uint256 v) private {
        uint256 b = balanceOf[f];
        if (b < v) revert InsufficientBalance();
        unchecked {
            balanceOf[f] = b - v;
            balanceOf[t] += v;
        }
        emit Transfer(f, t, v);
    }
}
