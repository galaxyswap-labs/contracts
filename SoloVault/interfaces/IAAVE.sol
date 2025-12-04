// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * @title IAAVE
 * @dev Interface for AAVE V3 integration module
 */
interface IAAVE {
    // Events
    event DepositedToAAVE(address indexed asset, uint256 amount);
    event WithdrawnFromAAVE(address indexed asset, uint256 amount);
    event BorrowedFromAAVE(address indexed asset, uint256 amount);
    event RepaidToAAVE(address indexed asset, uint256 amount);

    // Structs
    struct AAVEPosition {
        address asset;
        uint256 supplied;
        uint256 borrowed;
        uint256 availableToWithdraw;
        uint256 availableToBorrow;
    }

    // Operator functions
    function depositToAAVE(address asset, uint256 amount) external;
    function withdrawFromAAVE(address asset, uint256 amount) external;
    function borrowFromAAVE(address asset, uint256 amount) external;
    function repayToAAVE(address asset, uint256 amount) external;

    // View functions
    function getAAVEPositions() external view returns (AAVEPosition[] memory);
    function getSuppliedAmount(address asset) external view returns (uint256);
    function getBorrowedAmount(address asset) external view returns (uint256);
    function getAvailableToWithdraw(address asset) external view returns (uint256);
    function getAvailableToBorrow(address asset) external view returns (uint256);
    
    // Additional view functions
    function getUserAccountData() external view returns (
        uint256 totalCollateralBase,
        uint256 totalDebtBase,
        uint256 availableBorrowsBase,
        uint256 currentLiquidationThreshold,
        uint256 ltv,
        uint256 healthFactor
    );
    
    function getReserveData(address asset) external view returns (
        uint256 liquidityRate,
        uint256 variableBorrowRate,
        uint256 stableBorrowRate
    );
    
    // Batch view functions (gas optimized)
    function getSuppliedAndBorrowedAmounts(address asset) external view returns (uint256 supplied, uint256 borrowed);
    function getPositionData(address asset) external view returns (
        uint256 supplied,
        uint256 borrowed,
        uint256 availableToWithdraw,
        uint256 availableToBorrow,
        uint256 healthFactor
    );
    
    // Asset management
    function getSupportedAssets() external view returns (address[] memory);
    function isAssetSupported(address asset) external view returns (bool);
    
    // Price Oracle Integration
    function getAssetPrice(address asset) external view returns (uint256 price);
    function getAssetPrices(address[] calldata assets) external view returns (uint256[] memory prices);
    function convertBaseCurrencyToAsset(uint256 baseCurrencyAmount, address asset) external view returns (uint256 assetAmount);
    function convertAssetToBaseCurrency(uint256 assetAmount, address asset) external view returns (uint256 baseCurrencyAmount);
    function getPositionValueUSD(address asset) external view returns (uint256 collateralValueUSD, uint256 debtValueUSD);
    function getPriceOracle() external view returns (address oracle);
    
    // Advanced functions
    function getMaxSafeBorrowAmount(address asset) external view returns (uint256 maxBorrowAmount);
    function simulateBorrow(address asset, uint256 amount) external view returns (uint256 newHealthFactor, bool isHealthy);
    function getPortfolioUSDBreakdown() external view returns (
        address[] memory assets,
        uint256[] memory collateralValues, 
        uint256[] memory debtValues,
        int256[] memory netValues
    );
}