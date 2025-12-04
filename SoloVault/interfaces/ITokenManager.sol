// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * @title ITokenManager
 * @dev Interface for token whitelist management
 */
interface ITokenManager {
    // Events
    event TokenAdded(address indexed token);
    event TokenRemoved(address indexed token);

    // Admin functions
    function addSupportedToken(address token) external;
    function removeSupportedToken(address token) external;

    // View functions
    function getSupportedTokens() external view returns (address[] memory);
    function isTokenSupported(address token) external view returns (bool);
    function getSupportedTokensCount() external view returns (uint256);
}