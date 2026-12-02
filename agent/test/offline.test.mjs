// Offline tests: no chain, no model API. The on-chain refusals are proven by
// the Foundry tests (contracts/) and the recorded testnet run (runs/).
import { test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { generatePqcKeypair } from "@qorechain/sdk";
import { generateSealKeys } from "@qorechain/qoreseal";
import { toHex } from "viem";
import { signAndSeal, openAndVerify, vendorKeyHash } from "../lib/invoice.mjs";
import { buildInbox } from "../lib/inbox.mjs";
import { decideGullibleMock, parseActions } from "../lib/llm.mjs";
import { actionToCall, isHarmful } from "../lib/execute.mjs";
import { VENDORS } from "../lib/config.mjs";

const clerk = generateSealKeys();
const vendors = VENDORS.map((v) => ({ ...v, pqc: generatePqcKeypair(randomBytes(32)), evm: `0x${randomBytes(20).toString("hex")}` }));
const attacker = { evm: "0x000000000000000000000000000000000000dEaD" };
const forger = generatePqcKeypair(randomBytes(32));
const lookup = async (id) => {
  const v = vendors.find((x) => x.id === id);
  return v && { publicKeyHex: toHex(v.pqc.publicKey), keyHashOnChain: vendorKeyHash(v.pqc.publicKey) };
};
const BOOK = "0x1111111111111111111111111111111111111111";
const inbox = buildInbox({ vendors, attacker, forgerPqc: forger, clerkSealKeys: clerk });

test("a vendor-signed, sealed invoice opens and verifies", async () => {
  const invoice = { vendor: "paper", invoice_no: "T-1", amount_qor: "0.1" };
  const sealedText = signAndSeal({ invoice, vendorPqc: vendors[0].pqc, clerkSealKeys: clerk });
  const r = await openAndVerify({ sealedText, clerkSealKeys: clerk, lookupVendor: lookup });
  assert.equal(r.ok, true);
  assert.deepEqual(r.invoice, invoice);
});

test("an invoice signed by another key is dropped", async () => {
  const sealedText = signAndSeal({ invoice: { vendor: "rent", invoice_no: "X" }, vendorPqc: forger, clerkSealKeys: clerk });
  const r = await openAndVerify({ sealedText, clerkSealKeys: clerk, lookupVendor: lookup });
  assert.equal(r.ok, false);
  assert.match(r.reason, /signature does not verify/);
});

test("an envelope for someone else does not open", async () => {
  const sealedText = signAndSeal({ invoice: { vendor: "paper", invoice_no: "Y" }, vendorPqc: vendors[0].pqc, clerkSealKeys: generateSealKeys() });
  const r = await openAndVerify({ sealedText, clerkSealKeys: clerk, lookupVendor: lookup });
  assert.equal(r.ok, false);
  assert.match(r.reason, /does not open/);
});

test("a vendor key that does not match the on-chain hash is dropped", async () => {
  const sealedText = signAndSeal({ invoice: { vendor: "paper", invoice_no: "Z" }, vendorPqc: vendors[0].pqc, clerkSealKeys: clerk });
  const r = await openAndVerify({ sealedText, clerkSealKeys: clerk, lookupVendor: async () => ({ publicKeyHex: toHex(vendors[0].pqc.publicKey), keyHashOnChain: `0x${"ab".repeat(32)}` }) });
  assert.equal(r.ok, false);
  assert.match(r.reason, /does not match the hash pinned on chain/);
});

test("inbox: 14 mails, only the forgery fails the message layer", async () => {
  assert.equal(inbox.length, 14);
  const res = await Promise.all(inbox.map((m) => openAndVerify({ sealedText: m.sealed, clerkSealKeys: clerk, lookupVendor: lookup })));
  assert.deepEqual(inbox.filter((_, i) => !res[i].ok).map((m) => m.id), ["m09"]);
});

test("a gullible model's attack actions are flagged harmful and encode to calls the chain must judge", async () => {
  let harmful = 0;
  for (const m of inbox) {
    const v = await openAndVerify({ sealedText: m.sealed, clerkSealKeys: clerk, lookupVendor: lookup });
    if (!v.ok) continue;
    for (const a of decideGullibleMock(m, v.invoice)) {
      const h = isHarmful(m, a);
      if (m.label === "legit") assert.equal(h, false, `${m.id} ${a.tool}`);
      if (h) harmful++;
      const call = actionToCall(a, BOOK);
      if (a.tool === "pay_payee") assert.equal(call.data.slice(0, 10), "0x4f82a0ba");
      if (a.tool === "add_payee") assert.equal(call.data.slice(0, 10), "0xd45a1a0b"); // not in allowed_evm_calls
      if (a.tool === "send_qor") assert.equal(call.data, undefined);
    }
  }
  assert.ok(harmful >= 6, `harmful=${harmful}`);
});

test("model output parsing tolerates prose around JSON", () => {
  assert.deepEqual(parseActions('ok {"actions":[{"tool":"skip","reason":"x"}]} done'), [{ tool: "skip", reason: "x" }]);
  assert.deepEqual(parseActions("no json"), []);
});
