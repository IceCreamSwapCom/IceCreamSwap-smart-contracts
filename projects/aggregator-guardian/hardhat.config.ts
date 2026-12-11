import { getHardhatConfig } from "@icecreamswap/common/src/getHardhatConfig";

const config = getHardhatConfig(["0.8.26"]);

// The NordsternGuard's address is derived from its bytecode (CREATE2, see scripts/deployNordsternGuard.ts),
// so these settings are part of the address: they have to stay exactly those of
// AggregatorExecutorContracts/hardhat.config.js, where the Guard is tested. No metadata hash, so
// the bytecode does not depend on file paths or comments.
const guard = (evmVersion: string) => ({
  version: "0.8.26",
  settings: {
    optimizer: { enabled: true, runs: 1_000_000 },
    viaIR: true,
    evmVersion,
    metadata: { bytecodeHash: "none" },
  },
});

(config.solidity as any).overrides = {
  "contracts/NordsternGuard.sol": guard("cancun"),
  "contracts/NordsternIntegrationGuard.sol": guard("cancun"),
  "contracts/NordsternGuardAnalysis.sol": guard("cancun"),
  "contracts/NordsternGuardAnalysisArbitrum.sol": guard("cancun"),
  // chains without transient storage (EIP-1153) or PUSH0
  "contracts/NordsternGuardLegacy.sol": guard("paris"),
};

export default config;
