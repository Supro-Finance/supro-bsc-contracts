// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice 本合约用到的 Lagoon v0.5.x 同步入金入口。
interface ILagoonSyncDeposit {
    function asset() external view returns (address);
    function syncDeposit(uint256 assets, address receiver, address referral) external payable returns (uint256);
}

/// @title DepositRouter
/// @notice 开启白名单的金库只认白名单地址发起 `syncDeposit`;本合约是公开入口:
///         拉取用户资产 → `syncDeposit(assets, receiver=用户)`,份额直接铸给用户。
///         NAV 失效时 Lagoon 拒绝同步入金,本合约不提供异步入金,即「NAV 失效暂停入金」。
/// @dev    无管理员、不可升级、不留存资金:单笔交易内转入即转出,结束后余额与授权均为 0。
///         要换实现就部署新合约并由 whitelistManager 调整金库白名单。
contract DepositRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    ILagoonSyncDeposit public immutable vault;
    IERC20 public immutable asset;

    event Deposited(address indexed user, address indexed referral, uint256 assets, uint256 shares);

    error ZeroAddress();
    error ZeroAmount();
    error UnexpectedTransferAmount(uint256 received, uint256 expected);
    error SharesBelowMinimum(uint256 shares, uint256 minShares);
    error ResidualBalance(uint256 balance, uint256 expected);

    constructor(address vault_) {
        if (vault_ == address(0)) revert ZeroAddress();
        vault = ILagoonSyncDeposit(vault_);
        asset = IERC20(ILagoonSyncDeposit(vault_).asset());
    }

    /// @param assets    入金资产数量(资产最小单位)
    /// @param minShares 最少应得份额;结算改变 PPS 时防止按意外价格成交
    /// @param referral  透传给 Lagoon `Referral` 事件;推荐归属以 ReferralRegistry 绑定为准
    function deposit(uint256 assets, uint256 minShares, address referral)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (assets == 0) revert ZeroAmount();

        uint256 before = asset.balanceOf(address(this));
        asset.safeTransferFrom(msg.sender, address(this), assets);
        uint256 received = asset.balanceOf(address(this)) - before;
        if (received != assets) revert UnexpectedTransferAmount(received, assets);

        asset.forceApprove(address(vault), assets);
        // `before` 刻意取调用前的值:调用后余额必须回到原值(Router 不留资金);
        // vault 为构造时固定的 Lagoon 金库且本函数 nonReentrant
        // slither-disable-next-line reentrancy-balance
        shares = vault.syncDeposit(assets, msg.sender, referral);
        if (shares < minShares) revert SharesBelowMinimum(shares, minShares);
        uint256 left = asset.balanceOf(address(this));
        if (left != before) revert ResidualBalance(left, before);

        emit Deposited(msg.sender, referral, assets, shares);
    }
}
