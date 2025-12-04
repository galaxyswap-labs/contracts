// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import "../interfaces/IUniSwapV3.sol";
import "../interfaces/ITreasury.sol";
import "../interfaces/IAccessControl.sol";
import "../interfaces/ITokenManager.sol";

interface ISoloVault {
    function accessControlModule() external view returns (address);
    function uniSwapV3Module() external view returns (address);
    function tokenManagerModule() external view returns (address);
    function treasuryModule() external view returns (address);
    function admin() external view returns (address);
}

// UniSwap V3 interfaces
interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    struct IncreaseLiquidityParams {
        uint256 tokenId;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct DecreaseLiquidityParams {
        uint256 tokenId;
        uint128 liquidity;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function mint(MintParams calldata params) external payable returns (
        uint256 tokenId,
        uint128 liquidity,
        uint256 amount0,
        uint256 amount1
    );

    function increaseLiquidity(IncreaseLiquidityParams calldata params) external payable returns (
        uint128 liquidity,
        uint256 amount0,
        uint256 amount1
    );

    function decreaseLiquidity(DecreaseLiquidityParams calldata params) external payable returns (
        uint256 amount0,
        uint256 amount1
    );

    function collect(CollectParams calldata params) external payable returns (
        uint256 amount0,
        uint256 amount1
    );

    function positions(uint256 tokenId) external view returns (
        uint96 nonce,
        address operator,
        address token0,
        address token1,
        uint24 fee,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint256 feeGrowthInside0LastX128,
        uint256 feeGrowthInside1LastX128,
        uint128 tokensOwed0,
        uint128 tokensOwed1
    );
}

interface IUniswapV3Factory {
    function createPool(address tokenA, address tokenB, uint24 fee) external returns (address pool);
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

interface IUniswapV3Pool {
    function initialize(uint160 sqrtPriceX96) external;
    function liquidity() external view returns (uint128);
}

/**
 * @title UniSwapV3Module
 * @dev Module for UniSwap V3 integration in the FinSys system
 * @notice This contract handles UniSwap V3 operations including swaps, liquidity management, and fee collection
 */
contract UniSwapV3Module is IUniSwapV3, ReentrancyGuard, IERC721Receiver {
    using SafeERC20 for IERC20;

    // UniSwap V3 contract addresses (different for each network)
    address public immutable swapRouter;
    address public immutable nonfungiblePositionManager;
    address public immutable factory;
    
    // Tick spacing for each fee tier
    mapping(uint24 => int24) public feeToTickSpacing;

    // Manager contract address
    address public manager;
    
    // Treasury address for fee collection
    address public treasury;

    // State variables
    mapping(address => bool) private _managedPools;
    address[] private _poolList;
    uint256[] private _nftPositions;
    mapping(uint256 => bool) private _ownedPositions;
    
    // Custom fee settings for specific token pairs (keccak256(token0, token1) => fee)
    // Use ordered addresses: smaller address as token0, larger as token1
    mapping(bytes32 => uint24) private _customFees;

    // Fee tiers
    uint24 public constant ULTRA_LOW_FEE = 100;   // 0.01% - For stablecoin pairs
    uint24 public constant LOW_FEE = 500;         // 0.05% - For low volatility pairs
    uint24 public constant MEDIUM_FEE = 3000;     // 0.3%  - For standard pairs
    uint24 public constant HIGH_FEE = 10000;      // 1%    - For exotic pairs

    // Configurable parameters (packed in single slot)
    uint32 public transactionDeadline = 300;      // 300 seconds default (max ~136 years)
    uint16 public slippageTolerance = 50;        // 0.5% = 50/10000 (max 65.5%)
    
    // Security parameters
    uint16 public maxSlippageTolerance = 500;     // 5% maximum slippage allowed
    uint256 public maxDailySwapVolume = 1000000e18; // 1M USD worth per token per day
    uint32 public minSwapInterval = 10;           // 10 seconds minimum between swaps
    
    // Security tracking
    mapping(address => mapping(address => uint256)) public lastSwapTime;
    mapping(address => uint256) public dailySwapVolume;
    mapping(address => uint256) public lastSwapDay;
    
    // Configuration events
    event TransactionDeadlineUpdated(uint256 oldDeadline, uint256 newDeadline);
    event SlippageToleranceUpdated(uint256 oldSlippage, uint256 newSlippage);
    event SecurityParameterUpdated(string parameter, uint256 oldValue, uint256 newValue);

    // Custom errors
    error OnlyManager(address caller);
    error OnlyManagerOrTreasury(address caller);
    error OnlyAdmin(address caller);
    error InvalidAddress(address addr);
    error PoolAlreadyManaged(address pool);
    error PoolNotManaged(address pool);
    error InvalidTokenOrder(address token0, address token1);
    error InsufficientOutput(uint256 expected, uint256 actual);
    error PositionNotOwned(uint256 tokenId);
    error InvalidFee(uint24 fee);
    error SwapFailed();
    error InvalidTickRange();
    error TickOutOfRange();
    error InvalidTickSpacing(int24 tick, int24 tickSpacing);
    error PoolDoesNotExist(address token0, address token1, uint24 fee);
    error PoolHasNoLiquidity(address pool);

    /**
     * @dev Constructor
     * @param _swapRouter UniSwap V3 SwapRouter address
     * @param _nonfungiblePositionManager UniSwap V3 NonfungiblePositionManager address
     * @param _factory UniSwap V3 Factory address
     * @param _manager Address of the SoloVault contract
     */
    constructor(
        address _swapRouter,
        address _nonfungiblePositionManager,
        address _factory,
        address _manager
    ) {
        if (_swapRouter == address(0) || 
            _nonfungiblePositionManager == address(0) || 
            _factory == address(0) || 
            _manager == address(0)) {
            revert InvalidAddress(address(0));
        }

        swapRouter = _swapRouter;
        nonfungiblePositionManager = _nonfungiblePositionManager;
        factory = _factory;
        manager = _manager;
        
        // Initialize tick spacing for each fee tier
        feeToTickSpacing[ULTRA_LOW_FEE] = 1;     // 100 (0.01%) -> tickSpacing = 1
        feeToTickSpacing[LOW_FEE] = 10;          // 500 (0.05%) -> tickSpacing = 10  
        feeToTickSpacing[MEDIUM_FEE] = 60;       // 3000 (0.3%) -> tickSpacing = 60
        feeToTickSpacing[HIGH_FEE] = 200;        // 10000 (1%) -> tickSpacing = 200
    }

    // Modifiers
    modifier onlyManager() {
        if (msg.sender != manager) {
            revert OnlyManager(msg.sender);
        }
        _;
    }

    modifier onlyManagerOrTreasury() {
        address treasuryAddr = _getTreasuryAddress();
        if (msg.sender != manager && msg.sender != treasuryAddr) {
            revert OnlyManagerOrTreasury(msg.sender);
        }
        _;
    }

    modifier validFee(uint24 fee) {
        if (fee != ULTRA_LOW_FEE && fee != LOW_FEE && fee != MEDIUM_FEE && fee != HIGH_FEE) {
            revert InvalidFee(fee);
        }
        _;
    }

    modifier validTreasury() {
        address treasuryAddr = _getTreasuryAddress();
        if (treasuryAddr == address(0)) {
            revert InvalidAddress(address(0));
        }
        _;
    }
    
    /**
     * @dev Get current treasury address
     * @return treasuryAddr Address of treasury module
     */
    function _getTreasuryAddress() internal view returns (address treasuryAddr) {
        if (treasury != address(0)) {
            treasuryAddr = treasury;
        } else {
            // Fallback to manager's treasury module
            if (manager != address(0)) {
                try ISoloVault(manager).treasuryModule() returns (address managerTreasury) {
                    treasuryAddr = managerTreasury;
                } catch {
                    treasuryAddr = address(0);
                }
            }
        }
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

    // Admin functions

    /**
     * @dev Set manager address
     * @param _manager Address of the new manager contract
     */
    function setManager(address _manager) external onlyAdmin {
        if (_manager == address(0)) revert InvalidAddress(_manager);
        manager = _manager;
    }

    /**
     * @dev Set transaction deadline (in seconds)
     * @param _deadline New deadline in seconds from block.timestamp
     */
    function setTransactionDeadline(uint32 _deadline) external onlyAdmin {
        require(_deadline >= 10 && _deadline <= 3600, "Deadline must be between 10 seconds and 1 hour");
        uint32 oldDeadline = transactionDeadline;
        transactionDeadline = _deadline;
        emit TransactionDeadlineUpdated(oldDeadline, _deadline);
    }

    /**
     * @dev Set slippage tolerance (basis points: 100 = 1%)
     * @param _slippage New slippage tolerance in basis points
     */
    function setSlippageTolerance(uint16 _slippage) external onlyAdmin {
        require(_slippage >= 50 && _slippage <= maxSlippageTolerance, "Slippage out of allowed range");
        uint16 oldSlippage = slippageTolerance;
        slippageTolerance = _slippage;
        emit SlippageToleranceUpdated(oldSlippage, _slippage);
    }

    /**
     * @dev Set maximum slippage tolerance (Admin only)
     * @param _maxSlippage New maximum slippage tolerance
     */
    function setMaxSlippageTolerance(uint16 _maxSlippage) external onlyAdmin {
        require(_maxSlippage >= 100 && _maxSlippage <= 2500, "Max slippage must be between 1% and 25%");
        uint16 oldValue = maxSlippageTolerance;
        maxSlippageTolerance = _maxSlippage;
        emit SecurityParameterUpdated("maxSlippageTolerance", oldValue, _maxSlippage);
    }

    /**
     * @dev Set maximum daily swap volume per token (Admin only)
     * @param _maxVolume New maximum daily volume
     */
    function setMaxDailySwapVolume(uint256 _maxVolume) external onlyAdmin {
        require(_maxVolume >= 100000e18, "Max volume too low"); // At least 100k
        uint256 oldValue = maxDailySwapVolume;
        maxDailySwapVolume = _maxVolume;
        emit SecurityParameterUpdated("maxDailySwapVolume", oldValue, _maxVolume);
    }

    /**
     * @dev Set minimum interval between swaps (Admin only)
     * @param _interval New minimum interval in seconds
     */
    function setMinSwapInterval(uint32 _interval) external onlyAdmin {
        require(_interval >= 10 && _interval <= 3600, "Interval must be between 10 seconds and 1 hour");
        uint32 oldValue = minSwapInterval;
        minSwapInterval = _interval;
        emit SecurityParameterUpdated("minSwapInterval", oldValue, _interval);
    }

    // UniSwap V3 Operations

    /**
     * @dev Swap tokens using UniSwap V3
     * @param tokenIn Address of input token
     * @param tokenOut Address of output token
     * @param amountIn Amount of input token
     * @param minAmountOut Minimum amount of output token
     * @return amountOut Actual amount of output token received
     */
    function swapTokens(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut
    ) external override onlyManager nonReentrant returns (uint256 amountOut) {
        // Get optimal fee for this token pair using internal function (avoid external call)
        uint24 optimalFee = _getRecommendedFeeInternal(tokenIn, tokenOut);
        
        // Use internal swap function with recommended fee
        return _swapTokensInternal(tokenIn, tokenOut, amountIn, minAmountOut, optimalFee);
    }

    /**
     * @dev Swap tokens using UniSwap V3 with specific fee tier
     * @param tokenIn Address of input token
     * @param tokenOut Address of output token
     * @param amountIn Amount of input token
     * @param minAmountOut Minimum amount of output token
     * @param fee Specific fee tier to use for swap
     * @return amountOut Actual amount of output token received
     */
    function swapTokensWithFee(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint24 fee
    ) external override onlyManager nonReentrant validFee(fee) returns (uint256 amountOut) {
        return _swapTokensInternal(tokenIn, tokenOut, amountIn, minAmountOut, fee);
    }

    /**
     * @dev Internal swap function
     * @param tokenIn Address of input token
     * @param tokenOut Address of output token
     * @param amountIn Amount of input token
     * @param minAmountOut Minimum amount of output token
     * @param fee Fee tier to use
     * @return amountOut Actual amount of output token received
     */
    function _swapTokensInternal(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint24 fee
    ) internal returns (uint256 amountOut) {
        // Get treasury address
        address treasuryAddr = _getTreasuryAddress();
        if (treasuryAddr == address(0)) {
            revert InvalidAddress(address(0));
        }
        
        // Security validations
        _validateSwapSecurity(tokenIn, tokenOut, amountIn);
        
        // Validate pool exists and has liquidity
        _validatePoolForSwap(tokenIn, tokenOut, fee);
        
        // Transfer tokens from treasury to this contract
        IERC20(tokenIn).safeTransferFrom(treasuryAddr, address(this), amountIn);
        
        // Approve router to spend tokens
        IERC20(tokenIn).safeApprove(swapRouter, amountIn);

        // Prepare swap parameters - output goes to Treasury
        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter.ExactInputSingleParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            fee: fee, // Use specified fee
            recipient: treasuryAddr,  // Output goes to Treasury
            deadline: block.timestamp + transactionDeadline,
            amountIn: amountIn,
            amountOutMinimum: minAmountOut,
            sqrtPriceLimitX96: 0
        });

        try ISwapRouter(swapRouter).exactInputSingle(params) returns (uint256 _amountOut) {
            amountOut = _amountOut;
            
            if (amountOut < minAmountOut) {
                revert InsufficientOutput(minAmountOut, amountOut);
            }
            
            emit TokensSwapped(tokenIn, tokenOut, amountIn, amountOut);
        } catch {
            // Rollback: return tokens to treasury if swap failed
            uint256 remainingBalance = IERC20(tokenIn).balanceOf(address(this));
            if (remainingBalance > 0) {
                IERC20(tokenIn).safeTransfer(treasuryAddr, remainingBalance);
            }
            revert SwapFailed();
        }
        
        // Always cleanup approval after operation (success or failure)
        uint256 remainingAllowance = IERC20(tokenIn).allowance(address(this), swapRouter);
        if (remainingAllowance > 0) {
            IERC20(tokenIn).safeApprove(swapRouter, 0);
        }
    }

    /**
     * @dev Create a new UniSwap V3 pool
     * @param token0 Address of first token
     * @param token1 Address of second token
     * @param fee Fee tier for the pool
     * @return pool Address of created pool
     */
    function createPool(
        address token0,
        address token1,
        uint24 fee
    ) external override onlyManager validFee(fee) returns (address pool) {
        if (token0 >= token1) {
            revert InvalidTokenOrder(token0, token1);
        }

        // Check if pool already exists
        pool = IUniswapV3Factory(factory).getPool(token0, token1, fee);
        
        if (pool == address(0)) {
            // Pool doesn't exist, create new one
            pool = IUniswapV3Factory(factory).createPool(token0, token1, fee);
            
            // Initialize pool with 1:1 price ratio (sqrtPriceX96 = 2^96)
            // This represents a price of 1.0 for token0/token1
            uint160 sqrtPriceX96 = 79228162514264337593543950336;
            IUniswapV3Pool(pool).initialize(sqrtPriceX96);
            
            emit PoolCreated(token0, token1, fee, pool);
        }
        
        return pool;
    }

    /**
     * @dev Add liquidity to UniSwap V3 (Full Range)
     * @param token0 Address of first token
     * @param token1 Address of second token
     * @param amount0 Amount of first token
     * @param amount1 Amount of second token
     * @return tokenId NFT token ID for the position
     * @return liquidity Amount of liquidity minted
     * @return amount0Used Actual amount of token0 used
     * @return amount1Used Actual amount of token1 used
     */
    function addLiquidity(
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        uint24 fee
    ) external override onlyManager nonReentrant returns (
        uint256 tokenId,
        uint256 liquidity,
        uint256 amount0Used,
        uint256 amount1Used
    ) {
        return addLiquidityWithRange(
            token0,
            token1,
            amount0,
            amount1,
            -887220, // Full range lower tick
            887220,  // Full range upper tick
            fee
        );
    }

    /**
     * @dev Add liquidity to UniSwap V3 with custom price range
     * @param token0 Address of first token
     * @param token1 Address of second token
     * @param amount0 Amount of first token
     * @param amount1 Amount of second token
     * @param tickLower Lower tick for price range (use -887220 for full range)
     * @param tickUpper Upper tick for price range (use 887220 for full range)
     * @param fee Fee tier for the pool
     * @return tokenId NFT token ID for the position
     * @return liquidity Amount of liquidity minted
     * @return amount0Used Actual amount of token0 used
     * @return amount1Used Actual amount of token1 used
     */
    function addLiquidityWithRange(
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        int24 tickLower,
        int24 tickUpper,
        uint24 fee
    ) public override onlyManager nonReentrant validFee(fee) returns (
        uint256 tokenId,
        uint256 liquidity,
        uint256 amount0Used,
        uint256 amount1Used
    ) {
        return _addLiquidityInternal(token0, token1, amount0, amount1, tickLower, tickUpper, fee);
    }

    /**
     * @dev Internal function to add liquidity with range
     */
    function _addLiquidityInternal(
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        int24 tickLower,
        int24 tickUpper,
        uint24 fee
    ) internal returns (
        uint256 tokenId,
        uint256 liquidity,
        uint256 amount0Used,
        uint256 amount1Used
    ) {
        // Validate tick range and spacing
        _validateTicks(tickLower, tickUpper, fee);
        address treasuryAddr = _getTreasuryAddress();
        if (treasuryAddr == address(0)) revert InvalidAddress(address(0));

        // Handle token ordering
        bool swapped = token0 > token1;
        if (swapped) {
            (token0, token1) = (token1, token0);
            (amount0, amount1) = (amount1, amount0);
        }

        // Transfer and approve tokens
        IERC20(token0).safeTransferFrom(treasuryAddr, address(this), amount0);
        IERC20(token1).safeTransferFrom(treasuryAddr, address(this), amount1);
        IERC20(token0).safeApprove(nonfungiblePositionManager, amount0);
        IERC20(token1).safeApprove(nonfungiblePositionManager, amount1);

        // Mint position
        {
            INonfungiblePositionManager.MintParams memory params = INonfungiblePositionManager.MintParams({
                token0: token0,
                token1: token1,
                fee: fee,
                tickLower: tickLower,
                tickUpper: tickUpper,
                amount0Desired: amount0,
                amount1Desired: amount1,
                amount0Min: amount0 * _calculateSlippageMultiplier() / 10000,
                amount1Min: amount1 * _calculateSlippageMultiplier() / 10000,
                recipient: address(this), // NFT held by contract for management, but conceptually owned by Treasury
                deadline: block.timestamp + transactionDeadline
            });

            uint128 _liquidity;
            (tokenId, _liquidity, amount0Used, amount1Used) = 
                INonfungiblePositionManager(nonfungiblePositionManager).mint(params);
            liquidity = uint256(_liquidity);
        }

        // Store position tracking (NFT held by contract but conceptually owned by Treasury)
        _nftPositions.push(tokenId);
        _ownedPositions[tokenId] = true; // Contract manages NFT on behalf of Treasury

        // Return unused tokens and cleanup
        _returnUnusedTokensAndCleanup(token0, token1);

        // Emit event with proper token order
        if (swapped) {
            (amount0Used, amount1Used) = (amount1Used, amount0Used);
            emit LiquidityAdded(token1, token0, amount0Used, amount1Used, tokenId);
        } else {
            emit LiquidityAdded(token0, token1, amount0Used, amount1Used, tokenId);
        }
    }

    /**
     * @dev Increase liquidity for existing NFT position
     * @param tokenId NFT token ID
     * @param amount0Desired Amount of token0 to add
     * @param amount1Desired Amount of token1 to add
     * @return liquidity Amount of liquidity minted
     * @return amount0Used Actual amount of token0 used
     * @return amount1Used Actual amount of token1 used
     */
    function increaseLiquidity(
        uint256 tokenId,
        uint256 amount0Desired,
        uint256 amount1Desired
    ) external override onlyManager nonReentrant returns (
        uint256 liquidity,
        uint256 amount0Used,
        uint256 amount1Used
    ) {
        if (!_ownedPositions[tokenId]) {
            revert PositionNotOwned(tokenId);
        }
        
        // Get position details to identify tokens
        (, , address token0, address token1, , , , , , , , ) = 
            INonfungiblePositionManager(nonfungiblePositionManager).positions(tokenId);
        
        address treasuryAddr = _getTreasuryAddress();
        if (treasuryAddr == address(0)) revert InvalidAddress(address(0));
        
        // Transfer tokens from treasury to this contract
        IERC20(token0).safeTransferFrom(treasuryAddr, address(this), amount0Desired);
        IERC20(token1).safeTransferFrom(treasuryAddr, address(this), amount1Desired);
        
        // Approve tokens for position manager
        IERC20(token0).safeApprove(nonfungiblePositionManager, amount0Desired);
        IERC20(token1).safeApprove(nonfungiblePositionManager, amount1Desired);
        
        // Prepare increase liquidity parameters
        INonfungiblePositionManager.IncreaseLiquidityParams memory params = 
            INonfungiblePositionManager.IncreaseLiquidityParams({
                tokenId: tokenId,
                amount0Desired: amount0Desired,
                amount1Desired: amount1Desired,
                amount0Min: amount0Desired * _calculateSlippageMultiplier() / 10000,
                amount1Min: amount1Desired * _calculateSlippageMultiplier() / 10000,
                deadline: block.timestamp + transactionDeadline
            });
        
        // Increase liquidity
        uint128 _liquidity;
        (_liquidity, amount0Used, amount1Used) = 
            INonfungiblePositionManager(nonfungiblePositionManager).increaseLiquidity(params);
        liquidity = uint256(_liquidity);
        
        // Return unused tokens and cleanup approvals
        _returnUnusedTokensAndCleanup(token0, token1);
        
        emit LiquidityAdded(token0, token1, amount0Used, amount1Used, tokenId);
    }

    /**
     * @dev Helper function to return unused tokens and cleanup approvals
     */
    function _returnUnusedTokensAndCleanup(address token0, address token1) internal {
        address treasuryAddr = _getTreasuryAddress();
        uint256 balance0 = IERC20(token0).balanceOf(address(this));
        uint256 balance1 = IERC20(token1).balanceOf(address(this));
        
        if (balance0 > 0) {
            IERC20(token0).safeTransfer(treasuryAddr, balance0);
        }
        if (balance1 > 0) {
            IERC20(token1).safeTransfer(treasuryAddr, balance1);
        }

        IERC20(token0).safeApprove(nonfungiblePositionManager, 0);
        IERC20(token1).safeApprove(nonfungiblePositionManager, 0);
    }

    /**
     * @dev Remove liquidity from UniSwap V3
     * @param tokenId NFT token ID
     * @param liquidity Amount of liquidity to remove
     * @return amount0 Amount of token0 received
     * @return amount1 Amount of token1 received
     */
    function removeLiquidity(
        uint256 tokenId,
        uint256 liquidity
    ) external override onlyManager nonReentrant returns (uint256 amount0, uint256 amount1) {
        if (!_ownedPositions[tokenId]) {
            revert PositionNotOwned(tokenId);
        }

        INonfungiblePositionManager.DecreaseLiquidityParams memory params = 
            INonfungiblePositionManager.DecreaseLiquidityParams({
                tokenId: tokenId,
                liquidity: uint128(liquidity),
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + transactionDeadline
            });

        (amount0, amount1) = INonfungiblePositionManager(nonfungiblePositionManager)
            .decreaseLiquidity(params);

        // Collect the tokens to Treasury
        address treasuryAddr = _getTreasuryAddress();
        if (treasuryAddr == address(0)) {
            revert InvalidAddress(address(0));
        }

        INonfungiblePositionManager.CollectParams memory collectParams = 
            INonfungiblePositionManager.CollectParams({
                tokenId: tokenId,
                recipient: treasuryAddr,
                amount0Max: uint128(amount0),
                amount1Max: uint128(amount1)
            });

        INonfungiblePositionManager(nonfungiblePositionManager).collect(collectParams);

        emit LiquidityRemoved(tokenId, liquidity);
    }

    /**
     * @dev Collect fees from UniSwap V3 position
     * @param tokenId NFT token ID
     * @return amount0 Amount of token0 fees collected
     * @return amount1 Amount of token1 fees collected
     */
    function collectFees(
        uint256 tokenId
    ) external override onlyManagerOrTreasury nonReentrant returns (uint256 amount0, uint256 amount1) {
        if (!_ownedPositions[tokenId]) {
            revert PositionNotOwned(tokenId);
        }

        address treasuryAddr = _getTreasuryAddress();
        if (treasuryAddr == address(0)) {
            revert InvalidAddress(address(0));
        }

        // Get position details to identify tokens
        (, , address token0, address token1, , , , , , , , ) = 
            INonfungiblePositionManager(nonfungiblePositionManager).positions(tokenId);

        INonfungiblePositionManager.CollectParams memory params = 
            INonfungiblePositionManager.CollectParams({
                tokenId: tokenId,
                recipient: treasuryAddr,  // Always send to Treasury
                amount0Max: type(uint128).max,
                amount1Max: type(uint128).max
            });

        (amount0, amount1) = INonfungiblePositionManager(nonfungiblePositionManager).collect(params);

        // Notify treasury about collected fees with token details (if supported)
        if ((amount0 > 0 || amount1 > 0) && treasuryAddr != address(0)) {
            try ITreasury(treasuryAddr).addFeesFromUniSwap(token0, amount0, token1, amount1) {
                // Treasury supports fee tracking
            } catch {
                // Treasury doesn't support fee tracking (ignore)
            }
        }

        emit FeesCollected(tokenId, amount0, amount1);
    }

    /**
     * @dev Add pool to management
     * @param poolAddress Address of the pool
     */
    function addPoolToManagement(address poolAddress) external override onlyManager {
        if (poolAddress == address(0)) revert InvalidAddress(poolAddress);
        if (_managedPools[poolAddress]) revert PoolAlreadyManaged(poolAddress);

        _managedPools[poolAddress] = true;
        _poolList.push(poolAddress);

        emit PoolAddedToManagement(poolAddress);
    }

    /**
     * @dev Remove pool from management
     * @param poolAddress Address of the pool
     */
    function removePoolFromManagement(address poolAddress) external override onlyManager {
        if (!_managedPools[poolAddress]) revert PoolNotManaged(poolAddress);

        _managedPools[poolAddress] = false;

        // Remove from array
        for (uint256 i = 0; i < _poolList.length; i++) {
            if (_poolList[i] == poolAddress) {
                _poolList[i] = _poolList[_poolList.length - 1];
                _poolList.pop();
                break;
            }
        }

        emit PoolRemovedFromManagement(poolAddress);
    }

    /**
     * @dev Set custom fee for a token pair
     * @param token0 First token address
     * @param token1 Second token address
     * @param fee Fee tier to set
     */
    function setCustomFee(address token0, address token1, uint24 fee) external override onlyManager validFee(fee) {
        require(token0 != address(0) && token1 != address(0), "Invalid token addresses");
        
        // Ensure consistent ordering (token0 < token1)
        if (token0 > token1) {
            (token0, token1) = (token1, token0);
        }
        
        bytes32 pairKey = keccak256(abi.encodePacked(token0, token1));
        _customFees[pairKey] = fee;
        
        emit CustomFeeSet(token0, token1, fee);
    }

    /**
     * @dev Remove custom fee for a token pair
     * @param token0 First token address
     * @param token1 Second token address
     */
    function removeCustomFee(address token0, address token1) external override onlyManager {
        require(token0 != address(0) && token1 != address(0), "Invalid token addresses");
        
        // Ensure consistent ordering (token0 < token1)
        if (token0 > token1) {
            (token0, token1) = (token1, token0);
        }
        
        bytes32 pairKey = keccak256(abi.encodePacked(token0, token1));
        require(_customFees[pairKey] != 0, "No custom fee set for this pair");
        
        delete _customFees[pairKey];
        
        emit CustomFeeRemoved(token0, token1);
    }

    // View functions

    /**
     * @dev Get managed pools
     * @return Array of managed pool addresses
     */
    function getManagedPools() external view override returns (address[] memory) {
        // Filter active pools
        uint256 activeCount = 0;
        for (uint256 i = 0; i < _poolList.length; i++) {
            if (_managedPools[_poolList[i]]) {
                activeCount++;
            }
        }

        address[] memory activePools = new address[](activeCount);
        uint256 index = 0;
        for (uint256 i = 0; i < _poolList.length; i++) {
            if (_managedPools[_poolList[i]]) {
                activePools[index] = _poolList[i];
                index++;
            }
        }

        return activePools;
    }

    /**
     * @dev Check if pool is managed
     * @param pool Address of the pool
     * @return True if pool is managed
     */
    function isPoolManaged(address pool) external view override returns (bool) {
        return _managedPools[pool];
    }

    /**
     * @dev Get NFT positions owned by this contract
     * @return Array of NFT position token IDs
     */
    function getNFTPositions() external view override returns (uint256[] memory) {
        uint256 activeCount = 0;
        for (uint256 i = 0; i < _nftPositions.length; i++) {
            if (_ownedPositions[_nftPositions[i]]) {
                activeCount++;
            }
        }

        uint256[] memory activePositions = new uint256[](activeCount);
        uint256 index = 0;
        for (uint256 i = 0; i < _nftPositions.length; i++) {
            if (_ownedPositions[_nftPositions[i]]) {
                activePositions[index] = _nftPositions[i];
                index++;
            }
        }

        return activePositions;
    }

    /**
     * @dev Get custom fee for a token pair
     * @param token0 First token address
     * @param token1 Second token address
     * @return Custom fee (0 if not set)
     */
    function getCustomFee(address token0, address token1) external view override returns (uint24) {
        // Ensure consistent ordering (token0 < token1)
        if (token0 > token1) {
            (token0, token1) = (token1, token0);
        }
        
        bytes32 pairKey = keccak256(abi.encodePacked(token0, token1));
        return _customFees[pairKey];
    }

    /**
     * @dev Get position details
     * @param tokenId NFT token ID
     * @return token0 Address of token0
     * @return token1 Address of token1
     * @return fee Pool fee tier
     * @return tickLower Lower tick
     * @return tickUpper Upper tick
     * @return liquidity Current liquidity
     */
    function getPositionDetails(uint256 tokenId) external view returns (
        address token0,
        address token1,
        uint24 fee,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    ) {
        if (!_ownedPositions[tokenId]) {
            revert PositionNotOwned(tokenId);
        }

        (, , token0, token1, fee, tickLower, tickUpper, liquidity, , , , ) = 
            INonfungiblePositionManager(nonfungiblePositionManager).positions(tokenId);
    }

    // Fee tier utility functions

    /**
     * @dev Calculate slippage multiplier (gas optimized with unchecked)
     * @return multiplier Value to multiply with amount (10000 - slippageTolerance)
     */
    function _calculateSlippageMultiplier() internal view returns (uint256 multiplier) {
        unchecked {
            // Safe: slippageTolerance is max 1000, so 10000 - 1000 = 9000 > 0
            multiplier = 10000 - slippageTolerance;
        }
    }

    /**
     * @dev Internal function to get recommended fee (gas optimized)
     * @param token0 Address of first token
     * @param token1 Address of second token
     * @return fee Recommended fee tier
     */
    function _getRecommendedFeeInternal(address token0, address token1) internal view returns (uint24 fee) {
        // Ensure consistent ordering (token0 < token1)
        if (token0 > token1) {
            (token0, token1) = (token1, token0);
        }
        
        // First, check if there's a custom fee set for this pair
        bytes32 pairKey = keccak256(abi.encodePacked(token0, token1));
        uint24 customFee = _customFees[pairKey];
        if (customFee != 0) {
            return customFee;
        }
        
        // Get TokenManager to check token support
        address tokenManagerAddress = ISoloVault(manager).tokenManagerModule();
        if (tokenManagerAddress == address(0)) {
            // Fallback to medium fee if TokenManager not available
            return MEDIUM_FEE;
        }
        
        // Check if tokens are supported in the system
        ITokenManager tokenManager = ITokenManager(tokenManagerAddress);
        bool token0Supported = tokenManager.isTokenSupported(token0);
        bool token1Supported = tokenManager.isTokenSupported(token1);
        
        if (!token0Supported || !token1Supported) {
            // Use high fee for unsupported/exotic tokens
            return HIGH_FEE;
        }
        
        // For supported tokens, use different strategies:
        // - If both tokens are in the main supported list → LOW_FEE (0.05%)
        // - Default for supported pairs → MEDIUM_FEE (0.3%)
        // - Admin can manually use ULTRA_LOW_FEE (0.01%) for stablecoin pairs via setCustomFee
        
        address[] memory supportedTokens = tokenManager.getSupportedTokens();
        
        // If we have 3+ supported tokens and both tokens are in the main list
        // assume they are major tokens, use low fee
        if (supportedTokens.length >= 3 && token0Supported && token1Supported) {
            return LOW_FEE; // 0.05% for major supported pairs
        }
        
        // Default to medium fee for other supported pairs
        return MEDIUM_FEE; // 0.3%
    }

    /**
     * @dev Get recommended fee tier for a token pair
     * @param token0 Address of first token
     * @param token1 Address of second token  
     * @return fee Recommended fee tier
     * @notice Returns appropriate fee based on supported tokens in system
     * Admin can override by specifying fee directly in function calls
     */
    function getRecommendedFee(address token0, address token1) external view override returns (uint24 fee) {
        return _getRecommendedFeeInternal(token0, token1);
    }
    
    /**
     * @dev Get fee tier description
     * @param fee Fee tier value
     * @return description Human readable description
     */
    function getFeeDescription(uint24 fee) external pure returns (string memory description) {
        if (fee == ULTRA_LOW_FEE) {
            return "0.01% - Ultra Low (Stablecoin pairs)";
        } else if (fee == LOW_FEE) {
            return "0.05% - Low (Major pairs)";
        } else if (fee == MEDIUM_FEE) {
            return "0.30% - Medium (Standard pairs)";
        } else if (fee == HIGH_FEE) {
            return "1.00% - High (Exotic pairs)";
        } else {
            return "Unknown fee tier";
        }
    }

    /**
     * @dev Get all supported fee tiers
     * @return fees Array of all supported fee tiers
     */
    function getSupportedFeeTiers() external pure returns (uint24[] memory fees) {
        fees = new uint24[](4);
        fees[0] = ULTRA_LOW_FEE;  // 0.01%
        fees[1] = LOW_FEE;        // 0.05%
        fees[2] = MEDIUM_FEE;     // 0.3%
        fees[3] = HIGH_FEE;       // 1%
    }

    // Utility functions for price/tick conversion

    /**
     * @dev Calculate tick from price ratio
     * @param priceRatio Price ratio as (token1/token0) * 2^96
     * @return tick Corresponding tick value
     * @notice priceRatio should be calculated as: (price of token1 in token0) * 2^96
     * Example: If 1 token1 = 2000 token0, priceRatio = 2000 * 2^96
     */
    function getTickFromPriceRatio(uint256 priceRatio) public pure returns (int24 tick) {
        require(priceRatio > 0, "Price ratio must be positive");
        
        // Convert to sqrtPriceX96
        uint160 sqrtPriceX96 = uint160(sqrt(priceRatio));
        
        // Calculate tick using log base 1.0001
        // tick = log_1.0001(sqrtPriceX96 / 2^96)
        // This is simplified calculation - in production, use proper math library
        if (sqrtPriceX96 >= 2**96) {
            // Price >= 1, positive tick
            uint256 ratio = sqrtPriceX96 / (2**96);
            tick = int24(int256(log2(ratio) * 14427)); // log2(1.0001) ≈ 1/14427
        } else {
            // Price < 1, negative tick
            uint256 ratio = (2**96) / sqrtPriceX96;
            tick = -int24(int256(log2(ratio) * 14427));
        }
        
        // Ensure tick is within valid range
        if (tick < -887220) tick = -887220;
        if (tick > 887220) tick = 887220;
    }

    /**
     * @dev Get tick range for specific price range
     * @param minPrice Minimum price (token1/token0)
     * @param maxPrice Maximum price (token1/token0)
     * @return tickLower Lower tick
     * @return tickUpper Upper tick
     * @notice Prices should be in wei units (e.g., if 1 token1 = 2000 token0, pass 2000e18)
     */
    function getTickRangeFromPrices(
        uint256 minPrice, 
        uint256 maxPrice
    ) external pure returns (int24 tickLower, int24 tickUpper) {
        require(minPrice < maxPrice, "Invalid price range");
        
        // Convert prices to ratios with 2^96 scaling
        uint256 minPriceRatio = minPrice * (2**96) / 1e18;
        uint256 maxPriceRatio = maxPrice * (2**96) / 1e18;
        
        tickLower = getTickFromPriceRatio(minPriceRatio);
        tickUpper = getTickFromPriceRatio(maxPriceRatio);
    }

    /**
     * @dev Simple square root function
     */
    function sqrt(uint256 x) internal pure returns (uint256) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        uint256 y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
        return y;
    }

    /**
     * @dev Optimized log2 function using bit operations
     */
    function log2(uint256 x) internal pure returns (uint256) {
        if (x == 0) return 0;
        
        uint256 result = 0;
        unchecked {
            if (x >= 2**128) { x >>= 128; result += 128; }
            if (x >= 2**64) { x >>= 64; result += 64; }
            if (x >= 2**32) { x >>= 32; result += 32; }
            if (x >= 2**16) { x >>= 16; result += 16; }
            if (x >= 2**8) { x >>= 8; result += 8; }
            if (x >= 2**4) { x >>= 4; result += 4; }
            if (x >= 2**2) { x >>= 2; result += 2; }
            if (x >= 2**1) { result += 1; }
        }
        return result;
    }

    // ERC721 Receiver implementation
    function onERC721Received(
        address,
        address,
        uint256,
        bytes calldata
    ) external pure override returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }

    /**
     * @dev Validate pool exists and has liquidity for swap
     * @param tokenIn Input token address
     * @param tokenOut Output token address  
     * @param fee Fee tier
     */
    function _validatePoolForSwap(address tokenIn, address tokenOut, uint24 fee) internal view {
        // Ensure tokens are ordered correctly for pool lookup
        address token0 = tokenIn < tokenOut ? tokenIn : tokenOut;
        address token1 = tokenIn < tokenOut ? tokenOut : tokenIn;
        
        // Check if pool exists
        address pool = IUniswapV3Factory(factory).getPool(token0, token1, fee);
        if (pool == address(0)) {
            revert PoolDoesNotExist(token0, token1, fee);
        }
        
        // Check pool has liquidity
        uint128 liquidity = IUniswapV3Pool(pool).liquidity();
        if (liquidity == 0) {
            revert PoolHasNoLiquidity(pool);
        }
    }

    /**
     * @dev Validate tick range and spacing for given fee tier
     * @param tickLower Lower tick
     * @param tickUpper Upper tick  
     * @param fee Fee tier
     */
    function _validateTicks(int24 tickLower, int24 tickUpper, uint24 fee) internal view {
        // Basic range validation
        if (tickLower >= tickUpper) revert InvalidTickRange();
        if (tickLower < -887220 || tickUpper > 887220) revert TickOutOfRange();
        
        // Tick spacing validation based on fee tier
        int24 tickSpacing = feeToTickSpacing[fee];
        if (tickSpacing == 0) revert InvalidFee(fee);
        
        if (tickLower % tickSpacing != 0) {
            revert InvalidTickSpacing(tickLower, tickSpacing);
        }
        if (tickUpper % tickSpacing != 0) {
            revert InvalidTickSpacing(tickUpper, tickSpacing);
        }
    }

    /**
     * @dev Validate swap security constraints
     * @param tokenIn Input token address
     * @param tokenOut Output token address  
     * @param amountIn Input amount
     */
    function _validateSwapSecurity(address tokenIn, address tokenOut, uint256 amountIn) internal {
        // Check minimum interval between swaps
        uint256 lastSwap = lastSwapTime[tokenIn][tokenOut];
        if (block.timestamp < lastSwap + minSwapInterval) {
            revert("Swap interval too short");
        }
        
        // Update swap time
        lastSwapTime[tokenIn][tokenOut] = block.timestamp;
        
        // Check daily volume limit
        uint256 today = block.timestamp / 86400;
        if (lastSwapDay[tokenIn] != today) {
            dailySwapVolume[tokenIn] = 0;
            lastSwapDay[tokenIn] = today;
        }
        
        // Add current swap to daily volume
        dailySwapVolume[tokenIn] += amountIn;
        
        if (dailySwapVolume[tokenIn] > maxDailySwapVolume) {
            revert("Daily swap volume exceeded");
        }
    }

    /**
     * @dev Get current daily swap volume for a token
     * @param token Token address
     * @return volume Current daily volume
     */
    function getCurrentDailyVolume(address token) external view returns (uint256 volume) {
        uint256 today = block.timestamp / 86400;
        if (lastSwapDay[token] == today) {
            volume = dailySwapVolume[token];
        } else {
            volume = 0;
        }
    }

    /**
     * @dev Check if swap is allowed based on security constraints
     * @param tokenIn Input token
     * @param tokenOut Output token
     * @param amountIn Input amount
     * @return allowed Whether swap is allowed
     * @return reason Reason if not allowed
     */
    function isSwapAllowed(
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    ) external view returns (bool allowed, string memory reason) {
        // Check interval
        uint256 lastSwap = lastSwapTime[tokenIn][tokenOut];
        if (block.timestamp < lastSwap + minSwapInterval) {
            return (false, "Minimum interval not met");
        }
        
        // Check daily volume
        uint256 today = block.timestamp / 86400;
        uint256 currentVolume = lastSwapDay[tokenIn] == today ? dailySwapVolume[tokenIn] : 0;
        
        if (currentVolume + amountIn > maxDailySwapVolume) {
            return (false, "Daily volume limit would be exceeded");
        }
        
        return (true, "");
    }

    // Emergency functions
    
    /**
     * @dev Emergency withdraw NFT position (admin only) - Send position to Treasury
     * @param tokenId NFT token ID
     * @notice NFT held by contract but represents Treasury funds, emergency sends to Treasury
     */
    function emergencyWithdrawNFT(uint256 tokenId) external onlyAdmin {
        require(_ownedPositions[tokenId], "Position not owned by this contract");
        
        // Get treasury address - NFT should go to Treasury since it represents Treasury funds
        address treasuryAddr = _getTreasuryAddress();
        require(treasuryAddr != address(0), "Treasury address not set");
        
        // Transfer NFT from contract to Treasury
        IERC721(nonfungiblePositionManager).safeTransferFrom(
            address(this),
            treasuryAddr,
            tokenId
        );
        
        // Remove from tracking
        _ownedPositions[tokenId] = false;
    }

    /**
     * @dev Get admin address from SoloVault
     * @return Address of the admin
     */
    function _getAdminAddress() private view returns (address) {
        address admin = ISoloVault(manager).admin();
        require(admin != address(0), "Admin address not set");
        return admin;
    }
}
