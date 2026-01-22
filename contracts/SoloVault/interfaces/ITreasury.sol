// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * @title ITreasury
 * @dev Interface for treasury management module
 */
interface ITreasury {
    // Events
    event BenefitsAccountSet(address indexed account);
    event TokenApproved(address indexed token, address indexed spender, uint256 amount);
    event TokenApprovalRevoked(address indexed token, address indexed spender);
    event ETHWrappedToWETH(uint256 amount, address indexed by);
    event TokenDeposited(address indexed token, address indexed user, uint256 amount);
    event TokenWithdrawn(address indexed token, address indexed user, uint256 amount);

    // Structs
    struct TreasuryBalance {
        uint256 tokenDeposited;
        uint256 tokenFromFees;
        uint256 tokenWithdrawals;
    }

    // Configuration functions (Admin only)
    function setManager(address _manager) external;
    function setDepositAndWithdrawToken(address token) external;
    function getDepositAndWithdrawToken() external view returns (address);
    function setManagementFeeRate(uint256 newRate) external;
    function setPerformanceFeeRate(uint256 newRate) external;
    
    // Admin functions
    function setBenefitsAccount(address account) external;
    function addBenefitsAccount(address account) external;
    function removeBenefitsAccount(address account) external;
    function emergencyWithdraw(address token) external;
    
    // Token approval functions
    function approveToken(address token, address spender, uint256 amount) external;
    function revokeTokenApproval(address token, address spender) external;
    function renewApproval(address token, address spender, uint256 newAmount) external;
    
    // View functions for approval management
    function needsApprovalRenewal(address token, address spender) external view returns (bool);
    function getModuleAllowance(address token, address spender) external view returns (uint256);
    function getApprovalAge(address token, address spender) external view returns (uint256);

    // WETH/ETH conversion functions
    function wrapETHToWETH(uint256 amount) external;
    function getWETHAddress() external view returns (address);
    function getWETHBalance() external view returns (uint256);

    // Token deposit/withdraw functions
    function depositToken(uint256 amount) external;
    function withdrawToken(uint256 amount) external;
    function getMaxWithdrawableAmount() external view returns (uint256);

    // Fee collection functions
    function addFeesFromUniSwap(address token0, uint256 amount0, address token1, uint256 amount1) external;
    function withdrawAllFees() external;
    function withdrawFees(address token, uint256 amount) external;

    // Management fee functions
    function calculateManagementFee(address token) external view returns (uint256);
    function collectManagementFee(address token) external returns (uint256);
    function collectAllManagementFees() external returns (uint256);
    function getManagementFeeInfo(address token) external view returns (
        uint256 lastCollection,
        uint256 accumulatedFees,
        uint256 pendingFees
    );

    // Accounting functions
    function getDepositedBalance(address token) external view returns (uint256);
    function getFeesBalance(address token) external view returns (uint256);
    function getWithdrawalBalance(address token) external view returns (uint256);
    function canWithdrawFees(address token, uint256 amount) external view returns (bool);
    function getTreasuryBalanceToken(address token) external view returns (TreasuryBalance memory);

    // View functions
    function getTreasuryBalance() external view returns (TreasuryBalance memory);
    function getBenefitsAccounts() external view returns (address[] memory);
    function isTokenAllowed(address token) external view returns (bool);
    function canWithdrawToken() external view returns (bool);
    function canWithdrawToken(address token) external view returns (bool);
    
    // Additional analytics functions
    function getActualETHBalance() external view returns (uint256);
    function getTokenAnalytics() external view returns (
        uint256 deposited,
        uint256 fees,
        uint256 withdrawn,
        int256 netFlow
    );
    function getWithdrawalRate() external view returns (uint256);
}