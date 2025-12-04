// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * @title IUniSwapV3
 * @dev Interface for UniSwap V3 integration module
 */
interface IUniSwapV3 {
    // Events
    event TokensSwapped(
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut
    );
    event PoolCreated(
        address indexed token0,
        address indexed token1,
        uint24 fee,
        address pool
    );
    event LiquidityAdded(
        address indexed token0,
        address indexed token1,
        uint256 amount0,
        uint256 amount1,
        uint256 tokenId
    );
    event LiquidityRemoved(uint256 indexed tokenId, uint256 liquidity);
    event FeesCollected(uint256 indexed tokenId, uint256 amount0, uint256 amount1);
    event PoolAddedToManagement(address indexed pool);
    event PoolRemovedFromManagement(address indexed pool);
    event CustomFeeSet(address indexed token0, address indexed token1, uint24 fee);
    event CustomFeeRemoved(address indexed token0, address indexed token1);

    // Operator functions
    function swapTokens(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut
    ) external returns (uint256 amountOut);

    function swapTokensWithFee(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint24 fee
    ) external returns (uint256 amountOut);

    function createPool(
        address token0,
        address token1,
        uint24 fee
    ) external returns (address pool);

    function addLiquidity(
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        uint24 fee
    ) external returns (uint256 tokenId, uint256 liquidity, uint256 amount0Used, uint256 amount1Used);

    function addLiquidityWithRange(
        address token0,
        address token1,
        uint256 amount0,
        uint256 amount1,
        int24 tickLower,
        int24 tickUpper,
        uint24 fee
    ) external returns (uint256 tokenId, uint256 liquidity, uint256 amount0Used, uint256 amount1Used);

    function increaseLiquidity(
        uint256 tokenId,
        uint256 amount0Desired,
        uint256 amount1Desired
    ) external returns (uint256 liquidity, uint256 amount0Used, uint256 amount1Used);

    function removeLiquidity(
        uint256 tokenId,
        uint256 liquidity
    ) external returns (uint256 amount0, uint256 amount1);

    function collectFees(
        uint256 tokenId
    ) external returns (uint256 amount0, uint256 amount1);

    function addPoolToManagement(address poolAddress) external;
    function removePoolFromManagement(address poolAddress) external;
    function setCustomFee(address token0, address token1, uint24 fee) external;
    function removeCustomFee(address token0, address token1) external;

    // View functions
    function getManagedPools() external view returns (address[] memory);
    function isPoolManaged(address pool) external view returns (bool);
    function getNFTPositions() external view returns (uint256[] memory);
    function getCustomFee(address token0, address token1) external view returns (uint24);
    function getRecommendedFee(address token0, address token1) external view returns (uint24);
}