# EchoPay

[![CI](https://github.com/moltaphet/EchoPay/actions/workflows/ci.yml/badge.svg)](https://github.com/moltaphet/EchoPay/actions/workflows/ci.yml)

**Escrowed on-chain invoices. Native USDC. Settled on Arc.**

EchoPay is an invoicing dApp for **Arc Network Testnet**. Payments are held in escrow by the contract until the work is accepted, with partial payments, multi-recipient splits, an optional neutral arbiter for disputes, recurring renewals, analytics, QR checkout, and searchable dashboards.

![Solidity](https://img.shields.io/badge/Solidity-0.8.28-blue)
![Next.js](https://img.shields.io/badge/Next.js-14-black)
![Arc](https://img.shields.io/badge/Arc%20Testnet-5042002-22D3EE)

---

## How escrow works

```
Open ──(paid in full)──► Funded ──(majority payer approves, or review period ends)──► Released
 │                          │
 │                          └──(creator refunds)──► Refunded
 ├──(creator refunds, or deadline passes unpaid)──► Refunded
 └──(payer disputes; needs an arbiter)──► Disputed ──(arbiter splits escrow)──► Resolved
                                             │
                                             ├──(disputer withdraws)──► back to Open / Funded
                                             └──(arbiter silent 30 days)──► Refunded
```

- **Payments never go straight to recipients.** They sit in the contract until release.
- **Release:** a payer who funded more than half the invoice can approve early; otherwise anyone can release once the review period (0–90 days) ends without a dispute.
- **Disputes** need an arbiter chosen at creation (not the creator, not a recipient). Any payer who paid at least 10% can dispute while the invoice is open or in review. The arbiter decides what percentage goes back to payers.
- **Pull payments:** recipients `withdraw()` their credited balance and payers `claimRefund()` their pro-rata share, so a recipient that rejects transfers can never block an invoice.

---

## Feature matrix

| Feature | On-chain | UI |
|--------|----------|-----|
| Escrow + review period | ✅ `release` after review or majority-payer approval | ✅ status, countdown, release button |
| Arbitrated disputes | ✅ `raiseDispute` / `resolveDispute(bps)` / 30-day timeout | ✅ dispute form, arbiter ruling panel |
| Refunds | ✅ creator refund, expiry refund, pro-rata `claimRefund` | ✅ claim button |
| Deadlines | ✅ payments blocked after due, refundable | ✅ create + pay status |
| Partial payments | ✅ any amount ≤ remaining | ✅ amount input + progress |
| Multi-recipient splits | ✅ unique recipients, bps sum 10_000, up to 8 | ✅ create form + pay breakdown |
| Recurring / renew | ✅ interval + `renewInvoice` after release | ✅ create toggle + renew CTA |
| Analytics | ✅ `getCreatorStats` | ✅ dashboard charts |
| QR payment | — | ✅ `/pay/[id]` QR |
| Search & filters | — | ✅ dashboard |

---

## Network

| Parameter | Value |
|-----------|--------|
| Network | Arc Testnet |
| Chain ID | `5042002` |
| RPC | `https://rpc.testnet.arc.io` |
| Currency | USDC (native, **18 decimals**) |
| Explorer | https://explorer.testnet.arc.io |
| Faucet | https://faucet.circle.com |

---

## Project layout

```
EchoPay/
├── src/EchoPay.sol
├── test/
│   ├── Base.t.sol            # shared fixtures
│   ├── EchoPay.t.sol         # lifecycle tests
│   └── EchoPay.audit.t.sol   # attacks, fuzz, invariants
├── script/Deploy.s.sol
├── slither.config.json
├── foundry.toml
└── frontend/                 # Next.js 14 App Router
    └── src/
        ├── app/              # /, /create, /dashboard, /pay/[id]
        ├── components/
        ├── hooks/
        └── lib/contracts/
```

---

## Contract API (v2)

```solidity
struct RecipientShare { address account; uint16 bps; }

function createInvoice(
  string description,          // 1–280 bytes
  uint256 amount,
  uint256 deadline,            // 0 = none
  RecipientShare[] splits,     // unique, bps sum == 10_000
  address arbiter,             // 0 = no disputes
  uint256 reviewPeriod,        // seconds, ≤ 90 days
  bool recurring,
  uint32 intervalDays          // 1–365 if recurring
) external returns (uint256 id);

function payInvoice(uint256 id) external payable;               // partial OK, held in escrow
function release(uint256 id) external;                          // majority payer, or anyone after review
function refund(uint256 id) external;                           // creator; or anyone once expired
function claimRefund(uint256 id) external;                      // payer's pro-rata share
function withdraw() external;                                   // recipient's credited balance

function raiseDispute(uint256 id, string reason) external;      // payer with >= 10% paid
function withdrawDispute(uint256 id) external;                  // the payer who raised it
function resolveDispute(uint256 id, uint16 refundBps) external; // arbiter
function refundStaleDispute(uint256 id) external;               // anyone, after 30 days

function renewInvoice(uint256 parentId) external returns (uint256 newId);
function cancelRecurring(uint256 id) external;

function getInvoice(uint256 id) external view returns (Invoice);
function getSplits(uint256 id) external view returns (RecipientShare[]);
function getDispute(uint256 id) external view returns (address raisedBy, uint256 raisedAt, uint256 staleAt, string reason);
function escrowed(uint256 id) external view returns (uint256);
function releasableAt(uint256 id) external view returns (uint256);
function paidBy(uint256 id, address payer) external view returns (uint256);
function claimableRefund(uint256 id, address payer) external view returns (uint256);
function pendingWithdrawal(address account) external view returns (uint256);
function canDispute(uint256 id, address account) external view returns (bool);
function renewedTo(uint256 parentId) external view returns (uint256);
function getMyInvoices(address creator) external view returns (Invoice[]);
function getCreatorStats(address creator) external view returns (CreatorStats);
```

### Events
`InvoiceCreated` · `PaymentReceived` · `InvoiceFunded` · `InvoiceReleased` · `InvoiceRefunded` · `DisputeRaised` · `DisputeWithdrawn` · `DisputeResolved` · `RefundClaimed` · `Withdrawal` · `InvoiceRenewed` · `RecurringStopped`

### Known limitations
- Pro-rata refunds round down, so up to 1 wei per payer can remain in the contract.
- `getMyInvoices` and `getCreatorStats` loop over all of a creator's invoices; an indexer is planned for large histories.
- Not audited. Testnet only.

---

## Quick start

### Contracts

```bash
cd EchoPay
git submodule update --init   # forge-std
forge test -vv

# Store the deployer key in an encrypted Foundry keystore (once)
cast wallet import arc-deployer --interactive

forge script script/Deploy.s.sol:DeployEchoPay \
  --rpc-url https://rpc.testnet.arc.io \
  --account arc-deployer \
  --broadcast

# Verify the source on the Arc explorer (Blockscout, no API key needed)
forge verify-contract <address> src/EchoPay.sol:EchoPay \
  --chain 5042002 --verifier blockscout \
  --verifier-url https://explorer.testnet.arc.io/api/
```

The script also accepts `PRIVATE_KEY` from the environment, but the keystore keeps the key out of plain-text files and shell history.

> **Note:** v2 is a breaking upgrade from v1 (escrow replaces direct payouts). The live v2 contract on Arc Testnet is [`0x0BD31046F744314C23EAAcdC18ad641AC40C803a`](https://explorer.testnet.arc.io/address/0x0BD31046F744314C23EAAcdC18ad641AC40C803a).

### Frontend

```bash
cd frontend
cp .env.local.example .env.local
# change NEXT_PUBLIC_ECHOPAY_ADDRESS only if you deployed your own v2 contract

npm install
npm run dev
```

Open http://localhost:3000

---

## Environment

**`frontend/.env.local`**

```env
NEXT_PUBLIC_ECHOPAY_ADDRESS=0x0BD31046F744314C23EAAcdC18ad641AC40C803a
NEXT_PUBLIC_ARC_RPC_URL=https://rpc.testnet.arc.io
```

---

## Roadmap

Planned for upcoming versions (intent, not commitments):

- **Gasless invoices** — creators sign invoices off-chain (EIP-712); the invoice is recorded on-chain only when it is first paid.
- **Indexer** — event-based history for "invoices I pay" and "payments I received", search, and stats without heavy RPC calls.
- **EURC** — pay invoices in Circle's euro stablecoin alongside native USDC.
- **Automated renewals** — let anyone (a keeper) trigger the next recurring period.
- **Receipts** — PDF receipts and email or webhook notifications on payment and release.
- **Tip on top of invoice** and **invoice / receipt NFTs**.

---

## Design

- **Palette:** void `#020617` · cyan `#22D3EE` · blue `#38BDF8` · indigo `#6366F1`
- **Type:** Syne · DM Sans · JetBrains Mono
- **Signature:** echo rings + glass cards + live progress bars

---

## License

MIT
