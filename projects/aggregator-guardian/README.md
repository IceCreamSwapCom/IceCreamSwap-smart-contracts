# aggregator-guardian

The Guard of the aggregator: the contract users and integrators approve and call. It moves the input, runs the executor named in the calldata and checks that the recipient received the promised output, so the executor never has to be trusted.

| Contract | |
|---|---|
| `AggregatorGuard.sol` | The Guard that is live today, with `AggregatorGuardAnalysis*.sol` for simulation. |
| `NordsternGuard.sol` | Its successor, not deployed yet. Final: no owner, no storage, no constructor argument, so one bytecode has one address on every chain. The payer is always the caller. |
| `NordsternIntegrationGuard.sol` | The same contract plus a caller that forwards for its users (0x AllowanceHolder), for integrators such as Matcha Meta. A contract of its own, so that what an integrator needs is never part of the Guard our own users approve. |
| `NordsternGuardLegacy.sol` | The same contract for chains without transient storage (EIP-1153) or PUSH0. Generated, do not edit. |
| `NordsternGuardAnalysis.sol`, `NordsternGuardAnalysisArbitrum.sol` | The same contract for simulation by code override: `NordsternFinance()` returns amountOut, gas used, block number and the gas used before the executor's call. Generated, do not edit. |
| `interfaces/INordsternGuard.sol` | Typed signatures and errors for explorers and tooling. |

## NordsternGuard

One entry point, `NordsternFinance()`, with packed calldata that carries only the addresses a swap needs: no first receiver when the executor pulls the input, no recipient when the payer is paid. The layout, the trade log and the security invariants are documented in the contract's header. What it adds over `AggregatorGuard`:

- **`VERSION()`** returns 2. The aggregator API and the fee tester read it from the Guard they are configured with to tell it from `AggregatorGuard`, which has no such function, and build the calldata of the Guard they find.
- **Pull.** With the pull flag the Guard moves nothing up front. The executor may call `pull(address to, uint256 amount)` while the swap runs, for up to the swap's amount in total, and the Guard moves that from the payer to `to`. A Uniswap V3 pool is then paid from the user inside its callback, and every leg of a split takes its share from the user, without the input passing through the executor.
- **Less gas.** Written in assembly. A swap logs `NordsternSwap(uint256)` with one word, `(id << 128) | uint128(amountOut)`, where the id is the 4 byte tag from the calldata: the volume tracker finds the rest of the swap in the aggregator's request by that id and the time of the swap.
- **The output is always checked.** The recipient's balance of the buy token has to grow by at least `minAmountOut`, whoever calls.

`NordsternIntegrationGuard` adds to that, and only it has it, **0x AllowanceHolder**: `AllowanceHolder.exec(operator = Guard, token, amount, target = Guard, data)` with the forwarder flag set, so a meta aggregator whose users approved AllowanceHolder can call the Guard without wrapping it in a settler. The Guard is the operator, so an unspent rest of the allowance cannot be reached by anyone. `INTEGRATION=1` deploys it.

Both are developed and tested in [AggregatorExecutorContracts](https://github.com/IceCreamSwapCom/AggregatorExecutorContracts) (`contracts/guard`, `test/guard-security.js`), because its tests need the executors, and mirrored here with that repository's `scripts/sync-guard.js`. The gas measurements against the live Guard and against 0x are in that repository's README.

**The compiler settings are part of the address.** The Guard is deployed with CREATE2 through the deterministic deployment proxy, so its address is a hash of its bytecode. `hardhat.config.ts` pins the settings (0.8.26, via IR, 1,000,000 runs, Cancun, no metadata hash) to those of AggregatorExecutorContracts; both repositories compile these sources to identical bytecode. The executors hardcode the Guard's address, so do not change the sources or the settings here without changing them there.

```bash
npx hardhat compile
DRY_RUN=1 npx hardhat run scripts/deployNordsternGuard.ts --network <chain>   # address and estimate
npx hardhat run scripts/deployNordsternGuard.ts --network <chain>
LEGACY=1 npx hardhat run scripts/deployNordsternGuard.ts --network <chain>     # chains without EIP-1153 / PUSH0
```

The Guard is final and will hold every user's approval: it needs an audit before its first deployment.
