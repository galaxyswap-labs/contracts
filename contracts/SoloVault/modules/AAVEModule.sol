// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../interfaces/IAAVE.sol";
import "../interfaces/IAccessControl.sol";
import "../interfaces/ITreasury.sol";
import "../interfaces/ITokenManager.sol";

interface ISoloVault {
    function accessControlModule() external view returns (address);
    function treasuryModule() external view returns (address);
    function tokenManagerModule() external view returns (address);
    function admin() external view returns (address);
}

// AAVE V3 interfaces
interface IPool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf) external;
    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf) external returns (uint256);
    function getUserAccountData(address user) external view returns (
        uint256 totalCollateralBase,
        uint256 totalDebtBase,
        uint256 availableBorrowsBase,
        uint256 currentLiquidationThreshold,
        uint256 ltv,
        uint256 healthFactor
    );
}

interface IPoolAddressesProvider {
    function getPriceOracle() external view returns (address);
}

interface IPriceOracle {
    function getAssetPrice(address asset) external view returns (uint256);
    function getAssetsPrices(address[] calldata assets) external view returns (uint256[] memory);
    function getSourceOfAsset(address asset) external view returns (address);
    function getFallbackOracle() external view returns (address);
}

interface IPriceOracleGetter {
    function getAssetPrice(address asset) external view returns (uint256);
}

interface IPoolDataProvider {
    function getUserReserveData(address asset, address user) external view returns (
        uint256 currentATokenBalance,
        uint256 currentStableDebt,
        uint256 currentVariableDebt,
        uint256 principalStableDebt,
        uint256 scaledVariableDebt,
        uint256 stableBorrowRate,
        uint256 liquidityRate,
        uint40 stableRateLastUpdated,
        bool usageAsCollateralEnabled
    );
    
    function getReserveData(address asset) external view returns (
        uint256 unbacked,
        uint256 accruedToTreasuryScaled,
        uint256 totalAToken,
        uint256 totalStableDebt,
        uint256 totalVariableDebt,
        uint256 liquidityRate,
        uint256 variableBorrowRate,
        uint256 stableBorrowRate,
        uint256 averageStableBorrowRate,
        uint256 liquidityIndex,
        uint256 variableBorrowIndex,
        uint40 lastUpdateTimestamp
    );
}

/**
 * @title AAVEModule
 * @dev Module for AAVE V3 integration in the FinSys system
 * @notice This contract handles AAVE V3 operations for supported tokens managed by TokenManagerModule
 */
contract AAVEModule is IAAVE, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // AAVE V3 contract addresses
    address public immutable aavePool;
    address public immutable aaveDataProvider;
    address public immutable aaveAddressesProvider;

    // Manager contract address
    address public manager;

    // Price Oracle cache for gas optimization
    address private cachedPriceOracle;
    uint256 private lastOracleUpdate;

    // Interest rate mode (1 = stable, 2 = variable)  
    uint8 public constant VARIABLE_INTEREST_RATE = 2;

    // Configurable parameters - packed in single slot
    // Using uint128 for health factor (sufficient for 18 decimals with reasonable values)
    uint128 public minHealthFactor = 1.1e18;     // 1.1 minimum health factor
    uint128 public warningHealthFactor = 1.3e18; // 1.3 warning threshold
    
    // Emergency protection parameters
    uint256 public maxBorrowPercentage = 7500;   // 75% max borrow against collateral
    uint256 public emergencyRepayPercentage = 2000; // 20% emergency repay amount
    uint256 public criticalHealthFactor = 1.05e18; // 1.05 critical threshold

    // Configuration events
    event MinHealthFactorUpdated(uint256 oldFactor, uint256 newFactor);
    event HealthFactorWarning(uint256 currentFactor, uint256 warningThreshold);
    event EmergencyRepayExecuted(address asset, uint256 amount, uint256 newHealthFactor);
    event SecurityParameterUpdated(string parameter, uint256 oldValue, uint256 newValue);

    // Custom errors (gas optimized)
    error OnlyManager(address caller);
    error OnlyAdmin(address caller);
    error InvalidAddress(address addr);
    error UnsupportedAsset(address asset);
    error InsufficientBalance(uint256 requested, uint256 available);
    error AAVEOperationFailed(string operation);
    error InvalidAmount(uint256 amount);
    error TreasuryNotSet();

    /**
     * @dev Constructor
     * @param _aavePool AAVE V3 Pool address
     * @param _aaveDataProvider AAVE V3 Data Provider address
     * @param _aaveAddressesProvider AAVE V3 Addresses Provider address
     * @param _manager Address of the SoloVault contract
     */
    constructor(
        address _aavePool,
        address _aaveDataProvider,
        address _aaveAddressesProvider,
        address _manager
    ) {
        if (_aavePool == address(0) || 
            _aaveDataProvider == address(0) || 
            _aaveAddressesProvider == address(0) ||
            _manager == address(0)) {
            revert InvalidAddress(address(0));
        }

        aavePool = _aavePool;
        aaveDataProvider = _aaveDataProvider;
        aaveAddressesProvider = _aaveAddressesProvider;
        manager = _manager;
        
        // Initialize price oracle cache
        _updatePriceOracleCache();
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

    modifier onlySupportedToken(address token) {
        if (!_isTokenSupported(token)) {
            revert UnsupportedAsset(token);
        }
        _;
    }

    // Internal optimized functions

    /**
     * @dev Get treasury address (gas optimized)
     * @return treasuryAddr Address of treasury module
     */
    function _getTreasuryAddress() internal view returns (address treasuryAddr) {
        treasuryAddr = ISoloVault(manager).treasuryModule();
        
        if (treasuryAddr == address(0)) {
            revert TreasuryNotSet();
        }
    }

    /**
     * @dev Check if token is supported via TokenManagerModule
     * @param token Token address to check
     * @return isSupported True if token is supported
     */
    function _isTokenSupported(address token) internal view returns (bool isSupported) {
        address tokenManagerAddr = ISoloVault(manager).tokenManagerModule();
        if (tokenManagerAddr != address(0)) {
            isSupported = ITokenManager(tokenManagerAddr).isTokenSupported(token);
        }
    }

    /**
     * @dev Update price oracle cache (gas optimized)
     */
    function _updatePriceOracleCache() internal {
        try IPoolAddressesProvider(aaveAddressesProvider).getPriceOracle() returns (address oracle) {
            if (oracle != address(0)) {
                cachedPriceOracle = oracle;
                lastOracleUpdate = block.timestamp;
            }
        } catch {
            // Keep existing cache if update fails
        }
    }

    /**
     * @dev Get current price oracle address with caching
     * @return oracle Price oracle address
     */
    function _getPriceOracle() internal view returns (address oracle) {
        // Use cached oracle if recent (within 1 hour)
        unchecked {
            if (cachedPriceOracle != address(0) && 
                (block.timestamp - lastOracleUpdate) < 3600) {
                return cachedPriceOracle;
            }
        }
        
        // Fallback to direct call
        try IPoolAddressesProvider(aaveAddressesProvider).getPriceOracle() returns (address freshOracle) {
            return freshOracle;
        } catch {
            return cachedPriceOracle; // Return cached if call fails
        }
    }

    /**
     * @dev Get asset price in base currency (gas optimized)
     * @param asset Asset address
     * @return price Price in base currency (18 decimals)
     */
    function _getAssetPrice(address asset) internal view returns (uint256 price) {
        address oracle = _getPriceOracle();
        if (oracle == address(0)) return 0;
        
        try IPriceOracle(oracle).getAssetPrice(asset) returns (uint256 assetPrice) {
            return assetPrice;
        } catch {
            return 0;
        }
    }

    /**
     * @dev Convert base currency amount to asset amount
     * @param baseCurrencyAmount Amount in base currency
     * @param asset Asset address
     * @return assetAmount Amount in asset currency
     */
    function _convertBaseCurrencyToAsset(
        uint256 baseCurrencyAmount, 
        address asset
    ) internal view returns (uint256 assetAmount) {
        if (baseCurrencyAmount == 0) return 0;
        
        uint256 assetPrice = _getAssetPrice(asset);
        if (assetPrice == 0) return 0;
        
        unchecked {
            // Base currency is usually USD with 8 decimals in AAVE
            // Asset price is in USD with 8 decimals
            // Convert to asset amount: baseCurrencyAmount * 1e18 / assetPrice
            assetAmount = (baseCurrencyAmount * 1e18) / assetPrice;
        }
    }

    /**
     * @dev Convert asset amount to base currency amount
     * @param assetAmount Amount in asset currency
     * @param asset Asset address
     * @return baseCurrencyAmount Amount in base currency
     */
    function _convertAssetToBaseCurrency(
        uint256 assetAmount, 
        address asset
    ) internal view returns (uint256 baseCurrencyAmount) {
        if (assetAmount == 0) return 0;
        
        uint256 assetPrice = _getAssetPrice(asset);
        if (assetPrice == 0) return 0;
        
        unchecked {
            // Convert to base currency: assetAmount * assetPrice / 1e18
            baseCurrencyAmount = (assetAmount * assetPrice) / 1e18;
        }
    }

    /**
     * @dev Optimized balance check using assembly
     * @param token Token address
     * @param account Account address
     * @return tokenBalance Token balance
     */
    function _getBalance(address token, address account) internal view returns (uint256 tokenBalance) {
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, 0x70a0823100000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 0x04), account)
            
            let success := staticcall(gas(), token, ptr, 0x24, ptr, 0x20)
            if success {
                tokenBalance := mload(ptr)
            }
        }
    }

    // Admin functions

    /**
     * @dev Set manager address
     * @param _manager Address of the new manager contract
     */
    function setManager(address _manager) external onlyAdmin {
        if (_manager == address(0)) revert OnlyManager(_manager);
        manager = _manager;
    }

    /**
     * @dev Set minimum health factor threshold (gas optimized)
     * @param _minHealthFactor New minimum health factor (with 18 decimals)
     */
    function setMinHealthFactor(uint128 _minHealthFactor) external onlyAdmin {
        // Use unchecked for bounds checking (safe with known constants)
        unchecked {
            if (_minHealthFactor < 1.05e18 || _minHealthFactor > 2.0e18) {
                revert("Health factor must be between 1.05 and 2.0");
            }
        }
        
        uint128 oldFactor = minHealthFactor;
        minHealthFactor = _minHealthFactor;
        emit MinHealthFactorUpdated(oldFactor, _minHealthFactor);
    }

    /**
     * @dev Refresh price oracle cache (admin function)
     */
    function refreshPriceOracle() external onlyAdmin {
        _updatePriceOracleCache();
        emit SecurityParameterUpdated("price_oracle_refreshed", lastOracleUpdate, block.timestamp);
    }

    // AAVE Operations

    /**
     * @dev Deposit asset to AAVE on behalf of Treasury (gas optimized)
     * @param asset Address of the asset
     * @param amount Amount to deposit
     */
    function depositToAAVE(
        address asset, 
        uint256 amount
    ) external override onlyManager onlySupportedToken(asset) validAmount(amount) nonReentrant {
        // Cache treasury address (gas optimization)
        address treasuryAddr = _getTreasuryAddress();

        // Transfer token from treasury to this contract temporarily
        IERC20(asset).safeTransferFrom(treasuryAddr, address(this), amount);

        // Approve AAVE pool to spend tokens
        IERC20(asset).safeApprove(aavePool, amount);

        try IPool(aavePool).supply(asset, amount, treasuryAddr, 0) {
            // Supply successful - collateral is now owned by Treasury
            emit DepositedToAAVE(asset, amount);
        } catch {
            // Rollback: return tokens to treasury if deposit failed
            uint256 remainingBalance = _getBalance(asset, address(this));
            if (remainingBalance >= amount) {
                IERC20(asset).safeTransfer(treasuryAddr, remainingBalance);
            }
            revert AAVEOperationFailed("deposit");
        }
        
        // Cleanup approval
        IERC20(asset).safeApprove(aavePool, 0);
    }

    /**
     * @dev Withdraw Treasury's collateral from AAVE (gas optimized)
     * @param asset Address of the asset
     * @param amount Amount to withdraw (use type(uint256).max for all)
     */
    function withdrawFromAAVE(
        address asset, 
        uint256 amount
    ) external override onlyManager onlySupportedToken(asset) nonReentrant {
        // Cache treasury address
        address treasuryAddr = _getTreasuryAddress();

        // Only check available amount if not max withdrawal (gas optimization)
        if (amount != type(uint256).max) {
            uint256 availableToWithdraw = getAvailableToWithdraw(asset);
            if (amount > availableToWithdraw) {
                revert InsufficientBalance(amount, availableToWithdraw);
            }
        }

        try IPool(aavePool).withdraw(asset, amount, treasuryAddr) returns (uint256 withdrawnAmount) {
            // Withdraw successful - Treasury's collateral reduced, funds go to Treasury
            emit WithdrawnFromAAVE(asset, withdrawnAmount);
        } catch {
            revert AAVEOperationFailed("withdraw");
        }
    }

    /**
     * @dev Borrow asset from AAVE on behalf of Treasury (gas optimized)
     * @param asset Address of the asset
     * @param amount Amount to borrow
     */
    function borrowFromAAVE(
        address asset, 
        uint256 amount
    ) external override onlyManager onlySupportedToken(asset) validAmount(amount) nonReentrant {
        // Cache treasury address
        address treasuryAddr = _getTreasuryAddress();

        uint256 availableToBorrow = getAvailableToBorrow(asset);
        
        if (amount > availableToBorrow) {
            revert InsufficientBalance(amount, availableToBorrow);
        }

        // Security check: validate health factor after borrow
        _validateHealthFactorAfterBorrow(asset, amount);

        try IPool(aavePool).borrow(asset, amount, VARIABLE_INTEREST_RATE, 0, treasuryAddr) {
            // Borrow successful - debt is now owned by Treasury, funds go to Treasury
            emit BorrowedFromAAVE(asset, amount);
            
            // Post-borrow health check
            _checkHealthFactorAfterOperation();
        } catch {
            revert AAVEOperationFailed("borrow");
        }
    }

    /**
     * @dev Repay Treasury's debt to AAVE (gas optimized)
     * @param asset Address of the asset
     * @param amount Amount to repay (use type(uint256).max for all)
     */
    function repayToAAVE(
        address asset, 
        uint256 amount
    ) external override onlyManager onlySupportedToken(asset) nonReentrant {
        // Cache treasury address
        address treasuryAddr = _getTreasuryAddress();

        // Get current debt of Treasury (use unchecked for gas optimization)
        uint256 currentDebt = getBorrowedAmount(asset);
        
        uint256 repayAmount;
        unchecked {
            // Safe: max value check prevents overflow
            repayAmount = (amount == type(uint256).max) ? currentDebt : amount;
        }

        if (repayAmount > 0 && currentDebt > 0) {
            // Transfer tokens from treasury to this contract
            IERC20(asset).safeTransferFrom(treasuryAddr, address(this), repayAmount);

            // Approve AAVE pool to spend tokens
            IERC20(asset).safeApprove(aavePool, repayAmount);

            try IPool(aavePool).repay(asset, repayAmount, VARIABLE_INTEREST_RATE, treasuryAddr) 
                returns (uint256 actualRepaid) {
                // Repay successful - Treasury's debt is reduced
                emit RepaidToAAVE(asset, actualRepaid);
                
                // Return any unused tokens back to treasury (gas optimized balance check)
                uint256 remainingBalance = _getBalance(asset, address(this));
                if (remainingBalance > 0) {
                    IERC20(asset).safeTransfer(treasuryAddr, remainingBalance);
                }
            } catch {
                // Rollback: return tokens to treasury if repay failed
                uint256 remainingBalance = _getBalance(asset, address(this));
                if (remainingBalance > 0) {
                    IERC20(asset).safeTransfer(treasuryAddr, remainingBalance);
                }
                revert AAVEOperationFailed("repay");
            }
            
            // Cleanup approval
            IERC20(asset).safeApprove(aavePool, 0);
        }
    }

    // View functions

    /**
     * @dev Get all AAVE positions
     * @return Array of AAVE positions for all supported assets
     */
    function getAAVEPositions() external view override returns (AAVEPosition[] memory) {
        // Get supported tokens from TokenManagerModule
        address tokenManagerAddr = ISoloVault(manager).tokenManagerModule();
        if (tokenManagerAddr == address(0)) {
            return new AAVEPosition[](0);
        }
        
        address[] memory supportedTokens = ITokenManager(tokenManagerAddr).getSupportedTokens();
        AAVEPosition[] memory positions = new AAVEPosition[](supportedTokens.length);
        
        for (uint256 i = 0; i < supportedTokens.length; i++) {
            address asset = supportedTokens[i];
            positions[i] = AAVEPosition({
                asset: asset,
                supplied: getSuppliedAmount(asset),
                borrowed: getBorrowedAmount(asset),
                availableToWithdraw: getAvailableToWithdraw(asset),
                availableToBorrow: getAvailableToBorrow(asset)
            });
        }
        
        return positions;
    }

    /**
     * @dev Get supplied amount for an asset (Treasury's position) - gas optimized
     * @param asset Address of the asset
     * @return Amount supplied to AAVE by Treasury
     */
    function getSuppliedAmount(address asset) public view override onlySupportedToken(asset) returns (uint256) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) return 0;
        
        (uint256 currentATokenBalance, , , , , , , , ) = 
            IPoolDataProvider(aaveDataProvider).getUserReserveData(asset, treasuryAddr);
        return currentATokenBalance;
    }

    /**
     * @dev Get borrowed amount for an asset (Treasury's debt) - gas optimized
     * @param asset Address of the asset
     * @return Amount borrowed from AAVE by Treasury
     */
    function getBorrowedAmount(address asset) public view override onlySupportedToken(asset) returns (uint256) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) return 0;
        
        (, , uint256 currentVariableDebt, , , , , , ) = 
            IPoolDataProvider(aaveDataProvider).getUserReserveData(asset, treasuryAddr);
        return currentVariableDebt;
    }

    /**
     * @dev Get both supplied and borrowed amounts in single call (gas optimized)
     * @param asset Address of the asset
     * @return supplied Amount supplied to AAVE by Treasury
     * @return borrowed Amount borrowed from AAVE by Treasury
     */
    function getSuppliedAndBorrowedAmounts(address asset) external view override onlySupportedToken(asset) returns (uint256 supplied, uint256 borrowed) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) return (0, 0);
        
        (supplied, , borrowed, , , , , , ) = 
            IPoolDataProvider(aaveDataProvider).getUserReserveData(asset, treasuryAddr);
    }

    /**
     * @dev Batch function to get all position data in single call (gas optimized)
     * @param asset Address of the asset
     * @return supplied Amount supplied to AAVE by Treasury
     * @return borrowed Amount borrowed from AAVE by Treasury
     * @return availableToWithdraw Amount available to withdraw
     * @return availableToBorrow Amount available to borrow
     * @return healthFactor Current health factor
     */
    function getPositionData(address asset) external view override onlySupportedToken(asset) returns (
        uint256 supplied,
        uint256 borrowed, 
        uint256 availableToWithdraw,
        uint256 availableToBorrow,
        uint256 healthFactor
    ) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) return (0, 0, 0, 0, 0);
        
        // Get position data in single call
        (supplied, , borrowed, , , , , , ) = 
            IPoolDataProvider(aaveDataProvider).getUserReserveData(asset, treasuryAddr);
            
        // Get account data
        (, , availableToBorrow, , , healthFactor) = 
            IPool(aavePool).getUserAccountData(treasuryAddr);
            
        // Calculate available to withdraw (optimized logic)
        unchecked {
            if (borrowed == 0) {
                availableToWithdraw = supplied;
            } else if (healthFactor <= minHealthFactor) {
                availableToWithdraw = 0;
            } else {
                availableToWithdraw = supplied; // Conservative approach
            }
        }
    }

    /**
     * @dev Get available amount to withdraw for an asset (Treasury's position) - gas optimized
     * @param asset Address of the asset
     * @return Amount available to withdraw for Treasury
     */
    function getAvailableToWithdraw(address asset) public view override onlySupportedToken(asset) returns (uint256) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) return 0;
        
        uint256 supplied = getSuppliedAmount(asset);
        
        // Get Treasury's account data to check if withdrawal would affect health factor
        (, uint256 totalDebtBase, , , , uint256 healthFactor) = 
            IPool(aavePool).getUserAccountData(treasuryAddr);
        
        // Use unchecked for gas optimization (safe comparisons)
        unchecked {
            // If Treasury has no debt, can withdraw all
            if (totalDebtBase == 0) {
                return supplied;
            }
            
            // If health factor is low, limit withdrawal to maintain minimum health factor
            if (healthFactor <= minHealthFactor) {
                return 0;
            }
        }
        
        // Conservative approach: return supplied amount (AAVE will handle collateral checks)
        return supplied;
    }

    /**
     * @dev Get available amount to borrow for an asset (Treasury's capacity)
     * @param asset Address of the asset
     * @return Amount available to borrow for Treasury (in asset currency)
     */
    function getAvailableToBorrow(address asset) public view override onlySupportedToken(asset) returns (uint256) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) return 0;
        
        (, , uint256 availableBorrowsBase, , , ) = 
            IPool(aavePool).getUserAccountData(treasuryAddr);
        
        // Convert base currency to asset currency using price oracle
        return _convertBaseCurrencyToAsset(availableBorrowsBase, asset);
    }

    /**
     * @dev Get Treasury's account data from AAVE
     * @return totalCollateralBase Total collateral in base currency
     * @return totalDebtBase Total debt in base currency
     * @return availableBorrowsBase Available borrows in base currency
     * @return currentLiquidationThreshold Current liquidation threshold
     * @return ltv Loan to value ratio
     * @return healthFactor Health factor
     */
    function getUserAccountData() external view override returns (
        uint256 totalCollateralBase,
        uint256 totalDebtBase,
        uint256 availableBorrowsBase,
        uint256 currentLiquidationThreshold,
        uint256 ltv,
        uint256 healthFactor
    ) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) {
            return (0, 0, 0, 0, 0, 0);
        }
        return IPool(aavePool).getUserAccountData(treasuryAddr);
    }

    /**
     * @dev Get reserve data for an asset
     * @param asset Address of the asset
     * @return liquidityRate Current liquidity rate
     * @return variableBorrowRate Current variable borrow rate
     * @return stableBorrowRate Current stable borrow rate
     */
    function getReserveData(address asset) external view override onlySupportedToken(asset) returns (
        uint256 liquidityRate,
        uint256 variableBorrowRate,
        uint256 stableBorrowRate
    ) {
        (, , , , , liquidityRate, variableBorrowRate, stableBorrowRate, , , , ) = 
            IPoolDataProvider(aaveDataProvider).getReserveData(asset);
    }

    /**
     * @dev Get supported assets
     * @return Array of supported asset addresses
     */
    function getSupportedAssets() external view override returns (address[] memory) {
        address tokenManagerAddr = ISoloVault(manager).tokenManagerModule();
        if (tokenManagerAddr == address(0)) {
            return new address[](0);
        }
        return ITokenManager(tokenManagerAddr).getSupportedTokens();
    }

    /**
     * @dev Check if asset is supported
     * @param asset Address of the asset
     * @return True if asset is supported
     */
    function isAssetSupported(address asset) external view override returns (bool) {
        return _isTokenSupported(asset);
    }

    // Price Oracle Functions

    /**
     * @dev Get asset price from AAVE Price Oracle
     * @param asset Address of the asset
     * @return price Asset price in base currency (8 decimals for USD)
     */
    function getAssetPrice(address asset) external view onlySupportedToken(asset) returns (uint256 price) {
        return _getAssetPrice(asset);
    }

    /**
     * @dev Get multiple asset prices in one call (gas optimized)
     * @param assets Array of asset addresses
     * @return prices Array of prices in base currency
     */
    function getAssetPrices(address[] calldata assets) external view returns (uint256[] memory prices) {
        address oracle = _getPriceOracle();
        if (oracle == address(0)) {
            return new uint256[](assets.length);
        }
        
        try IPriceOracle(oracle).getAssetsPrices(assets) returns (uint256[] memory oraclePrices) {
            return oraclePrices;
        } catch {
            // Fallback to individual calls
            prices = new uint256[](assets.length);
            for (uint256 i = 0; i < assets.length; i++) {
                prices[i] = _getAssetPrice(assets[i]);
            }
        }
    }

    /**
     * @dev Convert base currency amount to asset amount (public function)
     * @param baseCurrencyAmount Amount in base currency
     * @param asset Asset address
     * @return assetAmount Amount in asset currency
     */
    function convertBaseCurrencyToAsset(
        uint256 baseCurrencyAmount, 
        address asset
    ) external view onlySupportedToken(asset) returns (uint256 assetAmount) {
        return _convertBaseCurrencyToAsset(baseCurrencyAmount, asset);
    }

    /**
     * @dev Convert asset amount to base currency amount (public function)
     * @param assetAmount Amount in asset currency
     * @param asset Asset address
     * @return baseCurrencyAmount Amount in base currency
     */
    function convertAssetToBaseCurrency(
        uint256 assetAmount, 
        address asset
    ) external view onlySupportedToken(asset) returns (uint256 baseCurrencyAmount) {
        return _convertAssetToBaseCurrency(assetAmount, asset);
    }

    /**
     * @dev Get USD value of Treasury's position for an asset
     * @param asset Asset address
     * @return collateralValueUSD USD value of supplied collateral
     * @return debtValueUSD USD value of borrowed debt
     */
    function getPositionValueUSD(address asset) external view override onlySupportedToken(asset) returns (
        uint256 collateralValueUSD,
        uint256 debtValueUSD
    ) {
        uint256 supplied = getSuppliedAmount(asset);
        uint256 borrowed = getBorrowedAmount(asset);
        
        if (supplied > 0) {
            collateralValueUSD = _convertAssetToBaseCurrency(supplied, asset);
        }
        
        if (borrowed > 0) {
            debtValueUSD = _convertAssetToBaseCurrency(borrowed, asset);
        }
    }

    /**
     * @dev Get current price oracle address
     * @return oracle Address of the price oracle
     */
    function getPriceOracle() external view returns (address oracle) {
        return _getPriceOracle();
    }

    /**
     * @dev Get price oracle cache info
     * @return cachedOracle Cached oracle address
     * @return lastUpdate Last update timestamp
     */
    function getPriceOracleCache() external view returns (address cachedOracle, uint256 lastUpdate) {
        return (cachedPriceOracle, lastOracleUpdate);
    }

    // Emergency functions

    /**
     * @dev Emergency withdraw Treasury's positions (admin only) - funds sent back to Treasury
     * @param asset Address of the asset
     */
    function emergencyWithdraw(address asset) external onlyAdmin onlySupportedToken(asset) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) {
            revert("Treasury not set");
        }
        
        uint256 supplied = getSuppliedAmount(asset);
        
        if (supplied > 0) {
            try IPool(aavePool).withdraw(asset, type(uint256).max, treasuryAddr) {
                // Withdrawal successful - Treasury's collateral withdrawn back to Treasury
            } catch {
                // If withdrawal fails, try to transfer any tokens held by this contract
                uint256 balance = IERC20(asset).balanceOf(address(this));
                if (balance > 0) {
                    IERC20(asset).safeTransfer(treasuryAddr, balance);
                }
            }
        }
    }

    /**
     * @dev Emergency repay Treasury's debt using funds from Treasury (admin only)
     * @param asset Address of the asset
     */
    function emergencyRepayAll(address asset) external onlyAdmin onlySupportedToken(asset) {
        address treasuryAddr = ISoloVault(manager).treasuryModule();
        if (treasuryAddr == address(0)) {
            revert("Treasury not set");
        }
        
        uint256 debt = getBorrowedAmount(asset);
        
        if (debt > 0) {
            // Check if treasury has enough balance
            uint256 treasuryBalance = IERC20(asset).balanceOf(treasuryAddr);
            if (treasuryBalance >= debt) {
                // Transfer from treasury to this contract
                IERC20(asset).safeTransferFrom(treasuryAddr, address(this), debt);
                
                // Approve and repay Treasury's debt
                IERC20(asset).safeApprove(aavePool, debt);
                try IPool(aavePool).repay(asset, type(uint256).max, VARIABLE_INTEREST_RATE, treasuryAddr) {
                    // Repayment successful - Treasury's debt reduced
                } catch {
                    // Return funds to treasury if repay fails
                    uint256 remainingBalance = IERC20(asset).balanceOf(address(this));
                    if (remainingBalance > 0) {
                        IERC20(asset).safeTransfer(treasuryAddr, remainingBalance);
                    }
                }
                
                // Cleanup approval
                IERC20(asset).safeApprove(aavePool, 0);
                
                // Return any remaining funds to treasury
                uint256 finalBalance = IERC20(asset).balanceOf(address(this));
                if (finalBalance > 0) {
                    IERC20(asset).safeTransfer(treasuryAddr, finalBalance);
                }
            }
        }
    }

    /**
     * @dev Validate health factor after a potential borrow operation
     * @param asset Asset to borrow
     * @param amount Amount to borrow
     */
    function _validateHealthFactorAfterBorrow(address asset, uint256 amount) internal view {
        // Get current account data
        (uint256 totalCollateralBase, uint256 totalDebtBase, , , uint256 ltv, ) = this.getUserAccountData();
        
        // Convert borrow amount to base currency for accurate calculation
        uint256 borrowAmountInBase = _convertAssetToBaseCurrency(amount, asset);
        uint256 estimatedNewDebt = totalDebtBase + borrowAmountInBase;
        
        if (totalCollateralBase == 0) {
            revert("No collateral available");
        }
        
        // Check if borrow would exceed max borrow percentage
        uint256 maxBorrowAmount = (totalCollateralBase * maxBorrowPercentage) / 10000;
        if (estimatedNewDebt > maxBorrowAmount) {
            revert("Borrow would exceed maximum allowed percentage");
        }
        
        // More accurate health factor estimation using price oracle
        if (ltv > 0 && estimatedNewDebt > 0) {
            // Health Factor = (Total Collateral * Liquidation Threshold) / Total Debt
            // Use conservative ltv as liquidation threshold approximation
            uint256 estimatedHealthFactor = (totalCollateralBase * ltv) / (estimatedNewDebt * 100);
            if (estimatedHealthFactor < minHealthFactor) {
                revert("Borrow would result in unhealthy position");
            }
        }
    }

    /**
     * @dev Check health factor after any operation and emit warnings if needed
     */
    function _checkHealthFactorAfterOperation() internal {
        (, , , , , uint256 healthFactor) = this.getUserAccountData();
        
        if (healthFactor < criticalHealthFactor) {
            emit HealthFactorWarning(healthFactor, criticalHealthFactor);
        } else if (healthFactor < warningHealthFactor) {
            emit HealthFactorWarning(healthFactor, warningHealthFactor);
        }
    }

    /**
     * @dev Emergency repay to improve health factor (Admin only)
     * @param asset Asset to repay
     * @param amount Amount to repay (0 for auto-calculate)
     */
    function emergencyRepay(address asset, uint256 amount) external onlyAdmin nonReentrant {
        (, , , , , uint256 currentHealthFactor) = this.getUserAccountData();
        
        // Only allow if health factor is critical
        if (currentHealthFactor >= warningHealthFactor) {
            revert("Health factor not in critical range");
        }
        
        // Calculate emergency repay amount if not specified
        if (amount == 0) {
            uint256 currentDebt = getBorrowedAmount(asset);
            amount = (currentDebt * emergencyRepayPercentage) / 10000;
        }
        
        // Execute emergency repayment
        this.repayToAAVE(asset, amount);
        
        // Check new health factor
        (, , , , , uint256 newHealthFactor) = this.getUserAccountData();
        emit EmergencyRepayExecuted(asset, amount, newHealthFactor);
    }

    /**
     * @dev Get health status report
     * @return status 0=critical, 1=warning, 2=healthy
     * @return healthFactor Current health factor
     * @return riskLevel Risk level percentage (0-100)
     */
    function getHealthStatus() external view returns (
        uint8 status,
        uint256 healthFactor,
        uint8 riskLevel
    ) {
        (, , , , , healthFactor) = this.getUserAccountData();
        
        if (healthFactor <= criticalHealthFactor) {
            status = 0; // Critical
            riskLevel = 95;
        } else if (healthFactor <= warningHealthFactor) {
            status = 1; // Warning
            riskLevel = 70;
        } else {
            status = 2; // Healthy
            riskLevel = 20;
        }
    }

    // Advanced Price Oracle Functions

    /**
     * @dev Get maximum safe borrow amount in asset currency
     * @param asset Asset to borrow
     * @return maxBorrowAmount Maximum safe amount to borrow
     */
    function getMaxSafeBorrowAmount(address asset) external view onlySupportedToken(asset) returns (uint256 maxBorrowAmount) {
        (uint256 totalCollateralBase, uint256 totalDebtBase, , , uint256 ltv, uint256 healthFactor) = this.getUserAccountData();
        
        if (totalCollateralBase == 0 || healthFactor <= minHealthFactor) {
            return 0;
        }
        
        // Calculate max borrow to maintain minimum health factor
        // Health Factor = (Collateral * LTV) / Total Debt
        // Target Health Factor = minHealthFactor
        // Max Total Debt = (Collateral * LTV) / minHealthFactor
        
        unchecked {
            uint256 maxTotalDebtBase = (totalCollateralBase * ltv) / (minHealthFactor * 100);
            
            if (maxTotalDebtBase <= totalDebtBase) {
                return 0; // Already at or above max debt
            }
            
            uint256 additionalDebtBase = maxTotalDebtBase - totalDebtBase;
            
            // Apply safety margin (use only maxBorrowPercentage of calculated amount)
            uint256 safeAdditionalDebtBase = (additionalDebtBase * maxBorrowPercentage) / 10000;
            
            // Convert to asset currency
            maxBorrowAmount = _convertBaseCurrencyToAsset(safeAdditionalDebtBase, asset);
        }
    }

    /**
     * @dev Simulate borrow operation and return expected health factor
     * @param asset Asset to borrow
     * @param amount Amount to borrow
     * @return newHealthFactor Expected health factor after borrow
     * @return isHealthy Whether the position would remain healthy
     */
    function simulateBorrow(address asset, uint256 amount) external view onlySupportedToken(asset) returns (
        uint256 newHealthFactor,
        bool isHealthy
    ) {
        (uint256 totalCollateralBase, uint256 totalDebtBase, , , uint256 ltv, ) = this.getUserAccountData();
        
        if (totalCollateralBase == 0) {
            return (0, false);
        }
        
        // Convert borrow amount to base currency
        uint256 borrowAmountInBase = _convertAssetToBaseCurrency(amount, asset);
        uint256 newTotalDebt = totalDebtBase + borrowAmountInBase;
        
        if (newTotalDebt == 0) {
            newHealthFactor = type(uint256).max;
            isHealthy = true;
        } else {
            // Calculate new health factor: (Collateral * LTV) / New Total Debt
            unchecked {
                newHealthFactor = (totalCollateralBase * ltv) / (newTotalDebt * 100);
            }
            isHealthy = newHealthFactor >= minHealthFactor;
        }
    }

    /**
     * @dev Get asset allocation in USD for portfolio analysis
     * @return assets Array of asset addresses
     * @return collateralValues Array of collateral values in USD
     * @return debtValues Array of debt values in USD
     * @return netValues Array of net values in USD (collateral - debt)
     */
    function getPortfolioUSDBreakdown() external view returns (
        address[] memory assets,
        uint256[] memory collateralValues,
        uint256[] memory debtValues,
        int256[] memory netValues
    ) {
        address tokenManagerAddr = ISoloVault(manager).tokenManagerModule();
        if (tokenManagerAddr == address(0)) {
            return (new address[](0), new uint256[](0), new uint256[](0), new int256[](0));
        }
        
        assets = ITokenManager(tokenManagerAddr).getSupportedTokens();
        uint256 length = assets.length;
        
        collateralValues = new uint256[](length);
        debtValues = new uint256[](length);
        netValues = new int256[](length);
        
        for (uint256 i = 0; i < length; i++) {
            address asset = assets[i];
            
            uint256 supplied = getSuppliedAmount(asset);
            uint256 borrowed = getBorrowedAmount(asset);
            
            if (supplied > 0) {
                collateralValues[i] = _convertAssetToBaseCurrency(supplied, asset);
            }
            
            if (borrowed > 0) {
                debtValues[i] = _convertAssetToBaseCurrency(borrowed, asset);
            }
            
            // Calculate net value (can be negative if debt > collateral for this asset)
            netValues[i] = int256(collateralValues[i]) - int256(debtValues[i]);
        }
    }

}

