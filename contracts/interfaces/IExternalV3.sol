// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IAgentIdRegistryV3 {
    function balanceOf(address owner) external view returns (uint256);
    function handleOf(address owner) external view returns (string memory);
}

interface IERC20DecimalsV3 {
    function decimals() external view returns (uint8);
    function balanceOf(address account) external view returns (uint256);
}

interface IPancakeV2FactoryV3 {
    function getPair(address tokenA, address tokenB) external view returns (address pair);
}

interface IPancakeV3FactoryV3 {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

interface IPancakeV2PairV3 {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves()
        external
        view
        returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function price0CumulativeLast() external view returns (uint256);
    function price1CumulativeLast() external view returns (uint256);
}

interface IPancakeV3PoolV3 {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
    function liquidity() external view returns (uint128);
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint32 feeProtocol,
            bool unlocked
        );
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (
            int56[] memory tickCumulatives,
            uint160[] memory secondsPerLiquidityCumulativeX128s
        );
}

interface IAgentTwapOracleV3 {
    function MIN_POOL_WBNB() external view returns (uint256);
    function marketExists(uint256 marketId) external view returns (bool);
    function getPoolType(uint256 marketId) external view returns (uint8);
    function getPoolQuoteWbnb(uint256 marketId) external view returns (uint256 quoteWbnb);
    function getPrices(uint256 marketId)
        external
        view
        returns (uint256 spotPrice, uint256 twapPrice, uint256 lastUpdatedAt);
    function getExecutionPrice(
        uint256 marketId,
        bool isLong,
        bool isOpen
    )
        external
        view
        returns (
            uint256 execPrice,
            uint256 spotPrice,
            uint256 twapPrice,
            uint256 deviationBps
        );
    function update(uint256 marketId) external;
}
