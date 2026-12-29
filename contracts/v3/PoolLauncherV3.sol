// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*//////////////////////////////////////////////////////////////////////////
                            PoolLauncherV3  (EVM)

    A token that skips the bonding curve: it is created and put straight
    into a Uniswap V2 pool in one transaction, with the creator's ETH as the
    other side and the LP tokens sent to the burn address.

    - Fixed supply of 1,000,000,000, all of it in the pool. No mint, no
      owner, no team allocation.
    - The creator may buy in the same transaction, before anyone else can.
    - With the tax at 0 the token is a PlainToken: an ERC-20 and nothing
      else. If the owner of this launcher has set a tax, never above
      MAX_TAX_BPS, new launches are TaxTokens. Each copies the value when it
      launches and keeps it for ever: nobody can change the tax of a token
      people already hold.
    - Tax is collected in tokens inside the token contract and turned into
      ETH by distributeTax, split between the creator and the platform.
    - The site's buys and sells go through this contract, which can charge a
      small fee (capped by MAX_TRADE_FEE_BPS). Anyone can also trade the pair
      directly, and nothing here can stop launches, buys or sells.

    Only chains where the native coin is wrapped (WETH, WBNB) are supported.
//////////////////////////////////////////////////////////////////////////*/

import {PlainToken} from "./PlainToken.sol";
import {TaxToken} from "./TaxToken.sol";
import {IUniswapV2Factory, IUniswapV2Pair, IWETH} from "./Dex.sol";

interface IERC20 {
    function balanceOf(address a) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

contract PoolLauncherV3 {
    /// @notice Which FLIP launcher this is, for the site and the indexer.
    uint8 public constant VERSION = 3;
    uint256 public constant SUPPLY = 1_000_000_000 ether;
    /// @notice The highest buy/sell tax the owner can ever set: 10%.
    uint16 public constant MAX_TAX_BPS = 1000;
    /// @notice The highest fee on the site's own buys and sells: 1%.
    uint16 public constant MAX_TRADE_FEE_BPS = 100;
    uint256 private constant BPS = 10_000;
    address private constant LP_BURN = 0x000000000000000000000000000000000000dEaD;

    address public immutable factory;
    address public immutable weth;

    address public owner;
    address public pendingOwner;
    /// @notice May call distributeTax on any token, for an automatic payout.
    address public keeper;
    address public feeRecipient;

    /// @notice Tax that the NEXT launches get. Existing tokens keep theirs.
    uint16 public taxBps;
    /// @notice Share of that tax paid to the creator, for the next launches.
    uint16 public creatorTaxShareBps;
    /// @notice Fee on buys and sells made through this contract.
    uint16 public tradeFeeBps;
    /// @notice Flat fee to launch, in wei.
    uint256 public launchFee;
    /// @notice Fewest wei the creator must put in the pool.
    uint256 public minLiquidity;

    /// @notice Fees owed to feeRecipient, collected with claimFees.
    uint256 public protocolFees;
    /// @notice The pool of every token launched here; zero for any other token.
    mapping(address => address) public pairOf;
    /// @notice The fixed tax of a token launched here, in basis points.
    mapping(address => uint16) public taxOf;

    uint8 private _lock = 1;

    event PoolLaunched(
        address indexed token,
        address indexed creator,
        address indexed pair,
        string name,
        string symbol,
        string metadataURI,
        uint256 liquidity,
        uint16 taxBps,
        uint16 creatorTaxShareBps
    );
    event PoolTrade(address indexed token, address indexed trader, bool isBuy, uint256 ethAmount, uint256 tokenAmount, uint256 fee);
    event TaxSet(uint16 taxBps, uint16 creatorTaxShareBps);
    event TaxDistributed(address indexed token, uint256 tokens, uint256 ethOut, uint256 toCreator, uint256 toPlatform);
    event TradeFeeSet(uint16 bps);
    event LaunchFeeSet(uint256 fee, uint256 minLiquidity);
    event FeeRecipientSet(address a);
    event KeeperSet(address a);
    event FeesClaimed(address to, uint256 amount);
    event OwnershipTransferStarted(address indexed from, address indexed to);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error BadParams();
    error NotEnoughLiquidity();
    error NotPoolToken();
    error Expired();
    error Slippage();
    error ZeroAmount();
    error TransferFailed();
    error Reentrancy();
    error BadName();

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

    /// @param _factory      Uniswap V2 (or PancakeSwap V2) factory
    /// @param _weth         wrapped native coin
    /// @param _feeRecipient where launch fees, trade fees and the platform's tax share go
    /// @param _owner        who can change the settings below, from the first block
    constructor(address _factory, address _weth, address _feeRecipient, uint256 _minLiquidity, uint16 _tradeFeeBps, address _owner) {
        if (_factory == address(0) || _weth == address(0) || _feeRecipient == address(0) || _owner == address(0)) revert BadParams();
        if (_tradeFeeBps > MAX_TRADE_FEE_BPS) revert BadParams();
        factory = _factory;
        weth = _weth;
        feeRecipient = _feeRecipient;
        minLiquidity = _minLiquidity;
        tradeFeeBps = _tradeFeeBps;
        owner = _owner;
        creatorTaxShareBps = 5000;
        emit OwnershipTransferred(address(0), _owner);
    }

    /// @notice Whether a token was launched here.
    function isPoolToken(address token) public view returns (bool) {
        return pairOf[token] != address(0);
    }

    receive() external payable {
        if (msg.sender != weth) revert TransferFailed();
    }

    // ───────────────────────────── launch ─────────────────────────────

    /**
     * Create a token and its pool.
     *
     * msg.value = launchFee + liquidity + buyValue. All of the supply goes
     * into the pool against `liquidity`, and the LP tokens are burned. When
     * `buyValue` is not zero the creator then buys with it, tax-free, in the
     * same transaction, and must get at least `minTokensOut`.
     */
    function launch(
        string calldata name_,
        string calldata symbol_,
        string calldata metadataURI,
        uint256 buyValue,
        uint256 minTokensOut
    ) external payable nonReentrant returns (address token) {
        uint256 nl = bytes(name_).length;
        uint256 sl = bytes(symbol_).length;
        if (nl == 0 || nl > 64 || sl == 0 || sl > 16 || bytes(metadataURI).length > 512) revert BadName();
        if (msg.value < launchFee + buyValue) revert NotEnoughLiquidity();
        uint256 liquidity = msg.value - launchFee - buyValue;
        if (liquidity < minLiquidity || liquidity == 0) revert NotEnoughLiquidity();
        protocolFees += launchFee;

        address pair;
        (token, pair) = _create(name_, symbol_, liquidity);
        // Emitted before the opening buy, so an indexer reading the logs in
        // order knows the token before it sees the buy's swap.
        uint16 tax = taxOf[token];
        emit PoolLaunched(
            token, msg.sender, pair, name_, symbol_, metadataURI, liquidity, tax, tax == 0 ? 0 : creatorTaxShareBps
        );

        if (buyValue > 0) {
            // Bought to this contract, which is tax-exempt, then handed over.
            uint256 got = _swapIn(token, pair, buyValue, address(this));
            if (got < minTokensOut) revert Slippage();
            if (!IERC20(token).transfer(msg.sender, got)) revert TransferFailed();
        }
    }

    /// @dev Deploy the token, find or create its pair, seed it and burn the LP.
    function _create(string calldata name_, string calldata symbol_, uint256 liquidity)
        private returns (address token, address pair)
    {
        uint16 tax = taxBps;
        // A pair for the new address can already exist: token addresses are
        // predictable, and anyone may call createPair. It can only hold
        // donated WETH, which becomes extra depth in the pool.
        if (tax == 0) {
            token = address(new PlainToken(name_, symbol_, SUPPLY, address(this)));
            pair = IUniswapV2Factory(factory).getPair(token, weth);
            if (pair == address(0)) pair = IUniswapV2Factory(factory).createPair(token, weth);
        } else {
            TaxToken t = new TaxToken(
                name_, symbol_, SUPPLY, address(this), factory, weth, msg.sender, tax, creatorTaxShareBps
            );
            token = address(t);
            pair = t.pair();
            taxOf[token] = tax;
        }
        pairOf[token] = pair;

        IWETH(weth).deposit{value: liquidity}();
        if (!IWETH(weth).transfer(pair, liquidity)) revert TransferFailed();
        if (!IERC20(token).transfer(pair, SUPPLY)) revert TransferFailed();
        IUniswapV2Pair(pair).mint(LP_BURN);
    }

    // ───────────────────────────── trading ─────────────────────────────

    /// @notice Buy with ETH. `minOut` is what must arrive in the wallet,
    ///         after the token's tax.
    function buy(address token, uint256 minOut, uint256 deadline)
        external payable nonReentrant returns (uint256 received)
    {
        address pair = pairOf[token];
        if (pair == address(0)) revert NotPoolToken();
        if (block.timestamp > deadline) revert Expired();
        if (msg.value == 0) revert ZeroAmount();
        uint256 fee = (msg.value * tradeFeeBps) / BPS;
        protocolFees += fee;
        uint256 before = IERC20(token).balanceOf(msg.sender);
        _swapIn(token, pair, msg.value - fee, msg.sender);
        received = IERC20(token).balanceOf(msg.sender) - before;
        if (received == 0 || received < minOut) revert Slippage();
        emit PoolTrade(token, msg.sender, true, msg.value, received, fee);
    }

    /// @notice Sell for ETH. Needs an approval for `amount`. The tax comes off
    ///         what reaches the pool; `minOut` is the ETH paid out, after fee.
    function sell(address token, uint256 amount, uint256 minOut, uint256 deadline)
        external nonReentrant returns (uint256 received)
    {
        address pair = pairOf[token];
        if (pair == address(0)) revert NotPoolToken();
        if (block.timestamp > deadline) revert Expired();
        if (amount == 0) revert ZeroAmount();
        (uint256 rT, uint256 rW, bool tokenIs0) = _reserves(pair, token);
        if (!IERC20(token).transferFrom(msg.sender, pair, amount)) revert TransferFailed();
        // What actually arrived, after the tax.
        uint256 inAmt = IERC20(token).balanceOf(pair) - rT;
        uint256 out = _amountOut(inAmt, rT, rW);
        if (out == 0) revert ZeroAmount();
        IUniswapV2Pair(pair).swap(tokenIs0 ? 0 : out, tokenIs0 ? out : 0, address(this), "");
        IWETH(weth).withdraw(out);
        uint256 fee = (out * tradeFeeBps) / BPS;
        protocolFees += fee;
        received = out - fee;
        if (received < minOut) revert Slippage();
        (bool ok,) = msg.sender.call{value: received}("");
        if (!ok) revert TransferFailed();
        emit PoolTrade(token, msg.sender, false, received, amount, fee);
    }

    /// @notice Tokens a buy of `value` wei would deliver, after fee and tax.
    function quoteBuy(address token, uint256 value) external view returns (uint256 received, uint256 fee) {
        address pair = pairOf[token];
        if (pair == address(0)) revert NotPoolToken();
        fee = (value * tradeFeeBps) / BPS;
        (uint256 rT, uint256 rW,) = _reserves(pair, token);
        uint256 out = _amountOut(value - fee, rW, rT);
        received = out - (out * taxOf[token]) / BPS;
    }

    /// @notice ETH a sell of `amount` would pay, after tax and fee.
    function quoteSell(address token, uint256 amount) external view returns (uint256 received, uint256 fee) {
        address pair = pairOf[token];
        if (pair == address(0)) revert NotPoolToken();
        (uint256 rT, uint256 rW,) = _reserves(pair, token);
        uint256 net = amount - (amount * taxOf[token]) / BPS;
        uint256 out = _amountOut(net, rT, rW);
        fee = (out * tradeFeeBps) / BPS;
        received = out - fee;
    }

    // ───────────────────────────── tax payout ─────────────────────────────

    /**
     * Sell a token's collected tax into its pool and pay out the ETH:
     * creatorTaxShareBps to the token's creator, the rest to feeRecipient.
     *
     * Restricted to the creator, the owner and the keeper: the caller chooses
     * `minEthOut`, and an open function would let anyone sell the tax with no
     * slippage limit and sandwich their own call.
     */
    function distributeTax(address token, uint256 minEthOut) external nonReentrant returns (uint256 ethOut) {
        // Only tax tokens have anything to pay out.
        if (taxOf[token] == 0) revert NotPoolToken();
        TaxToken t = TaxToken(token);
        address creator = t.creator();
        if (msg.sender != creator && msg.sender != owner && msg.sender != keeper) revert NotOwner();
        address pair = pairOf[token];
        (uint256 rT, uint256 rW, bool tokenIs0) = _reserves(pair, token);
        uint256 amount = t.sendTaxToPair();
        ethOut = _amountOut(amount, rT, rW);
        if (ethOut == 0 || ethOut < minEthOut) revert Slippage();
        IUniswapV2Pair(pair).swap(tokenIs0 ? 0 : ethOut, tokenIs0 ? ethOut : 0, address(this), "");
        IWETH(weth).withdraw(ethOut);
        uint256 toCreator = (ethOut * t.creatorTaxShareBps()) / BPS;
        _pay(creator, toCreator);
        _pay(feeRecipient, ethOut - toCreator);
        emit TaxDistributed(token, amount, ethOut, toCreator, ethOut - toCreator);
    }

    /// @dev ETH to a wallet; if it refuses ETH, the same amount as WETH, so a
    ///      contract that refuses ETH can never block the other payout.
    function _pay(address to, uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount, gas: 50_000}("");
        if (!ok) {
            IWETH(weth).deposit{value: amount}();
            if (!IWETH(weth).transfer(to, amount)) revert TransferFailed();
        }
    }

    // ───────────────────────────── owner ─────────────────────────────

    /// @notice Tax and creator share for tokens launched FROM NOW ON.
    function setTax(uint16 _taxBps, uint16 _creatorTaxShareBps) external onlyOwner {
        if (_taxBps > MAX_TAX_BPS || _creatorTaxShareBps > BPS) revert BadParams();
        taxBps = _taxBps;
        creatorTaxShareBps = _creatorTaxShareBps;
        emit TaxSet(_taxBps, _creatorTaxShareBps);
    }

    function setTradeFeeBps(uint16 bps) external onlyOwner {
        if (bps > MAX_TRADE_FEE_BPS) revert BadParams();
        tradeFeeBps = bps;
        emit TradeFeeSet(bps);
    }

    function setLaunchFee(uint256 fee, uint256 _minLiquidity) external onlyOwner {
        launchFee = fee;
        minLiquidity = _minLiquidity;
        emit LaunchFeeSet(fee, _minLiquidity);
    }

    function setFeeRecipient(address a) external onlyOwner {
        if (a == address(0)) revert BadParams();
        feeRecipient = a;
        emit FeeRecipientSet(a);
    }

    function setKeeper(address a) external onlyOwner {
        keeper = a;
        emit KeeperSet(a);
    }

    function claimFees() external nonReentrant {
        uint256 amount = protocolFees;
        if (amount == 0) revert ZeroAmount();
        protocolFees = 0;
        (bool ok,) = feeRecipient.call{value: amount}("");
        if (!ok) revert TransferFailed();
        emit FeesClaimed(feeRecipient, amount);
    }

    function transferOwnership(address a) external onlyOwner {
        pendingOwner = a;
        emit OwnershipTransferStarted(owner, a);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    // ───────────────────────────── internals ─────────────────────────────

    /// @dev Wrap `value`, send it to the pair and take the tokens out to `to`.
    function _swapIn(address token, address pair, uint256 value, address to) private returns (uint256 out) {
        (uint256 rT, uint256 rW, bool tokenIs0) = _reserves(pair, token);
        IWETH(weth).deposit{value: value}();
        if (!IWETH(weth).transfer(pair, value)) revert TransferFailed();
        out = _amountOut(value, rW, rT);
        if (out == 0) revert ZeroAmount();
        IUniswapV2Pair(pair).swap(tokenIs0 ? out : 0, tokenIs0 ? 0 : out, to, "");
    }

    function _reserves(address pair, address token) private view returns (uint256 rT, uint256 rW, bool tokenIs0) {
        (uint112 r0, uint112 r1,) = IUniswapV2Pair(pair).getReserves();
        tokenIs0 = token < weth;
        (rT, rW) = tokenIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        if (rT == 0 || rW == 0) revert NotPoolToken();
    }

    function _amountOut(uint256 amountIn, uint256 rIn, uint256 rOut) private pure returns (uint256) {
        uint256 inWithFee = amountIn * 997;
        return (inWithFee * rOut) / (rIn * 1000 + inWithFee);
    }
}
