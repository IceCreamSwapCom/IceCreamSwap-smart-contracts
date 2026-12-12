// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title AggregatorGuardAnalysisRuns
/// @notice Simulation only: never deployed. An eth_call puts this code at the Guard's address and
/// the instrumented Guard (one of the *Analysis contracts) at ANALYSIS, and so runs several
/// programs of one swap in a single call, each on the state the call started with.
///
/// A swap with a route through propAMM venues in front of its own route (executor V12) can take
/// two ways in a block, and which one is decided on chain. Both are simulated here, under the state
/// the venues quote on in the block that comes:
///
///   venue     the program that takes the venue route and reverts where a venue does not quote
///   own       the program whose venues are all asked and whose last gate refuses, so that the
///             swap's own route runs behind the gates
///   plain     the swap without a venue route, run only where the transaction will be that one:
///             a run above failed, the venue route pays less than the swap's own route, or the
///             swap's own route pays more than the venue route was planned for (maxOwnOut)
///
/// Every run is a delegatecall of this contract to itself that always reverts and carries the
/// Guard's answer out in the revert data. The revert takes back what the run wrote and what it
/// warmed (EIP-2929) and refunded, so the next run pays for every slot as a transaction of its
/// own would. Inside the run the instrumented Guard is a delegatecall as well: it runs at the
/// Guard's address with the sender of the eth_call as its caller, on the calldata the Guard would
/// get, and measures its gas itself, so what it reports is what it reports when it is called
/// directly. The two delegatecalls around it are outside that measure.
contract AggregatorGuardAnalysisRuns {
    /// Where the simulation puts the instrumented Guard's code: the last 20 bytes of
    /// keccak256("AggregatorGuardAnalysis").
    address internal constant ANALYSIS = 0x77c496029D0A632398a1757Fc9cFa298D1E658Ae;

    struct Run {
        bool ran;
        /// the Guard returned; data is then what it returned, else what it reverted with (empty
        /// where the run ran out of the gas it was given)
        bool ok;
        bytes data;
    }

    receive() external payable {}

    /// @param runGas the gas every run gets, as a transaction's limit would give it (0: all that
    /// is left)
    function simulateVenue(
        bytes calldata venueCall,
        bytes calldata ownCall,
        bytes calldata plainCall,
        uint256 maxOwnOut,
        uint256 runGas
    ) external payable returns (Run memory venue, Run memory own, Run memory plain) {
        venue = _run(venueCall, runGas);
        own = _run(ownCall, runGas);
        if (venue.ok && own.ok) {
            uint256 ownOut = _amountOut(own.data);
            if (_amountOut(venue.data) >= ownOut && ownOut <= maxOwnOut) return (venue, own, plain);
        }
        plain = _run(plainCall, runGas);
    }

    /// One program on the instrumented Guard. Always reverts, with (ok, data) of the Guard's call.
    function run(bytes calldata guardCall) external payable {
        (bool ok, bytes memory data) = ANALYSIS.delegatecall(guardCall);
        bytes memory answer = abi.encode(ok, data);
        assembly ("memory-safe") {
            revert(add(answer, 32), mload(answer))
        }
    }

    function _run(bytes calldata guardCall, uint256 runGas) private returns (Run memory r) {
        r.ran = true;
        (, bytes memory answer) = address(this).delegatecall{gas: runGas == 0 ? gasleft() : runGas}(
            abi.encodeCall(this.run, (guardCall))
        );
        // empty where run itself ran out of gas
        if (answer.length >= 96) (r.ok, r.data) = abi.decode(answer, (bool, bytes));
    }

    /// The first word of the instrumented Guard's answer.
    function _amountOut(bytes memory data) private pure returns (uint256 amountOut) {
        if (data.length < 32) return 0;
        assembly ("memory-safe") {
            amountOut := mload(add(data, 32))
        }
    }
}
