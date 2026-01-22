// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "./interfaces/IAccessControl.sol";
import "./interfaces/ITokenManager.sol";
import "./interfaces/IUniSwapV3.sol";
import "./interfaces/IAAVE.sol";
import "./interfaces/ITreasury.sol";

/**
 * @title SoloVault
 * @dev Main contract that manages all modules in the SoloVault system
 * @notice This contract focuses on access control, token management, and comprehensive system reporting
 */
contract SoloVault is ReentrancyGuard, Pausable {
    // Module addresses
    address public accessControlModule;
    address public tokenManagerModule;
    address public uniSwapV3Module;
    address public uniSwapV4Module;
    address public aaveModule;
    address public treasuryModule;

    // Events
    event ModuleUpdated(string indexed moduleName, address indexed oldModule, address indexed newModule);
    event SystemPaused(address indexed by);
    event SystemUnpaused(address indexed by);
    
    // Structs for comprehensive reporting
    struct SystemOverview {
        uint256 totalValueLocked;           // Total TVL across all modules (in USD)
        uint256 treasuryBalance;            // Treasury total balance
        uint256 aaveCollateral;             // Total AAVE collateral
        uint256 aaveDebt;                   // Total AAVE debt
        uint256 uniswapV3Liquidity;         // UniSwap V3 total liquidity
        uint256 uniswapV4Liquidity;         // UniSwap V4 total liquidity
        uint256 healthFactor;               // AAVE health factor
        bool systemPaused;                  // System pause status
        uint256 supportedTokensCount;       // Number of supported tokens
    }
    
    struct TreasuryReport {
        address[] tokens;                   // List of tokens
        uint256[] depositedBalances;        // Deposited amounts per token
        uint256[] feesBalances;             // Fees collected per token
        uint256[] totalBalances;            // Total balances per token
        uint256 totalValueUSD;              // Total value in USD
    }
    
    struct AAVEReport {
        address[] assets;                   // AAVE assets
        uint256[] suppliedAmounts;          // Supplied amounts
        uint256[] borrowedAmounts;          // Borrowed amounts
        uint256[] collateralValuesUSD;      // Collateral values in USD
        uint256[] debtValuesUSD;            // Debt values in USD
        uint256 totalCollateralUSD;         // Total collateral
        uint256 totalDebtUSD;               // Total debt
        uint256 healthFactor;               // Health factor
        uint256 availableBorrowsUSD;        // Available to borrow
    }
    
    struct UniSwapReport {
        address[] managedPools;             // Managed pool addresses
        uint256[] liquidityAmounts;         // Liquidity per pool
        uint256 totalLiquidityUSD;          // Total liquidity in USD
        uint256[] nftPositions;             // NFT position IDs
        uint256 totalFeesCollectedUSD;      // Total fees collected
    }
    
    struct ModuleActivity {
        address moduleAddress;
        string moduleName;
        bool isActive;
        uint256 lastActivityTimestamp;
        uint256 transactionCount;
    }

    // Custom errors
    error ModuleNotSet(string moduleName);
    error UnauthorizedAccess(address caller);
    error InvalidModuleAddress(address moduleAddress);

    /**
     * @dev Constructor
     * @param _accessControlModule Address of the AccessControlModule (must be set during deployment)
     */
    constructor(address _accessControlModule) {
        require(_accessControlModule != address(0), "AccessControlModule required");
        accessControlModule = _accessControlModule;
    }

    // Modifiers
    modifier onlyAdmin() {
        if (!IAccessControl(accessControlModule).isAdmin(msg.sender)) {
            revert UnauthorizedAccess(msg.sender);
        }
        _;
    }

    modifier onlyOperator() {
        if (!IAccessControl(accessControlModule).isOperator(msg.sender)) {
            revert UnauthorizedAccess(msg.sender);
        }
        _;
    }

    modifier moduleExists(address moduleAddress) {
        if (moduleAddress == address(0)) {
            revert InvalidModuleAddress(moduleAddress);
        }
        _;
    }

    // Module Management Functions (Admin Only)
    
    /**
     * @dev Set the access control module
     * @param _module Address of the access control module
     */
    function setAccessControlModule(address _module) external onlyAdmin moduleExists(_module) {
        address oldModule = accessControlModule;
        accessControlModule = _module;
        emit ModuleUpdated("AccessControl", oldModule, _module);
    }

    /**
     * @dev Set the token manager module
     * @param _module Address of the token manager module
     */
    function setTokenManagerModule(address _module) external onlyAdmin moduleExists(_module) {
        address oldModule = tokenManagerModule;
        tokenManagerModule = _module;
        emit ModuleUpdated("TokenManager", oldModule, _module);
    }

    /**
     * @dev Set the UniSwap V3 module
     * @param _module Address of the UniSwap V3 module
     */
    function setUniSwapV3Module(address _module) external onlyAdmin moduleExists(_module) {
        address oldModule = uniSwapV3Module;
        uniSwapV3Module = _module;
        emit ModuleUpdated("UniSwapV3", oldModule, _module);
    }

    /**
     * @dev Set the UniSwap V4 module
     * @param _module Address of the UniSwap V4 module
     */
    function setUniSwapV4Module(address _module) external onlyAdmin moduleExists(_module) {
        address oldModule = uniSwapV4Module;
        uniSwapV4Module = _module;
        emit ModuleUpdated("UniSwapV4", oldModule, _module);
    }

    /**
     * @dev Set the AAVE module
     * @param _module Address of the AAVE module
     */
    function setAAVEModule(address _module) external onlyAdmin moduleExists(_module) {
        address oldModule = aaveModule;
        aaveModule = _module;
        emit ModuleUpdated("AAVE", oldModule, _module);
    }

    /**
     * @dev Set the treasury module
     * @param _module Address of the treasury module
     */
    function setTreasuryModule(address _module) external onlyAdmin moduleExists(_module) {
        address oldModule = treasuryModule;
        treasuryModule = _module;
        emit ModuleUpdated("Treasury", oldModule, _module);
    }

    // Access Control Proxy Functions

    /**
     * @dev Set a new operator (Admin only)
     * @param newOperator Address of the new operator
     */
    function setOperator(address newOperator) external onlyAdmin {
        if (accessControlModule == address(0)) revert ModuleNotSet("AccessControl");
        IAccessControl(accessControlModule).setOperator(newOperator);
    }

    /**
     * @dev Transfer adminship (Admin only)
     * @param newAdmin Address of the new admin
     */
    function transferAdminship(address newAdmin) external onlyAdmin {
        if (accessControlModule == address(0)) revert ModuleNotSet("AccessControl");
        IAccessControl(accessControlModule).transferAdminship(newAdmin);
    }

    /**
     * @dev Revoke operator (Admin only)
     */
    function revokeOperator() external onlyAdmin {
        if (accessControlModule == address(0)) revert ModuleNotSet("AccessControl");
        IAccessControl(accessControlModule).revokeOperator();
    }

    // Token Manager Proxy Functions

    /**
     * @dev Add a supported token (Admin only)
     * @param token Address of the token to add
     */
    function addSupportedToken(address token) external onlyAdmin {
        if (tokenManagerModule == address(0)) revert ModuleNotSet("TokenManager");
        ITokenManager(tokenManagerModule).addSupportedToken(token);
    }

    /**
     * @dev Remove a supported token (Admin only)
     * @param token Address of the token to remove
     */
    function removeSupportedToken(address token) external onlyAdmin {
        if (tokenManagerModule == address(0)) revert ModuleNotSet("TokenManager");
        ITokenManager(tokenManagerModule).removeSupportedToken(token);
    }

    // ============ System Pause/Unpause ============

    /**
     * @dev Pause the system
     */
    function pause() external onlyAdmin {
        _pause();
        emit SystemPaused(msg.sender);
    }

    /**
     * @dev Unpause the system
     */
    function unpause() external onlyAdmin {
        _unpause();
        emit SystemUnpaused(msg.sender);
    }

    // ============ Comprehensive System Reporting Functions ============

    /**
     * @dev Get complete system overview
     * @return overview SystemOverview struct with all key metrics
     */
    function getSystemOverview() external view returns (SystemOverview memory overview) {
        overview.systemPaused = paused();
        
        // Get supported tokens count
        if (tokenManagerModule != address(0)) {
            overview.supportedTokensCount = ITokenManager(tokenManagerModule).getSupportedTokens().length;
        }
        
        // Get Treasury balance (simplified, actual implementation needs price oracle)
        if (treasuryModule != address(0)) {
            ITreasury.TreasuryBalance memory treasuryBal = ITreasury(treasuryModule).getTreasuryBalance();
            overview.treasuryBalance = treasuryBal.tokenDeposited + treasuryBal.tokenFromFees;
        }
        
        // Get AAVE data
        if (aaveModule != address(0)) {
            try IAAVE(aaveModule).getUserAccountData() returns (
                uint256 totalCollateralBase,
                uint256 totalDebtBase,
                uint256, // availableBorrowsBase
                uint256, // currentLiquidationThreshold
                uint256, // ltv
                uint256 healthFactor
            ) {
                overview.aaveCollateral = totalCollateralBase;
                overview.aaveDebt = totalDebtBase;
                overview.healthFactor = healthFactor;
            } catch {
                // If AAVE call fails, set defaults
                overview.aaveCollateral = 0;
                overview.aaveDebt = 0;
                overview.healthFactor = type(uint256).max;
            }
        }
        
        // Calculate total TVL (simplified)
        overview.totalValueLocked = overview.treasuryBalance + overview.aaveCollateral;
        
        return overview;
    }

    /**
     * @dev Get detailed Treasury report
     * @return report TreasuryReport struct with all treasury metrics
     */
    function getTreasuryReport() external view returns (TreasuryReport memory report) {
        if (treasuryModule == address(0)) revert ModuleNotSet("Treasury");
        if (tokenManagerModule == address(0)) revert ModuleNotSet("TokenManager");
        
        address[] memory tokens = ITokenManager(tokenManagerModule).getSupportedTokens();
        uint256 tokenCount = tokens.length;
        
        report.tokens = tokens;
        report.depositedBalances = new uint256[](tokenCount);
        report.feesBalances = new uint256[](tokenCount);
        report.totalBalances = new uint256[](tokenCount);
        
        for (uint256 i = 0; i < tokenCount; i++) {
            try ITreasury(treasuryModule).getDepositedBalance(tokens[i]) returns (uint256 deposited) {
                report.depositedBalances[i] = deposited;
            } catch {
                report.depositedBalances[i] = 0;
            }
            
            try ITreasury(treasuryModule).getFeesBalance(tokens[i]) returns (uint256 fees) {
                report.feesBalances[i] = fees;
            } catch {
                report.feesBalances[i] = 0;
            }
            
            report.totalBalances[i] = report.depositedBalances[i] + report.feesBalances[i];
        }
        
        // Note: totalValueUSD would require price oracle integration
        report.totalValueUSD = 0;
        
        return report;
    }

    /**
     * @dev Get detailed AAVE report
     * @return report AAVEReport struct with all AAVE positions and metrics
     */
    function getAAVEReport() external view returns (AAVEReport memory report) {
        if (aaveModule == address(0)) revert ModuleNotSet("AAVE");
        
        // Get account data
        try IAAVE(aaveModule).getUserAccountData() returns (
            uint256 totalCollateralBase,
            uint256 totalDebtBase,
            uint256 availableBorrowsBase,
            uint256, // currentLiquidationThreshold
            uint256, // ltv
            uint256 healthFactor
        ) {
            report.totalCollateralUSD = totalCollateralBase;
            report.totalDebtUSD = totalDebtBase;
            report.availableBorrowsUSD = availableBorrowsBase;
            report.healthFactor = healthFactor;
        } catch {
            report.totalCollateralUSD = 0;
            report.totalDebtUSD = 0;
            report.availableBorrowsUSD = 0;
            report.healthFactor = type(uint256).max;
        }
        
        // Get positions
        try IAAVE(aaveModule).getAAVEPositions() returns (IAAVE.AAVEPosition[] memory positions) {
            uint256 posCount = positions.length;
            report.assets = new address[](posCount);
            report.suppliedAmounts = new uint256[](posCount);
            report.borrowedAmounts = new uint256[](posCount);
            report.collateralValuesUSD = new uint256[](posCount);
            report.debtValuesUSD = new uint256[](posCount);
            
            for (uint256 i = 0; i < posCount; i++) {
                report.assets[i] = positions[i].asset;
                report.suppliedAmounts[i] = positions[i].supplied;
                report.borrowedAmounts[i] = positions[i].borrowed;
                
                // Try to get USD values
                try IAAVE(aaveModule).getPositionValueUSD(positions[i].asset) returns (
                    uint256 collateralValueUSD,
                    uint256 debtValueUSD
                ) {
                    report.collateralValuesUSD[i] = collateralValueUSD;
                    report.debtValuesUSD[i] = debtValueUSD;
                } catch {
                    report.collateralValuesUSD[i] = 0;
                    report.debtValuesUSD[i] = 0;
                }
            }
        } catch {
            // Return empty arrays if positions call fails
            report.assets = new address[](0);
            report.suppliedAmounts = new uint256[](0);
            report.borrowedAmounts = new uint256[](0);
            report.collateralValuesUSD = new uint256[](0);
            report.debtValuesUSD = new uint256[](0);
        }
        
        return report;
    }

    /**
     * @dev Get detailed UniSwap V3 report
     * @return report UniSwapReport struct with V3 liquidity and positions
     */
    function getUniSwapV3Report() external view returns (UniSwapReport memory report) {
        if (uniSwapV3Module == address(0)) revert ModuleNotSet("UniSwapV3");
        
        try IUniSwapV3(uniSwapV3Module).getManagedPools() returns (address[] memory pools) {
            report.managedPools = pools;
            report.liquidityAmounts = new uint256[](pools.length);
            // Note: Actual liquidity amounts would require querying each pool
        } catch {
            report.managedPools = new address[](0);
            report.liquidityAmounts = new uint256[](0);
        }
        
        try IUniSwapV3(uniSwapV3Module).getNFTPositions() returns (uint256[] memory positions) {
            report.nftPositions = positions;
        } catch {
            report.nftPositions = new uint256[](0);
        }
        
        // Note: USD values would require price oracle and pool data
        report.totalLiquidityUSD = 0;
        report.totalFeesCollectedUSD = 0;
        
        return report;
    }

    /**
     * @dev Get detailed UniSwap V4 report
     * @return report UniSwapReport struct with V4 liquidity and positions
     */
    function getUniSwapV4Report() external view returns (UniSwapReport memory report) {
        if (uniSwapV4Module == address(0)) revert ModuleNotSet("UniSwapV4");
        
        try IUniSwapV3(uniSwapV4Module).getManagedPools() returns (address[] memory pools) {
            report.managedPools = pools;
            report.liquidityAmounts = new uint256[](pools.length);
        } catch {
            report.managedPools = new address[](0);
            report.liquidityAmounts = new uint256[](0);
        }
        
        try IUniSwapV3(uniSwapV4Module).getNFTPositions() returns (uint256[] memory positions) {
            report.nftPositions = positions;
        } catch {
            report.nftPositions = new uint256[](0);
        }
        
        report.totalLiquidityUSD = 0;
        report.totalFeesCollectedUSD = 0;
        
        return report;
    }

    /**
     * @dev Get activity status of all modules
     * @return activities Array of ModuleActivity structs
     */
    function getModulesActivity() external view returns (ModuleActivity[] memory activities) {
        activities = new ModuleActivity[](6);
        
        activities[0] = ModuleActivity({
            moduleAddress: accessControlModule,
            moduleName: "AccessControl",
            isActive: accessControlModule != address(0),
            lastActivityTimestamp: 0, // Would need to track in real implementation
            transactionCount: 0 // Would need to track in real implementation
        });
        
        activities[1] = ModuleActivity({
            moduleAddress: tokenManagerModule,
            moduleName: "TokenManager",
            isActive: tokenManagerModule != address(0),
            lastActivityTimestamp: 0,
            transactionCount: 0
        });
        
        activities[2] = ModuleActivity({
            moduleAddress: treasuryModule,
            moduleName: "Treasury",
            isActive: treasuryModule != address(0),
            lastActivityTimestamp: 0,
            transactionCount: 0
        });
        
        activities[3] = ModuleActivity({
            moduleAddress: aaveModule,
            moduleName: "AAVE",
            isActive: aaveModule != address(0),
            lastActivityTimestamp: 0,
            transactionCount: 0
        });
        
        activities[4] = ModuleActivity({
            moduleAddress: uniSwapV3Module,
            moduleName: "UniSwapV3",
            isActive: uniSwapV3Module != address(0),
            lastActivityTimestamp: 0,
            transactionCount: 0
        });
        
        activities[5] = ModuleActivity({
            moduleAddress: uniSwapV4Module,
            moduleName: "UniSwapV4",
            isActive: uniSwapV4Module != address(0),
            lastActivityTimestamp: 0,
            transactionCount: 0
        });
        
        return activities;
    }

    /**
     * @dev Get consolidated protocol health metrics
     * @return isHealthy Overall system health
     * @return healthFactor AAVE health factor
     * @return utilizationRate Treasury utilization rate
     * @return riskLevel Risk assessment (0=low, 1=medium, 2=high, 3=critical)
     */
    function getProtocolHealth() external view returns (
        bool isHealthy,
        uint256 healthFactor,
        uint256 utilizationRate,
        uint8 riskLevel
    ) {
        healthFactor = type(uint256).max; // Default: max (no risk)
        utilizationRate = 0;
        riskLevel = 0; // Low risk
        
        // Check AAVE health factor
        if (aaveModule != address(0)) {
            try IAAVE(aaveModule).getUserAccountData() returns (
                uint256 totalCollateralBase,
                uint256 totalDebtBase,
                uint256, // availableBorrowsBase
                uint256, // currentLiquidationThreshold
                uint256, // ltv
                uint256 hf
            ) {
                healthFactor = hf;
                
                // Calculate utilization rate
                if (totalCollateralBase > 0) {
                    utilizationRate = (totalDebtBase * 10000) / totalCollateralBase;
                }
                
                // Assess risk level based on health factor
                // Health factor format: 1e18 = 1.0
                if (hf < 1.1e18) {
                    riskLevel = 3; // Critical: HF < 1.1
                } else if (hf < 1.5e18) {
                    riskLevel = 2; // High: HF < 1.5
                } else if (hf < 2e18) {
                    riskLevel = 1; // Medium: HF < 2.0
                } else {
                    riskLevel = 0; // Low: HF >= 2.0
                }
            } catch {
                // If call fails, assume healthy
                riskLevel = 0;
            }
        }
        
        // System is healthy if:
        // 1. Not paused
        // 2. Health factor > 1.2
        // 3. Risk level is not critical
        isHealthy = !paused() && healthFactor > 1.2e18 && riskLevel < 3;
        
        return (isHealthy, healthFactor, utilizationRate, riskLevel);
    }

    // ============ Legacy View Functions (kept for backward compatibility) ============

    /**
     * @dev Get all module addresses
     */
    function getModules() external view returns (
        address accessControl,
        address tokenManager,
        address uniSwapV3,
        address uniSwapV4,
        address aave,
        address treasury
    ) {
        return (
            accessControlModule,
            tokenManagerModule,
            uniSwapV3Module,
            uniSwapV4Module,
            aaveModule,
            treasuryModule
        );
    }

    /**
     * @dev Check if all critical modules are set
     */
    function areAllModulesSet() external view returns (bool) {
        return accessControlModule != address(0) &&
               tokenManagerModule != address(0) &&
               treasuryModule != address(0);
    }

    /**
     * @dev Get supported tokens
     */
    function getSupportedTokens() external view returns (address[] memory) {
        if (tokenManagerModule == address(0)) revert ModuleNotSet("TokenManager");
        return ITokenManager(tokenManagerModule).getSupportedTokens();
    }

    /**
     * @dev Check if token is supported
     * @param token Address of the token
     */
    function isTokenSupported(address token) external view returns (bool) {
        if (tokenManagerModule == address(0)) return false;
        return ITokenManager(tokenManagerModule).isTokenSupported(token);
    }

    /**
     * @dev Get treasury balance (legacy - use getTreasuryReport for detailed info)
     */
    function getTreasuryBalance() external view returns (ITreasury.TreasuryBalance memory) {
        if (treasuryModule == address(0)) revert ModuleNotSet("Treasury");
        return ITreasury(treasuryModule).getTreasuryBalance();
    }

    /**
     * @dev Get AAVE positions (legacy - use getAAVEReport for detailed info)
     */
    function getAAVEPositions() external view returns (IAAVE.AAVEPosition[] memory) {
        if (aaveModule == address(0)) revert ModuleNotSet("AAVE");
        return IAAVE(aaveModule).getAAVEPositions();
    }

    /**
     * @dev Get Treasury's account data from AAVE (legacy)
     */
    function getAAVEUserAccountData() external view returns (
        uint256 totalCollateralBase,
        uint256 totalDebtBase,
        uint256 availableBorrowsBase,
        uint256 currentLiquidationThreshold,
        uint256 ltv,
        uint256 healthFactor
    ) {
        if (aaveModule == address(0)) revert ModuleNotSet("AAVE");
        return IAAVE(aaveModule).getUserAccountData();
    }

    /**
     * @dev Get position data for an asset (legacy)
     */
    function getAAVEPositionData(address asset) external view returns (
        uint256 supplied,
        uint256 borrowed,
        uint256 availableToWithdraw,
        uint256 availableToBorrow,
        uint256 healthFactor
    ) {
        if (aaveModule == address(0)) revert ModuleNotSet("AAVE");
        return IAAVE(aaveModule).getPositionData(asset);
    }

    /**
     * @dev Get recommended fee for token pair from V3 module (legacy)
     */
    function getRecommendedFee(address token0, address token1) external view returns (uint24 fee) {
        if (uniSwapV3Module == address(0)) revert ModuleNotSet("UniSwapV3");
        return IUniSwapV3(uniSwapV3Module).getRecommendedFee(token0, token1);
    }

    // ============ Module Address Getters ============

    /**
     * @dev Get Treasury module address for direct calls
     */
    function getTreasuryModule() external view returns (address) {
        return treasuryModule;
    }
    
    /**
     * @dev Get AAVE module address for direct calls
     */
    function getAAVEModule() external view returns (address) {
        return aaveModule;
    }
    
    /**
     * @dev Get UniSwap V3 module address for direct calls
     */
    function getUniSwapV3Module() external view returns (address) {
        return uniSwapV3Module;
    }
    
    /**
     * @dev Get UniSwap V4 module address for direct calls
     */
    function getUniSwapV4Module() external view returns (address) {
        return uniSwapV4Module;
    }
    
    /**
     * @dev Get Token Manager module address for direct calls
     */
    function getTokenManagerModule() external view returns (address) {
        return tokenManagerModule;
    }
    
    /**
     * @dev Check if both V3 and V4 modules are available
     */
    function getUniSwapModuleAvailability() external view returns (bool hasV3, bool hasV4) {
        return (uniSwapV3Module != address(0), uniSwapV4Module != address(0));
    }

    // Fallback function to receive ETH
    receive() external payable {
        // Forward ETH to treasury if available
        if (treasuryModule != address(0)) {
            // Transfer ETH to treasury
            (bool success, ) = payable(treasuryModule).call{value: msg.value}("");
            if (success) {
                // Then wrap ETH to WETH in treasury
                ITreasury(treasuryModule).wrapETHToWETH(msg.value);
            }
        }
    }
}