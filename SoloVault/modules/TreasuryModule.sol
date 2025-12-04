// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../interfaces/ITreasury.sol";
import "../interfaces/IAccessControl.sol";
import "../interfaces/ITokenManager.sol";

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
    function balanceOf(address account) external view returns (uint256);
}

interface ISoloVault {
    function accessControlModule() external view returns (address);
    function uniSwapV3Module() external view returns (address);
    function uniSwapV4Module() external view returns (address);
    function aaveModule() external view returns (address);
    function tokenManagerModule() external view returns (address);
    function getActiveUniSwapModule() external view returns (address);
}

// Interface for getting ETH/Stablecoin price from UniSwap V3 pool
interface IUniswapV3Pool {
    function slot0() external view returns (
        uint160 sqrtPriceX96,
        int24 tick,
        uint16 observationIndex,
        uint16 observationCardinality,
        uint16 observationCardinalityNext,
        uint8 feeProtocol,
        bool unlocked
    );
}

/**
 * @title TreasuryModule
 * @dev Module for treasury management in the FinSys system
 * @notice This contract manages ETH and Stablecoin deposits/withdrawals with reserves and benefits distribution
 */
contract TreasuryModule is ITreasury, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // Manager contract address
    address public manager;
    
    // Deposit And Withdraw Token address 
    address public depositAndWithdrawToken;
    
    // WETH contract address for ETH/WETH conversions
    address public immutable WETH;

    // Treasury balances (legacy fields removed)

    // New: Token-specific accounting system
    mapping(address => uint256) private _tokenDeposited;
    mapping(address => uint256) private _tokenFromFees;
    mapping(address => uint256) private _tokenFromWithdrawals;

    // Reserve requirements (legacy fields removed)

    // Benefits accounts
    address[] private _benefitsAccounts;
    mapping(address => bool) private _isBenefitsAccount;

    // Custom errors
    error OnlyManager(address caller);
    error OnlyAdmin(address caller);
    error OnlyManagerOrUniSwap(address caller);
    error InvalidAddress(address addr);
    error InsufficientReserves(uint256 requested, uint256 available);
    error InsufficientBalance(uint256 requested, uint256 available);
    error InvalidAmount(uint256 amount);
    error BenefitsAccountAlreadyExists(address account);
    error BenefitsAccountNotFound(address account);
    error NoBenefitsAccounts();
    error TransferFailed();
    error TokenNotAllowed(address token);
    error TokenAlreadyAllowed(address token);

    /**
     * @dev Constructor
     * @param _depositAndWithdrawToken Address of the token for deposit/withdraw
     * @param _manager Address of the SoloVault contract
     * @param _weth Address of the WETH token contract
     */
    constructor(
        address _depositAndWithdrawToken,
        address _manager,
        address _weth
    ) {
        if (_depositAndWithdrawToken == address(0) || _manager == address(0) || _weth == address(0)) {
            revert InvalidAddress(address(0));
        }
        depositAndWithdrawToken = _depositAndWithdrawToken;
        manager = _manager;
        WETH = _weth;
        _tokenDeposited[_depositAndWithdrawToken] = 0;
        _tokenFromFees[_depositAndWithdrawToken] = 0;
        _tokenFromWithdrawals[_depositAndWithdrawToken] = 0;
        _tokenDeposited[WETH] = 0;
        _tokenFromFees[WETH] = 0;
        _tokenFromWithdrawals[WETH] = 0;
        _lastManagementFeeCollection[_depositAndWithdrawToken] = block.timestamp;
        _lastManagementFeeCollection[WETH] = block.timestamp;
    }

    // Modifiers
    modifier onlyManager() {
        if (msg.sender != manager) {
            revert OnlyManager(msg.sender);
        }
        _;
    }

    modifier validAmount(uint256 amount) {
        if (amount == 0) {
            revert InvalidAmount(amount);
        }
        _;
    }

    modifier validAddress(address addr) {
        if (addr == address(0)) {
            revert InvalidAddress(addr);
        }
        _;
    }

    modifier onlyAdmin() {
        // Admin check through manager
        if (manager == address(0)) {
            revert OnlyAdmin(msg.sender);
        }
        address accessControlModule = ISoloVault(manager).accessControlModule();
        if (accessControlModule == address(0) || !IAccessControl(accessControlModule).isAdmin(msg.sender)) {
            revert OnlyAdmin(msg.sender);
        }
        _;
    }

    modifier onlyAllowedToken(address token) {
        address tokenManagerModule = ISoloVault(manager).tokenManagerModule();
        if (tokenManagerModule == address(0) || !ITokenManager(tokenManagerModule).isTokenSupported(token)) {
            revert TokenNotAllowed(token);
        }
        _;
    }

    modifier onlyOperator() {
        address accessControlModule = ISoloVault(manager).accessControlModule();
        if (accessControlModule == address(0) || !IAccessControl(accessControlModule).isOperator(msg.sender)) {
            revert OnlyAdmin(msg.sender);
        }
        _;
    }

    modifier onlyUniSwap() {
        address uniSwapV3 = ISoloVault(manager).uniSwapV3Module();
        address uniSwapV4 = ISoloVault(manager).uniSwapV4Module();
        if (msg.sender != uniSwapV3 && msg.sender != uniSwapV4) {
            revert OnlyManagerOrUniSwap(msg.sender);
        }
        _;
    }

    // Admin functions

    /**
     * @dev Set manager address
     * @param _manager Address of the new manager contract
     */
    function setManager(address _manager) external onlyAdmin validAddress(_manager) {
        manager = _manager;
    }

    /**
     * @dev Set depositAndWithdrawToken address (Admin only)
     */
    function setDepositAndWithdrawToken(address token) external onlyAdmin onlyAllowedToken(token) {
        depositAndWithdrawToken = token;
    }

    /**
     * @dev Get depositAndWithdrawToken address
     */
    function getDepositAndWithdrawToken() external view returns (address) {
        return depositAndWithdrawToken;
    }

    /**
     * @dev Set management fee rate (Admin only)
     * @param newRate New management fee rate in basis points (e.g., 200 = 2% per year)
     */
    function setManagementFeeRate(uint256 newRate) external onlyAdmin {
        require(newRate <= 1000, "Management fee too high"); // Max 10% per year
        uint256 oldRate = managementFeeRate;
        managementFeeRate = newRate;
        emit ManagementFeeRateUpdated(oldRate, newRate);
    }

    /**
     * @dev Set performance fee rate (Admin only)
     * @param newRate New performance fee rate in basis points (e.g., 2000 = 20% of profits)
     */
    function setPerformanceFeeRate(uint256 newRate) external onlyAdmin {
        require(newRate <= 5000, "Performance fee too high"); // Max 50% of profits
        uint256 oldRate = performanceFeeRate;
        performanceFeeRate = newRate;
        emit PerformanceFeeRateUpdated(oldRate, newRate);
    }

    /**
     * @dev Set benefits account (replaces existing list)
     * @param account Address of the benefits account
     */
    function setBenefitsAccount(address account) external override onlyAdmin validAddress(account) {
        // Clear existing accounts
        for (uint256 i = 0; i < _benefitsAccounts.length; i++) {
            _isBenefitsAccount[_benefitsAccounts[i]] = false;
        }
        delete _benefitsAccounts;

        // Add new account
        _benefitsAccounts.push(account);
        _isBenefitsAccount[account] = true;
        
        emit BenefitsAccountSet(account);
    }

    /**
     * @dev Add benefits account
     * @param account Address of the benefits account to add
     */
    function addBenefitsAccount(address account) external override onlyAdmin validAddress(account) {
        if (_isBenefitsAccount[account]) {
            revert BenefitsAccountAlreadyExists(account);
        }

        _benefitsAccounts.push(account);
        _isBenefitsAccount[account] = true;
        
        emit BenefitsAccountSet(account);
    }

    /**
     * @dev Remove benefits account
     * @param account Address of the benefits account to remove
     */
    function removeBenefitsAccount(address account) external override onlyAdmin {
        if (!_isBenefitsAccount[account]) {
            revert BenefitsAccountNotFound(account);
        }

        _isBenefitsAccount[account] = false;

        // Remove from array
        for (uint256 i = 0; i < _benefitsAccounts.length; i++) {
            if (_benefitsAccounts[i] == account) {
                _benefitsAccounts[i] = _benefitsAccounts[_benefitsAccounts.length - 1];
                _benefitsAccounts.pop();
                break;
            }
        }
        
        emit BenefitsAccountSet(account);
    }

    // Security constants
    uint256 public constant MAX_SINGLE_APPROVAL = 10000000e18; // 10M tokens max per approval
    uint256 public constant BASIS_POINTS = 10000; // 100% = 10000 basis points
    uint256 public constant SECONDS_PER_YEAR = 365 days;
    
    // Fee structure (configurable)
    uint256 public managementFeeRate = 200; // 2% per year = 200 basis points
    uint256 public performanceFeeRate = 2000; // 20% of profits = 2000 basis points
    
    // Management fee tracking per token
    mapping(address => uint256) private _lastManagementFeeCollection;
    mapping(address => uint256) private _accumulatedManagementFees;
    
    // Limited approvals tracking
    mapping(address => mapping(address => uint256)) public moduleAllowances;
    mapping(address => mapping(address => uint256)) public lastApprovalTime;
    
    // Additional events
    event LimitedApprovalSet(address indexed token, address indexed spender, uint256 amount);
    event ApprovalRenewed(address indexed token, address indexed spender, uint256 newAmount);
    event ManagementFeeCollected(address indexed token, uint256 amount, address indexed operator);
    event ManagementFeeRateUpdated(uint256 oldRate, uint256 newRate);
    event PerformanceFeeRateUpdated(uint256 oldRate, uint256 newRate);
    
    // Additional errors
    error ApprovalTooHigh(uint256 requested, uint256 maximum);
    error ApprovalExpired(address token, address spender);

    /**
     * @dev Approve token spending for a module with security limits
     * @param token Address of the ERC20 token to approve
     * @param spender Address of the module/contract to approve
     * @param amount Amount to approve (capped at MAX_SINGLE_APPROVAL for security)
     */
    function approveToken(address token, address spender, uint256 amount) 
        external 
        override
        onlyAdmin 
        onlyAllowedToken(token)
        validAddress(token) 
        validAddress(spender) 
    {
        // Security check: limit approval amount
        if (amount > MAX_SINGLE_APPROVAL) {
            revert ApprovalTooHigh(amount, MAX_SINGLE_APPROVAL);
        }
        
        // Revoke previous approval first (security best practice)
        IERC20(token).safeApprove(spender, 0);
        
        // Set new approval
        IERC20(token).safeApprove(spender, amount);
        
        // Track allowance for monitoring
        moduleAllowances[token][spender] = amount;
        lastApprovalTime[token][spender] = block.timestamp;
        
        emit TokenApproved(token, spender, amount);
        emit LimitedApprovalSet(token, spender, amount);
    }

    /**
     * Revoke token approval for a spender
     * @param token Address of the ERC20 token
     * @param spender Address of the spender to revoke
     */
    function revokeTokenApproval(address token, address spender) 
        external 
        override
        onlyAdmin 
        onlyAllowedToken(token)
        validAddress(token) 
        validAddress(spender) 
    {
        IERC20(token).safeApprove(spender, 0);
        
        // Clear tracking
        moduleAllowances[token][spender] = 0;
        lastApprovalTime[token][spender] = 0;
        
        emit TokenApprovalRevoked(token, spender);
    }

    /**
     * @dev Check if approval needs renewal (expires after 90 days for security)
     * @param token Token address
     * @param spender Spender address
     * @return needsRenewal True if approval is older than 90 days
     */
    function needsApprovalRenewal(address token, address spender) external view returns (bool needsRenewal) {
        uint256 approvalAge = block.timestamp - lastApprovalTime[token][spender];
        needsRenewal = approvalAge > 90 days;
    }

    /**
     * @dev Renew approval for a module
     * @param token Token address
     * @param spender Module address
     * @param newAmount New approval amount
     */
    function renewApproval(address token, address spender, uint256 newAmount) 
        external 
        onlyAdmin 
        onlyAllowedToken(token)
        validAddress(spender)
    {
        if (newAmount > MAX_SINGLE_APPROVAL) {
            revert ApprovalTooHigh(newAmount, MAX_SINGLE_APPROVAL);
        }
        
        // Revoke and re-approve
        IERC20(token).safeApprove(spender, 0);
        IERC20(token).safeApprove(spender, newAmount);
        
        // Update tracking
        moduleAllowances[token][spender] = newAmount;
        lastApprovalTime[token][spender] = block.timestamp;
        
        emit ApprovalRenewed(token, spender, newAmount);
    }

    /**
     * @dev Get current allowance for a module
     * @param token Token address
     * @param spender Module address
     * @return allowance Current tracked allowance amount
     */
    function getModuleAllowance(address token, address spender) external view returns (uint256 allowance) {
        allowance = moduleAllowances[token][spender];
    }

    /**
     * @dev Get approval age in seconds
     * @param token Token address
     * @param spender Module address
     * @return age Age of approval in seconds
     */
    function getApprovalAge(address token, address spender) external view returns (uint256 age) {
        if (lastApprovalTime[token][spender] == 0) return 0;
        age = block.timestamp - lastApprovalTime[token][spender];
    }

    /**
     * @dev Get operator address
     * @return Operator address, or address(0) if not set
     */
    function _getOperatorAddress() internal view returns (address) {
        address accessControlModule = ISoloVault(manager).accessControlModule();
        if (accessControlModule == address(0)) return address(0);
        return IAccessControl(accessControlModule).operator();
    }

    // WETH/ETH Conversion Functions

    /**
     * @dev Wrap ETH to WETH
     * @notice Convert treasury's ETH to WETH for DeFi operations
     * @param amount Amount of ETH to wrap (in wei)
     */
    function wrapETHToWETH(uint256 amount) 
        external 
        override
        onlyAdmin 
        validAmount(amount) 
        nonReentrant 
    {
        // Check if treasury has sufficient ETH balance
        uint256 ethBalance = address(this).balance;
        if (ethBalance < amount) {
            revert InsufficientBalance(amount, ethBalance);
        }
        
        // Wrap ETH to WETH using WETH contract
        IWETH(WETH).deposit{value: amount}();
        _tokenDeposited[WETH] += amount;

        emit ETHWrappedToWETH(amount, msg.sender);
    }



    /**
     * @dev Get WETH contract address
     * @return WETH contract address
     */
    function getWETHAddress() external view override returns (address) {
        return WETH;
    }

    /**
     * @dev Get WETH balance of treasury
     * @return WETH balance
     */
    function getWETHBalance() external view override returns (uint256) {
        return IERC20(WETH).balanceOf(address(this));
    }

    // Token Deposit/Withdraw Functions

    /**
     * @dev Deposit depositAndWithdrawToken to treasury
     * @notice Anyone can deposit tokens, no user tracking required
     * @param amount Amount of tokens to deposit
     */
    function depositToken(uint256 amount) 
        external 
        override
        validAmount(amount) 
        nonReentrant 
    {
        if (depositAndWithdrawToken == address(0)) {
            revert InvalidAddress(address(0));
        }

        // Transfer tokens from user to treasury
        IERC20(depositAndWithdrawToken).safeTransferFrom(msg.sender, address(this), amount);
        
        // Initialize management fee tracking on first deposit
        if (_tokenDeposited[depositAndWithdrawToken] == 0) {
            _lastManagementFeeCollection[depositAndWithdrawToken] = block.timestamp;
        }
        
        // Update deposited balance (no user tracking needed)
        _tokenDeposited[depositAndWithdrawToken] += amount;
        
        emit TokenDeposited(depositAndWithdrawToken, msg.sender, amount);
    }

    /**
     * @dev Withdraw depositAndWithdrawToken from treasury
     * @notice Only Admin or Operator can withdraw tokens
     * @notice Withdrawn tokens are distributed equally among benefits accounts
     * @param amount Amount of tokens to withdraw
     */
    function withdrawToken(uint256 amount) 
        external 
        override
        onlyOperator
        validAmount(amount) 
        nonReentrant 
    {
        if (depositAndWithdrawToken == address(0)) {
            revert InvalidAddress(address(0));
        }

        // Check if there are benefits accounts to distribute to
        if (_benefitsAccounts.length == 0) {
            revert NoBenefitsAccounts();
        }

        // Check if treasury has sufficient token balance
        uint256 treasuryBalance = IERC20(depositAndWithdrawToken).balanceOf(address(this));
        if (treasuryBalance < amount) {
            revert InsufficientBalance(amount, treasuryBalance);
        }

        // Check if withdrawal amount doesn't exceed deposited amount
        // Treasury balance must be greater than total deposited amount after withdrawal
        uint256 totalDeposited = _tokenDeposited[depositAndWithdrawToken];
        if (treasuryBalance - amount < totalDeposited) {
            revert InsufficientReserves(amount, treasuryBalance - totalDeposited);
        }
        
        // Calculate performance fee (only if there's profit)
        // Profit = total treasury balance - deposited amount (includes all profit sources: UniSwap, AAVE, etc.)
        address operatorAddr = _getOperatorAddress();
        uint256 performanceFee = 0;
        uint256 benefitsAmount = amount;
        
        if (operatorAddr != address(0) && treasuryBalance > totalDeposited) {
            // Calculate actual profit available from all sources
            uint256 totalProfit = treasuryBalance - totalDeposited;
                
            // Profit portion being withdrawn (min of amount or total profit)
            uint256 profitWithdrawn = amount < totalProfit ? amount : totalProfit;
                
            if (profitWithdrawn > 0) {
                performanceFee = (profitWithdrawn * performanceFeeRate) / BASIS_POINTS; // Default 20% of profit
                // Transfer performance fee to operator
                if (performanceFee > 0) {
                    benefitsAmount = amount - performanceFee;
                    IERC20(depositAndWithdrawToken).safeTransfer(operatorAddr, performanceFee);
                    emit TokenWithdrawn(depositAndWithdrawToken, operatorAddr, performanceFee);
                }
            }

            // Update withdrawal tracking (total amount withdrawn)
            _tokenFromWithdrawals[depositAndWithdrawToken] += amount;
            
            // Distribute remaining amount equally among benefits accounts
            uint256 amountPerAccount = benefitsAmount / _benefitsAccounts.length;
            uint256 remainder = benefitsAmount % _benefitsAccounts.length;

            for (uint256 i = 0; i < _benefitsAccounts.length; i++) {
                uint256 transferAmount = amountPerAccount;
                if (i == 0) transferAmount += remainder; // Give remainder to first account
                
                if (transferAmount > 0) {
                    IERC20(depositAndWithdrawToken).safeTransfer(_benefitsAccounts[i], transferAmount);
                    emit TokenWithdrawn(depositAndWithdrawToken, _benefitsAccounts[i], transferAmount);
                }
            }
        }
    }

    /**
     * @dev Get maximum withdrawable amount for depositAndWithdrawToken
     * @notice Maximum amount = treasury balance - total deposited amount
     * @return Maximum amount that can be withdrawn by admin/operator
     */
    function getMaxWithdrawableAmount() external view returns (uint256) {
        if (depositAndWithdrawToken == address(0)) {
            return 0;
        }
        
        uint256 treasuryBalance = IERC20(depositAndWithdrawToken).balanceOf(address(this));
        uint256 totalDeposited = _tokenDeposited[depositAndWithdrawToken];
        
        return treasuryBalance > totalDeposited ? treasuryBalance - totalDeposited : 0;
    }

    /**
     * @dev Calculate management fee for a specific token
     * @param token Token address to calculate fee for
     * @return feeAmount Amount of management fee accrued
     */
    function calculateManagementFee(address token) public view returns (uint256 feeAmount) {
        uint256 depositedAmount = _tokenDeposited[token];
        if (depositedAmount == 0) return 0;
        
        uint256 lastCollection = _lastManagementFeeCollection[token];
        if (lastCollection == 0) return 0;
        
        uint256 timeElapsed = block.timestamp - lastCollection;
        if (timeElapsed == 0) return 0;
        
        // Calculate fee: (depositedAmount * managementFeeRate * timeElapsed) / (BASIS_POINTS * SECONDS_PER_YEAR)
        // Example: 1000 tokens * 200 (2%) * 31536000 (1 year) / (10000 * 31536000) = 20 tokens
        feeAmount = (depositedAmount * managementFeeRate * timeElapsed) / (BASIS_POINTS * SECONDS_PER_YEAR);
        
        return feeAmount;
    }

    /**
     * @dev Internal function to collect management fee for a specific token
     * @param token Token address to collect fee from
     * @param operatorAddr Operator address to receive the fee
     * @return feeCollected Amount of fee collected
     */
    function _collectManagementFeeInternal(address token, address operatorAddr) 
        internal 
        returns (uint256 feeCollected)
    {
        // Skip if no deposits
        if (_tokenDeposited[token] == 0) return 0;
        
        // Calculate accrued fee
        feeCollected = calculateManagementFee(token);
        if (feeCollected == 0) return 0;
        
        // Check if treasury has sufficient balance
        uint256 treasuryBalance = IERC20(token).balanceOf(address(this));
        if (treasuryBalance < feeCollected) return 0;
        
        // Update tracking
        _lastManagementFeeCollection[token] = block.timestamp;
        _accumulatedManagementFees[token] += feeCollected;
        
        // Management fee reduces deposited amount (fee taken from principal)
        _tokenDeposited[token] -= feeCollected;
        // Track as withdrawal
        _tokenFromWithdrawals[token] += feeCollected;
        
        // Transfer fee to operator
        IERC20(token).safeTransfer(operatorAddr, feeCollected);
        
        emit ManagementFeeCollected(token, feeCollected, operatorAddr);
        
        return feeCollected;
    }

    /**
     * @dev Collect management fee for a specific token (Operator only)
     * @param token Token address to collect fee from
     * @return feeCollected Amount of fee collected
     */
    function collectManagementFee(address token) 
        external 
        onlyOperator
        onlyAllowedToken(token)
        nonReentrant
        returns (uint256 feeCollected)
    {
        address operatorAddr = _getOperatorAddress();
        require(operatorAddr != address(0), "Operator not set");
        
        feeCollected = _collectManagementFeeInternal(token, operatorAddr);
        require(feeCollected > 0, "No fee to collect");
        
        return feeCollected;
    }

    /**
     * @dev Collect management fees for all supported tokens (Operator only)
     * @return totalFeesCollected Total amount of fees collected across all tokens
     */
    function collectAllManagementFees() 
        external 
        onlyOperator
        nonReentrant
        returns (uint256 totalFeesCollected)
    {
        address tokenManagerModule = ISoloVault(manager).tokenManagerModule();
        require(tokenManagerModule != address(0), "TokenManager not set");
        
        address operatorAddr = _getOperatorAddress();
        require(operatorAddr != address(0), "Operator not set");
        
        // Get all supported tokens
        address[] memory supportedTokens = ITokenManager(tokenManagerModule).getSupportedTokens();
        
        totalFeesCollected = 0;
        
        // Collect management fee for each token with deposits
        for (uint256 i = 0; i < supportedTokens.length; i++) {
            totalFeesCollected += _collectManagementFeeInternal(supportedTokens[i], operatorAddr);
        }
        
        return totalFeesCollected;
    }

    /**
     * @dev Get management fee info for a token
     * @param token Token address
     * @return lastCollection Timestamp of last fee collection
     * @return accumulatedFees Total management fees collected historically
     * @return pendingFee Current pending fee amount
     */
    function getManagementFeeInfo(address token) external view returns (
        uint256 lastCollection,
        uint256 accumulatedFees,
        uint256 pendingFee
    ) {
        lastCollection = _lastManagementFeeCollection[token];
        accumulatedFees = _accumulatedManagementFees[token];
        pendingFee = calculateManagementFee(token);
    }

    /**
     * @dev Get benefits accounts
     * @return Array of benefits account addresses
     */
    function getBenefitsAccounts() external view override returns (address[] memory) {
        return _benefitsAccounts;
    }

    /**
     * @dev Get contract's actual ETH balance
     * @return ETH balance
     */
    function getActualETHBalance() external view returns (uint256) {
        return address(this).balance;
    }

    /**
     * @dev Get comprehensive analytics for depositAndWithdrawToken
     */
    function getTokenAnalytics() external view returns (
        uint256 deposited,
        uint256 fees,
        uint256 withdrawn,
        int256 netFlow
    ) {
        deposited = _tokenDeposited[depositAndWithdrawToken];
        fees = _tokenFromFees[depositAndWithdrawToken];
        withdrawn = _tokenFromWithdrawals[depositAndWithdrawToken];
        netFlow = int256(deposited) - int256(withdrawn);
    }

    /**
     * @dev Get withdrawal rate as percentage (withdrawn/deposited * 100) for depositAndWithdrawToken
     */
    function getWithdrawalRate() external view returns (uint256) {
        uint256 deposited = _tokenDeposited[depositAndWithdrawToken];
        uint256 withdrawn = _tokenFromWithdrawals[depositAndWithdrawToken];

        if (deposited == 0) {
            return withdrawn > 0 ? type(uint256).max : 0; // Infinite rate if no deposits but withdrawals exist
        }
        
        return (withdrawn * 100) / deposited;
    }

    // Implementation of missing ITreasury functions
    function addFeesFromUniSwap(address token0, uint256 amount0, address token1, uint256 amount1) external override onlyUniSwap {
        if (amount0 > 0 && token0 != address(0)) {
            _tokenFromFees[token0] += amount0;
        }
        if (amount1 > 0 && token1 != address(0)) {
            _tokenFromFees[token1] += amount1;
        }
    }

    function canWithdrawFees(address token, uint256 amount) external view override returns (bool) {
        return _tokenFromFees[token] >= amount;
    }

    function canWithdrawToken() external view override returns (bool) {
        if (depositAndWithdrawToken == address(0)) return false;
        return IERC20(depositAndWithdrawToken).balanceOf(address(this)) > _tokenDeposited[depositAndWithdrawToken];
    }

    function canWithdrawToken(address token) external view onlyAllowedToken(token) returns (bool) {
        return IERC20(token).balanceOf(address(this)) > _tokenDeposited[token];
    }

    /**
     * @dev Get admin address
     * @return Admin address, or address(0) if not set
     */
    function _getAdminAddress() internal view returns (address) {
        address accessControlModule = ISoloVault(manager).accessControlModule();
        if (accessControlModule == address(0)) return address(0);
        return IAccessControl(accessControlModule).admin();
    }

    function emergencyWithdraw(address token) external override onlyAdmin {
        // Get admin address - only admin can receive emergency funds
        address adminAddr = _getAdminAddress();
        require(adminAddr != address(0), "Admin address not set");
        
        if (token == address(0)) {
            payable(adminAddr).transfer(address(this).balance);
        } else {
            IERC20(token).safeTransfer(adminAddr, IERC20(token).balanceOf(address(this)));
        }
    }

    function getDepositedBalance(address token) external view override returns (uint256) {
        return _tokenDeposited[token];
    }

    function getFeesBalance(address token) external view override returns (uint256) {
        return _tokenFromFees[token];
    }

    function getWithdrawalBalance(address token) external view override returns (uint256) {
        return _tokenFromWithdrawals[token];
    }

    function getTreasuryBalanceToken(address token) external view override onlyAllowedToken(token) returns (TreasuryBalance memory) {
        return TreasuryBalance({
            tokenDeposited: _tokenDeposited[token],
            tokenFromFees: _tokenFromFees[token],
            tokenWithdrawals: _tokenFromWithdrawals[token]
        });
    }

    function getTreasuryBalance() external view override returns (TreasuryBalance memory) {
        return TreasuryBalance({
            tokenDeposited: _tokenDeposited[depositAndWithdrawToken],
            tokenFromFees: _tokenFromFees[depositAndWithdrawToken],
            tokenWithdrawals: _tokenFromWithdrawals[depositAndWithdrawToken]
        });
    }

    function isTokenAllowed(address token) external view override returns (bool) {
        return token == depositAndWithdrawToken;
    }

    /**
     * @dev Withdraw fees for a specific token
     */
    function withdrawFees(address token, uint256 amount) external override onlyOperator onlyAllowedToken(token) validAmount(amount) nonReentrant {
        _withdrawFeesInternal(token, amount);
    }

    function withdrawAllFees() external override onlyOperator {
        address tokenManagerModule = ISoloVault(manager).tokenManagerModule();
        if (tokenManagerModule == address(0)) {
            revert InvalidAddress(address(0));
        }
        
        // Get all supported tokens from TokenManagerModule
        address[] memory supportedTokens = ITokenManager(tokenManagerModule).getSupportedTokens();
        
        // Withdraw fees for each supported token
        for (uint256 i = 0; i < supportedTokens.length; i++) {
            address token = supportedTokens[i];
            uint256 fees = _tokenFromFees[token];
            if (fees > 0) {
                _withdrawFeesInternal(token, fees);
            }
        }
    }

    /**
     * @dev Internal function to withdraw fees for a specific token
     */
    function _withdrawFeesInternal(address token, uint256 amount) internal {
        if (_tokenFromFees[token] < amount) {
            revert InsufficientBalance(amount, _tokenFromFees[token]);
        }
        
        if (_benefitsAccounts.length == 0) {
            revert NoBenefitsAccounts();
        }

        // Deduct from fees balance
        _tokenFromFees[token] -= amount;

        // Handle performance fee
        address operatorAddr = _getOperatorAddress();
        uint256 performanceFee = 0;
        uint256 benefitsAmount = amount;
        
        if (operatorAddr != address(0)) {
            performanceFee = (amount * performanceFeeRate) / BASIS_POINTS; // Default 20% of fees
            benefitsAmount = amount - performanceFee;
                
            // Transfer performance fee to operator
            if (performanceFee > 0) {
                IERC20(token).safeTransfer(operatorAddr, performanceFee);
            }

            // Track total withdrawal (includes both performance fee and benefits distribution)
            _tokenFromWithdrawals[token] += amount;

            // Distribute remaining amount equally among benefits accounts
            uint256 amountPerAccount = benefitsAmount / _benefitsAccounts.length;
            uint256 remainder = benefitsAmount % _benefitsAccounts.length;

            for (uint256 i = 0; i < _benefitsAccounts.length; i++) {
                uint256 transferAmount = amountPerAccount;
                if (i == 0) transferAmount += remainder; // Give remainder to first account
                if (transferAmount > 0) {
                    // ERC20 transfer
                    IERC20(token).safeTransfer(_benefitsAccounts[i], transferAmount);
                }
            }
        }
    }

    // Receive ETH
    receive() external payable {}

    // Fallback
    fallback() external payable {}
}
