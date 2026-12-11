// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Typed view of the NordsternGuard (and of NordsternIntegrationGuard, which adds a flag
///         and no function) for explorers, ABI tooling and integrators. The Guard
///         itself answers in its fallback and reads a swap's calldata packed, as laid out in
///         NordsternGuard.sol: the swap takes no ABI arguments, everything after its selector is
///         packed bytes that an ABI encoder cannot produce. Build the calldata with the calldata
///         library, not with this interface.
interface INordsternGuard {
    /// @notice Swap. Returns what the recipient's tokenOut balance grew by. Its arguments follow
    ///         the selector packed.
    function NordsternFinance() external payable returns (uint256 amountOut);

    /// @notice Send `amount` of the running swap's tokenIn from its payer to `to`. Only the
    ///         executor of a swap that runs in pull mode can call this, for up to that swap's
    ///         amountIn in total.
    function pull(address to, uint256 amount) external;

    /// @notice 2. The AggregatorGuard before this one has no such function and answers the call
    ///         with nothing, which is how a calldata builder tells the two apart.
    function VERSION() external view returns (uint256);

    /// @notice Logged once per swap: (id << 128) | uint128(amountOut). The id is the 4 byte tag
    ///         from the calldata. Everything else about the swap is known to whoever built it.
    event NordsternSwap(uint256 idAndAmountOut);

    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    /// @notice pull() by a caller that is not the executor of a running pull mode swap, or for
    ///         more than is left of that swap's amountIn.
    error InsufficientAllowance();
    /// @notice A pull mode swap with the same executor is already running.
    error LimitInUse();
}
