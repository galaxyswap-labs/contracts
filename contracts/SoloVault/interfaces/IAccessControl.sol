// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * @title IAccessControl
 * @dev Interface for access control management with Admin and Operator roles
 */
interface IAccessControl {
    // Events
    event AdminChanged(address indexed oldAdmin, address indexed newAdmin);
    event OperatorSet(address indexed operator);
    event OperatorRevoked(address indexed operator);

    // Admin functions
    function setOperator(address newOperator) external;
    function transferAdminship(address newAdmin) external;
    function revokeOperator() external;

    // View functions
    function admin() external view returns (address);
    function operator() external view returns (address);
    function isAdmin(address account) external view returns (bool);
    function isOperator(address account) external view returns (bool);
}