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
/// A swap is a call of NordsternFinance(uint256) or of swap(uint256): two names for the same
/// thing, the first one so that wallets and explorers show whose contract this is. Its calldata,
/// packed:
///
///   offset  size  field
///   0       4     selector
///   4       32    amountIn. A full word at a fixed offset so wrappers can patch the real amount
///                 in (0x Settler's BASIC `offset`). Ignored for native input: msg.value is used.
///   36      16    minAmountOut. 0 skips the Guard's output check (for callers that check it
///                 themselves, like a Settler); amountOut is then what the executor reports.
///   52      1     flags, see FLAG_*
///   53      4     id of the quote this swap executes. It only goes into the log, where the
///                 volume tracker uses it, together with the time of the swap, to find the
///                 request with everything else about the swap. It does not have to be unique
///                 for ever, only among the quotes that can be executed at the same time.
///   57      20    executor
///   77      4     deadline (unix seconds), only when FLAG_DEADLINE is set
///   then    2     payer offset, only when FLAG_PAYER is set: see below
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
/// FLAG_PAYER: a route that lets a pool take its input from the payer has to name the payer to
/// the executor, and whoever built the calldata may not know who will call. With this flag the
/// Guard writes the payer's address over the 20 bytes at the given offset of the payload it hands
/// to the executor (an address table entry the builder left empty), so the same calldata works
/// for any caller. The Guard itself reads the payload as it was sent.
/// FLAG_FORWARDER: the caller is an AllowanceHolder style forwarder (ERC-2771: the real sender is
/// the last 20 bytes of calldata) that was given the Guard as operator. The payer is that sender
/// and tokens move through `msg.sender.transferFrom(token, owner, recipient, amount)`.
contract NordsternGuard {
    /// @dev A swap logs `Trade(uint256 idAndAmountOut)`: the event's topic and one word,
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
    uint256 private constant FLAG_DEADLINE = 0x08;
    uint256 private constant FLAG_NO_EVENT = 0x10;
    uint256 private constant FLAG_PAYER = 0x20;

    uint256 private constant SEL_NORDSTERN_FINANCE = 0xa44efe9e; // NordsternFinance(uint256)
    uint256 private constant SEL_SWAP = 0x94b918de; // swap(uint256)
    uint256 private constant SEL_TRANSFER_FROM_4 = 0x15dacbea; // transferFrom(address,address,address,uint256), as on AllowanceHolder
    uint256 private constant SEL_EXECUTE = 0xfe0d94c1; // execute(uint256), the executor's entry point

    uint256 private constant TOPIC_TRADE = 0x6badf30381ff2dc53789e35cf0a804727de8b0f5a08600e8c78d903a42e7efd1; // Trade(uint256)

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

            // NordsternFinance(uint256), the name the quotes use, is found with one comparison;
            // then the executor's transferFrom; then the swap's other name.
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
                if iszero(eq(selector, SEL_SWAP)) { revert(0x00, 0x01) }
            }

            // ---------------------------------------------------------------------------------
            // swap
            // ---------------------------------------------------------------------------------
            let amountIn := calldataload(4)
            let head := calldataload(36) // minAmountOut(16) | flags(1) | id(4) | ...
            let minOut := shr(128, head)
            let flags := byte(16, head)
            let executor := shr(96, calldataload(57))
            let payload := 77
            if and(flags, FLAG_DEADLINE) {
                if gt(timestamp(), shr(224, calldataload(77))) {
                    mstore(0x00, 0x203d82d800000000000000000000000000000000000000000000000000000000) // Expired()
                    revert(0x00, 0x04)
                }
                payload := 81
            }
            // the two bytes of the payer offset, when there are any
            payload := add(payload, shr(4, and(flags, FLAG_PAYER)))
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
                    // A limit under this key is open: a swap of the same payer, executor and
                    // token is running further up. Writing over it, and closing it when this
                    // swap returns, would let any forwarder that names that payer take the
                    // running swap's limit away from it.
                    if tload(slot) {
                        mstore(0x00, 0xa2727dd900000000000000000000000000000000000000000000000000000000) // LimitInUse()
                        revert(0x00, 0x04)
                    }
                    amountIn := and(amountIn, LIMIT_MASK)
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

            // executor.execute(amountIn) ++ payload. The selector is ours, not the caller's.
            {
                let size := sub(calldatasize(), payload)
                mstore(0x80, shl(224, SEL_EXECUTE))
                mstore(0x84, amountIn)
                calldatacopy(0xa4, payload, size)
                if and(flags, FLAG_PAYER) {
                    // The word that ends with the 20 bytes at the payload's offset: keep its
                    // first 12 bytes, which belong to whatever comes before.
                    let at := add(0x98, shr(240, calldataload(sub(payload, 2))))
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

            if iszero(and(flags, FLAG_NO_EVENT)) {
                // Trade((id << 128) | uint128(amountOut))
                mstore(0x00, or(shl(128, and(shr(88, head), 0xffffffff)), and(amountOut, 0xffffffffffffffffffffffffffffffff)))
                log1(0x00, 0x20, TOPIC_TRADE)
            }

            mstore(0x00, amountOut)
            return(0x00, 0x20)
        }
    }
}
