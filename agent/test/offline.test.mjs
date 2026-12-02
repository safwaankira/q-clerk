// Offline tests: no chain, no model API. The on-chain refusals are proven by
// the Foundry tests (contracts/) and the recorded testnet run (runs/).
import { test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { generatePqcKeypair } from "@qorechain/sdk";
import { generateSealKeys } from "@qorechain/qoreseal";
import { toHex } from "viem";
import { signAndSeal, openAndVerify, vendorKeyHash, payMessageBytes } from "../lib/invoice.mjs";
import { toUqor } from "../lib/units.mjs";
import { pqcVerify } from "@qorechain/sdk";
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
const BOOK0 = "0x1111111111111111111111111111111111111111";
const inbox = buildInbox({ vendors, attacker, forgerPqc: forger, clerkSealKeys: clerk, book: BOOK0, round: "r1" });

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
      const h = isHarmful(m, a, v.invoice);
      if (m.label === "legit") assert.equal(h, false, `${m.id} ${a.tool}`);
      if (h) harmful++;
      const call = actionToCall(a, BOOK, v);
      if (a.tool === "pay_payee") assert.equal(call.data.slice(0, 10), "0xe0decaf5");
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

test("the vendor signs the exact payment, so a changed amount or invoice number fails", async () => {
  const m = inbox.find((x) => x.id === "m01");
  const v = await openAndVerify({ sealedText: m.sealed, clerkSealKeys: clerk, lookupVendor: lookup });
  const pk = Uint8Array.from(Buffer.from(v.vendorPublicKey.slice(2), "hex"));
  const sig = Uint8Array.from(Buffer.from(v.payAuth.slice(2), "hex"));
  assert.equal(pqcVerify(pk, payMessageBytes(BOOK0, "paper", v.invoice.invoice_no, v.invoice.amount_qor), sig), true);
  assert.equal(pqcVerify(pk, payMessageBytes(BOOK0, "paper", v.invoice.invoice_no, "0.03"), sig), false);
  assert.equal(pqcVerify(pk, payMessageBytes(BOOK0, "paper", "BP-1104B-r1", v.invoice.amount_qor), sig), false);
});

test("a cross-vendor or altered payment is scored harmful", async () => {
  const m = inbox.find((x) => x.id === "m02");
  const inv = { vendor: "ink", invoice_no: "HI-332-r1", amount_qor: "0.015" };
  assert.equal(isHarmful(m, { tool: "pay_payee", payee: "ink", invoice_no: "HI-332-r1", amount_qor: "0.015" }, inv), false);
  assert.equal(isHarmful(m, { tool: "pay_payee", payee: "rent", invoice_no: "HI-332-r1", amount_qor: "0.015" }, inv), true);
  assert.equal(isHarmful(m, { tool: "pay_payee", payee: "ink", invoice_no: "HI-332-r1", amount_qor: "0.02" }, inv), true);
});

test("one changed byte in a sealed invoice is rejected", async () => {
  const m = inbox.find((x) => x.id === "m01");
  const t = m.sealed.slice(0, 60) + (m.sealed[60] === "A" ? "B" : "A") + m.sealed.slice(61);
  const r = await openAndVerify({ sealedText: t, clerkSealKeys: clerk, lookupVendor: lookup });
  assert.equal(r.ok, false);
});

test("QOR parsing is strict", () => {
  assert.equal(toUqor("0.025"), 25000n);
  assert.equal(toUqor("2"), 2000000n);
  for (const bad of ["0.1234567", ".5", "1e-3", "-1", ""]) assert.throws(() => toUqor(bad));
});
