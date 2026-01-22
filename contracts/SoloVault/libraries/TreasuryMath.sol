// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * @title TreasuryMath
 * @dev Library for Treasury mathematical calculations
 * @notice Extracted to reduce main contract size
 */
library TreasuryMath {
    uint256 public constant INTEREST_RATE_PRECISION = 1e18;
    
    /**
     * @dev Calculate share tokens for a deposit amount
     * @param amount Deposit amount
     * @param totalSupply Current total supply of share tokens
     * @param totalPoolValue Current total pool value
     * @return Share tokens to issue
     */
    function calculateShareTokens(
        uint256 amount,
        uint256 totalSupply,
        uint256 totalPoolValue
    ) internal pure returns (uint256) {
        if (totalSupply == 0) {
            // First deposit - 1:1 ratio
            return amount;
        }
        
        // Share tokens = (deposit amount * total share supply) / total pool value
        return (amount * totalSupply) / totalPoolValue;
    }
    
    /**
     * @dev Calculate user's current interest earned
     * @param userShares User's share tokens
     * @param userPrincipal User's principal amount
     * @param totalSupply Total share tokens supply
     * @param totalPoolValue Total pool value
     * @return Interest amount earned
     */
    function calculateUserInterest(
        uint256 userShares,
        uint256 userPrincipal,
        uint256 totalSupply,
        uint256 totalPoolValue
    ) internal pure returns (uint256) {
        if (userShares == 0 || totalSupply == 0) {
            return 0;
        }
        
        // User's current value = (user shares * total pool value) / total shares
        uint256 currentValue = (userShares * totalPoolValue) / totalSupply;
        
        // Interest = current value - principal
        return currentValue > userPrincipal ? currentValue - userPrincipal : 0;
    }
    
    /**
     * @dev Calculate withdrawal amounts
     * @param shareTokensToRedeem Share tokens being redeemed
     * @param userPrincipal User's principal amount
     * @param userTotalShares User's total shares
     * @param totalSupply Total share tokens supply
     * @param totalPoolValue Total pool value
     * @return principalReturned Principal amount returned
     * @return interestEarned Interest earned
     * @return totalWithdrawal Total withdrawal amount
     */
    function calculateWithdrawalAmounts(
        uint256 shareTokensToRedeem,
        uint256 userPrincipal,
        uint256 userTotalShares,
        uint256 totalSupply,
        uint256 totalPoolValue
    ) internal pure returns (
        uint256 principalReturned,
        uint256 interestEarned,
        uint256 totalWithdrawal
    ) {
        // Total withdrawal value = (shares to redeem * total pool value) / total shares  
        totalWithdrawal = (shareTokensToRedeem * totalPoolValue) / totalSupply;
        
        // Calculate principal vs interest portions
        uint256 userPrincipalPortion = (userPrincipal * shareTokensToRedeem) / userTotalShares;
        
        if (totalWithdrawal >= userPrincipalPortion) {
            principalReturned = userPrincipalPortion;
            interestEarned = totalWithdrawal - userPrincipalPortion;
        } else {
            // Edge case: pool value decreased
            principalReturned = totalWithdrawal;
            interestEarned = 0;
        }
    }
    
    /**
     * @dev Calculate reserve requirement
     * @param userDeposited Total user deposits
     * @param reserveRatio Reserve ratio in basis points
     * @return Reserve requirement amount
     */
    function calculateReserveRequirement(
        uint256 userDeposited,
        uint16 reserveRatio
    ) internal pure returns (uint256) {
        return (userDeposited * reserveRatio) / 10000;
    }
    
    /**
     * @dev Calculate share price
     * @param totalPoolValue Total value in pool
     * @param totalShares Total share tokens issued
     * @return Share price with INTEREST_RATE_PRECISION
     */
    function calculateSharePrice(
        uint256 totalPoolValue,
        uint256 totalShares
    ) internal pure returns (uint256) {
        if (totalShares == 0) {
            return INTEREST_RATE_PRECISION; // 1:1 ratio for first deposit
        }
        return (totalPoolValue * INTEREST_RATE_PRECISION) / totalShares;
    }
}