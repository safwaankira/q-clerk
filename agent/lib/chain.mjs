// Keys and chain plumbing. The broadcast/onChain helpers are adapted from
// qorechain/build-before-qday workshop-2/02-pq-agent/agent.mjs (Apache-2.0).
import { readFileSync, writeFileSync, existsSync, mkdirSync, chmodSync } from "node:fs";
import { StargateClient } from "@cosmjs/stargate";
import { ed25519 } from "@noble/curves/ed25519";
import { sealKeysFromSeed } from "@qorechain/qoreseal";
import {
  EthNativeSigner, deriveUnifiedAccount, decodeAuthenticatorExecutions,
} from "@qorechain/sdk";
import { createPublicClient, createWalletClient, http, defineChain } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { CHAIN_ID, EVM_CHAIN_ID, REST, RPC, EVM_RPC, DIR, OWNER_ENV, AGENT_ENV, STATE } from "./config.mjs";

// ---------- key files (never printed, never in the repo) ----------
export const readEnv = (file) => {
  if (!existsSync(file)) throw new Error(`missing ${file}: run the init commands first (see README)`);
  return Object.fromEntries(readFileSync(file, "utf8").split("\n").filter((l) => /^[A-Z0-9_]+=/.test(l))
    .map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1).replace(/^"(.*)"$/, "$1")]));
};
export const writeSecret = (file, text) => {
  mkdirSync(DIR, { recursive: true, mode: 0o700 });
  if (existsSync(file)) throw new Error(`${file} already exists; not overwriting`);
  writeFileSync(file, text, { mode: 0o600 });
  chmodSync(file, 0o600);
};
export const readState = () => (existsSync(STATE) ? JSON.parse(readFileSync(STATE, "utf8")) : {});
export const writeState = (patch) => {
  mkdirSync(DIR, { recursive: true, mode: 0o700 });
  const s = { ...readState(), ...patch };
  writeFileSync(STATE, JSON.stringify(s, null, 2));
  return s;
};

export const owner = async () => deriveUnifiedAccount(readEnv(OWNER_ENV).QORE_MNEMONIC, 0);
export const gas = async () => deriveUnifiedAccount(readEnv(AGENT_ENV).GAS_MNEMONIC, 0);
export const clerkKey = () => {
  const sk = Uint8Array.from(Buffer.from(readEnv(AGENT_ENV).AGENT_ED25519_KEY, "hex"));
  const pk = ed25519.getPublicKey(sk);
  return { sk, pk, wallet: { publicKey: pk, async signMessage(m) { return { signature: ed25519.sign(m, sk) }; } } };
};
export const clerkSealKeys = () => sealKeysFromSeed(Uint8Array.from(Buffer.from(readEnv(AGENT_ENV).SEAL_SEED, "hex")));

// ---------- native lane ----------
export async function getJson(path) {
  const r = await fetch(`${REST}${path}`);
  return r.status === 200 ? r.json() : null;
}
export async function balanceUqor(addr) {
  const b = await getJson(`/cosmos/bank/v1beta1/balances/${addr}`);
  return BigInt(b?.balances?.find((x) => x.denom === "uqor")?.amount ?? "0");
}

/** Sign with both keys (secp256k1 + ML-DSA-87) and broadcast. mode "classical" only for PQC key registration. */
export async function broadcast(acc, messages, memo, mode = "hybrid", gasDefault = 900000) {
  const a = await getJson(`/cosmos/auth/v1beta1/accounts/${acc.cosmos}`);
  const base = a?.account?.base_account ?? a?.account ?? {};
  const signer = new EthNativeSigner(acc, { signMode: mode, rest: REST });
  const transport = await StargateClient.connect(RPC);
  const req = { chainId: CHAIN_ID, accountNumber: BigInt(base.account_number ?? 0), sequence: BigInt(base.sequence ?? 0), memo, messages };
  try {
    let gasLimit = gasDefault;
    try { const sim = await signer.simulate?.(transport, req); if (sim) gasLimit = Math.ceil(Number(sim) * 1.4); } catch { /* keep the default */ }
    const fee = { amount: [{ denom: "uqor", amount: String(Math.ceil(gasLimit * 0.15)) }], gas: String(gasLimit) };
    return await signer.signAndBroadcast(transport, { ...req, fee });
  } finally { transport.disconnect(); }
}

/** The chain's own record of a tx: code, events, and whether the hybrid ML-DSA-87 check passed. */
export async function onChain(hash) {
  for (let i = 0; i < 20; i++) {
    const t = await getJson(`/cosmos/tx/v1beta1/txs/${hash}`);
    if (t) {
      const ev = t.tx_response.events.filter((e) => e.type === "pqc_hybrid_verify")
        .map((e) => Object.fromEntries(e.attributes.map((x) => [x.key, x.value])));
      return { code: t.tx_response.code, events: t.tx_response.events, height: t.tx_response.height, hybrid: ev.some((e) => e.status === "verified") };
    }
    await new Promise((s) => setTimeout(s, 3000));
  }
  return null;
}

/** Relay one signed authenticator execution through the gas wallet and decode what the chain decided. */
export async function relayExecution(msg, memo) {
  const g = await gas();
  let res;
  try { res = await broadcast(g, [msg], memo, "hybrid", Number(process.env.QCLERK_RELAY_GAS ?? 1200000)); } catch (e) {
    return { ok: false, refusedBy: "chain (ante)", reason: String(e?.message ?? e).slice(0, 300) };
  }
  if (res.code) return { ok: false, refusedBy: "chain (tx)", reason: res.rawLog?.slice(0, 300), tx: res.transactionHash };
  const c = await onChain(res.transactionHash);
  const [x] = decodeAuthenticatorExecutions({ msgResponses: res.msgResponses ?? [], events: c?.events ?? res.events ?? [] }, [msg]);
  // Fail closed: no decoded result means we cannot claim it executed.
  if (!x) return { ok: false, refusedBy: "unknown (no execution result decoded)", reason: "check the tx in the explorer", tx: res.transactionHash };
  if (!x.success) return { ok: false, refusedBy: "chain (execution)", reason: x.reason || x.vmError || "execution failed", tx: res.transactionHash };
  return { ok: true, tx: res.transactionHash, hybrid: c?.hybrid ?? false };
}

// ---------- EVM lane (owner only, inside a scoped EVM window) ----------
export const qoreTestnet = defineChain({
  id: EVM_CHAIN_ID, name: "QoreChain diana", nativeCurrency: { name: "QOR", symbol: "QOR", decimals: 18 },
  rpcUrls: { default: { http: [EVM_RPC] } },
});
export const publicClient = () => createPublicClient({ chain: qoreTestnet, transport: http(EVM_RPC) });
export const ownerWallet = async () => {
  const o = await owner();
  return createWalletClient({ account: privateKeyToAccount(o.privateKey), chain: qoreTestnet, transport: http(EVM_RPC) });
};
