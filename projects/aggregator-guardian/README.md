# aggregator-guardian

The Guard of the aggregator: the contract users and integrators approve and call. It moves the input, runs the executor named in the calldata and checks that the recipient received the promised output, so the executor never has to be trusted.

| Contract | |
|---|---|
| `AggregatorGuard.sol` | The Guard that is live today, with `AggregatorGuardAnalysis*.sol` for simulation. |
| `NordsternGuard.sol` | Its successor, not deployed yet. Final: no owner, no storage, no constructor argument, so one bytecode has one address on every chain. |
| `NordsternGuardLegacy.sol` | The same contract for chains without transient storage (EIP-1153) or PUSH0. Generated, do not edit. |
| `NordsternGuardAnalysis.sol`, `NordsternGuardAnalysisArbitrum.sol` | The same contract for simulation by code override: `swap` returns amountOut, gas used and block number. Generated, do not edit. |
| `interfaces/INordsternGuard.sol` | Typed signatures and errors for explorers and tooling. |

## NordsternGuard

The calldata layout, funding modes, trade log and security invariants are documented in the contract's header. What it adds over `AggregatorGuard`:

- **0x AllowanceHolder.** `AllowanceHolder.exec(operator, token, amount, target = Guard, data)` works with the executor or the Guard as operator, so a meta aggregator whose users approved AllowanceHolder can call the Guard without wrapping it in a settler.
- **Lazy funding.** The executor may pull the input from the payer while it runs, up to the swap's amount, through `transferFrom(token, owner, recipient, amount)` (AllowanceHolder's signature). A Uniswap V3 pool is then paid from the user inside its callback, without the input passing through the executor.
- **A patchable amount.** `amountIn` is a full word at calldata offset 4.
- **Less gas.** Written in assembly; the output check can be waived by a caller that checks it itself. A swap logs `Trade(uint256)` with one word, `(id << 128) | uint128(amountOut)`, where the id is the 4 byte tag from the calldata: the volume tracker finds the rest of the swap in the aggregator's request by that id and the time of the swap.
- **A name.** A swap is `NordsternFinance(uint256)`, which is what wallets and explorers show; `swap(uint256)` is the same call under a generic name.

It is developed and tested in [AggregatorExecutorContracts](https://github.com/IceCreamSwapCom/AggregatorExecutorContracts) (`contracts/guard`, `test/guard-security.js`), because its tests need the executors, and mirrored here with that repository's `scripts/sync-guard.js`. The gas measurements against the live Guard and against 0x are in that repository's README.

**The compiler settings are part of the address.** The Guard is deployed with CREATE2 through the deterministic deployment proxy, so its address is a hash of its bytecode. `hardhat.config.ts` pins the settings (0.8.26, via IR, 1,000,000 runs, Cancun, no metadata hash) to those of AggregatorExecutorContracts; both repositories compile these sources to identical bytecode. The executors hardcode the Guard's address, so do not change the sources or the settings here without changing them there.

```bash
npx hardhat compile
DRY_RUN=1 npx hardhat run scripts/deployNordsternGuard.ts --network <chain>   # address and estimate
npx hardhat run scripts/deployNordsternGuard.ts --network <chain>
LEGACY=1 npx hardhat run scripts/deployNordsternGuard.ts --network <chain>     # chains without EIP-1153 / PUSH0
```

The Guard is final and will hold every user's approval: it needs an audit before its first deployment.
