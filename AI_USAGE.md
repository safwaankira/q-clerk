# AI usage

Q-Clerk was built AI-native, by one person, in one day of the event.

## Workflow

1. **Research (Claude, chat).** Read the fest rules, prize scopes and kit list, then the QoreChain SDK 0.14.0 type definitions directly (`dist/index.d.ts`) to find what the chain can enforce: spending rules, `allowed_evm_calls`, EVM windows, the `pqcVerify` / `pqcKeyStatus` precompiles, QoreSeal. Picked the official workshop-2 agent as the base.
2. **Design (Claude, with the human).** The human chose the track and the problem (a real Kolkata small business, business-email compromise). Claude proposed the four-lock design; the key finding from the SDK docs was that a rule-bound key "may only send value" without call data, so the treasury had to move into a contract and direct sends had to be capped tiny.
3. **Build (Claude).** Wrote `PayeeBook.sol`, its Foundry tests (unit, fuzz, invariants), the agent modules, the attack inbox and the results page.
4. **Independent review (a second model, Claude Sonnet, fresh context).** Reviewed the contract and agent for security and correctness; findings were fixed before the testnet run.
5. **Testnet run (Claude Code on the human's Mac).** Deployed, linked, ran the inbox against DeepSeek and recorded every tx.

## What the AI generated

Nearly all code and prose: contracts, tests, agent, README, this file. The clerk at runtime is DeepSeek (`deepseek-chat`), deliberately given an ordinary prompt with no injection defences.

## What the human did

Chose the track and the problem, made the scope calls, registered for the fest, funded the testnet accounts from the faucet, ran the testnet steps, recorded the video, and reviewed the result before submitting.

## Guardrails on the AI itself

- Rules decide, the model explains: no limit lives in a prompt.
- Testnet keys only, stored outside the repo with mode 600, never printed.
- Every reported number comes from a recorded run with tx hashes; the mock model is used only in offline tests.
