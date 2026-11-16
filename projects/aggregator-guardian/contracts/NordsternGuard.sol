// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title NordsternGuard
/// @notice The one contract users and integrators approve and call. It moves the caller's input
///         token, runs an arbitrary executor, and then checks that the recipient received the
///         promised output. The executor is named by the caller and is never trusted: the Guard
///         holds no funds, grants the executor nothing but a spending limit on this one swap's
///         input, and reverts the whole transaction when the output check fails.
///
/// This contract is final: no owner, no storage, no upgrade path, no chain-specific constant, so
/// the same bytecode can sit at the same address on every chain.
///
/// Security invariants (each one is enforced below and covered by test/guard-security.js):
///  1. `token.transferFrom(owner, ..)` is only ever called with `owner == msg.sender` of the
///     swap that authorised it, for that swap's `tokenIn`, and for at most `amountIn` in total.
///  2. The only other calls the Guard makes are: the executor with a selector the Guard fixes
///     (never caller-controlled bytes, so the Guard cannot be steered into calling an ERC20), a
///     `balanceOf` staticcall, and `transferFrom(token, owner, to, amount)` on the forwarder that
///     called it (a call back to msg.sender grants an attacker nothing).
///  3. With `minAmountOut > 0` the recipient's `tokenOut` balance grows by at least that much, or
///     everything reverts, whatever the executor did.
///  4. The spending limit the executor gets in lazy mode lives in transient storage, is keyed by
///     (executor, owner, token) and is cleared before the swap returns. While it is open nobody
///     can replace it (a second swap under the same key reverts), and without an open limit
///     transferFrom() moves nothing, not even a zero amount.
///
/// A swap is a call of NordsternFinance(). The function takes no ABI arguments: everything
/// after the selector is packed, at fixed offsets.
///
///   offset  size  field
///   0       4     selector
///   4       16    amountIn. Ignored for native input: msg.value is used.
///   20      16    minAmountOut. 0 skips the Guard's output check (for callers that check it
///                 themselves); amountOut is then what the executor reports.
///   36      1     flags, see FLAG_*
///   37      4     id of the quote this swap executes. It only goes into the log, where the
///                 volume tracker uses it, together with the time of the swap, to find the
///                 request with everything else about the swap. It does not have to be unique
///                 for ever, only among the quotes that can be executed at the same time.
///   41      20    executor
///   61      4     deadline (unix seconds), 0 for none
///   65      2     payer offset, 0 for none: see below
///   67      1     the executor's, not read here
///   68      20    recipient
///   88      20    tokenOut
///   108     20    tokenIn
///   128     20    firstReceiver, only read in push mode
///   148           the executor's, not read here
///
/// A token of address(0) is the native coin. Everything from offset 67 on is the executor's
/// data: it is handed to the executor as it is, behind `execute(uint256)`'s selector and the
/// effective amountIn as one word. What the executor makes of it is the executor's business; the
/// Guard only requires that the four addresses it acts on stand where the table above has them.
///
/// Funding modes (flags bits 0-1):
///   0  none   the Guard moves nothing: native input, an executor that was given its own
///             allowance (AllowanceHolder.exec with the executor as operator), or prefunded.
///   1  push   before the executor runs, amountIn goes from the payer straight to firstReceiver
///             (a pool that takes prepaid input, or the executor).
///   2  lazy   the executor may pull up to amountIn from the payer while it runs, by calling
///             transferFrom(token, owner, recipient, amount) on the Guard. Same signature as 0x
///             AllowanceHolder, so the executor uses one code path for both. This is what lets a
///             Uniswap V3 style pool be paid inside its callback, straight from the user.
/// Payer offset: a route that lets a pool take its input from the payer has to name the payer to
/// the executor, and whoever built the calldata may not know who will call. With an offset that
/// is not 0 the Guard writes the payer's address over the 20 bytes at that offset of the data it
/// hands to the executor (counted from calldata offset 67; a place the builder left empty), so
/// the same calldata works for any caller. The Guard itself reads the calldata as it was sent.
/// FLAG_FORWARDER: the caller is an AllowanceHolder style forwarder (ERC-2771: the real sender is
/// the last 20 bytes of calldata) that was given the Guard as operator. The payer is that sender
/// and tokens move through `msg.sender.transferFrom(token, owner, recipient, amount)`.
contract NordsternGuard {
    /// @dev Every swap logs `NordsternSwap(uint256 idAndAmountOut)`: the event's topic and one word,
    ///        zero(12) | id(4) | amountOut(16)       i.e. (id << 128) | uint128(amountOut)
    ///      amountOut is the measured balance change of the recipient, or, when minAmountOut was
    ///      0, the figure the executor reported (unverified). An amount above uint128 is
    ///      truncated in the log only. Tokens, amountIn, recipient and the rest are not logged:
    ///      whoever built the swap knows them by its id.
    error Expired();
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    error InsufficientAllowance();
    error LimitInUse();

    uint256 private constant FLAG_FUNDING_MASK = 0x03; // 1 = push, 2 = lazy
    uint256 private constant FLAG_FORWARDER = 0x04;

    uint256 private constant SEL_NORDSTERN_FINANCE = 0xcbbed008; // NordsternFinance()
    uint256 private constant SEL_TRANSFER_FROM_4 = 0x15dacbea; // transferFrom(address,address,address,uint256), as on AllowanceHolder
    uint256 private constant SEL_EXECUTE = 0xfe0d94c1; // execute(uint256), the executor's entry point

    uint256 private constant TOPIC_SWAP = 0x1b7e9e6f247f96c7bfe5c3613305ed3b4daf55be30452aefad282760180ecff2; // NordsternSwap(uint256)

    // A stored spending limit: the amount left in the low 254 bits and two marks above it.
    // LIMIT_OPEN is set for as long as the swap runs, so an open limit is never a zero word, even
    // when it is spent. VIA_FORWARDER: the tokens move through a forwarder, whose address is in the
    // next transient slot.
    uint256 private constant VIA_FORWARDER = 1 << 255;
    uint256 private constant LIMIT_OPEN = 1 << 254;
    uint256 private constant LIMIT_MASK = (1 << 254) - 1;

    // Everything runs in the fallback: the calldata is packed, not ABI encoded, and Solidity's
    // own dispatch would only add steps. INordsternGuard carries the typed signatures for
    // explorers and tooling.
    fallback() external payable {
        assembly {
            function bubble() {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
            // keccak256(operator ++ owner ++ token), the same key AllowanceHolder uses
            function limitSlot(operator, owner, token) -> slot {
                mstore(0x28, token)
                mstore(0x14, owner)
                mstore(0x00, operator)
                slot := keccak256(0x0c, 0x3c)
            }
            // token.transferFrom(owner, to, amount). The return value is not checked: a token that
            // returns false leaves the pool unpaid, and the swap fails at the pool or at the output
            // check.
            function erc20TransferFrom(token, owner, to, amount) {
                mstore(0x00, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, owner)
                mstore(0x24, to)
                mstore(0x44, amount)
                if iszero(call(gas(), token, 0, 0x00, 0x64, 0x00, 0x00)) { bubble() }
            }
            // forwarder.transferFrom(token, owner, to, amount)
            function forwarderTransferFrom(forwarder, token, owner, to, amount) {
                mstore(0x00, 0x15dacbea00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, token)
                mstore(0x24, owner)
                mstore(0x44, to)
                mstore(0x64, amount)
                if iszero(call(gas(), forwarder, 0, 0x00, 0x84, 0x00, 0x00)) { bubble() }
            }
            function balanceOf(token, account) -> bal {
                switch token
                case 0 { bal := balance(account) }
                default {
                    mstore(0x00, 0x70a0823100000000000000000000000000000000000000000000000000000000)
                    mstore(0x04, account)
                    if iszero(staticcall(gas(), token, 0x00, 0x24, 0x00, 0x20)) { bubble() }
                    if lt(returndatasize(), 0x20) { revert(0x00, 0x00) }
                    bal := mload(0x00)
                }
            }

            let selector := shr(224, calldataload(0))

            // The swap is found with one comparison; then the executor's transferFrom.
            if iszero(eq(selector, SEL_NORDSTERN_FINANCE)) {
                // -----------------------------------------------------------------------------
                // transferFrom(token, owner, recipient, amount): the executor spending its limit
                // -----------------------------------------------------------------------------
                if eq(selector, SEL_TRANSFER_FROM_4) {
                    let token := shr(96, shl(96, calldataload(0x04)))
                    let owner := shr(96, shl(96, calldataload(0x24)))
                    let to := shr(96, shl(96, calldataload(0x44)))
                    let amount := calldataload(0x64)

                    let slot := limitSlot(caller(), owner, token)
                    let limit := tload(slot)
                    let marks := and(limit, not(LIMIT_MASK))
                    limit := and(limit, LIMIT_MASK)
                    // No marks: no swap of this owner is running with the caller as its executor,
                    // and then nothing is called at all, whatever the amount.
                    if or(callvalue(), or(iszero(marks), gt(amount, limit))) {
                        mstore(0x00, 0x13be252b00000000000000000000000000000000000000000000000000000000) // InsufficientAllowance()
                        revert(0x00, 0x04)
                    }
                    tstore(slot, or(sub(limit, amount), marks))

                    switch and(marks, VIA_FORWARDER)
                    case 0 { erc20TransferFrom(token, owner, to, amount) }
                    default { forwarderTransferFrom(tload(add(slot, 1)), token, owner, to, amount) }

                    mstore(0x00, 1)
                    return(0x00, 0x20)
                }

                // Anything else, balanceOf(address) included, reverts with one byte of return
                // data: the cheapest way through AllowanceHolder's check that its target is not
                // an ERC20.
                revert(0x00, 0x01)
            }

            // ---------------------------------------------------------------------------------
            // swap
            // ---------------------------------------------------------------------------------
            let amountIn := calldataload(4) // amountIn(16) | minAmountOut(16)
            let minOut := and(amountIn, 0xffffffffffffffffffffffffffffffff)
            amountIn := shr(128, amountIn)
            // flags(1) | id(4) | executor(20) | deadline(4) | payer offset(2) | 1 byte of the executor's
            let head := calldataload(36)
            let flags := byte(0, head)
            let executor := and(shr(56, head), 0xffffffffffffffffffffffffffffffffffffffff)
            {
                let deadline := and(shr(24, head), 0xffffffff)
                if deadline {
                    if gt(timestamp(), deadline) {
                        mstore(0x00, 0x203d82d800000000000000000000000000000000000000000000000000000000) // Expired()
                        revert(0x00, 0x04)
                    }
                }
            }
            let recipient := shr(96, calldataload(68))
            let tokenOut := shr(96, calldataload(88))
            let tokenIn := shr(96, calldataload(108))

            // The payer: the caller, or the sender an AllowanceHolder style forwarder appended.
            let payer := caller()
            if and(flags, FLAG_FORWARDER) { payer := shr(96, calldataload(sub(calldatasize(), 20))) }

            let slot := 0
            switch tokenIn
            case 0 { amountIn := callvalue() }
            default {
                switch and(flags, FLAG_FUNDING_MASK)
                case 1 {
                    // push
                    let firstReceiver := shr(96, calldataload(128))
                    switch and(flags, FLAG_FORWARDER)
                    case 0 { erc20TransferFrom(tokenIn, payer, firstReceiver, amountIn) }
                    default { forwarderTransferFrom(caller(), tokenIn, payer, firstReceiver, amountIn) }
                }
                case 2 {
                    // lazy: a spending limit for this executor, on this payer's tokenIn
                    slot := limitSlot(executor, payer, tokenIn)
                    // A limit under this key is open: a swap of the same payer, executor and
                    // token is running further up. Writing over it, and closing it when this
                    // swap returns, would let any forwarder that names that payer take the
                    // running swap's limit away from it.
                    if tload(slot) {
                        mstore(0x00, 0xa2727dd900000000000000000000000000000000000000000000000000000000) // LimitInUse()
                        revert(0x00, 0x04)
                    }
                    switch and(flags, FLAG_FORWARDER)
                    case 0 { tstore(slot, or(amountIn, LIMIT_OPEN)) }
                    default {
                        tstore(slot, or(amountIn, or(LIMIT_OPEN, VIA_FORWARDER)))
                        tstore(add(slot, 1), caller())
                    }
                }
            }

            let balanceBefore := 0
            if minOut { balanceBefore := balanceOf(tokenOut, recipient) }

            // executor.execute(amountIn) ++ the executor's data. The selector is ours, not the
            // caller's.
            {
                let size := sub(calldatasize(), 67)
                mstore(0x80, shl(224, SEL_EXECUTE))
                mstore(0x84, amountIn)
                calldatacopy(0xa4, 67, size)
                let payerOffset := and(shr(8, head), 0xffff)
                if payerOffset {
                    // The word that ends with the 20 bytes at that offset: keep its first 12
                    // bytes, which belong to whatever comes before.
                    let at := add(0x98, payerOffset)
                    mstore(at, or(and(mload(at), not(0xffffffffffffffffffffffffffffffffffffffff)), payer))
                }
                if iszero(call(gas(), executor, callvalue(), 0x80, add(size, 0x24), 0x00, 0x00)) { bubble() }
            }

            // Unverified figure from the executor; only used when the caller waived the check.
            let amountOut := 0
            if gt(returndatasize(), 0x1f) {
                returndatacopy(0x00, 0x00, 0x20)
                amountOut := mload(0x00)
            }

            if slot {
                // Close the spending limit. How much of it was taken matters to one check
                // only, below: a swap whose input and output are the same token.
                if eq(tokenIn, tokenOut) { amountIn := sub(amountIn, and(tload(slot), LIMIT_MASK)) }
                tstore(slot, 0)
            }

            if minOut {
                let balanceAfter := balanceOf(tokenOut, recipient)
                // A lazy pull that left the recipient's own balance of the same token is part
                // of what the swap has to bring back.
                if slot { if eq(tokenIn, tokenOut) { if eq(payer, recipient) { balanceAfter := add(balanceAfter, amountIn) } } }
                amountOut := 0
                if gt(balanceAfter, balanceBefore) { amountOut := sub(balanceAfter, balanceBefore) }
                if lt(amountOut, minOut) {
                    mstore(0x00, 0x2c19b8b800000000000000000000000000000000000000000000000000000000) // InsufficientOutput(uint256,uint256)
                    mstore(0x04, amountOut)
                    mstore(0x24, minOut)
                    revert(0x00, 0x44)
                }
            }

            // NordsternSwap((id << 128) | uint128(amountOut)), on every swap
            mstore(0x00, or(shl(128, and(shr(216, head), 0xffffffff)), and(amountOut, 0xffffffffffffffffffffffffffffffff)))
            log1(0x00, 0x20, TOPIC_SWAP)

            mstore(0x00, amountOut)
            return(0x00, 0x20)
        }
    }
}
