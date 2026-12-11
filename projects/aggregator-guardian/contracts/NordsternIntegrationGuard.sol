// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title NordsternIntegrationGuard
/// @notice The NordsternGuard for an integrator whose users do not call it themselves: the same
///         contract, plus a caller that forwards for its users (FLAG_FORWARDER). It is deployed
///         for such integrations only (Matcha Meta through 0x AllowanceHolder); our own swaps
///         run through NordsternGuard, which has none of this and which nobody has to trust
///         with a forwarder's rules. A change an integrator asks for is made here, or in a
///         further contract like this one, never in NordsternGuard.
///
///         Like NordsternGuard, it moves the payer's input token, runs an executor, and then
///         requires that the recipient received the promised output. The executor is named by
///         the caller and is never trusted: the Guard holds no funds, gives the executor nothing
///         but a spending limit on this one swap's input, and reverts the whole transaction when
///         the output check fails.
///
/// This contract is final: no owner, no storage, no upgrade path, no chain-specific constant, so
/// the same bytecode can sit at the same address on every chain.
///
/// A swap is a call of NordsternFinance(). It takes no ABI arguments: everything after the
/// selector is packed, at fixed offsets.
///
///   offset  size  field
///   0       4     selector
///   4       1     flags, see FLAG_*
///   5       4     id of the quote this swap executes. It only goes into the log, where the
///                 volume tracker uses it to find the request with everything else about the swap.
///   9       20    executor
///   29      16    amountIn
///   45      16    minAmountOut
///   61      1     the executor's, not read here: how many addresses follow, the recipient
///                 counted whether the calldata has it or not
///   62      20    firstReceiver  only without FLAG_PULL: where the Guard pushes the input to
///           20    tokenIn
///           20    tokenOut
///           20    recipient      only with FLAG_RECIPIENT: without it the payer is paid
///                 the executor's, not read here
///
/// The two addresses most swaps do not need are not in their calldata: a swap in pull mode that
/// pays its payer has tokenIn at 62, tokenOut at 82 and the executor's bytes from 102 on.
///
/// A token of address(0) is the native coin; it comes with the call and the Guard moves nothing
/// (such a swap sets FLAG_PULL, which is what leaves firstReceiver out). Everything from offset
/// 29 on is handed to the executor behind the selector of execute(), with the recipient always
/// in its place: where the calldata leaves it out, the Guard puts the payer there. The executor
/// so finds an address table that starts with [firstReceiver,] tokenIn, tokenOut, recipient.
/// What it makes of the bytes is its own business; the Guard only requires the addresses it
/// acts on where the table above has them.
///
/// The payer is the caller. With FLAG_FORWARDER the caller is an allowance holder (0x
/// AllowanceHolder, called as `exec(operator = Guard, token, amount, target = Guard, data)`):
/// the payer is the sender it appended to the calldata (ERC-2771), and tokens move through
/// `caller.transferFrom(token, payer, to, amount)`.
///
/// The input reaches the route in one of two ways:
///   push  (default)    amountIn goes from the payer to firstReceiver before the executor runs:
///                      a pool that takes prepaid input, or the executor.
///   pull  (FLAG_PULL)  the executor may take up to amountIn from the payer while it runs, by
///                      calling pull(to, amount). This is what lets a pool that is paid inside its
///                      callback (Uniswap V3), or a pool manager, be paid straight by the payer.
///
/// What the Guard guarantees, whatever the executor does (test/guard-security.js):
///  1. A payer's tokens only move inside a swap that payer started, only that swap's tokenIn,
///     and at most amountIn of it in total.
///  2. The recipient's tokenOut balance grows by at least minAmountOut, or everything reverts.
///  3. The Guard calls nothing but: the token's transferFrom or the calling forwarder's
///     transferFrom (a call back to the caller gives an attacker nothing), balanceOf, and the
///     executor with a selector the Guard fixes, never caller-controlled bytes.
///  4. The executor's limit lives in transient storage under the executor's address. It cannot
///     be replaced while it is open (a second pull mode swap with the same executor reverts) and
///     it is gone when the swap returns.
///
/// VERSION() returns 2, as NordsternGuard's does: the calldata is the same, with one flag more.
contract NordsternIntegrationGuard {
    /// @dev Every swap logs `NordsternSwap(uint256 idAndAmountOut)`: the event's topic and one word,
    ///      (id << 128) | uint128(amountOut). amountOut is the measured growth of the recipient's
    ///      balance (truncated to 128 bits in the log only). Tokens, amountIn, recipient and the
    ///      rest are not logged: whoever built the swap knows them by its id.
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    error InsufficientAllowance();
    error LimitInUse();

    uint256 private constant GUARD_VERSION = 2;

    uint256 private constant FLAG_PULL = 1 << 248; // flags are the first byte of the header word
    uint256 private constant FLAG_FORWARDER = 2 << 248;
    uint256 private constant FLAG_RECIPIENT = 4 << 248;

    uint256 private constant SEL_NORDSTERN_FINANCE = 0xcbbed008; // NordsternFinance()
    uint256 private constant SEL_PULL = 0xf2d5d56b; // pull(address,uint256)
    uint256 private constant SEL_VERSION = 0xffa1ad74; // VERSION()

    uint256 private constant TOPIC_SWAP = 0x1b7e9e6f247f96c7bfe5c3613305ed3b4daf55be30452aefad282760180ecff2; // NordsternSwap(uint256)

    // An executor's limit, in the transient slot of the executor's address: what is left of
    // amountIn in the low bits and two marks above it. LIMIT_OPEN is set for as long as the swap
    // runs, so an open limit is never a zero word, even when it is spent. The swap's tokenIn,
    // payer and (with VIA_FORWARDER) forwarder are in the slots next to it.
    uint256 private constant LIMIT_OPEN = 1 << 255;
    uint256 private constant VIA_FORWARDER = 1 << 254;
    uint256 private constant LIMIT_MASK = (1 << 254) - 1;
    uint256 private constant SLOT_TOKEN = 1 << 160;
    uint256 private constant SLOT_PAYER = 2 << 160;
    uint256 private constant SLOT_FORWARDER = 3 << 160;

    // Everything runs in the fallback: the calldata is packed, not ABI encoded, and Solidity's
    // own dispatch would only add steps. INordsternGuard has the typed signatures.
    fallback() external payable {
        assembly {
            function bubble() {
                returndatacopy(0x00, 0x00, returndatasize())
                revert(0x00, returndatasize())
            }
            // Moves the payer's tokens: token.transferFrom(payer, to, amount), or through the
            // forwarder that called the swap, forwarder.transferFrom(token, payer, to, amount).
            // The return value is not checked: a token that returns false leaves the route
            // unpaid, and the swap fails there or at the output check.
            function move(forwarder, token, payer, to, amount) {
                switch forwarder
                case 0 {
                    mstore(0x00, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
                    mstore(0x04, payer)
                    mstore(0x24, to)
                    mstore(0x44, amount)
                    if iszero(call(gas(), token, 0, 0x00, 0x64, 0x00, 0x00)) { bubble() }
                }
                default {
                    mstore(0x00, 0x15dacbea00000000000000000000000000000000000000000000000000000000)
                    mstore(0x04, token)
                    mstore(0x24, payer)
                    mstore(0x44, to)
                    mstore(0x64, amount)
                    if iszero(call(gas(), forwarder, 0, 0x00, 0x84, 0x00, 0x00)) { bubble() }
                }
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

            if iszero(eq(selector, SEL_NORDSTERN_FINANCE)) {
                // -----------------------------------------------------------------------------
                // pull(to, amount): the executor of a running swap takes input from its payer
                // -----------------------------------------------------------------------------
                if eq(selector, SEL_PULL) {
                    let slot := caller()
                    let limit := tload(slot)
                    let amount := calldataload(0x24)
                    // A zero word: no pull mode swap is running with the caller as its executor,
                    // and then nothing is called at all, whatever the amount.
                    if or(iszero(limit), gt(amount, and(limit, LIMIT_MASK))) {
                        mstore(0x00, 0x13be252b00000000000000000000000000000000000000000000000000000000) // InsufficientAllowance()
                        revert(0x00, 0x04)
                    }
                    tstore(slot, sub(limit, amount))
                    let forwarder := 0
                    if and(limit, VIA_FORWARDER) { forwarder := tload(or(slot, SLOT_FORWARDER)) }
                    move(forwarder, tload(or(slot, SLOT_TOKEN)), tload(or(slot, SLOT_PAYER)), calldataload(0x04), amount)
                    return(0x00, 0x00)
                }

                if eq(selector, SEL_VERSION) {
                    mstore(0x00, GUARD_VERSION)
                    return(0x00, 0x20)
                }

                // Anything else, balanceOf(address) included, reverts with one byte of return
                // data: the cheapest way through AllowanceHolder's check that its target is not
                // an ERC20.
                revert(0x00, 0x01)
            }

            // ---------------------------------------------------------------------------------
            // NordsternFinance(): the swap
            // ---------------------------------------------------------------------------------
            let head := calldataload(4) // flags(1) | id(4) | executor(20) | ..
            let executor := and(shr(56, head), 0xffffffffffffffffffffffffffffffffffffffff)
            let amountIn := calldataload(29) // amountIn(16) | minAmountOut(16)
            let minAmountOut := and(amountIn, 0xffffffffffffffffffffffffffffffff)
            amountIn := shr(128, amountIn)
            // The address table: firstReceiver is only in it when the Guard pushes the input.
            let at := add(62, mul(20, iszero(and(head, FLAG_PULL))))
            let tokenIn := shr(96, calldataload(at))
            let tokenOut := shr(96, calldataload(add(at, 20)))
            at := add(at, 40) // the recipient's place in the table

            // The payer: the caller, or the sender a forwarder appended.
            let payer := caller()
            let forwarder := 0
            if and(head, FLAG_FORWARDER) {
                forwarder := caller()
                payer := shr(96, calldataload(sub(calldatasize(), 20)))
            }

            // The recipient: the payer, unless the calldata names another.
            let recipient := payer
            if and(head, FLAG_RECIPIENT) { recipient := shr(96, calldataload(at)) }

            // pull mode: the executor's limit is open while it runs
            let pulls := mul(iszero(iszero(tokenIn)), and(head, FLAG_PULL))
            if tokenIn {
                switch pulls
                case 0 { move(forwarder, tokenIn, payer, shr(96, calldataload(62)), amountIn) }
                default {
                    // A limit of this executor is open: a swap further up is running with it.
                    // Writing over that limit, and closing it when this swap returns, would
                    // take it away from the swap it belongs to.
                    if tload(executor) {
                        mstore(0x00, 0xa2727dd900000000000000000000000000000000000000000000000000000000) // LimitInUse()
                        revert(0x00, 0x04)
                    }
                    tstore(or(executor, SLOT_TOKEN), tokenIn)
                    tstore(or(executor, SLOT_PAYER), payer)
                    switch forwarder
                    case 0 { tstore(executor, or(amountIn, LIMIT_OPEN)) }
                    default {
                        tstore(or(executor, SLOT_FORWARDER), forwarder)
                        tstore(executor, or(amountIn, or(LIMIT_OPEN, VIA_FORWARDER)))
                    }
                }
            }

            let amountOut := balanceOf(tokenOut, recipient)

            // executor.execute(), with the calldata from amountIn on behind the selector. The
            // selector is ours, not the caller's.
            {
                let size := sub(calldatasize(), 29)
                mstore(0x80, 0x6146195400000000000000000000000000000000000000000000000000000000) // execute()
                switch and(head, FLAG_RECIPIENT)
                case 0 {
                    // the payer takes the recipient's place in the table
                    let before := sub(at, 29)
                    calldatacopy(0x84, 29, before)
                    mstore(add(0x84, before), shl(96, payer))
                    calldatacopy(add(0x98, before), at, sub(calldatasize(), at))
                    size := add(size, 20)
                }
                default { calldatacopy(0x84, 29, size) }
                if iszero(call(gas(), executor, callvalue(), 0x80, add(size, 0x04), 0x00, 0x00)) { bubble() }
            }

            if pulls { tstore(executor, 0) }

            // What the recipient's balance grew by. Input pulled from a recipient that is also
            // the payer, in the token it is paid in, is not added back: such a swap is counted
            // short, never long (a route from a token to itself pushes its input).
            {
                let balanceAfter := balanceOf(tokenOut, recipient)
                amountOut := mul(gt(balanceAfter, amountOut), sub(balanceAfter, amountOut))
            }
            if lt(amountOut, minAmountOut) {
                mstore(0x00, 0x2c19b8b800000000000000000000000000000000000000000000000000000000) // InsufficientOutput(uint256,uint256)
                mstore(0x04, amountOut)
                mstore(0x24, minAmountOut)
                revert(0x00, 0x44)
            }

            // NordsternSwap((id << 128) | uint128(amountOut))
            mstore(0x00, or(shl(128, and(shr(216, head), 0xffffffff)), and(amountOut, 0xffffffffffffffffffffffffffffffff)))
            log1(0x00, 0x20, TOPIC_SWAP)

            mstore(0x00, amountOut)
            return(0x00, 0x20)
        }
    }
}
