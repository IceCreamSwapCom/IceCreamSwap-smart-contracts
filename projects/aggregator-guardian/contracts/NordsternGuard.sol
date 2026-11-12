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
///     swap() that authorised it, for that swap's `tokenIn`, and for at most `amountIn` in total.
///  2. The only other calls the Guard makes are: the executor with a selector the Guard fixes
///     (never caller-controlled bytes, so the Guard cannot be steered into calling an ERC20), a
///     `balanceOf` staticcall, and `transferFrom(token, owner, to, amount)` on the forwarder that
///     called it (a call back to msg.sender grants an attacker nothing).
///  3. With `minAmountOut > 0` the recipient's `tokenOut` balance grows by at least that much, or
///     everything reverts, whatever the executor did.
///  4. The spending limit the executor gets in lazy mode lives in transient storage, is keyed by
///     (executor, owner, token) and is cleared before swap() returns.
///
/// swap() calldata, packed:
///
///   offset  size  field
///   0       4     selector, swap(uint256)
///   4       32    amountIn. A full word at a fixed offset so wrappers can patch the real amount
///                 in (0x Settler's BASIC `offset`). Ignored for native input: msg.value is used.
///   36      16    minAmountOut. 0 skips the Guard's output check (for callers that check it
///                 themselves, like a Settler); amountOut is then what the executor reports.
///   52      1     flags, see FLAG_*
///   53      2     id, a tracking tag that only goes into the event
///   55      20    executor
///   75      4     deadline (unix seconds), only when FLAG_DEADLINE is set
///   then          executor payload, forwarded verbatim. It starts with the executor's address
///                 table, whose first entries the Guard reads too:
///                   count(1) | recipient | tokenOut | tokenIn | firstReceiver | ...
///                 A token of address(0) is the native coin. firstReceiver is only read in push
///                 mode.
///
/// The executor is called with `execute(uint256)`'s selector, the effective amountIn as one word,
/// then the payload.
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
/// FLAG_FORWARDER: the caller is an AllowanceHolder style forwarder (ERC-2771: the real sender is
/// the last 20 bytes of calldata) that was given the Guard as operator. The payer is that sender
/// and tokens move through `msg.sender.transferFrom(token, owner, recipient, amount)`.
contract NordsternGuard {
    /// @dev Logged without ABI encoding to keep it cheap, as LOG1 with topic0 = TRADE_TOPIC and
    ///      95 bytes of data:
    ///        id(2) | flags(1) | recipient(20) | tokenIn(20) | tokenOut(20) | amountIn(16) | amountOut(16)
    ///      amountIn is what was actually taken in lazy mode. amountOut is the measured balance
    ///      change of the recipient, or, when minAmountOut was 0, the figure the executor
    ///      reported (unverified). Amounts above uint128 are truncated in the event only.
    ///      TRADE_TOPIC = keccak256("NordsternTrade")
    ///                  = 0xed72b82ab76be3b1ddd0e28432fcfd562a54c85c41725befe662bdf0c729bb3b
    error Expired();
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    error InsufficientAllowance();

    uint256 private constant FLAG_FUNDING_MASK = 0x03; // 1 = push, 2 = lazy
    uint256 private constant FLAG_FORWARDER = 0x04;
    uint256 private constant FLAG_DEADLINE = 0x08;
    uint256 private constant FLAG_NO_EVENT = 0x10;

    uint256 private constant SEL_SWAP = 0x94b918de; // swap(uint256)
    uint256 private constant SEL_TRANSFER_FROM_4 = 0x15dacbea; // transferFrom(address,address,address,uint256), as on AllowanceHolder
    uint256 private constant SEL_EXECUTE = 0xfe0d94c1; // execute(uint256), the executor's entry point

    // Top bit of a stored spending limit: the tokens move through a forwarder, whose address is in
    // the next transient slot.
    uint256 private constant VIA_FORWARDER = 1 << 255;

    // Everything runs in the fallback: the calldata is packed, not ABI encoded, and a second
    // external function would only add a dispatch step. INordsternGuard carries the typed
    // signatures for explorers and tooling.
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

            // ---------------------------------------------------------------------------------
            // swap
            // ---------------------------------------------------------------------------------
            if eq(selector, SEL_SWAP) {
                let amountIn := calldataload(4)
                let head := calldataload(36) // minAmountOut(16) | flags(1) | id(2) | ...
                let minOut := shr(128, head)
                let flags := byte(16, head)
                let executor := shr(96, calldataload(55))
                let payload := 75
                if and(flags, FLAG_DEADLINE) {
                    if gt(timestamp(), shr(224, calldataload(75))) {
                        mstore(0x00, 0x203d82d800000000000000000000000000000000000000000000000000000000) // Expired()
                        revert(0x00, 0x04)
                    }
                    payload := 79
                }
                let recipient := shr(96, calldataload(add(payload, 1)))
                let tokenOut := shr(96, calldataload(add(payload, 21)))
                let tokenIn := shr(96, calldataload(add(payload, 41)))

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
                        let firstReceiver := shr(96, calldataload(add(payload, 61)))
                        switch and(flags, FLAG_FORWARDER)
                        case 0 { erc20TransferFrom(tokenIn, payer, firstReceiver, amountIn) }
                        default { forwarderTransferFrom(caller(), tokenIn, payer, firstReceiver, amountIn) }
                    }
                    case 2 {
                        // lazy: a spending limit for this executor, on this payer's tokenIn
                        slot := limitSlot(executor, payer, tokenIn)
                        amountIn := and(amountIn, not(VIA_FORWARDER))
                        switch and(flags, FLAG_FORWARDER)
                        case 0 { tstore(slot, amountIn) }
                        default {
                            tstore(slot, or(amountIn, VIA_FORWARDER))
                            tstore(add(slot, 1), caller())
                        }
                    }
                }

                let balanceBefore := 0
                if minOut { balanceBefore := balanceOf(tokenOut, recipient) }

                // executor.execute(amountIn) ++ payload. The selector is ours, not the caller's.
                {
                    let size := sub(calldatasize(), payload)
                    mstore(0x80, shl(224, SEL_EXECUTE))
                    mstore(0x84, amountIn)
                    calldatacopy(0xa4, payload, size)
                    if iszero(call(gas(), executor, callvalue(), 0x80, add(size, 0x24), 0x00, 0x00)) { bubble() }
                }

                // Unverified figure from the executor; only used when the caller waived the check.
                let amountOut := 0
                if gt(returndatasize(), 0x1f) {
                    returndatacopy(0x00, 0x00, 0x20)
                    amountOut := mload(0x00)
                }

                if slot {
                    // Close the spending limit and learn how much was actually taken.
                    let rest := and(tload(slot), not(VIA_FORWARDER))
                    tstore(slot, 0)
                    amountIn := sub(amountIn, rest)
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

                if iszero(and(flags, FLAG_NO_EVENT)) {
                    // id(2) flags(1) recipient(20) tokenIn(20) tokenOut(20) amountIn(16) amountOut(16).
                    // Written back to front: each mstore's left padding lands on bytes the next
                    // field overwrites, which also truncates the amounts to 16 bytes.
                    mstore(63, amountOut) // bytes 79..94
                    mstore(47, amountIn) // bytes 63..78
                    mstore(31, tokenOut) // bytes 43..62
                    mstore(11, tokenIn) // bytes 23..42
                    // bytes 0..31: id, flags, recipient and the first 9 bytes of tokenIn again
                    mstore(0, or(or(shl(240, shr(104, head)), shl(232, flags)), or(shl(72, recipient), shr(88, tokenIn))))
                    log1(0, 95, 0xed72b82ab76be3b1ddd0e28432fcfd562a54c85c41725befe662bdf0c729bb3b)
                }

                mstore(0x00, amountOut)
                return(0x00, 0x20)
            }

            // ---------------------------------------------------------------------------------
            // transferFrom(token, owner, recipient, amount): the executor spending its limit
            // ---------------------------------------------------------------------------------
            if eq(selector, SEL_TRANSFER_FROM_4) {
                let token := shr(96, shl(96, calldataload(0x04)))
                let owner := shr(96, shl(96, calldataload(0x24)))
                let to := shr(96, shl(96, calldataload(0x44)))
                let amount := calldataload(0x64)

                let slot := limitSlot(caller(), owner, token)
                let limit := tload(slot)
                let viaForwarder := and(limit, VIA_FORWARDER)
                limit := and(limit, not(VIA_FORWARDER))
                if or(callvalue(), gt(amount, limit)) {
                    mstore(0x00, 0x13be252b00000000000000000000000000000000000000000000000000000000) // InsufficientAllowance()
                    revert(0x00, 0x04)
                }
                tstore(slot, or(sub(limit, amount), viaForwarder))

                switch viaForwarder
                case 0 { erc20TransferFrom(token, owner, to, amount) }
                default { forwarderTransferFrom(tload(add(slot, 1)), token, owner, to, amount) }

                mstore(0x00, 1)
                return(0x00, 0x20)
            }

            // Anything else, balanceOf(address) included, reverts with one byte of return data:
            // the cheapest way through AllowanceHolder's check that its target is not an ERC20.
            revert(0x00, 0x01)
        }
    }
}
