// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

/// @notice 本合约用到的 Lagoon v0.5.x 入口(ERC-7540 赎回 + ERC-4626 折算)。
interface ILagoonRedeem {
    function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256);
    function redeem(uint256 shares, address receiver, address controller) external returns (uint256);
    function claimableRedeemRequest(uint256 requestId, address controller) external view returns (uint256);
    function pendingRedeemRequest(uint256 requestId, address controller) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function convertToAssets(uint256 shares, uint256 requestId) external view returns (uint256);
    function convertToShares(uint256 assets) external view returns (uint256);
    function asset() external view returns (address);
    function safe() external view returns (address);
}

/// @title RedemptionQueue
/// @notice 金库份额赎回的前置排队。Lagoon 每次 NAV 结算会处理待赎回池里的全部请求,
///         所以用户份额先进本合约排队,满等待期且经客户 Safe(RELEASER)审核放行后才进入 Lagoon 待赎回池。
///
///         **v2(客户 10-17):申请即锁价,排队与待结算期间不再享受收益。**
///         - 申请时按最近一次已结算 NAV 记下「锁定价值」(`lockedAssets`);
///         - 放行以本合约为 controller 进入 Lagoon,每笔放行记一张兑付单(份额 + 兑付上限 + Lagoon epoch);
///         - 结算后任何人可调 `collect`:本合约从 Lagoon 领取该 epoch 的资产,每张兑付单付给用户
///           min(兑付上限, 按该 epoch 结算价折算的价值),差额(= 排队期间收益,含取整尾差)转回金库 safe(Custody),
///           归剩余持有人;推送失败的记入 `owed`,用户自取(`claim`);
///         - 撤回未放行部分:退回份额 = min(剩余份额, 锁定价值按当前价折回的份额),多出的份额记入
///           `forfeitedShares`,由 RELEASER 放行回池(`releaseForfeited`),所得全部转回 Custody;
///         - NAV 下跌时按结算价值兑付(用户不享受上涨、承担下跌)。
///
///         - 等待期:请求上链时固定 `eligibleAt = requestedAt + minWait`,之后改 minWait 不影响已有请求;
///           部分放行后的余额保留原 eligibleAt、排队位置与锁定比例。
///         - 放行可部分(B 方案):每笔放行额 ≤ 该请求剩余额;分配顺序(FIFO)与闸门额度由链下
///           双人审核决定,本合约只强制等待期、额度不超剩余、仅 RELEASER 可放行。
///         - 未放行的份额用户可随时撤回(含本合约暂停期间;金库自身暂停时份额不可转移,撤回随之暂停),
///           本合约不提供任何管理员转出份额或资产的入口;未经 `request` 直接转入本合约的份额无法取回。
///         - 金库进入 Closing / Closed 后放行必然失败(Lagoon onlyOpen),用户撤回后按 Lagoon 关闭流程直接赎回。
///
/// @dev    金库须开启白名单且只放行本合约与 DepositRouter,否则用户可绕过本合约直接 requestRedeem。
///         本合约**绝不**对任何地址 approve 份额或在金库上 setOperator:Lagoon `_requestRedeem` 对
///         `msg.sender != owner` 走 `_spendAllowance(owner, msg.sender)`,零授权是"别人不能以本合约
///         为 owner 发起赎回"的唯一保证。
///
///         Lagoon 同一 controller 跨 epoch 只允许一笔未结算请求(`OnlyOneRequestAllowed`):v2 全部放行共用
///         本合约这一个 controller,所以估值提议(updateNewTotalAssets)之后、结算之前不能再放行,链下须预检。
///         `_requestRedeem` 会把 controller 上一 epoch 的可领资产自动打给 controller —— 本合约每次请求前
///         先自己领取(`_claimSettled`),记账不依赖这条隐式路径。
///
///         **本合约部署在 Transparent 代理之后,升级权(ProxyAdmin.owner)= Timelock(提案 / 执行仅 Custody Safe)。**
///
///         **存储布局纪律**:叶子合约,不留 `__gap`;新增状态变量一律追加在尾部(v1 的五个变量顺序、类型不变)。
contract RedemptionQueue is Initializable, AccessControlUpgradeable, PausableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant RELEASER_ROLE = keccak256("RELEASER_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    uint64 public constant MIN_WAIT_FLOOR = 7 days;
    uint64 public constant MIN_WAIT_CEIL = 30 days;

    struct Request {
        address user;
        uint64 eligibleAt;
        uint64 requestedAt;
        uint128 remaining;
    }

    /// @notice 一笔放行进入 Lagoon 后的兑付单。`user == address(0)` 是没收份额回池,所得全部转回 Custody。
    struct Ticket {
        address user;
        uint64 requestId;
        uint128 shares;
        uint128 cap;
        uint64 epoch;
    }

    struct EpochState {
        uint128 shares; // 本合约在该 epoch 请求的份额(= 兑付单份额之和)
        uint128 assets; // 从 Lagoon 领到的资产
        uint128 paid; // 已付给用户(含记入 owed)
        uint64 cursor; // 已处理到第几张兑付单
        bool claimed;
        bool done;
    }

    // ------------------------------------------------------------------ v1 存储(顺序 / 类型不可变)

    /// @notice Lagoon 金库(份额 token 即金库本身)
    /// @dev 不提供 setter,初始化后只有升级能改动。
    address public vault;

    /// @notice 新请求的等待期(秒)
    uint64 public minWait;

    /// @notice 最近分配的请求号(从 1 开始)
    uint256 public lastRequestId;

    mapping(uint256 => Request) public requests;

    /// @notice 全部请求未放行、未撤回的剩余份额之和
    uint256 public totalQueued;

    // ------------------------------------------------------------------ v2 存储(追加)

    /// @notice 请求剩余份额的锁定价值(资产 atom);放行 / 撤回按份额比例扣减
    mapping(uint256 => uint256) public lockedAssets;

    uint256 public lastTicketId;
    mapping(uint256 => Ticket) public tickets;
    mapping(uint256 => uint256[]) internal _epochTickets;
    mapping(uint256 => EpochState) public epochs;

    /// @notice 本合约最近一次 requestRedeem 进入的 Lagoon epoch(0 = 还没有)
    uint256 public currentEpoch;

    /// @notice 放行过的 epoch 依序排列;`distributedUntil` 之前的都已分发完
    uint256[] internal _epochList;
    uint256 public distributedUntil;

    /// @notice 撤回时没收、待放行回池的份额
    uint256 public forfeitedShares;

    /// @notice 推送失败、待用户自取的资产
    mapping(address => uint256) public owed;
    uint256 public totalOwed;

    /// @notice 锁价已就绪:新部署在 `initialize`、v1 升级在 `initializeV2` 置位。
    ///         升级时漏调 `initializeV2` → 老请求没有锁定价值,按 min 规则会兑付 0;所以未就绪时拒绝放行与新请求,
    ///         撤回按 v1 口径退回全部剩余份额。
    bool public lockReady;

    event Requested(uint256 indexed id, address indexed user, uint256 shares, uint64 requestedAt, uint64 eligibleAt);
    event Cancelled(uint256 indexed id, address indexed user, uint256 shares);
    event Released(uint256 indexed id, address indexed user, uint256 shares, uint256 remaining, uint256 vaultRequestId);
    event ReleaseSkipped(uint256 indexed id, uint256 requestedAmount);
    event MinWaitUpdated(uint64 previous, uint64 current);

    event Locked(uint256 indexed id, uint256 lockedAssets);
    event Forfeited(uint256 indexed id, address indexed user, uint256 shares, uint256 returnedShares);
    event TicketIssued(
        uint256 indexed ticketId,
        uint256 indexed requestId,
        address indexed user,
        uint256 epoch,
        uint256 shares,
        uint256 cap
    );
    event EpochClaimed(uint256 indexed epoch, uint256 shares, uint256 assets);
    event Paid(uint256 indexed ticketId, address indexed user, uint256 assets, bool deferred);
    event EpochDistributed(uint256 indexed epoch, uint256 assets, uint256 paid, uint256 excess, address custody);
    event Claimed(address indexed user, uint256 assets);

    error ZeroAddress();
    error ZeroAmount();
    error MinWaitOutOfRange(uint64 minWait);
    error NotRequestOwner(uint256 id);
    error NothingQueued(uint256 id);
    error ExceedsRemaining(uint256 id, uint256 amount, uint256 remaining);
    error NotEligible(uint256 id, uint64 eligibleAt);
    error LengthMismatch();
    error NotProxyAdmin(address caller);
    error BadLegacyLocks(uint256 id);
    error ExceedsForfeited(uint256 amount, uint256 forfeited);
    error EpochNotSettled(uint256 epoch);
    error NothingOwed();
    error LocksNotReady();
    error ClaimMismatch(uint256 epoch, uint256 expected, uint256 received);

    modifier whenLockReady() {
        if (!lockReady) revert LocksNotReady();
        _;
    }

    constructor() {
        _disableInitializers();
    }

    /// @param vault_    Lagoon 金库
    /// @param admin     DEFAULT_ADMIN_ROLE(客户 Custody Safe)
    /// @param minWait_  初始等待期(7–30 天)
    function initialize(address vault_, address admin, uint64 minWait_) external initializer {
        if (vault_ == address(0) || admin == address(0)) revert ZeroAddress();
        __AccessControl_init();
        __Pausable_init();
        vault = vault_;
        _setMinWait(minWait_);
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        lockReady = true;
    }

    /// @notice v1 → v2:给升级时仍在排队的请求写入锁定价值(按各自申请时最近一次已结算 NAV,由链下逐笔核对)。
    /// @dev 只能在 ProxyAdmin.upgradeAndCall 里随升级原子调用(msg.sender = EIP-1967 admin),不存在抢跑窗口。
    ///      `ids` 必须严格递增,且恰好覆盖全部剩余 > 0 的请求;漏一笔即整笔回滚(漏的请求会按 0 兑付)。
    function initializeV2(uint256[] calldata ids, uint256[] calldata locked) external reinitializer(2) {
        if (msg.sender != ERC1967Utils.getAdmin()) revert NotProxyAdmin(msg.sender);
        if (ids.length != locked.length) revert LengthMismatch();
        uint256 k = 0;
        uint256 last = lastRequestId;
        for (uint256 id = 1; id <= last; ++id) {
            if (requests[id].remaining == 0) continue;
            if (k >= ids.length || ids[k] != id || locked[k] == 0) revert BadLegacyLocks(id);
            lockedAssets[id] = locked[k];
            emit Locked(id, locked[k]);
            ++k;
        }
        if (k != ids.length) revert BadLegacyLocks(k < ids.length ? ids[k] : 0);
        lockReady = true;
    }

    /// @notice 实现版本
    function version() external pure returns (string memory) {
        return "2.0.0";
    }

    // ------------------------------------------------------------------ user

    /// @notice 份额转入排队,按最近一次已结算 NAV 锁定价值。需先对本合约 approve 份额。
    function request(uint256 shares) external nonReentrant whenNotPaused whenLockReady returns (uint256 id) {
        if (shares == 0) revert ZeroAmount();

        id = ++lastRequestId;
        uint64 nowTs = uint64(block.timestamp);
        uint64 eligibleAt = nowTs + minWait;
        requests[id] = Request({
            user: msg.sender, eligibleAt: eligibleAt, requestedAt: nowTs, remaining: SafeCast.toUint128(shares)
        });
        totalQueued += shares;
        uint256 locked = ILagoonRedeem(vault).convertToAssets(shares);
        lockedAssets[id] = locked;

        IERC20(vault).safeTransferFrom(msg.sender, address(this), shares);
        emit Requested(id, msg.sender, shares, nowTs, eligibleAt);
        emit Locked(id, locked);
    }

    /// @notice 撤回某笔请求的全部未放行份额。暂停期间仍可撤回。
    ///         退回份额按锁定价值折算:当前价高于锁定价时,多出的份额(排队期间收益)没收回池。
    function cancel(uint256 id) external nonReentrant {
        Request storage r = requests[id];
        if (r.user != msg.sender) revert NotRequestOwner(id);
        uint256 amount = r.remaining;
        if (amount == 0) revert NothingQueued(id);

        uint256 lock = lockedAssets[id];
        uint256 back = lockReady ? Math.min(amount, ILagoonRedeem(vault).convertToShares(lock)) : amount;
        r.remaining = 0;
        lockedAssets[id] = 0;
        totalQueued -= amount;
        if (back < amount) {
            forfeitedShares += amount - back;
            emit Forfeited(id, msg.sender, amount - back, back);
        }

        if (back > 0) IERC20(vault).safeTransfer(msg.sender, back);
        emit Cancelled(id, msg.sender, back);
    }

    /// @notice 领取推送失败、记在名下的兑付资产
    function claim() external nonReentrant returns (uint256 amount) {
        amount = owed[msg.sender];
        if (amount == 0) revert NothingOwed();
        owed[msg.sender] = 0;
        totalOwed -= amount;
        IERC20(_asset()).safeTransfer(msg.sender, amount);
        emit Claimed(msg.sender, amount);
    }

    // -------------------------------------------------------------- releaser

    /// @notice 放行(可部分)。剩余为 0 的请求(提案后被用户撤回)跳过并发 `ReleaseSkipped`,
    ///         否则任一用户都能在 Safe 签名窗口内撤回、让整批失败;
    ///         其余不满足条件(未到期 / 放行额超剩余 / Lagoon 拒绝)整批回滚。
    /// @dev 兑付上限按锁定价值的份额比例分摊;整笔放行时 = 剩余锁定价值(不留取整尾差)。
    function release(uint256[] calldata ids, uint256[] calldata amounts)
        external
        onlyRole(RELEASER_ROLE)
        nonReentrant
        whenNotPaused
        whenLockReady
    {
        uint256 n = ids.length;
        if (n == 0 || n != amounts.length) revert LengthMismatch();
        _claimSettled();
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            uint256 amount = amounts[i];
            Request storage r = requests[id];
            uint256 remaining = r.remaining;
            if (amount == 0) revert ZeroAmount();
            if (remaining == 0) {
                emit ReleaseSkipped(id, amount);
                continue;
            }
            if (amount > remaining) revert ExceedsRemaining(id, amount, remaining);
            // 等待期以天计,验证者秒级时间戳偏移不影响
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp < r.eligibleAt) revert NotEligible(id, r.eligibleAt);

            uint256 lock = lockedAssets[id];
            uint256 cap = amount == remaining ? lock : Math.mulDiv(lock, amount, remaining);
            lockedAssets[id] = lock - cap;
            unchecked {
                remaining -= amount;
            }
            r.remaining = SafeCast.toUint128(remaining);
            totalQueued -= amount;

            uint256 epoch = _requestRedeem(amount);
            _issue(r.user, id, amount, cap, epoch);
            emit Released(id, r.user, amount, remaining, epoch);
        }
    }

    /// @notice 把撤回时没收的份额放行回池;所得在分发时全部转回 Custody。
    function releaseForfeited(uint256 amount)
        external
        onlyRole(RELEASER_ROLE)
        nonReentrant
        whenNotPaused
        whenLockReady
    {
        if (amount == 0) revert ZeroAmount();
        if (amount > forfeitedShares) revert ExceedsForfeited(amount, forfeitedShares);
        forfeitedShares -= amount;
        _claimSettled();
        _issue(address(0), 0, amount, 0, _requestRedeem(amount));
    }

    // ---------------------------------------------------------------- 分发(任何人可调)

    // 分发路径先领取 Lagoon 资产、再逐张推送 USDT,推送失败要在调用之后记 owed、处理进度也只能在推送之后落定,
    // 所以写状态必然在外部调用之后。可调用的外部合约只有初始化时固定的 Lagoon 金库与其资产 token(USDT),
    // 两者都不回调;所有对外入口都有 nonReentrant。
    // slither-disable-start reentrancy-no-eth

    /// @notice 分发某个已结算 epoch:领取 Lagoon 资产 → 逐张兑付单付款 → 全部处理完把差额转回 Custody。
    ///         `maxTickets` 限制本次处理张数(单批过大时分几笔调用)。暂停期间也可调用(用户的钱不被冻结)。
    function collect(uint256 epoch, uint256 maxTickets) public nonReentrant {
        _collect(epoch, maxTickets);
    }

    /// @notice 依序分发所有已结算、未分发完的 epoch;没有可分发的就什么也不做(给结算批量交易追加用,不会让其回滚)。
    function collectPending() external nonReentrant {
        uint256 len = _epochList.length;
        for (uint256 i = distributedUntil; i < len; ++i) {
            uint256 epoch = _epochList[i];
            if (epochs[epoch].done) continue;
            if (!_claim(epoch)) break; // 还没结算(或结算时 Lagoon 因 Safe 资产不足跳过了赎回)
            _collect(epoch, type(uint256).max);
        }
    }

    // slither-disable-end reentrancy-no-eth

    function epochTicketCount(uint256 epoch) external view returns (uint256) {
        return _epochTickets[epoch].length;
    }

    function epochTicketAt(uint256 epoch, uint256 index) external view returns (uint256) {
        return _epochTickets[epoch][index];
    }

    function epochCount() external view returns (uint256) {
        return _epochList.length;
    }

    function epochAt(uint256 index) external view returns (uint256) {
        return _epochList[index];
    }

    // ----------------------------------------------------------------- admin

    /// @notice 调整新请求的等待期(7–30 天),已有请求的 eligibleAt 不变。
    function setMinWait(uint64 minWait_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setMinWait(minWait_);
    }

    /// @notice 应急暂停新请求与放行(撤回、分发、领取不受影响)
    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    /// @notice 恢复(仅管理员多签)
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    // -------------------------------------------------------------- internal

    function _setMinWait(uint64 minWait_) private {
        if (minWait_ < MIN_WAIT_FLOOR || minWait_ > MIN_WAIT_CEIL) revert MinWaitOutOfRange(minWait_);
        emit MinWaitUpdated(minWait, minWait_);
        minWait = minWait_;
    }

    function _asset() private view returns (address) {
        return ILagoonRedeem(vault).asset();
    }

    /// @dev 以本合约为 controller / owner 进入 Lagoon;记录 epoch(Lagoon v0.5 没有 lastRedeemRequestId getter)。
    function _requestRedeem(uint256 shares) private returns (uint256 epoch) {
        // slither-disable-next-line reentrancy-no-eth,calls-loop
        epoch = ILagoonRedeem(vault).requestRedeem(shares, address(this), address(this));
        if (epoch != currentEpoch) {
            currentEpoch = epoch;
            _epochList.push(epoch);
        }
    }

    function _issue(address user, uint256 requestId, uint256 shares, uint256 cap, uint256 epoch) private {
        uint256 ticketId = ++lastTicketId;
        tickets[ticketId] = Ticket({
            user: user,
            requestId: SafeCast.toUint64(requestId),
            shares: SafeCast.toUint128(shares),
            cap: SafeCast.toUint128(cap),
            epoch: SafeCast.toUint64(epoch)
        });
        _epochTickets[epoch].push(ticketId);
        epochs[epoch].shares += SafeCast.toUint128(shares);
        emit TicketIssued(ticketId, requestId, user, epoch, shares, cap);
    }

    /// @dev Lagoon 只允许领取 controller 最近那个 epoch;每次新请求前先把它领掉,记下领到的资产。
    function _claimSettled() private {
        if (currentEpoch != 0) _claim(currentEpoch);
    }

    /// @return ok 该 epoch 已结算并领取(或之前已领取)
    /// @dev 可领份额 > 0 ⇒ 该 epoch 必是 Lagoon 记录的本合约最近一个 epoch(Lagoon 换 epoch 前总会先领掉上一个),
    ///      所以 redeem 领到的一定是它。
    ///      可领与待结算都为 0 而本合约在该 epoch 有份额 ⇒ 已结算且已被 Lagoon 自动领给本合约:白名单内的第三方
    ///      以本合约为 controller 发起 requestRedeem 时 `_requestRedeem` 会这样做。金额按 Lagoon 同一公式还原,
    ///      否则该 epoch 永远分发不了。
    function _claim(uint256 epoch) private returns (bool ok) {
        EpochState storage s = epochs[epoch];
        if (s.claimed) return true;
        if (s.shares == 0) return false;
        ILagoonRedeem v = ILagoonRedeem(vault);
        uint256 shares = v.claimableRedeemRequest(epoch, address(this));
        bool autoClaimed = shares == 0;
        if (autoClaimed) {
            if (v.pendingRedeemRequest(epoch, address(this)) > 0) return false;
            shares = s.shares;
        }
        // Lagoon `_redeem` 付 `_convertToAssets(shares, epoch, Floor)`,与公开的 convertToAssets(shares, epoch) 同一公式
        uint256 expected = v.convertToAssets(shares, epoch);
        s.assets = SafeCast.toUint128(expected);
        s.claimed = true;
        emit EpochClaimed(epoch, shares, expected);
        if (autoClaimed) return true;

        IERC20 token = IERC20(v.asset());
        uint256 before = token.balanceOf(address(this));
        uint256 got = v.redeem(shares, address(this), address(this));
        uint256 received = token.balanceOf(address(this)) - before;
        if (got != expected || received != expected) revert ClaimMismatch(epoch, expected, received);
        return true;
    }

    function _advance() private {
        uint256 len = _epochList.length;
        uint256 i = distributedUntil;
        while (i < len && epochs[_epochList[i]].done) ++i;
        distributedUntil = i;
    }

    // 理由同 collect 上方说明
    // slither-disable-start reentrancy-no-eth
    function _collect(uint256 epoch, uint256 maxTickets) private {
        EpochState storage s = epochs[epoch];
        if (s.done) return;
        if (!_claim(epoch)) revert EpochNotSettled(epoch);
        uint256[] storage ids = _epochTickets[epoch];
        uint256 len = ids.length;
        uint256 i = s.cursor;
        uint256 end = maxTickets >= len - i ? len : i + maxTickets;
        uint256 paid = s.paid;
        address token = _asset();
        for (; i < end; ++i) {
            paid += _pay(ids[i], epoch, token);
        }
        s.cursor = SafeCast.toUint64(i);
        s.paid = SafeCast.toUint128(paid);
        if (i < len) return;
        s.done = true;
        _advance();
        uint256 excess = uint256(s.assets) - paid;
        address custody = ILagoonRedeem(vault).safe();
        if (excess > 0) IERC20(token).safeTransfer(custody, excess);
        emit EpochDistributed(epoch, s.assets, paid, excess, custody);
    }

    /// @dev 兑付 = min(兑付上限, 按该 epoch 结算价折算);逐张向下取整,合计不超过 Lagoon 按总份额向下取整给的资产。
    function _pay(uint256 ticketId, uint256 epoch, address token) private returns (uint256 pay) {
        Ticket storage t = tickets[ticketId];
        address user = t.user;
        if (user == address(0)) return 0;
        pay = Math.min(ILagoonRedeem(vault).convertToAssets(t.shares, epoch), t.cap);
        if (pay == 0) return 0;
        bool deferred = !_tryTransfer(token, user, pay);
        if (deferred) {
            owed[user] += pay;
            totalOwed += pay;
        }
        emit Paid(ticketId, user, pay, deferred);
    }

    // slither-disable-end reentrancy-no-eth

    /// @dev 推送给用户;失败(回滚 / 返回 false)不回滚整批,由调用方记入 owed。
    function _tryTransfer(address token, address to, uint256 amount) private returns (bool) {
        // slither-disable-next-line low-level-calls
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        // 长度已限定 32 字节,bytes32 转换不截断
        // forge-lint: disable-next-line(unsafe-typecast)
        return ok && (ret.length == 0 ? token.code.length > 0 : (ret.length == 32 && uint256(bytes32(ret)) == 1));
    }
}
