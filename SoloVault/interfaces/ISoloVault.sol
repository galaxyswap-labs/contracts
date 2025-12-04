// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "./ITreasury.sol";
import "./IAAVE.sol";

/**
 * @title ISoloVault
 * @dev Interface for SoloVault contract
 */
interface ISoloVault {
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

    // Module Management Functions (Admin Only)
    function setAccessControlModule(address _module) external;
    function setTokenManagerModule(address _module) external;
    function setUniSwapV3Module(address _module) external;
    function setUniSwapV4Module(address _module) external;
    function setAAVEModule(address _module) external;
    function setTreasuryModule(address _module) external;

    // Access Control Proxy Functions
    function setOperator(address newOperator) external;
    function transferAdminship(address newAdmin) external;
    function revokeOperator() external;

    // Token Manager Proxy Functions
    function addSupportedToken(address token) external;
    function removeSupportedToken(address token) external;

    // System Control Functions
    function pause() external;
    function unpause() external;

    // Comprehensive Reporting Functions
    function getSystemOverview() external view returns (SystemOverview memory overview);
    function getTreasuryReport() external view returns (TreasuryReport memory report);
    function getAAVEReport() external view returns (AAVEReport memory report);
    function getUniSwapV3Report() external view returns (UniSwapReport memory report);
    function getUniSwapV4Report() external view returns (UniSwapReport memory report);
    function getModulesActivity() external view returns (ModuleActivity[] memory activities);
    function getProtocolHealth() external view returns (
        uint256 healthScore,
        bool isHealthy,
        string memory status,
        string[] memory warnings
    );

    // Module Information Functions
    function getModules() external view returns (
        address accessControl,
        address tokenManager,
        address treasury,
        address aave,
        address uniSwapV3,
        address uniSwapV4
    );
    function areAllModulesSet() external view returns (bool);
    
    // Token Management Functions
    function getSupportedTokens() external view returns (address[] memory);
    function isTokenSupported(address token) external view returns (bool);

    // Legacy View Functions (for backward compatibility)
    function getTreasuryBalance() external view returns (ITreasury.TreasuryBalance memory);
    function getAAVEPositions() external view returns (IAAVE.AAVEPosition[] memory);
    function getAAVEUserAccountData() external view returns (
        uint256 totalCollateralBase,
        uint256 totalDebtBase,
        uint256 availableBorrowsBase,
        uint256 currentLiquidationThreshold,
        uint256 ltv,
        uint256 healthFactor
    );
    function getAAVEPositionData(address asset) external view returns (
        uint256 supplied,
        uint256 borrowed,
        uint256 collateralValue,
        uint256 debtValue
    );
    function getRecommendedFee(address token0, address token1) external view returns (uint24 fee);

    // Module Address Getters
    function getTreasuryModule() external view returns (address);
    function getAAVEModule() external view returns (address);
    function getUniSwapV3Module() external view returns (address);
    function getUniSwapV4Module() external view returns (address);
    function getTokenManagerModule() external view returns (address);
    function getUniSwapModuleAvailability() external view returns (bool hasV3, bool hasV4);

    // Public State Variables (auto-generated getters)
    function accessControlModule() external view returns (address);
    function tokenManagerModule() external view returns (address);
    function uniSwapV3Module() external view returns (address);
    function uniSwapV4Module() external view returns (address);
    function aaveModule() external view returns (address);
    function treasuryModule() external view returns (address);
}
