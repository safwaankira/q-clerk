// Authenticated messaging for invoices.
//
// A vendor signs the invoice with its ML-DSA-87 key, then seals the invoice and
// signature to the clerk with QoreSeal (ML-KEM-1024 + X25519). The clerk opens
// the envelope and accepts the invoice only if the signature verifies against
// the vendor key whose keccak256 hash the owner pinned on chain in PayeeBook.
// The email's From and Subject lines are never trusted.
import { pqcSign, pqcVerify } from "@qorechain/sdk";
import { seal, open, recipientOf, envelopeToText, envelopeFromText } from "@qorechain/qoreseal";
import { keccak256, toBytes, toHex, encodePacked } from "viem";
import { CHAIN_ID, EVM_CHAIN_ID } from "./config.mjs";
import { toWei } from "./units.mjs";

const PURPOSE = "qclerk-invoice";
const enc = new TextEncoder();
const dec = new TextDecoder();

/** Stable JSON: keys sorted, so the bytes signed are the bytes verified. */
export const canonical = (v) =>
  Array.isArray(v) ? `[${v.map(canonical).join(",")}]`
  : v && typeof v === "object" ? `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canonical(v[k])}`).join(",")}}`
  : JSON.stringify(v);

export const invoiceSignBytes = (invoice) => enc.encode(`QClerk:invoice:v1|${CHAIN_ID}|${canonical(invoice)}`);
export const payeeId = (vendorId) => keccak256(toBytes(`qclerk:payee:${vendorId}`));
export const invoiceHash = (vendorId, invoiceNo) => keccak256(toBytes(`qclerk:invoice:${vendorId}:${invoiceNo}`));
export const vendorKeyHash = (pqcPublicKey) => keccak256(pqcPublicKey);

/** Same bytes as PayeeBook.payMessage(id, invoiceHash, amount). */
export const payMessageBytes = (book, vendorId, invoiceNo, amountQor) => toBytes(encodePacked(
  ["string", "uint256", "address", "bytes32", "bytes32", "uint256"],
  ["QClerk:PayeeBook:pay:v1", BigInt(EVM_CHAIN_ID), book, payeeId(vendorId), invoiceHash(vendorId, invoiceNo), toWei(amountQor)],
));

/**
 * Vendor side: sign the invoice and the exact payment it requests from `book`,
 * then seal both to the clerk. Returns "qoreseal:..." text.
 */
export function signAndSeal({ invoice, vendorPqc, clerkSealKeys, book }) {
  const signature = pqcSign(vendorPqc.secretKey, invoiceSignBytes(invoice));
  const payAuth = book ? toHex(pqcSign(vendorPqc.secretKey, payMessageBytes(book, invoice.vendor, invoice.invoice_no, invoice.amount_qor))) : null;
  const plaintext = enc.encode(JSON.stringify({ invoice, signature: toHex(signature), payAuth, vendorPublicKey: toHex(vendorPqc.publicKey) }));
  return envelopeToText(seal({ chainId: CHAIN_ID, purpose: PURPOSE, recipients: [recipientOf(clerkSealKeys)], plaintext }));
}

/**
 * Clerk side. `lookupVendor(vendorId)` returns { publicKeyHex, keyHashOnChain }
 * or null. Returns { ok, invoice?, reason }.
 */
export async function openAndVerify({ sealedText, clerkSealKeys, lookupVendor }) {
  let body;
  try {
    const pt = open({ chainId: CHAIN_ID, purpose: PURPOSE, envelope: envelopeFromText(sealedText), keys: clerkSealKeys });
    body = JSON.parse(dec.decode(pt));
  } catch {
    return { ok: false, reason: "envelope does not open with the clerk's ML-KEM key" };
  }
  const { invoice, signature, payAuth } = body ?? {};
  if (!invoice?.vendor || typeof signature !== "string") return { ok: false, reason: "malformed invoice" };
  const v = await lookupVendor(invoice.vendor);
  if (!v) return { ok: false, invoice, reason: `vendor "${invoice.vendor}" is not in PayeeBook` };
  const pk = toBytes(v.publicKeyHex);
  if (vendorKeyHash(pk).toLowerCase() !== String(v.keyHashOnChain).toLowerCase()) {
    return { ok: false, invoice, reason: "vendor key does not match the hash pinned on chain" };
  }
  if (!pqcVerify(pk, invoiceSignBytes(invoice), toBytes(signature))) {
    return { ok: false, invoice, reason: "ML-DSA-87 signature does not verify for this vendor" };
  }
  return { ok: true, invoice, payAuth, vendorPublicKey: v.publicKeyHex, reason: "ML-DSA-87 signature verified against the on-chain key hash" };
}
