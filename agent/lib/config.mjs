// Network, key files and the shop's policy. QoreChain diana TESTNET only.
import { homedir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

export const CHAIN_ID = "qorechain-diana";
export const EVM_CHAIN_ID = 9800;
export const REST = process.env.QORE_REST ?? "https://api-testnet.qore.host";
export const RPC = process.env.QORE_RPC ?? "https://rpc-testnet.qore.host";
export const EVM_RPC = process.env.QORE_EVM_RPC ?? "https://evm-testnet.qore.host";
export const EXPLORER = "https://explore.qore.network/tx/";

export const DIR = process.env.QCLERK_DIR ?? join(homedir(), ".config", "qclerk");
export const OWNER_ENV = join(DIR, "owner.env");
export const AGENT_ENV = join(DIR, "agent.env");
export const VENDORS_ENV = join(DIR, "vendors.json");
export const STATE = join(DIR, "state.json"); // deployed book address etc. (not secret)

export const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
export const RUNS = join(ROOT, "runs");

// Basu Print House, a small print shop in Kolkata, and the five vendors it pays.
// Amounts are test QOR. Caps live in PayeeBook (contract) and in the account's
// spending rule (chain), never in the prompt.
export const SHOP = "Basu Print House, Kolkata";
export const VENDORS = [
  { id: "paper", name: "Bally Paper Mart", capQor: "0.03" },
  { id: "ink", name: "Howrah Ink & Toner", capQor: "0.02" },
  { id: "power", name: "Calcutta Grid Co.", capQor: "0.025" },
  { id: "rent", name: "A. K. Ghosh (landlord)", capQor: "0.04" },
  { id: "net", name: "Salt Lake Fibre", capQor: "0.01" },
];
export const BOOK = {
  dailyCapQor: "0.5", // whole book, per UTC day
  maxPaymentsPerDay: 24,
  fundQor: "0.6", // what the owner puts in the treasury
};
// The rule on the owner account that binds the clerk key. Direct sends from the
// account (the path an injected "pay this new address" takes) are capped here.
export const CLERK_RULE = { perTxQor: "0.001", dailyQor: "0.002", hours: 24 };
