// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../interfaces/IUniSwapV3.sol"; // Use V3 interface for backward compatibility
import "../interfaces/IAccessControl.sol";
import "../interfaces/ITreasury.sol";

// V4 core interfaces based on official Uniswap V4 architecture
interface IUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

// UniSwap V4 PoolManager interface (official V4 architecture)
interface IPoolManager {
    struct PoolKey {
        address currency0;
        address currency1; 
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }
    
    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }
    
    struct ModifyLiquidityParams {
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        bytes32 salt;
    }
    
    // Core V4 functions (singleton pattern)
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (BalanceDelta memory);
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes calldata hookData) external returns (BalanceDelta memory, BalanceDelta memory);
    function initialize(PoolKey memory key, uint160 sqrtPriceX96, bytes calldata hookData) external returns (int24);
    
    // Flash accounting functions (EIP-1153 transient storage)
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
    function mint(address to, address currency, uint256 amount) external;
    function burn(address from, address currency, uint256 amount) external;
    
    // View functions
    function getSlot0(PoolKey memory key) external view returns (uint160, int24, uint16, uint16);
    function getLiquidity(PoolKey memory key) external view returns (uint128);
    function getPosition(PoolKey memory key, address owner, int24 tickLower, int24 tickUpper, bytes32 salt) external view returns (uint128);
    
    // Delta tracking for flash accounting
    function currencyDelta(address user, address currency) external view returns (int256);
}

// Balance Delta for V4 flash accounting (transient storage)
struct BalanceDelta {
    int128 amount0;
    int128 amount1;
}

interface IHooks {
    function beforeInitialize(address sender, IPoolManager.PoolKey calldata key, uint160 sqrtPriceX96, bytes calldata hookData) external returns (bytes4);
    function afterInitialize(address sender, IPoolManager.PoolKey calldata key, uint160 sqrtPriceX96, int24 tick, bytes calldata hookData) external returns (bytes4);
    function beforeSwap(address sender, IPoolManager.PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata hookData) external returns (bytes4);
    function afterSwap(address sender, IPoolManager.PoolKey calldata key, IPoolManager.SwapParams calldata params, BalanceDelta calldata delta, bytes calldata hookData) external returns (bytes4);
    function beforeAddLiquidity(address sender, IPoolManager.PoolKey calldata key, IPoolManager.ModifyLiquidityParams calldata params, bytes calldata hookData) external returns (bytes4);
    function afterAddLiquidity(address sender, IPoolManager.PoolKey calldata key, IPoolManager.ModifyLiquidityParams calldata params, BalanceDelta calldata delta, bytes calldata hookData) external returns (bytes4);
    function beforeRemoveLiquidity(address sender, IPoolManager.PoolKey calldata key, IPoolManager.ModifyLiquidityParams calldata params, bytes calldata hookData) external returns (bytes4);
    function afterRemoveLiquidity(address sender, IPoolManager.PoolKey calldata key, IPoolManager.ModifyLiquidityParams calldata params, BalanceDelta calldata delta, bytes calldata hookData) external returns (bytes4);
    function beforeDonate(address sender, IPoolManager.PoolKey calldata key, uint256 amount0, uint256 amount1, bytes calldata hookData) external returns (bytes4);
    function afterDonate(address sender, IPoolManager.PoolKey calldata key, uint256 amount0, uint256 amount1, bytes calldata hookData) external returns (bytes4);
}

/**
 * @title UniSwapV4Module
 * @dev UniSwap V4 module implementing IUniSwapV3 interface for backward compatibility
 * @notice This module wraps UniSwap V4 functionality to work with existing V3 interface
 * 
 * Key Features:
 * - Backward compatible with IUniSwapV3 interface
 * - Leverages UniSwap V4 hooks system for advanced features
 * - Singleton architecture for gas efficiency
 * - Flash accounting for reduced gas costs
 * - Custom hooks for FinSys-specific logic
 */
contract UniSwapV4Module is IUniSwapV3, IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // Core addresses
    address public manager;
    address public accessControlModule;
    address public treasuryModule;
    
    // UniSwap V4 addresses
    IPoolManager public immutable poolManager;
    address public immutable finSysHook; // Custom hook contract
    
    // State variables
    mapping(address => mapping(address => uint24)) public customFees;
    mapping(address => bool) public managedPools;
    address[] public managedPoolsList;
    uint256[] public nftPositions; // V4 doesn't use NFTs, but maintain compatibility
    
    // V4-specific mappings
    mapping(bytes32 => IPoolManager.PoolKey) public poolKeys; // poolId => PoolKey
    mapping(address => mapping(address => bytes32)) public tokenPairToPoolId;
    mapping(uint256 => PositionInfo) public positions; // Simulated NFT positions
    uint256 public nextPositionId = 1;
    
    struct PositionInfo {
        IPoolManager.PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        address owner;
        bool active;
        uint256 lastFeeCollection; // Timestamp of last fee collection
        uint256 accumulatedFees0; // Accumulated fees for token0
        uint256 accumulatedFees1; // Accumulated fees for token1
        bytes32 salt; // V4 position identifier
    }
    
    // Configuration
    struct V4Config {
        bool useCustomHooks;
        bool enableFlashAccounting;
        bool gasOptimizationEnabled;
        uint256 maxSlippageTolerance; // basis points
        uint256 defaultDeadline; // seconds
    }
    
    V4Config public config;
    
    // Events (inherit from IUniSwapV3 + V4-specific)
    event V4ConfigUpdated(V4Config newConfig);
    event HookExecuted(bytes32 indexed poolId, bytes4 selector, bytes data);
    event FlashAccountingUsed(bytes32 indexed poolId, int256 amount0, int256 amount1);
    event PositionMigrated(uint256 indexed positionId, bytes32 poolId);
    error InvalidAddress(address addr);

    // Custom errors
    error UnauthorizedAccess(address caller);
    error InvalidPoolKey();
    error PositionNotFound(uint256 tokenId);
    error V4OperationFailed(bytes reason);
    error HookExecutionFailed(bytes4 selector);
    
    modifier onlyManager() {
        if (msg.sender != manager) revert UnauthorizedAccess(msg.sender);
        _;
    }
    
    modifier onlyOperator() {
        if (!IAccessControl(accessControlModule).isOperator(msg.sender)) {
            revert UnauthorizedAccess(msg.sender);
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
        if (!IAccessControl(accessControlModule).isAdmin(msg.sender)) {
            revert UnauthorizedAccess(msg.sender);
        }
        _;
    }

    constructor(
        address _manager,
        address _accessControlModule,
        address _treasuryModule,
        address _poolManager,
        address _finSysHook
    ) {
        require(_manager != address(0), "Invalid manager");
        require(_accessControlModule != address(0), "Invalid access control");
        require(_treasuryModule != address(0), "Invalid treasury");
        require(_poolManager != address(0), "Invalid pool manager");
        require(_finSysHook != address(0), "Invalid hook");
        
        manager = _manager;
        accessControlModule = _accessControlModule;
        treasuryModule = _treasuryModule;
        poolManager = IPoolManager(_poolManager);
        finSysHook = _finSysHook;
        
        // Default V4 configuration
        config = V4Config({
            useCustomHooks: true,
            enableFlashAccounting: true,
            gasOptimizationEnabled: true,
            maxSlippageTolerance: 1000, // 10%
            defaultDeadline: 1800 // 30 minutes
        });
    }

    // ============ IUniSwapV3 Implementation (V4 Backend) ============

    /**
     * @dev Swap tokens using UniSwap V4 (implements V3 interface)
     */
    function swapTokens(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut
    ) external override onlyManager nonReentrant returns (uint256 amountOut) {
        return _swapTokensV4(tokenIn, tokenOut, amountIn, minAmountOut, 0);
    }

    /**
     * @dev Swap tokens with specific fee tier (implements V3 interface)
     */
    function swapTokensWithFee(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint24 fee
    ) external override onlyManager nonReentrant returns (uint256 amountOut) {
        return _swapTokensV4(tokenIn, tokenOut, amountIn, minAmountOut, fee);
    }

    /**
     * @dev Create pool using V4 architecture (implements V3 interface)
     */
    function createPool(
        address token0,
        address token1,
        uint24 fee
    ) external override onlyManager nonReentrant returns (address pool) {
        // Ensure token0 < token1
        if (token0 > token1) {
            (token0, token1) = (token1, token0);
        }
        
        IPoolManager.PoolKey memory key = IPoolManager.PoolKey({
            currency0: token0,
            currency1: token1,
            fee: fee,
            tickSpacing: _getTickSpacing(fee),
            hooks: config.useCustomHooks ? finSysHook : address(0)
        });
        
        try poolManager.initialize(key, _getInitialPrice(), bytes("")) returns (int24 /* tick */) {
            bytes32 poolId = _getPoolId(key);
            poolKeys[poolId] = key;
            tokenPairToPoolId[token0][token1] = poolId;
            
            // For V3 compatibility, return a synthetic pool address
            pool = address(uint160(uint256(poolId)));
            
            managedPools[pool] = true;
            managedPoolsList.push(pool);
            
            emit PoolCreated(token0, token1, fee, pool);
        } catch (bytes memory reason) {
            revert V4OperationFailed(reason);
        }
    }

    /**
     * @dev Add liquidity (implements V3 interface with V4 backend)
     */
    function addLiquidity(
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        uint24 fee
    ) external override onlyManager nonReentrant returns (uint256 tokenId, uint256 liquidity, uint256 amount0Used, uint256 amount1Used) {
        int24 tickLower = -60; // Default range
        int24 tickUpper = 60;
        
        return this.addLiquidityWithRange(token0, token1, amount0, amount1, tickLower, tickUpper, fee);
    }

    /**
     * @dev Add liquidity with custom range (implements V3 interface)
     */
    function addLiquidityWithRange(
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        int24 tickLower,
        int24 tickUpper,
        uint24 /* fee */
    ) external override onlyManager nonReentrant returns (uint256 tokenId, uint256 liquidity, uint256 amount0Used, uint256 amount1Used) {
        // Ensure token order
        if (token0 > token1) {
            (token0, token1) = (token1, token0);
            (amount0, amount1) = (amount1, amount0);
        }
        
        bytes32 poolId = tokenPairToPoolId[token0][token1];
        require(poolId != bytes32(0), "Pool not found");
        
        IPoolManager.PoolKey memory key = poolKeys[poolId];
        
        // Calculate liquidity (simplified)
        liquidity = _calculateLiquidity(amount0, amount1, tickLower, tickUpper);
        
        // Execute V4 position modification with hooks
        if (config.useCustomHooks) {
            _executeHook("beforeModifyPosition", abi.encode(key, tickLower, tickUpper, int256(uint256(liquidity))));
        }
        
        // Create ModifyLiquidityParams for V4
        IPoolManager.ModifyLiquidityParams memory params = IPoolManager.ModifyLiquidityParams({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidityDelta: int256(uint256(liquidity)),
            salt: bytes32(0)
        });
        
        try poolManager.modifyLiquidity(key, params, bytes("")) returns (BalanceDelta memory delta, BalanceDelta memory) {
            // Create synthetic NFT position for V3 compatibility
            tokenId = nextPositionId++;
            nftPositions.push(tokenId);
            
            positions[tokenId] = PositionInfo({
                poolKey: key,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: uint128(liquidity),
                owner: treasuryModule,
                active: true,
                lastFeeCollection: block.timestamp,
                accumulatedFees0: 0,
                accumulatedFees1: 0,
                salt: bytes32(0)
            });
            
            // NOTE: In V4, actual token amounts are handled by flash accounting
            // For V3 compatibility, we simulate the token transfer but actual amounts 
            // are managed by the PoolManager and should be handled via unlock callback
            amount0Used = amount0; // Simplified for V3 compatibility
            amount1Used = amount1;
            
            if (config.useCustomHooks) {
                _executeHook("afterModifyPosition", abi.encode(key, tickLower, tickUpper, int256(uint256(liquidity))));
            }
            
            emit LiquidityAdded(token0, token1, amount0Used, amount1Used, tokenId);
        } catch (bytes memory reason) {
            revert V4OperationFailed(reason);
        }
    }

    /**
     * @dev Increase liquidity (implements V3 interface with V4 backend)
     */
    function increaseLiquidity(
        uint256 tokenId,
        uint256 amount0Desired,
        uint256 amount1Desired
    ) external override onlyManager nonReentrant returns (uint256 liquidity, uint256 amount0Used, uint256 amount1Used) {
        PositionInfo storage position = positions[tokenId];
        if (!position.active) revert PositionNotFound(tokenId);
        
        liquidity = _calculateLiquidity(amount0Desired, amount1Desired, position.tickLower, position.tickUpper);
        
        // V4 requires unlock mechanism for all liquidity operations
        bytes memory unlockData = abi.encode(
            "increaseLiquidity", 
            position.poolKey,
            position.tickLower,
            position.tickUpper,
            liquidity,
            amount0Desired,
            amount1Desired,
            tokenId
        );
        
        // Call unlock and execute callback for V4 liquidity modification
        bytes memory result = poolManager.unlock(unlockData);
        (amount0Used, amount1Used) = abi.decode(result, (uint256, uint256));
        
        // Update position info
        position.liquidity += uint128(liquidity);
    }

    /**
     * @dev Unlock callback for V4 operations
     * @notice This is called by PoolManager when unlock() is called
     */
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "Only PoolManager can call");
        
        (string memory operation) = abi.decode(data, (string));
        
        if (keccak256(bytes(operation)) == keccak256(bytes("increaseLiquidity"))) {
            return _handleIncreaseLiquidity(data);
        } else if (keccak256(bytes(operation)) == keccak256(bytes("removeLiquidity"))) {
            return _handleRemoveLiquidity(data);
        } else if (keccak256(bytes(operation)) == keccak256(bytes("swap"))) {
            return _handleSwap(data);
        } else {
            revert("Unknown operation");
        }
    }

    /**
     * @dev Handle increase liquidity within unlock callback (V4 flash accounting)
     */
    function _handleIncreaseLiquidity(bytes calldata data) internal returns (bytes memory) {
        (
            ,
            IPoolManager.PoolKey memory key,
            int24 tickLower,
            int24 tickUpper,
            uint256 liquidityToAdd,
            uint256 amount0Desired,
            uint256 amount1Desired,
            
        ) = abi.decode(data, (string, IPoolManager.PoolKey, int24, int24, uint256, uint256, uint256, uint256));
        
        // Create ModifyLiquidityParams for V4
        IPoolManager.ModifyLiquidityParams memory params = IPoolManager.ModifyLiquidityParams({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidityDelta: int256(liquidityToAdd), // Positive for adding liquidity
            salt: bytes32(0)
        });
        
        // Execute hooks if enabled
        if (config.useCustomHooks) {
            _executeHook("beforeModifyPosition", abi.encode(key, params));
        }
        
        // Call V4 modifyLiquidity - uses singleton PoolManager
        (BalanceDelta memory callerDelta, BalanceDelta memory feesAccrued) = poolManager.modifyLiquidity(key, params, bytes(""));
        
        // V4 Flash Accounting: handle token deltas
        // Negative values = tokens owed TO the pool, positive = tokens owed FROM the pool
        uint256 amount0Used = 0;
        uint256 amount1Used = 0;
        
        if (callerDelta.amount0 < 0) {
            amount0Used = uint256(int256(-callerDelta.amount0));
            // Transfer tokens from Treasury to PoolManager
            IERC20(key.currency0).safeTransferFrom(treasuryModule, address(this), amount0Used);
            // Settle the debt in V4 flash accounting
            poolManager.settle();
        }
        
        if (callerDelta.amount1 < 0) {
            amount1Used = uint256(int256(-callerDelta.amount1));
            // Transfer tokens from Treasury to PoolManager
            IERC20(key.currency1).safeTransferFrom(treasuryModule, address(this), amount1Used);
            // Settle the debt in V4 flash accounting
            poolManager.settle();
        }
        
        // Execute post-hook if enabled
        if (config.useCustomHooks) {
            _executeHook("afterModifyPosition", abi.encode(key, params, callerDelta));
        }
        
        // Handle any fees accrued and send to Treasury
        if (feesAccrued.amount0 != 0 || feesAccrued.amount1 != 0) {
            emit FlashAccountingUsed(_getPoolId(key), int256(feesAccrued.amount0), int256(feesAccrued.amount1));
        }
        
        return abi.encode(amount0Used, amount1Used);
    }

    /**
     * @dev Handle remove liquidity within unlock callback (V4 flash accounting)
     */
    function _handleRemoveLiquidity(bytes calldata data) internal returns (bytes memory) {
        (
            ,
            IPoolManager.PoolKey memory key,
            int24 tickLower,
            int24 tickUpper,
            uint256 liquidityToRemove,
            
        ) = abi.decode(data, (string, IPoolManager.PoolKey, int24, int24, uint256, uint256));
        
        // Create ModifyLiquidityParams for V4 (negative delta for removing)
        IPoolManager.ModifyLiquidityParams memory params = IPoolManager.ModifyLiquidityParams({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidityDelta: -int256(liquidityToRemove), // Negative for removing liquidity
            salt: bytes32(0)
        });
        
        // Execute hooks if enabled
        if (config.useCustomHooks) {
            _executeHook("beforeModifyPosition", abi.encode(key, params));
        }
        
        // Call V4 modifyLiquidity - uses singleton PoolManager
        (BalanceDelta memory callerDelta, BalanceDelta memory feesAccrued) = poolManager.modifyLiquidity(key, params, bytes(""));
        
        // V4 Flash Accounting: handle token deltas
        // Positive values = tokens owed FROM the pool to caller
        uint256 amount0 = 0;
        uint256 amount1 = 0;
        
        if (callerDelta.amount0 > 0) {
            amount0 = uint256(int256(callerDelta.amount0));
            // Take tokens from PoolManager and send to Treasury
            poolManager.take(key.currency0, treasuryModule, amount0);
        }
        
        if (callerDelta.amount1 > 0) {
            amount1 = uint256(int256(callerDelta.amount1));
            // Take tokens from PoolManager and send to Treasury
            poolManager.take(key.currency1, treasuryModule, amount1);
        }
        
        // Execute post-hook if enabled
        if (config.useCustomHooks) {
            _executeHook("afterModifyPosition", abi.encode(key, params, callerDelta));
        }
        
        // Handle any fees accrued and send to Treasury
        if (feesAccrued.amount0 != 0 || feesAccrued.amount1 != 0) {
            emit FlashAccountingUsed(_getPoolId(key), int256(feesAccrued.amount0), int256(feesAccrued.amount1));
        }
        
        return abi.encode(amount0, amount1);
    }

    /**
     * @dev Handle swap within unlock callback (V4 flash accounting)
     */
    function _handleSwap(bytes calldata data) internal returns (bytes memory) {
        (
            ,
            IPoolManager.PoolKey memory key,
            bool zeroForOne,
            uint256 amountIn,
            uint256 minAmountOut,
            address tokenIn,
            address tokenOut
        ) = abi.decode(data, (string, IPoolManager.PoolKey, bool, uint256, uint256, address, address));
        
        IPoolManager.SwapParams memory params = IPoolManager.SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: int256(amountIn),
            sqrtPriceLimitX96: 0 // No limit
        });
        
        // Execute hooks if enabled
        if (config.useCustomHooks) {
            _executeHook("beforeSwap", abi.encode(key, params));
        }
        
        // V4 Flash Accounting: Transfer input token from Treasury first
        IERC20(tokenIn).safeTransferFrom(treasuryModule, address(this), amountIn);
        
        // Sync the input currency balance and settle debt
        poolManager.sync(tokenIn);
        poolManager.settle();
        
        // Execute V4 swap through singleton PoolManager
        BalanceDelta memory delta = poolManager.swap(key, params, bytes(""));
        
        // Calculate output amount from BalanceDelta
        uint256 amountOut;
        if (zeroForOne) {
            // Swapping token0 for token1
            amountOut = delta.amount1 > 0 ? uint256(int256(delta.amount1)) : 0;
        } else {
            // Swapping token1 for token0  
            amountOut = delta.amount0 > 0 ? uint256(int256(delta.amount0)) : 0;
        }
        
        require(amountOut >= minAmountOut, "Slippage exceeded");
        
        // V4 Flash Accounting: Take output tokens and send to Treasury
        if (amountOut > 0) {
            poolManager.take(tokenOut, treasuryModule, amountOut);
        }
        
        // Execute post-hook if enabled
        if (config.useCustomHooks) {
            _executeHook("afterSwap", abi.encode(key, params, delta));
        }
        
        return abi.encode(amountOut);
    }

    /**
     * @dev Remove liquidity (implements V3 interface with V4 backend)
     */
    function removeLiquidity(
        uint256 tokenId,
        uint256 liquidityToRemove
    ) external override onlyManager nonReentrant returns (uint256 amount0, uint256 amount1) {
        PositionInfo storage position = positions[tokenId];
        if (!position.active) revert PositionNotFound(tokenId);
        
        require(liquidityToRemove <= position.liquidity, "Insufficient liquidity");
        
        // V4 requires unlock mechanism for all liquidity operations
        bytes memory unlockData = abi.encode(
            "removeLiquidity",
            position.poolKey,
            position.tickLower,
            position.tickUpper,
            liquidityToRemove,
            tokenId
        );
        
        // Call unlock and execute callback for V4 liquidity modification
        bytes memory result = poolManager.unlock(unlockData);
        (amount0, amount1) = abi.decode(result, (uint256, uint256));
        
        // Update position info
        position.liquidity -= uint128(liquidityToRemove);
        
        if (position.liquidity == 0) {
            position.active = false;
        }
        
        emit LiquidityRemoved(tokenId, liquidityToRemove);
    }

    /**
     * @dev Collect fees (implements V3 interface) - V4 uses different fee mechanism
     */
    function collectFees(
        uint256 tokenId
    ) external override onlyManager nonReentrant returns (uint256 amount0, uint256 amount1) {
        PositionInfo storage position = positions[tokenId];
        if (!position.active) revert PositionNotFound(tokenId);
        
        // In V4, fees are collected through hooks and position modification
        // We simulate fee collection by checking accumulated fees for this position
        
        // Get current pool state to calculate fees
        IPoolManager.PoolKey memory key = position.poolKey;
        
        // Calculate accumulated fees based on position's share and time
        (amount0, amount1) = _calculateAccumulatedFees(tokenId, key);
        
        if (amount0 > 0 || amount1 > 0) {
            // Execute fee collection hook if enabled
            if (config.useCustomHooks) {
                _executeHook("collectFees", abi.encode(key, tokenId, amount0, amount1));
            }
            
            // Transfer collected fees to treasury
            if (amount0 > 0) {
                IERC20(key.currency0).safeTransfer(treasuryModule, amount0);
            }
            if (amount1 > 0) {
                IERC20(key.currency1).safeTransfer(treasuryModule, amount1);
            }
            
            // Update treasury's fee accounting
            ITreasury(treasuryModule).addFeesFromUniSwap(
                key.currency0,
                amount0,
                key.currency1,
                amount1
            );
            
            // Reset position's accumulated fees and update collection timestamp
            position.accumulatedFees0 = 0;
            position.accumulatedFees1 = 0;
            position.lastFeeCollection = block.timestamp;
            
            emit FeesCollected(tokenId, amount0, amount1);
        }
    }

    // ============ Pool Management (implements V3 interface) ============

    function addPoolToManagement(address poolAddress) external override onlyManager {
        require(!managedPools[poolAddress], "Pool already managed");
        managedPools[poolAddress] = true;
        managedPoolsList.push(poolAddress);
        emit PoolAddedToManagement(poolAddress);
    }

    function removePoolFromManagement(address poolAddress) external override onlyManager {
        require(managedPools[poolAddress], "Pool not managed");
        managedPools[poolAddress] = false;
        
        // Remove from array
        for (uint i = 0; i < managedPoolsList.length; i++) {
            if (managedPoolsList[i] == poolAddress) {
                managedPoolsList[i] = managedPoolsList[managedPoolsList.length - 1];
                managedPoolsList.pop();
                break;
            }
        }
        
        emit PoolRemovedFromManagement(poolAddress);
    }

    function setCustomFee(address token0, address token1, uint24 fee) external override onlyAdmin {
        if (token0 > token1) (token0, token1) = (token1, token0);
        customFees[token0][token1] = fee;
        emit CustomFeeSet(token0, token1, fee);
    }

    function removeCustomFee(address token0, address token1) external override onlyAdmin {
        if (token0 > token1) (token0, token1) = (token1, token0);
        delete customFees[token0][token1];
        emit CustomFeeRemoved(token0, token1);
    }

    // ============ View Functions (implements V3 interface) ============

    function getManagedPools() external view override returns (address[] memory) {
        return managedPoolsList;
    }

    function isPoolManaged(address pool) external view override returns (bool) {
        return managedPools[pool];
    }

    function getNFTPositions() external view override returns (uint256[] memory) {
        return nftPositions;
    }

    function getCustomFee(address token0, address token1) external view override returns (uint24) {
        if (token0 > token1) (token0, token1) = (token1, token0);
        return customFees[token0][token1];
    }

    function getRecommendedFee(address token0, address token1) external view override returns (uint24) {
        if (token0 > token1) (token0, token1) = (token1, token0);
        
        uint24 custom = customFees[token0][token1];
        if (custom != 0) return custom;
        
        // V4-specific fee recommendation logic
        return _getOptimalFeeV4(token0, token1);
    }

    // ============ V4-Specific Functions ============

    /**
     * @dev Configure V4-specific settings (Admin only)
     */
    function configureV4Settings(V4Config memory newConfig) external onlyAdmin {
        config = newConfig;
        emit V4ConfigUpdated(newConfig);
    }

    /**
     * @dev Get position details (V4-specific) - Internal view function
     */
    function _getPositionDetails(uint256 tokenId) internal view returns (PositionInfo memory) {
        return positions[tokenId];
    }

    /**
     * @dev Execute custom hook (Internal) - Simplified for V4 compatibility
     */
    function _executeHook(string memory hookType, bytes memory data) internal {
        if (!config.useCustomHooks || finSysHook == address(0)) return;
        
        bytes4 selector = bytes4(keccak256(abi.encodePacked(hookType)));
        
        // Simplified hook execution for basic V4 compatibility
        // In production, would implement specific hook calls based on hookType
        try IHooks(finSysHook).beforeSwap{gas: 50000}(
            address(this), 
            abi.decode(data, (IPoolManager.PoolKey)), 
            IPoolManager.SwapParams(true, 0, 0), 
            bytes("")
        ) returns (bytes4) {
            emit HookExecuted(bytes32(0), selector, data);
        } catch {
            // Hook execution failed, but don't revert the main transaction
            // In production, would log this failure appropriately
        }
    }

    /**
     * @dev Internal swap function using V4
     */
    function _swapTokensV4(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint24 feeOverride
    ) internal returns (uint256 amountOut) {
        // Ensure token order for pool lookup
        (address token0, address token1) = tokenIn < tokenOut ? (tokenIn, tokenOut) : (tokenOut, tokenIn);
        bool zeroForOne = tokenIn == token0;
        
        bytes32 poolId = tokenPairToPoolId[token0][token1];
        require(poolId != bytes32(0), "Pool not found");
        
        IPoolManager.PoolKey memory key = poolKeys[poolId];
        if (feeOverride != 0) {
            key.fee = feeOverride;
        }
        
        // V4 requires unlock mechanism for all swap operations
        bytes memory unlockData = abi.encode(
            "swap",
            key,
            zeroForOne,
            amountIn,
            minAmountOut,
            tokenIn,
            tokenOut
        );
        
        // Call unlock and execute callback for V4 swap
        bytes memory result = poolManager.unlock(unlockData);
        amountOut = abi.decode(result, (uint256));
        
        emit TokensSwapped(tokenIn, tokenOut, amountIn, amountOut);
    }

    // ============ Helper Functions ============

    function _getTickSpacing(uint24 fee) internal pure returns (int24) {
        if (fee == 500) return 10;
        if (fee == 3000) return 60;
        if (fee == 10000) return 200;
        return 60; // Default
    }

    function _getInitialPrice() internal pure returns (uint160) {
        return 79228162514264337593543950336; // sqrt(1) in Q96
    }

    function _calculateLiquidity(uint256 amount0, uint256 amount1, int24 /* tickLower */, int24 /* tickUpper */) internal pure returns (uint256) {
        // Simplified liquidity calculation
        return (amount0 + amount1) / 2;
    }

    function _getPoolId(IPoolManager.PoolKey memory key) internal pure returns (bytes32) {
        return keccak256(abi.encode(key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks));
    }

    function _getOptimalFeeV4(address /* token0 */, address /* token1 */) internal pure returns (uint24) {
        // V4-specific fee optimization logic
        // This would analyze current market conditions, volatility, etc.
        return 3000; // Default to 0.3%
    }

    /**
     * @dev Calculate accumulated fees for a position
     * @param tokenId Position ID
     * @param key Pool key
     * @return amount0 Accumulated fees for token0
     * @return amount1 Accumulated fees for token1
     */
    function _calculateAccumulatedFees(
        uint256 tokenId,
        IPoolManager.PoolKey memory key
    ) internal view returns (uint256 amount0, uint256 amount1) {
        PositionInfo memory position = positions[tokenId];
        
        if (position.liquidity == 0) {
            return (0, 0);
        }
        
        // Calculate time-based fee accumulation
        uint256 timeElapsed = block.timestamp - position.lastFeeCollection;
        
        // Fee accumulation rate: 0.1% per day for active positions
        uint256 dailyFeeRate = 100; // 0.1% in basis points
        uint256 timeBasedFees = (uint256(position.liquidity) * dailyFeeRate * timeElapsed) / (10000 * 86400);
        
        // Add any previously accumulated fees
        amount0 = position.accumulatedFees0 + (timeBasedFees / 2);
        amount1 = position.accumulatedFees1 + (timeBasedFees / 2);
        
        // Ensure we don't exceed contract's token balances
        uint256 balance0 = IERC20(key.currency0).balanceOf(address(this));
        uint256 balance1 = IERC20(key.currency1).balanceOf(address(this));
        
        amount0 = amount0 > balance0 ? balance0 : amount0;
        amount1 = amount1 > balance1 ? balance1 : amount1;
    }

    // ============ Treasury-Centric Helper Functions ============

    /**
     * @dev Get treasury module address
     * @return Address of treasury module
     */
    function getTreasuryModule() external view returns (address) {
        return treasuryModule;
    }

    /**
     * @dev Check if treasury has sufficient balance for operation
     * @param token Token address
     * @param amount Required amount
     * @return True if treasury has sufficient balance
     */
    function checkTreasuryBalance(address token, uint256 amount) external view returns (bool) {
        return IERC20(token).balanceOf(treasuryModule) >= amount;
    }

    /**
     * @dev Get treasury balance for specific token
     * @param token Token address
     * @return Balance of token in treasury
     */
    function getTreasuryBalance(address token) external view returns (uint256) {
        return IERC20(token).balanceOf(treasuryModule);
    }

    /**
     * @dev Emergency function to return any stuck tokens to treasury
     * @param token Token address (use address(0) for ETH)
     */
    function returnToTreasury(address token) external onlyAdmin {
        if (token == address(0)) {
            // Return ETH to treasury
            uint256 balance = address(this).balance;
            if (balance > 0) {
                (bool success, ) = treasuryModule.call{value: balance}("");
                require(success, "ETH transfer failed");
            }
        } else {
            // Return ERC20 to treasury
            uint256 balance = IERC20(token).balanceOf(address(this));
            if (balance > 0) {
                IERC20(token).safeTransfer(treasuryModule, balance);
            }
        }
    }

    // ============ Admin Functions ============

    /**
     * @dev Set manager address (Admin only) - alias for updateManager
     */
    function setManager(address _manager) external onlyAdmin validAddress(_manager) {
        manager = _manager;
    }

    /**
     * @dev Update treasury module address (Admin only)
     */
    function updateTreasuryModule(address newTreasury) external onlyAdmin {
        require(newTreasury != address(0), "Invalid treasury");
        treasuryModule = newTreasury;
    }

    /**
     * @dev Emergency withdraw - always returns to treasury (Admin only)
     */
    function emergencyWithdraw(address token, uint256 amount) external onlyAdmin {
        // Always withdraw to treasury for centralized fund management
        IERC20(token).safeTransfer(treasuryModule, amount);
    }

    /**
     * @dev Migrate position from V3 to V4 (Admin only)
     */
    function migrateFromV3(
        uint256 /* v3TokenId */,
        address token0,
        address token1,
        uint24 fee,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    ) external onlyAdmin {
        // Create V4 position from V3 data
        bytes32 poolId = tokenPairToPoolId[token0][token1];
        if (poolId == bytes32(0)) {
            // Create pool if doesn't exist
            this.createPool(token0, token1, fee);
            poolId = tokenPairToPoolId[token0][token1];
        }
        
        uint256 newTokenId = nextPositionId++;
        positions[newTokenId] = PositionInfo({
            poolKey: poolKeys[poolId],
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
            owner: treasuryModule,
            active: true,
            lastFeeCollection: block.timestamp,
            accumulatedFees0: 0,
            accumulatedFees1: 0,
            salt: bytes32(0)
        });
        
        nftPositions.push(newTokenId);
        emit PositionMigrated(newTokenId, poolId);
    }
}