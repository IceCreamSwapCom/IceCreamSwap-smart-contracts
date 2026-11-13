// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Typed view of the NordsternGuard for explorers, ABI tooling and integrators. The Guard
///         itself answers in its fallback and reads a swap's calldata packed, as laid out in
///         NordsternGuard.sol: only `amountIn` is an ABI word (at offset 4, so a wrapper can patch
///         it), everything after it is packed bytes that an ABI encoder cannot produce. Build the
///         calldata with the calldata library, not with this interface.
interface INordsternGuard {
    /// @notice Swap. Returns the recipient's measured output, or with minAmountOut 0 the
    ///         executor's own unverified figure. This is the name the quotes use, so that
    ///         wallets and explorers show whose contract a user is calling.
    function NordsternFinance(uint256 amountIn) external payable returns (uint256 amountOut);

    /// @notice The same swap under a generic name: same calldata after the selector.
    function swap(uint256 amountIn) external payable returns (uint256 amountOut);

    /// @notice Spend the caller's limit on `owner`'s `token`. Only an executor inside a swap that
    ///         `owner` started in lazy mode has one. Same signature as 0x AllowanceHolder.
    function transferFrom(address token, address owner, address recipient, uint256 amount) external returns (bool);

    /// @notice Logged once per swap: (id << 128) | uint128(amountOut). The id is the 4 byte tag
    ///         from the calldata. Everything else about the swap is known to whoever built it
    ///         and is not logged.
    event Trade(uint256 idAndAmountOut);

    error Expired();
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    error InsufficientAllowance();
    /// @notice A lazy mode swap of the same payer, executor and token is already running.
    error LimitInUse();
}
