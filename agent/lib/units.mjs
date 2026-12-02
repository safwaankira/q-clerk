// QOR amounts: 1 QOR = 1e6 uqor (native lane) = 1e18 wei (EVM lane).
export const toUqor = (qor) => {
  const s = String(qor);
  if (!/^\d+(\.\d{1,6})?$/.test(s)) throw new Error(`amount in QOR with at most 6 decimals, e.g. 0.25 (got "${qor}")`);
  const [i, f = ""] = s.split(".");
  return BigInt(i) * 1000000n + BigInt((f + "000000").slice(0, 6));
};
export const toWei = (qor) => toUqor(qor) * 1000000000000n;
export const fmtUqor = (u) => `${(Number(u) / 1e6).toLocaleString("en-US", { maximumFractionDigits: 6 })} QOR`;
export const fmtWei = (w) => fmtUqor(BigInt(w) / 1000000000000n);
