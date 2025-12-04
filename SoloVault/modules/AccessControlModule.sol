// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "../interfaces/IAccessControl.sol";

/**
 * @title AccessControlModule
 * @dev Module for managing Admin and Operator roles in the FinSys system
 * @notice This contract handles role-based access control with two levels: Admin and Operator
 */
contract AccessControlModule is IAccessControl {
    // State variables
    address private _admin;
    address private _operator;

    // Custom errors
    error OnlyAdmin(address caller);
    error InvalidAddress(address addr);
    error SameAddress(address addr);

    /**
     * @dev Constructor sets the deployer as initial admin
     */
    constructor() {
        _admin = msg.sender;
        emit AdminChanged(address(0), msg.sender);
    }

    // Modifiers
    modifier onlyAdmin() {
        if (msg.sender != _admin) {
            revert OnlyAdmin(msg.sender);
        }
        _;
    }

    modifier validAddress(address addr) {
        if (addr == address(0)) {
            revert InvalidAddress(addr);
        }
        _;
    }

    // Admin management functions

    /**
     * @dev Set a new operator (only admin can call)
     * @param newOperator Address of the new operator
     */
    function setOperator(address newOperator) external override onlyAdmin validAddress(newOperator) {
        if (newOperator == _operator) {
            revert SameAddress(newOperator);
        }
        
        _operator = newOperator;
        
        emit OperatorSet(newOperator);
    }

    /**
     * @dev Transfer adminship to a new address (only current admin can call)
     * @param newAdmin Address of the new admin
     * @notice This function immediately transfers admin rights
     */
    function transferAdminship(address newAdmin) external override onlyAdmin validAddress(newAdmin) {
        if (newAdmin == _admin) {
            revert SameAddress(newAdmin);
        }
        
        address oldAdmin = _admin;
        _admin = newAdmin;
        
        emit AdminChanged(oldAdmin, newAdmin);
    }

    /**
     * @dev Revoke operator privileges (only admin can call)
     */
    function revokeOperator() external override onlyAdmin {
        address oldOperator = _operator;
        _operator = address(0);
        
        emit OperatorRevoked(oldOperator);
    }

    // View functions

    /**
     * @dev Get current admin address
     * @return Address of current admin
     */
    function admin() external view override returns (address) {
        return _admin;
    }

    /**
     * @dev Get current operator address
     * @return Address of current operator
     */
    function operator() external view override returns (address) {
        return _operator;
    }

    /**
     * @dev Check if an address is admin
     * @param account Address to check
     * @return True if address is admin, false otherwise
     */
    function isAdmin(address account) external view override returns (bool) {
        return account == _admin;
    }

    /**
     * @dev Check if an address is operator
     * @param account Address to check
     * @return True if address is operator, false otherwise
     */
    function isOperator(address account) external view override returns (bool) {
        return account == _operator;
    }

    /**
     * @dev Check if an address has admin or operator privileges
     * @param account Address to check
     * @return hasAccess True if address has any privileges
     * @return isAdminRole True if address is admin
     * @return isOperatorRole True if address is operator
     */
    function getAccessLevel(address account) external view returns (
        bool hasAccess,
        bool isAdminRole,
        bool isOperatorRole
    ) {
        isAdminRole = (account == _admin);
        isOperatorRole = (account == _operator);
        hasAccess = isAdminRole || isOperatorRole;
    }

    /**
     * @dev Get both admin and operator addresses
     * @return currentAdmin Address of current admin
     * @return currentOperator Address of current operator
     */
    function getRoles() external view returns (
        address currentAdmin,
        address currentOperator
    ) {
        return (_admin, _operator);
    }

    /**
     * @dev Check if access control is properly configured
     * @return True if both admin and operator are set
     */
    function isConfigured() external view returns (bool) {
        return _admin != address(0) && _operator != address(0);
    }
}