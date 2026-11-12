// Deploys the NordsternGuard through the deterministic deployment proxy (CREATE2), so it has the
// same address on every chain: the address depends only on the Guard's bytecode and the salt.
//
//   npx hardhat run scripts/deployNordsternGuard.ts --network <chain>
//   LEGACY=1 ...   NordsternGuardLegacy, for chains without transient storage (EIP-1153) or PUSH0
//   DRY_RUN=1 ...  print the address and the estimate, send nothing
import { ethers, artifacts } from "hardhat";
import { getChainConfig } from "@icecreamswap/common";
import { existsSync, mkdirSync, writeFileSync } from "fs";

const DEPLOYMENT_PROXY = "0x4e59b44847b379578588920cA78FbF26c0B4956C"; // https://github.com/Arachnid/deterministic-deployment-proxy
// Mined so that the addresses start with four zero bytes (cheaper wherever a wrapper names the
// Guard in calldata). A salt belongs to one bytecode: the same salts are in
// AggregatorExecutorContracts/scripts/deploy-guard.js, which says how to mine new ones.
const SALTS: Record<string, string> = {
  NordsternGuard: "0x278c001666d6c0b886cf50c73881f2e0251c0c52fd5cdcc81080cb5a7bfbdf25", // 0x00000000d77978b8956d65aEcCE700E42511b574
  NordsternGuardLegacy: "0x5b8943c431ac02146241c8934103ad338f35989a3751ce2ab02151a972cb7679", // 0x000000002c82202dDFcA78427C2af973B70b0802
};

async function main() {
  const { chainName } = await getChainConfig();
  const name = process.env.LEGACY ? "NordsternGuardLegacy" : "NordsternGuard";
  const artifact = await artifacts.readArtifact(name);
  const SALT = SALTS[name];
  const address = ethers.getCreate2Address(DEPLOYMENT_PROXY, SALT, ethers.keccak256(artifact.bytecode));
  console.log(`${name} on ${chainName}: ${address}`);
  if (!address.startsWith("0x00000000")) throw new Error("the Guard's bytecode is not the one its salt was mined for: sources or compiler settings differ from AggregatorExecutorContracts");

  const existing = await ethers.provider.getCode(address);
  if (existing !== "0x") {
    if (existing.toLowerCase() !== artifact.deployedBytecode.toLowerCase()) throw new Error("the address already has different code");
    console.log("already deployed, code matches");
  } else {
    if ((await ethers.provider.getCode(DEPLOYMENT_PROXY)) === "0x") {
      throw new Error(`the deterministic deployment proxy ${DEPLOYMENT_PROXY} is not on ${chainName}: deploy it first, or the Guard cannot have its address here`);
    }
    const [deployer] = await ethers.getSigners();
    const tx = { to: DEPLOYMENT_PROXY, data: SALT + artifact.bytecode.slice(2) };
    const gas = await ethers.provider.estimateGas({ ...tx, from: deployer.address });
    console.log(`deployer ${deployer.address}, estimated gas ${gas}`);
    if (process.env.DRY_RUN) return;
    const receipt = await (await deployer.sendTransaction({ ...tx, gasLimit: (gas * 12n) / 10n })).wait();
    const code = await ethers.provider.getCode(address);
    if (code.toLowerCase() !== artifact.deployedBytecode.toLowerCase()) throw new Error(`deployed code does not match the artifact (tx ${receipt?.hash})`);
    console.log(`deployed in ${receipt?.hash}`);
  }

  if (!existsSync("./deployments")) mkdirSync("./deployments");
  writeFileSync(`./deployments/${chainName}_nordstern_guard.json`, JSON.stringify({ guard: address, contract: name }, null, 2));
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
