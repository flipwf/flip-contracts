// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*//////////////////////////////////////////////////////////////////////////
                            LaunchPadV3  (EVM)

  Multi-chain bonding-curve launchpad. Base / BNB / any EVM chain.

  CURVE
    Constant product over virtual reserves:  k = vQuote * vBase
    vQuote opens non-zero (virtual, unbacked) to set the launch price.
    vBase  = curveSupply + floorVBase; the floor is unbuyable and therefore
    fixes the launch -> graduation price multiple (14.88x at the shipped
    parameters). Graduation fires when the last curve token sells.

  FEATURE SET  (benchmarked against pump.fun, LetsBonk, Zora, Clanker,
                Flaunch, Virtuals, four.meme)
    - Fee split: protocol / creator / referrer, set per launch.
    - Optional flat launch fee, owner-set under a hard ceiling.
    - Decaying sniper tax over an opening window. The tax does NOT go to the
      protocol: it is added to the curve's reserve, so it ends up in the
      graduation pool. Snipers fund deeper liquidity for everyone.
    - Per-wallet buy cap during the opening window.
    - Bundled dev buy: creator can seed up to 16 wallets in the launch tx,
      closing the first-block window that bots otherwise own.
    - Creator may re-tune their own fee exactly ONCE, and only downward or
      within a hard cap (anti-"vamping").
    - Minimum time on curve before graduation can complete, so a single
      coordinated pump cannot insta-graduate.
    - LP minted to 0xdEaD: liquidity is permanent by construction.
    - The DEX pair is created at launch and cannot receive the token until
      graduation, so nobody can set the pool price before the curve does.
    - The target raise must sit inside an owner-set band, so every token on
      the pad really does share one set of economics.
    - No mint function anywhere: supply is fixed at initialize(), not
      "fixed" by a revoked permission that an owner could restore.

  FOR CREATORS
    - The opening-window wallet cap is a share of each token's own raise
      (walletCapBps). The creator's
      opening buy and a whole bundled launch count against the creator's
      cap together.
    - Creator lock: at launch the creator may lock their opening buy for
      30, 90 or 365 days. The tokens stay in this contract and only the
      creator can claim them, only after the date.
    - Creator payees: the creator's fee can be split across up to 10
      wallets. The creator role can be handed to another address
      (a team wallet, a community takeover); payees reset when it moves.
    - Owner can tune the wallet-cap share, within 0..100% of the raise.

  WHAT THE OWNER CANNOT DO
    There is no switch that stops launches, buys or sells, no way to touch a
    curve's reserve or a holder's tokens, and no way to change the curve or
    raise the trading fee of a token.

  ACCOUNTING INVARIANT
    address(this).balance  >=  SUM(curves[t].realQuote)
                             + protocolFees + SUM(creatorFees)
                             + SUM(referrerFees)
    Locked creator tokens are held here too, on top of curve and LP supply.
//////////////////////////////////////////////////////////////////////////*/

import {CurveToken} from "./CurveToken.sol";
import {CurveTokenMaker} from "./CurveTokenMaker.sol";
import {IUniswapV2Factory, IUniswapV2Pair, IWETH} from "./Dex.sol";

contract LaunchPadV3 {
    /// @notice Which FLIP launchpad this is, for the site and the indexer.
    uint8 public constant VERSION = 3;

    // ───────────────────────────── types ──────────────────────────────

    /// @dev Protocol-wide, set at deploy. Not per-launch, so every token on
    ///      the pad has identical curve shape and identical economics.
    struct Params {
        uint256 curveSupply;      // S: sellable on the curve
        uint256 lpSupply;         // seeded into the DEX at graduation
        uint256 floorVBase;       // L: unbuyable floor, sets price multiple
        uint16 protocolFeeBps;    // base trade fee to the protocol
        uint16 creatorFeeBps;     // base trade fee to the creator
        uint16 maxCreatorFeeBps;  // ceiling a creator may re-tune to
        uint16 referrerShareBps;  // share OF the protocol fee, to a referrer
        uint16 migrationFeeBps;   // cut of the raise taken at graduation
        uint16 snipeTaxBps;       // extra fee at t=0, decays to 0
        uint32 snipeWindow;       // seconds over which the tax decays
        uint32 minCurveSeconds;   // curve cannot complete before this
        uint16 walletCapBps;      // per-wallet cap in the window, bps of the raise
    }

    struct Curve {
        uint128 vQuote;
        uint128 vBase;
        uint128 realBase;      // curve tokens still unsold
        uint128 realQuote;     // quote held and owed to this curve
        address creator;
        uint64 launchTime;
        bool graduated;
        bool feeEdited;        // creator's one allowed fee change
        uint16 creatorFeeBps;  // per-token, starts at params default
        uint256 targetRaise;   // R, pinned from a USD target at creation
    }

    // ───────────────────────────── storage ────────────────────────────

    Params public params;
    CurveTokenMaker public immutable tokenMaker;
    address public immutable router;
    /// @notice Read off the router once, at deploy. Graduation talks to the
    ///         factory and the pair directly and never calls the router.
    address public immutable factory;
    address public immutable weth;
    address public owner;
    address public feeRecipient;

    mapping(address => Curve) public curves;
    mapping(address => uint256) public creatorFees;
    mapping(address => uint256) public referrerFees;
    /// @dev token => buyer => quote spent during the opening window
    mapping(address => mapping(address => uint256)) public windowSpend;
    /**
     * @dev token => quote held back because `addLiquidityETH` refused.
     *
     * Non-zero only for a graduated token whose pool could not be seeded
     * automatically (see `seedPool`). It is the exact amount `migrateStalled`
     * is allowed to send to the pair, and nothing else can move it.
     */
    mapping(address => uint256) public stalledQuote;
    uint256 public protocolFees;
    address[] public allTokens;

    /**
     * What a creator chose to do with their share of the trading fee, in
     * basis points OF THAT SHARE. Whatever is not listed goes to the creator.
     * Set at launch and never changeable: a buyer who saw "half is burned"
     * must be able to rely on it.
     *
     *   liquidityBps  added to the pool at graduation, LP burned with the rest
     *   burnBps       spent buying the token from the new pool, then burned
     *   holdersBps    paid to whoever holds the token when the pool opens
     */
    struct FeeSplit {
        uint16 liquidityBps;
        uint16 burnBps;
        uint16 holdersBps;
    }

    /// Quote accrued for each purpose while the curve runs.
    struct Pots {
        uint128 liquidity;
        uint128 burn;
        uint128 holders;
    }

    mapping(address => FeeSplit) public feeSplit;
    mapping(address => Pots) public pots;
    /// @notice The most a creator may assign to each purpose. Zero switches
    ///         that option off. Owner-set; existing tokens are not affected.
    FeeSplit public maxFeeSplit;

    struct LaunchOptions {
        uint16 liquidityBps;
        uint16 burnBps;
        uint16 holdersBps;
        uint16 lockDays;
    }

    /// @notice A creator's opening buy, held here until `unlockAt`.
    struct CreatorLock {
        uint128 amount;
        uint64 unlockAt;
        address beneficiary;
    }
    mapping(address => CreatorLock) public creatorLock;

    /// @notice Where a token's creator fee goes, if not all to the creator.
    struct Payee {
        address to;
        uint16 bps;
    }
    mapping(address => Payee[]) internal _payees;
    uint256 public constant MAX_PAYEES = 10;

    /// @notice token => quote set aside for holders when the pool opened.
    mapping(address => uint256) public holderPot;
    /// @notice token => supply the pot is divided over.
    mapping(address => uint256) public holderEligible;
    /// @notice token => quote already claimed from the pot.
    mapping(address => uint256) public holderPaid;
    mapping(address => mapping(address => bool)) public holderClaimed;

    /**
     * @notice The band a launch's target raise must fall inside.
     *
     * `launch()` takes the raise as an argument because it is pinned from a
     * USD figure that moves with the market. The band is what makes every
     * token on the pad share the same economics: without it a creator could
     * pass a raise of almost nothing and buy the whole curve for dust. The
     * owner keeps it around the current USD target. Both zero (the state
     * after deploy) means no launch is accepted until it has been set.
     */
    /// @notice Gas that must be left when a buy finishes a curve. The
    ///         heaviest seeding measured (pool, burn pot and holder snapshot)
    ///         uses about 460k; this leaves room for the 1/64 a call keeps
    ///         back and for chains that price storage higher.
    uint256 public constant SEED_GAS_MIN = 900_000;

    uint128 public raiseMin;
    uint128 public raiseMax;

    /**
     * @notice Flat fee, in native units, charged once per launch.
     *
     * Paid on top of any opening buy and credited to protocol fees. It is a
     * price for listing, not a tax on the curve: none of it touches the
     * token's reserve. Zero after deploy. The owner can change it, but never
     * above MAX_LAUNCH_FEE, so it cannot be raised into a way of blocking
     * launches or surprising a creator with a large charge.
     */
    uint256 public launchFee;
    /// @notice Ceiling for `launchFee`, fixed at deploy. It is per deployment
    ///         rather than a constant because 0.1 of the native coin is a
    ///         real fee on Ethereum and a few cents on Flow.
    uint256 public immutable MAX_LAUNCH_FEE;

    /**
     * @notice How the raise becomes the quote side of the pool.
     *
     * Zero, the usual case: the native coin is wrapped through `weth`
     * (WETH, WBNB, WFLOW) and the wrapped token is sent to the pair.
     *
     * Non-zero: the chain's native coin IS a token. On Arc the gas coin is
     * USDC, with 18 decimals as native value and 6 through its ERC-20
     * interface, both views of one balance, and there is nothing to wrap.
     * `weth` then holds that ERC-20 interface and this is the ratio between
     * the two (1e12 on Arc): the pool receives `wei / scale` token units by a
     * plain transfer. The remainder below one token unit cannot be expressed
     * in the token and is credited to protocol fees.
     */
    uint256 public immutable nativeTokenScale;

    /// @notice Referrers that may earn a share. An open referral field is a
    ///         fee discount for anyone with a second address, so the share is
    ///         paid only to addresses the owner has approved as partners.
    mapping(address => bool) public referrerApproved;

    uint256 private constant BPS = 10_000;
    uint256 private _lock = 1;

    /// @notice Graduation LP recipient. Unspendable by construction.
    address public constant LP_BURN = 0x000000000000000000000000000000000000dEaD;

    // ───────────────────────────── events ─────────────────────────────
    // Indexers key off these. vQuote/vBase ride along on every trade so a
    // consumer can recompute price without replaying contract state.

    event Launched(
        address indexed token,
        address indexed creator,
        string name,
        string symbol,
        string metadataURI,
        uint256 vQuote,
        uint256 vBase,
        uint256 targetRaise,
        uint64 launchTime
    );
    event Trade(
        address indexed token,
        address indexed trader,
        address indexed referrer,
        bool isBuy,
        uint256 quoteAmount,
        uint256 baseAmount,
        uint256 feePaid,
        uint256 snipeTaxPaid,
        uint128 vQuote,
        uint128 vBase,
        uint128 realQuote
    );
    event Graduated(
        address indexed token,
        address indexed pair,
        uint256 quoteSeeded,
        uint256 tokensSeeded,
        uint256 lpBurned
    );
    /// @notice Curve closed but the DEX pool refused the liquidity. The quote
    /// is held in `stalledQuote` awaiting `migrateStalled`. Indexers should
    /// treat this as "graduated, migration pending", not as a failure.
    event GraduationStalled(address indexed token, uint256 quoteHeld, uint256 tokensOwed);
    event CreatorFeeChanged(address indexed token, uint16 oldBps, uint16 newBps);
    event FeesClaimed(address indexed who, uint256 amount, uint8 kind); // 0=creator 1=referrer 2=protocol

    // Privileged state changes are emitted so the admin surface is auditable
    // from chain data alone, rather than only from the operator's own logs.
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event FeeRecipientChanged(address indexed previousRecipient, address indexed newRecipient);
    event RaiseBoundsSet(uint128 min, uint128 max);
    event MinCurveSecondsSet(uint32 previousSeconds, uint32 newSeconds);
    event LaunchFeeSet(uint256 previousFee, uint256 newFee);
    /// @notice Emitted with every launch that paid a fee, so the fee is
    ///         accountable from chain data like every other protocol fee.
    event LaunchFeePaid(address indexed token, address indexed creator, uint256 amount);
    event ReferrerApprovalSet(address indexed referrer, bool approved);
    event FeeSplitSet(address indexed token, uint16 liquidityBps, uint16 burnBps, uint16 holdersBps);
    event FeeSplitCapsSet(uint16 liquidityBps, uint16 burnBps, uint16 holdersBps);
    event PotAddedToLiquidity(address indexed token, uint256 amount);
    event PotBurned(address indexed token, uint256 quoteSpent, uint256 tokensBurned);
    event HolderPotOpened(address indexed token, uint256 amount, uint256 eligibleSupply);
    event HolderShareClaimed(address indexed token, address indexed holder, uint256 amount);
    event CreatorLocked(address indexed token, address indexed creator, uint256 amount, uint64 unlockAt);
    event CreatorUnlocked(address indexed token, address indexed creator, uint256 amount);
    event CreatorTransferred(address indexed token, address indexed from, address indexed to);
    event CreatorPayeesSet(address indexed token, address[] to, uint16[] bps);
    event WalletCapSet(uint16 previousBps, uint16 newBps);

    // ───────────────────────────── errors ─────────────────────────────
    error NotOwner();
    error NotCreator();
    error Reentrancy();
    error UnknownToken();
    error AlreadyGraduated();
    error ZeroAmount();
    error SlippageExceeded();
    error CurveInsolvent();
    error TransferFailed();
    error BadParams();
    error WalletCapExceeded();
    error TooEarlyToGraduate();
    error FeeAlreadyEdited();
    error BundleTooLarge();
    error NotGraduated();
    error OnlySelf();
    error GasTooLowToGraduate();
    error LaunchFeeNotPaid();
    error SplitNotAllowed();
    error AlreadyClaimed();
    error BadLockPeriod();
    error NothingToLock();
    error StillLocked();
    error BadPayees();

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

    constructor(
        address _router,
        address _weth,
        address _feeRecipient,
        Params memory p,
        uint256 _maxLaunchFee,
        uint256 _nativeTokenScale
    ) {
        _validate(p);
        // 0 = wrap; otherwise a power-of-ten gap between 18 decimals and the
        // token's own, which is never 1 and never more than 1e18.
        if (_nativeTokenScale == 1 || _nativeTokenScale > 1e18) revert BadParams();
        MAX_LAUNCH_FEE = _maxLaunchFee;
        nativeTokenScale = _nativeTokenScale;
        // These three are immutable or near-immutable and are read on paths
        // that must not be allowed to fail, so they are checked here where the
        // mistake is still cheap to fix.
        if (_router == address(0) || _weth == address(0) || _feeRecipient == address(0)) {
            revert BadParams();
        }
        owner = msg.sender;
        router = _router;
        // No factory means no pair to graduate into, and that has to fail at
        // deploy rather than at the first launch.
        address f = _factoryOf(_router);
        if (f == address(0)) revert BadParams();
        factory = f;
        weth = _weth;
        feeRecipient = _feeRecipient;
        params = p;
        tokenMaker = new CurveTokenMaker();
    }

    function _validate(Params memory p) private pure {
        if (p.curveSupply == 0 || p.floorVBase == 0 || p.lpSupply == 0) revert BadParams();
        // Total trade fee is capped at 5% and the sniper tax at 25%, so no
        // deployment can start with a fee that makes trading pointless.
        if (uint256(p.protocolFeeBps) + p.creatorFeeBps > 500) revert BadParams();
        if (p.maxCreatorFeeBps > 300 || p.maxCreatorFeeBps < p.creatorFeeBps) revert BadParams();
        // The 5% promise has to hold AFTER a creator uses their one fee edit,
        // not only at the default. Checking the default alone let
        // protocol 4% + ceiling 3% through.
        if (uint256(p.protocolFeeBps) + p.maxCreatorFeeBps > 500) revert BadParams();
        if (p.referrerShareBps > BPS) revert BadParams();
        if (p.migrationFeeBps > 500) revert BadParams();
        if (p.snipeTaxBps > 2500) revert BadParams();
        if (p.snipeWindow > 1 hours) revert BadParams();
        if (p.minCurveSeconds > 1 days) revert BadParams();
        if (p.walletCapBps > BPS) revert BadParams();
    }

    // ───────────────────────────── launch ─────────────────────────────

    /// @param targetRaise R, in native quote units. Pinned from a USD target
    ///        (via oracle, off-chain or on) so a launch on Base and a launch
    ///        on Solana share the same opening and graduation market caps.
    function launch(
        string calldata name,
        string calldata symbol,
        string calldata metadataURI,
        uint256 targetRaise
    ) external payable nonReentrant returns (address token) {
        uint256 fee = launchFee;
        if (msg.value < fee) revert LaunchFeeNotPaid();
        token = _createToken(name, symbol, metadataURI, targetRaise);
        _takeLaunchFee(token, fee);
        // Whatever was sent beyond the fee is the creator's opening buy.
        uint256 devBuy = msg.value - fee;
        if (devBuy > 0) _buy(token, devBuy, 0, msg.sender, msg.sender, address(0));
    }

    /// @notice Launch, and fix what happens to the creator's share of fees.
    /// @dev Each part is in basis points of the creator share and must be
    ///      within the owner's cap for that option; together at most 100%.
    function launchWithSplit(
        string calldata name,
        string calldata symbol,
        string calldata metadataURI,
        uint256 targetRaise,
        uint16 liquidityBps,
        uint16 burnBps,
        uint16 holdersBps
    ) external payable nonReentrant returns (address token) {
        FeeSplit memory cap = maxFeeSplit;
        if (
            liquidityBps > cap.liquidityBps || burnBps > cap.burnBps || holdersBps > cap.holdersBps
                || uint256(liquidityBps) + burnBps + holdersBps > BPS
        ) revert SplitNotAllowed();

        uint256 fee = launchFee;
        if (msg.value < fee) revert LaunchFeeNotPaid();
        token = _createToken(name, symbol, metadataURI, targetRaise);
        // Before the opening buy, so that buy's fee is already split.
        if (liquidityBps != 0 || burnBps != 0 || holdersBps != 0) {
            feeSplit[token] = FeeSplit(liquidityBps, burnBps, holdersBps);
            emit FeeSplitSet(token, liquidityBps, burnBps, holdersBps);
        }
        _takeLaunchFee(token, fee);
        uint256 devBuy = msg.value - fee;
        if (devBuy > 0) _buy(token, devBuy, 0, msg.sender, msg.sender, address(0));
    }

    /// @notice Everything a launch can choose, in one call.
    /// @param o.liquidityBps, o.burnBps, o.holdersBps  as in launchWithSplit
    /// @param o.lockDays  0, 30, 90 or 365. Non-zero locks the opening buy in
    ///                    this contract until the date; it then needs an
    ///                    opening buy (msg.value above the launch fee).
    function launchWithOptions(
        string calldata name,
        string calldata symbol,
        string calldata metadataURI,
        uint256 targetRaise,
        LaunchOptions calldata o
    ) external payable nonReentrant returns (address token) {
        FeeSplit memory cap = maxFeeSplit;
        if (
            o.liquidityBps > cap.liquidityBps || o.burnBps > cap.burnBps || o.holdersBps > cap.holdersBps
                || uint256(o.liquidityBps) + o.burnBps + o.holdersBps > BPS
        ) revert SplitNotAllowed();
        if (o.lockDays != 0 && o.lockDays != 30 && o.lockDays != 90 && o.lockDays != 365) {
            revert BadLockPeriod();
        }

        uint256 fee = launchFee;
        if (msg.value < fee) revert LaunchFeeNotPaid();
        uint256 devBuy = msg.value - fee;
        if (o.lockDays != 0 && devBuy == 0) revert NothingToLock();

        token = _createToken(name, symbol, metadataURI, targetRaise);
        if (o.liquidityBps != 0 || o.burnBps != 0 || o.holdersBps != 0) {
            feeSplit[token] = FeeSplit(o.liquidityBps, o.burnBps, o.holdersBps);
            emit FeeSplitSet(token, o.liquidityBps, o.burnBps, o.holdersBps);
        }
        _takeLaunchFee(token, fee);
        if (devBuy == 0) return token;

        if (o.lockDays == 0) {
            _buy(token, devBuy, 0, msg.sender, msg.sender, address(0));
        } else {
            uint256 got = _buy(token, devBuy, 0, address(this), msg.sender, address(0));
            uint64 until = uint64(block.timestamp + uint256(o.lockDays) * 1 days);
            creatorLock[token] = CreatorLock({amount: _u128(got), unlockAt: until, beneficiary: msg.sender});
            emit CreatorLocked(token, msg.sender, got, until);
        }
    }

    /// @notice Claim a creator lock once its date has passed.
    function claimLocked(address token) external nonReentrant returns (uint256 amt) {
        CreatorLock memory l = creatorLock[token];
        if (l.amount == 0) revert ZeroAmount();
        if (msg.sender != l.beneficiary) revert NotCreator();
        if (block.timestamp < l.unlockAt) revert StillLocked();
        amt = l.amount;
        delete creatorLock[token];
        if (!CurveToken(token).transfer(msg.sender, amt)) revert TransferFailed();
        emit CreatorUnlocked(token, msg.sender, amt);
    }

    function _takeLaunchFee(address token, uint256 fee) private {
        if (fee == 0) return;
        protocolFees += fee;
        emit LaunchFeePaid(token, msg.sender, fee);
    }

    /// @notice Launch and split the opening buy across several wallets in the
    ///         same transaction. This is the anti-sniper primitive that
    ///         matters most: there is no block in which a bot can buy before
    ///         the creator's own allocation is already placed.
    /// @param recipients wallets to receive tokens, max 16
    /// @param amounts    quote to spend for each; with the launch fee they
    ///                   must sum to exactly msg.value
    function launchBundled(
        string calldata name,
        string calldata symbol,
        string calldata metadataURI,
        uint256 targetRaise,
        address[] calldata recipients,
        uint256[] calldata amounts
    ) external payable nonReentrant returns (address token) {
        uint256 n = recipients.length;
        if (n == 0 || n > 16 || n != amounts.length) revert BundleTooLarge();

        uint256 fee = launchFee;
        if (msg.value < fee) revert LaunchFeeNotPaid();
        token = _createToken(name, symbol, metadataURI, targetRaise);
        _takeLaunchFee(token, fee);

        uint256 total = fee;
        for (uint256 i; i < n; ++i) {
            total += amounts[i];
        }
        if (total != msg.value) revert ZeroAmount();

        for (uint256 i; i < n; ++i) {
            if (amounts[i] > 0 && !curves[token].graduated) {
                // The whole bundle counts against the creator's opening cap.
                _buy(token, amounts[i], 0, recipients[i], msg.sender, address(0));
            }
        }
    }

    function _createToken(
        string calldata name,
        string calldata symbol,
        string calldata metadataURI,
        uint256 targetRaise
    ) private returns (address token) {
        if (targetRaise == 0) revert ZeroAmount();
        Params memory p = params;

        // Bound the raise before it is used in arithmetic. Without this,
        // `targetRaise * floorVBase` overflows uint256 for absurd inputs and
        // the caller gets a bare panic(0x11) instead of a named error. At the
        // uint128 ceiling the product is ~9.5e64, comfortably inside uint256,
        // and the resulting vQuote still fits uint128.
        if (targetRaise > type(uint128).max) revert BadParams();
        if (targetRaise < raiseMin || targetRaise > raiseMax) revert BadParams();

        // The token's own constructor creates its pair, so the pair exists from
        // the first block and the token can refuse every transfer into it
        // until graduation (see CurveToken._move).
        token = tokenMaker.make(name, symbol, p.curveSupply + p.lpSupply, factory, weth);

        // vQuote = R * L / S, which makes the curve graduate at exactly R.
        uint256 vQuote = (targetRaise * p.floorVBase) / p.curveSupply;
        // A zero virtual reserve prices the whole curve at nothing.
        if (vQuote == 0) revert BadParams();
        uint256 vBase = p.curveSupply + p.floorVBase;

        curves[token] = Curve({
            vQuote: _u128(vQuote),
            vBase: _u128(vBase),
            realBase: _u128(p.curveSupply),
            realQuote: 0,
            creator: msg.sender,
            launchTime: uint64(block.timestamp),
            graduated: false,
            feeEdited: false,
            creatorFeeBps: p.creatorFeeBps,
            targetRaise: targetRaise
        });
        allTokens.push(token);

        emit Launched(
            token, msg.sender, name, symbol, metadataURI,
            vQuote, vBase, targetRaise, uint64(block.timestamp)
        );
    }

    // ───────────────────────────── trading ────────────────────────────

    function buy(address token, uint256 minBaseOut, address referrer)
        external payable nonReentrant returns (uint256)
    {
        return _buy(token, msg.value, minBaseOut, msg.sender, msg.sender, referrer);
    }

    /// @dev Everything a buy resolves to. Held in memory rather than as a
    ///      dozen stack locals, which keeps _buy within the EVM stack limit.
    struct BuyCalc {
        uint256 baseOut;
        uint256 net;       // credited to vQuote and to the reserve
        uint256 fee;       // split protocol / creator / referrer
        uint256 tax;       // sniper tax, credited to the reserve only
        uint256 refund;    // returned when the final buy overshoots
        uint256 snipeBps;
        bool graduates;
    }

    function _calcBuy(Curve storage c, Params memory p, uint256 quoteIn)
        private view returns (BuyCalc memory b)
    {
        b.snipeBps = _snipeTaxBps(c.launchTime, p);
        uint256 feeBps = uint256(p.protocolFeeBps) + c.creatorFeeBps;

        uint256 effIn = quoteIn;
        b.fee = (effIn * feeBps) / BPS;
        b.tax = (effIn * b.snipeBps) / BPS;
        b.net = effIn - b.fee - b.tax;
        b.baseOut = (uint256(c.vBase) * b.net) / (uint256(c.vQuote) + b.net);

        if (b.baseOut >= c.realBase) {
            b.graduates = true;
            b.baseOut = c.realBase;

            // Quote actually required for the remaining tokens, rounded UP so
            // the curve can never under-charge on the final buy.
            uint256 denom = uint256(c.vBase) - b.baseOut;
            uint256 needed = denom == 0
                ? b.net
                : (uint256(c.vQuote) * b.baseOut + denom - 1) / denom;

            if (needed < b.net) {
                // Gross the requirement back up through the fee and tax rates,
                // +1 to absorb integer division, and refund the difference.
                effIn = (needed * BPS) / (BPS - feeBps - b.snipeBps) + 1;
                if (effIn > quoteIn) effIn = quoteIn;
                b.fee = (effIn * feeBps) / BPS;
                b.tax = (effIn * b.snipeBps) / BPS;
                b.net = effIn - b.fee - b.tax;
                b.refund = quoteIn - effIn;
            }
        }
    }

    /// @param to     receives the tokens
    /// @param capKey whose opening-window allowance this buy uses: the buyer,
    ///               or the creator for an opening, bundled or locked buy
    function _buy(
        address token,
        uint256 quoteIn,
        uint256 minBaseOut,
        address to,
        address capKey,
        address referrer
    ) private returns (uint256) {
        Curve storage c = curves[token];
        if (c.vBase == 0) revert UnknownToken();
        if (c.graduated) revert AlreadyGraduated();
        if (quoteIn == 0) revert ZeroAmount();

        Params memory p = params;
        BuyCalc memory b = _calcBuy(c, p, quoteIn);

        // Per-wallet cap, enforced only while the opening window is open.
        // The cap is a share of THIS token's raise, so it means the same
        // thing for a small raise as for a large one.
        if (b.snipeBps > 0 && p.walletCapBps > 0) {
            uint256 spent = windowSpend[token][capKey] + quoteIn - b.refund;
            if (spent > (c.targetRaise * p.walletCapBps) / BPS) revert WalletCapExceeded();
            windowSpend[token][capKey] = spent;
        }

        // Graduation must not land before the minimum time on curve, or one
        // coordinated pump could insta-graduate the token.
        if (b.graduates && block.timestamp < uint256(c.launchTime) + p.minCurveSeconds) {
            revert TooEarlyToGraduate();
        }
        if (b.baseOut < minBaseOut) revert SlippageExceeded();

        c.vQuote += _u128(b.net);
        c.vBase -= _u128(b.baseOut);
        c.realBase -= _u128(b.baseOut);
        // net AND tax are credited to the reserve. The tax raises the reserve
        // without raising vQuote, so it cannot be sold back out: it is locked
        // in and ends up in the graduation pool.
        c.realQuote += _u128(b.net + b.tax);

        _splitFee(token, b.fee, referrer, p);

        emit Trade(
            token, to, referrer, true, b.net, b.baseOut, b.fee, b.tax,
            c.vQuote, c.vBase, c.realQuote
        );

        if (!CurveToken(token).transfer(to, b.baseOut)) revert TransferFailed();

        // Graduate BEFORE refunding. `_send` hands control to the buyer, and
        // refunding first left a window where the curve was sold out
        // (realBase == 0) but not yet flagged `graduated` — an inconsistent
        // state visible to anything the buyer's receive() hook called. The
        // reentrancy mutex already blocked trading in that window, but
        // ordering it this way removes the inconsistency rather than relying
        // on the mutex to make it harmless.
        if (c.realBase == 0) _graduate(token, p);
        if (b.refund > 0) _send(to, b.refund);

        return b.baseOut;
    }

    /// @notice Sell back to the curve. Always open until graduation, when the
    ///         token starts trading in its pool: nobody can close it.
    function sell(address token, uint256 baseIn, uint256 minQuoteOut, address referrer)
        external nonReentrant returns (uint256 quoteOut)
    {
        Curve storage c = curves[token];
        if (c.vBase == 0) revert UnknownToken();
        if (c.graduated) revert AlreadyGraduated();
        if (baseIn == 0) revert ZeroAmount();

        Params memory p = params;
        uint256 gross = (uint256(c.vQuote) * baseIn) / (uint256(c.vBase) + baseIn);
        uint256 fee = (gross * (uint256(p.protocolFeeBps) + c.creatorFeeBps)) / BPS;
        quoteOut = gross - fee;

        if (quoteOut < minQuoteOut) revert SlippageExceeded();
        if (gross > c.realQuote) revert CurveInsolvent();

        c.vQuote -= _u128(gross);
        c.vBase += _u128(baseIn);
        c.realBase += _u128(baseIn);
        c.realQuote -= _u128(gross);

        _splitFee(token, fee, referrer, p);

        emit Trade(
            token, msg.sender, referrer, false, gross, baseIn, fee, 0,
            c.vQuote, c.vBase, c.realQuote
        );

        // Pull tokens in before paying out.
        (bool ok, bytes memory ret) = token.call(
            abi.encodeWithSelector(
                CurveToken.transferFrom.selector, msg.sender, address(this), baseIn
            )
        );
        if (!ok || (ret.length > 0 && !abi.decode(ret, (bool)))) revert TransferFailed();

        _send(msg.sender, quoteOut);
    }

    /// @notice Linearly decaying opening tax, in bps. Zero once the window
    ///         has elapsed.
    function _snipeTaxBps(uint64 launchTime, Params memory p)
        private view returns (uint256)
    {
        if (p.snipeTaxBps == 0 || p.snipeWindow == 0) return 0;
        uint256 elapsed = block.timestamp - launchTime;
        if (elapsed >= p.snipeWindow) return 0;
        return (uint256(p.snipeTaxBps) * (p.snipeWindow - elapsed)) / p.snipeWindow;
    }

    // ─────────────────────────── graduation ───────────────────────────

    /**
     * Seeds the DEX pool and burns the LP.
     *
     * Liquidity goes in by transferring both assets to the pair and calling
     * `pair.mint` — not through the router. `addLiquidityETH` matches whatever
     * ratio is already in the pool and reverts when exactly one reserve is
     * non-zero, so a single wei of WETH donated to the pair followed by
     * `sync()` was enough to make it revert forever, at any slippage setting.
     * A direct mint has neither behaviour: it mints against what THIS
     * transaction delivered.
     *
     * Combined with the pair lock in CurveToken, the pair's token balance is
     * provably zero until this function runs, so its LP supply is zero too
     * and the first mint sets the price: `toPool` quote against `lpSupply`
     * tokens. Anything an attacker donated beforehand is simply extra depth.
     *
     * The seeding still runs inside a try/catch. Nothing is known that can
     * make it fail, and that is exactly when a fallback is worth having: if
     * it does fail, the curve closes, the reserve is held in `stalledQuote`,
     * and `migrateStalled` retries the same steps. A graduating buy must
     * never revert because of something that happened in a pool.
     */
    function _graduate(address token, Params memory p) private {
        Curve storage c = curves[token];
        c.graduated = true;

        uint256 raised = c.realQuote;
        uint256 migFee = (raised * p.migrationFeeBps) / BPS;
        uint256 toPool = raised - migFee;

        c.realQuote = 0;
        protocolFees += migFee;

        // The creator's liquidity pot joins the raise. It rides in toPool, so
        // a stalled graduation holds it in stalledQuote with everything else.
        uint256 extra = pots[token].liquidity;
        if (extra > 0) {
            pots[token].liquidity = 0;
            toPool += extra;
            emit PotAddedToLiquidity(token, extra);
        }

        // The seeding below may fail without failing the buy (try/catch). A
        // wallet estimating gas looks for the smallest limit at which the
        // transaction succeeds, and with the try/catch that includes limits
        // at which the seeding runs out of gas and is skipped: the buy
        // "succeeds", the curve closes, and the pool is left unseeded until
        // the owner calls migrateStalled. Seen on Sepolia. Demanding the gas
        // the seeding needs up front makes those limits fail the whole buy,
        // so estimates land above them, and a buyer cannot stall a pool on
        // purpose by sending a tight limit either.
        if (gasleft() < SEED_GAS_MIN) revert GasTooLowToGraduate();
        try this.seedPool(token, toPool) returns (uint256 lp, uint256 seeded) {
            emit Graduated(token, CurveToken(token).pair(), seeded, p.lpSupply, lp);
        } catch {
            // Everything seedPool did was rolled back with its call frame: the
            // quote is still here and the pair is still locked.
            stalledQuote[token] = toPool;
            emit GraduationStalled(token, toPool, p.lpSupply);
        }
    }

    /**
     * @dev The four steps that turn a finished curve into a pool. External
     *      only so `_graduate` can wrap it in try/catch and have a failure
     *      undo all four together; callable by this contract and nobody else.
     */
    /// @return lp      LP tokens minted to the burn address
    /// @return seeded  native value that went into the pool, in wei
    function seedPool(address token, uint256 toPool) external returns (uint256 lp, uint256 seeded) {
        if (msg.sender != address(this)) revert OnlySelf();
        address pair = CurveToken(token).pair();

        Pots memory pot = pots[token];
        if (pot.holders > 0) CurveToken(token).openPairWithSnapshot();
        else CurveToken(token).openPair();
        uint256 scale = nativeTokenScale;
        if (scale == 0) {
            IWETH(weth).deposit{value: toPool}();
            if (!IWETH(weth).transfer(pair, toPool)) revert TransferFailed();
            seeded = toPool;
        } else {
            // The native coin is itself the token: send it through its ERC-20
            // interface, in that interface's units. What is left below one
            // unit stays here as protocol fees rather than as unowned dust.
            uint256 units = toPool / scale;
            seeded = units * scale;
            protocolFees += toPool - seeded;
            if (!IWETH(weth).transfer(pair, units)) revert TransferFailed();
        }
        if (!CurveToken(token).transfer(pair, params.lpSupply)) revert TransferFailed();
        lp = IUniswapV2Pair(pair).mint(LP_BURN);

        // The creator's other two pots. Done here, inside the same call
        // frame, so a failure undoes them together with the seeding and the
        // retry starts from a clean slate.
        if (pot.burn > 0) {
            pots[token].burn = 0;
            _buyAndBurn(token, pair, pot.burn, scale);
        }
        if (pot.holders > 0) {
            pots[token].holders = 0;
            uint256 eligible = CurveToken(token).snapshotEligible();
            if (eligible == 0) {
                // Nobody to pay. Cannot happen once anything was sold, but
                // the quote must never be left without an owner.
                _payCreator(token, pot.holders);
            } else {
                holderPot[token] = pot.holders;
                holderEligible[token] = eligible;
                emit HolderPotOpened(token, pot.holders, eligible);
            }
        }
    }

    /// @dev Buys from the pool that was seeded a few lines earlier in the
    ///      same transaction, so there is no moment in which anyone else can
    ///      trade in between.
    function _buyAndBurn(address token, address pair, uint256 amount, uint256 scale) private {
        uint256 units = amount;
        if (scale == 0) {
            IWETH(weth).deposit{value: amount}();
        } else {
            units = amount / scale;
            protocolFees += amount - units * scale;
        }
        (uint112 r0, uint112 r1,) = IUniswapV2Pair(pair).getReserves();
        bool wethFirst = weth < token;
        (uint256 rW, uint256 rT) = wethFirst ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 out = (units * 997 * rT) / (rW * 1000 + units * 997);
        if (out == 0) revert ZeroAmount();
        if (!IWETH(weth).transfer(pair, units)) revert TransferFailed();
        if (wethFirst) IUniswapV2Pair(pair).swap(0, out, LP_BURN, "");
        else IUniswapV2Pair(pair).swap(out, 0, LP_BURN, "");
        emit PotBurned(token, units * (scale == 0 ? 1 : scale), out);
    }

    // ───────────────────────────── holder payout ──────────────────────

    /// @notice What `who` can claim from a token's holder pot right now.
    function holderShareOf(address token, address who) public view returns (uint256) {
        uint256 pot = holderPot[token];
        if (pot == 0 || holderClaimed[token][who]) return 0;
        return (pot * CurveToken(token).balanceAtSnapshot(who)) / holderEligible[token];
    }

    /// @notice Claim your part of the pot, by what you held when the pool opened.
    function claimHolderShare(address token) external nonReentrant returns (uint256 amt) {
        if (holderClaimed[token][msg.sender]) revert AlreadyClaimed();
        amt = holderShareOf(token, msg.sender);
        if (amt == 0) revert ZeroAmount();
        holderClaimed[token][msg.sender] = true;
        holderPaid[token] += amt;
        _send(msg.sender, amt);
        emit HolderShareClaimed(token, msg.sender, amt);
    }

    /**
     * Retry for a graduation whose pool could not be seeded.
     *
     * Takes no amounts on purpose: it can only repeat the automatic seeding,
     * with the same amounts, to the same pair, burning the same LP tokens.
     */
    function migrateStalled(address token) external onlyOwner nonReentrant {
        uint256 held = stalledQuote[token];
        if (held == 0) revert ZeroAmount();
        if (!curves[token].graduated) revert NotGraduated();

        stalledQuote[token] = 0;
        (uint256 lp, uint256 seeded) = this.seedPool(token, held);

        emit Graduated(token, CurveToken(token).pair(), seeded, params.lpSupply, lp);
    }

    /// @dev Read the factory off the router rather than storing a second
    ///      address that could drift out of sync with it.
    function _factoryOf(address r) private view returns (address f) {
        (bool ok, bytes memory ret) = r.staticcall(abi.encodeWithSignature("factory()"));
        if (ok && ret.length == 32) f = abi.decode(ret, (address));
    }

    // ───────────────────────────── fees ───────────────────────────────

    /// @dev Every share ACCRUES. Nothing is pushed during a trade, so a
    ///      recipient that reverts on receive cannot brick trading.
    function _splitFee(address token, uint256 fee, address referrer, Params memory p)
        private
    {
        if (fee == 0) return;
        uint256 total = uint256(p.protocolFeeBps) + curves[token].creatorFeeBps;

        uint256 toCreator = total == 0 ? 0 : (fee * curves[token].creatorFeeBps) / total;
        uint256 rest = fee - toCreator;
        if (toCreator > 0) {
            FeeSplit memory fs = feeSplit[token];
            uint256 kept = toCreator;
            if (fs.liquidityBps != 0 || fs.burnBps != 0 || fs.holdersBps != 0) {
                uint256 l = (toCreator * fs.liquidityBps) / BPS;
                uint256 b = (toCreator * fs.burnBps) / BPS;
                uint256 h = (toCreator * fs.holdersBps) / BPS;
                Pots storage pt = pots[token];
                pt.liquidity += uint128(l);
                pt.burn += uint128(b);
                pt.holders += uint128(h);
                kept = toCreator - l - b - h;
            }
            if (kept > 0) _payCreator(token, kept);
        }

        uint256 toRef = 0;
        if (
            referrer != address(0) && referrer != msg.sender
                && referrerApproved[referrer] && p.referrerShareBps > 0
        ) {
            toRef = (rest * p.referrerShareBps) / BPS;
            if (toRef > 0) referrerFees[referrer] += toRef;
        }
        protocolFees += rest - toRef;
    }

    /// @dev Credits a token's creator share to its payees, or to the creator.
    function _payCreator(address token, uint256 amt) private {
        Payee[] storage ps = _payees[token];
        uint256 n = ps.length;
        if (n == 0) {
            creatorFees[curves[token].creator] += amt;
            return;
        }
        uint256 left = amt;
        for (uint256 i; i + 1 < n; ++i) {
            uint256 part = (amt * ps[i].bps) / BPS;
            creatorFees[ps[i].to] += part;
            left -= part;
        }
        // Rounding dust goes to the last payee, so nothing is unowned.
        creatorFees[ps[n - 1].to] += left;
    }

    /// @notice Split this token's creator fee across up to 10 wallets.
    ///         Applies to fees from now on; what was earned stays where it is.
    ///         An empty list sends everything to the creator again.
    function setCreatorPayees(address token, address[] calldata to, uint16[] calldata bps) external {
        Curve storage c = curves[token];
        if (c.vBase == 0) revert UnknownToken();
        if (msg.sender != c.creator) revert NotCreator();
        uint256 n = to.length;
        if (n > MAX_PAYEES || n != bps.length) revert BadPayees();
        delete _payees[token];
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            if (to[i] == address(0) || bps[i] == 0) revert BadPayees();
            sum += bps[i];
            _payees[token].push(Payee(to[i], bps[i]));
        }
        if (n != 0 && sum != BPS) revert BadPayees();
        emit CreatorPayeesSet(token, to, bps);
    }

    function payeesOf(address token) external view returns (Payee[] memory) {
        return _payees[token];
    }

    /// @notice Hand the creator role to another address. The new creator
    ///         receives future fees and may change the fee once if it has not
    ///         been changed yet. Payees reset; a creator lock is NOT moved.
    function transferCreator(address token, address to) external {
        Curve storage c = curves[token];
        if (c.vBase == 0) revert UnknownToken();
        if (msg.sender != c.creator) revert NotCreator();
        if (to == address(0) || to == c.creator) revert BadParams();
        c.creator = to;
        delete _payees[token];
        emit CreatorTransferred(token, msg.sender, to);
    }

    function claimCreatorFees() external nonReentrant returns (uint256 amt) {
        amt = creatorFees[msg.sender];
        if (amt == 0) revert ZeroAmount();
        creatorFees[msg.sender] = 0;
        _send(msg.sender, amt);
        emit FeesClaimed(msg.sender, amt, 0);
    }

    function claimReferrerFees() external nonReentrant returns (uint256 amt) {
        amt = referrerFees[msg.sender];
        if (amt == 0) revert ZeroAmount();
        referrerFees[msg.sender] = 0;
        _send(msg.sender, amt);
        emit FeesClaimed(msg.sender, amt, 1);
    }

    function withdrawProtocolFees() external nonReentrant returns (uint256 amt) {
        amt = protocolFees;
        if (amt == 0) revert ZeroAmount();
        protocolFees = 0;
        _send(feeRecipient, amt);
        emit FeesClaimed(feeRecipient, amt, 2);
    }

    /// @notice A creator may re-tune their own fee exactly once, and never
    ///         above the protocol ceiling. This is the fix for "vamping",
    ///         where a creator raises fees after attracting holders.
    function setCreatorFee(address token, uint16 newBps) external {
        Curve storage c = curves[token];
        if (c.vBase == 0) revert UnknownToken();
        if (msg.sender != c.creator) revert NotCreator();
        if (c.feeEdited) revert FeeAlreadyEdited();
        if (newBps > params.maxCreatorFeeBps) revert BadParams();
        uint16 old = c.creatorFeeBps;
        c.feeEdited = true;
        c.creatorFeeBps = newBps;
        emit CreatorFeeChanged(token, old, newBps);
    }

    // ───────────────────────────── views ──────────────────────────────

    function quoteBuy(address token, uint256 quoteIn)
        external view returns (uint256 baseOut, uint256 fee, uint256 tax)
    {
        Curve memory c = curves[token];
        if (c.vBase == 0 || c.graduated) return (0, 0, 0);
        Params memory p = params;
        fee = (quoteIn * (uint256(p.protocolFeeBps) + c.creatorFeeBps)) / BPS;
        tax = (quoteIn * _snipeTaxBps(c.launchTime, p)) / BPS;
        uint256 net = quoteIn - fee - tax;
        baseOut = (uint256(c.vBase) * net) / (uint256(c.vQuote) + net);
        if (baseOut > c.realBase) baseOut = c.realBase;
    }

    function quoteSell(address token, uint256 baseIn)
        external view returns (uint256 quoteOut, uint256 fee)
    {
        Curve memory c = curves[token];
        if (c.vBase == 0 || c.graduated) return (0, 0);
        uint256 gross = (uint256(c.vQuote) * baseIn) / (uint256(c.vBase) + baseIn);
        fee = (gross * (uint256(params.protocolFeeBps) + c.creatorFeeBps)) / BPS;
        quoteOut = gross - fee;
    }

    /// @return bps Progress toward graduation, in basis points.
    function progressBps(address token) external view returns (uint256 bps) {
        Curve memory c = curves[token];
        if (c.vBase == 0) return 0;
        if (c.graduated) return BPS;
        return ((params.curveSupply - c.realBase) * BPS) / params.curveSupply;
    }

    /// @notice Current opening tax and how long the window has left.
    /// @return taxBps      current sniper tax, in basis points
    /// @return secondsLeft seconds until the tax reaches zero
    function snipeStatus(address token)
        external view returns (uint256 taxBps, uint256 secondsLeft)
    {
        Curve memory c = curves[token];
        if (c.vBase == 0) return (0, 0);
        Params memory p = params;
        taxBps = _snipeTaxBps(c.launchTime, p);
        // No tax means no window to count down. Reporting the raw window here
        // made a pad configured with snipeTaxBps = 0 return "0% tax, 300s
        // left", which renders as a countdown for something that will never
        // happen.
        if (taxBps == 0) return (0, 0);
        uint256 elapsed = block.timestamp - c.launchTime;
        secondsLeft = elapsed >= p.snipeWindow ? 0 : p.snipeWindow - elapsed;
    }

    function currentPrice(address token) external view returns (uint256) {
        Curve memory c = curves[token];
        if (c.vBase == 0) return 0;
        return (uint256(c.vQuote) * 1e18) / uint256(c.vBase);
    }

    function tokenCount() external view returns (uint256) {
        return allTokens.length;
    }

    /// @notice Paged token list, newest first. For indexer backfill.
    function tokensPaged(uint256 offset, uint256 limit)
        external view returns (address[] memory out)
    {
        uint256 n = allTokens.length;
        if (offset >= n) return new address[](0);
        uint256 end = offset + limit;
        if (end > n) end = n;
        out = new address[](end - offset);
        for (uint256 i; i < out.length; ++i) {
            out[i] = allTokens[n - 1 - offset - i];
        }
    }

    // ───────────────────────────── admin ──────────────────────────────
    // Deliberately narrow. There is no setter for the curve's shape or the
    // fee ceiling and none that reaches a reserve or a holder's balance, so
    // even a stolen owner key cannot stop sells or take what is in a curve.

    /// @notice Which fee options creators are offered, and how far each may
    ///         go. Zero hides an option. Applies to launches from now on.
    function setFeeSplitCaps(uint16 liquidityBps, uint16 burnBps, uint16 holdersBps) external onlyOwner {
        if (liquidityBps > BPS || burnBps > BPS || holdersBps > BPS) revert BadParams();
        maxFeeSplit = FeeSplit(liquidityBps, burnBps, holdersBps);
        emit FeeSplitCapsSet(liquidityBps, burnBps, holdersBps);
    }

    /// @notice Opening-window cap per wallet, in bps of each token's raise.
    ///         Zero turns the cap off. Affects buys from now on.
    function setWalletCapBps(uint16 bps) external onlyOwner {
        if (bps > BPS) revert BadParams();
        emit WalletCapSet(params.walletCapBps, bps);
        params.walletCapBps = bps;
    }

    function setFeeRecipient(address a) external onlyOwner {
        if (a == address(0)) revert BadParams();
        emit FeeRecipientChanged(feeRecipient, a);
        feeRecipient = a;
    }

    function setRaiseBounds(uint128 min, uint128 max) external onlyOwner {
        if (min == 0 || min > max) revert BadParams();
        raiseMin = min;
        raiseMax = max;
        emit RaiseBoundsSet(min, max);
    }

    /**
     * @notice The shortest time a curve may take to finish, counted from its
     *         launch. Applies to every curve still running, so lowering it
     *         can let a nearly full curve finish sooner. Same ceiling as at
     *         deploy: one day.
     */
    function setMinCurveSeconds(uint32 s) external onlyOwner {
        if (s > 1 days) revert BadParams();
        emit MinCurveSecondsSet(params.minCurveSeconds, s);
        params.minCurveSeconds = s;
    }

    function setLaunchFee(uint256 fee) external onlyOwner {
        if (fee > MAX_LAUNCH_FEE) revert BadParams();
        emit LaunchFeeSet(launchFee, fee);
        launchFee = fee;
    }

    function setReferrerApproved(address referrer, bool approved) external onlyOwner {
        if (referrer == address(0)) revert BadParams();
        referrerApproved[referrer] = approved;
        emit ReferrerApprovalSet(referrer, approved);
    }

    function transferOwnership(address a) external onlyOwner {
        if (a == address(0)) revert BadParams();
        emit OwnershipTransferred(owner, a);
        owner = a;
    }

    // ───────────────────────────── internals ──────────────────────────

    function _send(address to, uint256 amt) private {
        (bool ok, ) = to.call{value: amt}("");
        if (!ok) revert TransferFailed();
    }

    function _u128(uint256 v) private pure returns (uint128) {
        if (v > type(uint128).max) revert BadParams();
        return uint128(v);
    }

    receive() external payable {}
}
