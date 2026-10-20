# Vanta Equities

**Attestation-backed tokenization of Nigerian Exchange (NGX) equities, with naira-denominated dividends and native DeFi composability.**

> **Status:** Pre-build design document (October 2026). Nothing in this repository is deployed yet. This README records the architecture, the decisions behind it, and the trade-offs that come with them, so the build can be checked against it.
>
> **Network target (v1):** Ethereum Sepolia testnet only.

Vanta is one of three projects in the **NEXUS** portfolio:

| Project | Role | Status |
|---|---|---|
| **Nexus Protocol** | CDP-style overcollateralized stablecoin, **xNGN**, pegged to the Nigerian naira | Built, tested, deployed (Sepolia, Base Sepolia, Arbitrum Sepolia) |
| **Vanta Equities** | Tokenized NGX equities, 1 token = 1 custodian-held share | This repository (design stage) |
| **Strata Exchange** | Oracle-priced DEX with xNGN as the base pair for all RWA listings | Planned |

The three are designed to stand on their own but connect cleanly. Vanta tokens become **Nexus collateral**, Vanta dividends are paid in **xNGN**, and Vanta tokens trade against xNGN on **Strata**.

---

## Table of contents

1. [Why Vanta](#1-why-vanta)
2. [How it works](#2-how-it-works)
3. [Architecture](#3-architecture)
4. [Design decisions](#4-design-decisions)
5. [Token mechanics](#5-token-mechanics)
6. [Dividends](#6-dividends)
7. [Oracle and market calendar](#7-oracle-and-market-calendar)
8. [Compliance model](#8-compliance-model)
9. [Roles and permissions](#9-roles-and-permissions)
10. [System invariants](#10-system-invariants)
11. [Integrations](#11-integrations)
12. [Trust assumptions and known limitations](#12-trust-assumptions-and-known-limitations)
13. [Regulatory assumptions](#13-regulatory-assumptions)
14. [Repository layout (planned)](#14-repository-layout-planned)
15. [Tooling and getting started](#15-tooling-and-getting-started)
16. [Roadmap](#16-roadmap)
17. [Further documentation](#17-further-documentation)

---

## 1. Why Vanta

Most tokenized-stock products today wrap **US** equities and pay out in **US dollar** stablecoins. Nigerian investors who want exposure to Dangote Cement, MTN Nigeria or GTCO still go through a stockbroker, settle in naira through the CSCS depository, and cannot use those holdings anywhere in DeFi.

Vanta explores what an on-chain NGX equity looks like when it is designed for naira-native DeFi from day one:

- **1:1 backed.** Every token is backed by one share held by a custodian. Minting is blocked on-chain unless a fresh custodian attestation covers the new supply.
- **Naira rails.** Prices are in NGN, and dividends arrive in xNGN, so holders never need to convert to dollars.
- **Composable.** Token balances never change because of corporate actions, so AMM pools and lending vaults stay in sync.
- **Market-aware.** Price staleness follows the NGX trading calendar (weekends and public holidays) instead of a fixed heartbeat that would mark every price stale on a Sunday.
- **Compliance-ready.** A pluggable compliance module enforces KYC where real shares enter or leave the system, and can be switched to a full transfer allowlist without redeploying tokens.

---

## 2. How it works

```
 Investor ──(NGN + KYC)──▶ Custodian buys shares on NGX
                                   │
                                   ▼
               Custodian posts attestation (shares held)
                                   │
                                   ▼
        Minter mints tokens ─▶ checks: KYC'd recipient, fresh attestation,
                               supply × sharesPerToken ≤ attested shares
                                   │
                                   ▼
          Holder trades on Strata · deposits in Nexus as collateral · holds
                                   │
                ┌──────────────────┴──────────────────┐
                ▼                                     ▼
   Company declares dividend                Holder requests redemption
   → entitlement recorded at                → tokens escrowed
     qualification date                     → custodian transfers/sells shares
   → custodian funds xNGN (net of 10%         off-chain, then burns tokens
     WHT) on payment day                    
   → holders claim xNGN                     
```

---

## 3. Architecture

### Contracts

| Contract | Pattern | Responsibility |
|---|---|---|
| `VantaFactory` | UUPS proxy | Owns the `UpgradeableBeacon`; deploys one `BeaconProxy` per ticker via CREATE2; maintains the ticker → token registry |
| `VantaEquityToken` | Beacon implementation | Per-ticker ERC-20. Gated mint, redemption burn, share multiplier, dividend accrual, compliance hook, per-ticker pause |
| `VantaAttestationRegistry` | UUPS proxy | Custodian-posted share counts per ticker, exposed through an `AggregatorV3Interface`-style read with staleness checks |
| `VantaOracle` | UUPS proxy | NGN price per share for each ticker, with market-calendar-aware staleness and per-update deviation bounds |
| `VantaCompliance` | UUPS proxy | KYC registry plus transfer policy (`EDGES_ONLY` or `FULL_ALLOWLIST`) |
| `VantaRedemptionManager` | UUPS proxy | Escrows tokens for redemption requests; the custodian settles off-chain, then burns or rejects |
| `VantaTreasury` | Simple (Ownable) | Receives Vanta's own protocol-held dividends (e.g. on tokens sitting in redemption escrow) |
| `VantaCollateralAdapter` | Immutable, one per ticker | Presents price-per-*token* as an `AggregatorV3Interface` feed for `NexusOracle` |

**Internal modules and libraries**

- `VantaSplits` (abstract): the `sharesPerToken` multiplier and conversion helpers.
- `VantaDividends` (abstract): the accumulator, dividend records and settlement logic.
- `MarketCalendar` (library): WAT session logic, weekend handling and holiday lookups.
- `VantaErrors` and `VantaEvents`, plus interfaces `IVantaEquityToken`, `IVantaAttestation`, `IVantaOracle`, `IVantaCompliance`.

### Dependency diagram

```mermaid
graph TD
    TL[Timelock / Multisig] -->|admin| F[VantaFactory UUPS]
    TL -->|owner| B[UpgradeableBeacon]
    F -->|deploys BeaconProxy via CREATE2| T1[DANGCEM token]
    F --> T2[MTNN token]
    F --> T3[GTCO token]
    B -.->|implementation| T1
    B -.-> T2
    B -.-> T3
    T1 -->|mint check| A[VantaAttestationRegistry]
    T1 -->|transfer / mint / redeem check| C[VantaCompliance]
    T1 -->|dividends in| X[xNGN - Nexus]
    R[VantaRedemptionManager] -->|escrow + burn| T1
    O[VantaOracle] --> AD[VantaCollateralAdapter]
    T1 -->|sharesPerToken| AD
    AD -->|AggregatorV3| N[NexusOracle]
    O --> MC[MarketCalendar lib]
```

---

## 4. Design decisions

Each decision is listed with the reason it was chosen and the caveats it creates. These are binding for v1. Changing one means revisiting this section.

### D1. Beacon proxies for per-ticker tokens
**Why:** RWA token logic will need to change (compliance hooks, dividend handling, custodian or regulator requirements). With a beacon, one upgrade reaches every ticker. Minimal clones are cheaper, but a bug in a clone could never be fixed.

**Caveats:**
- The beacon owner can rewrite every token at once, so it must be held by a multisig behind a timelock, never an EOA.
- The storage layout is effectively permanent from the first deployment. Use ERC-7201 namespaced storage and never reorder fields.
- The implementation constructor calls `_disableInitializers()`.
- Each ticker deploys through CREATE2 with salt `keccak256(abi.encode(normalizedTicker, version))`. Normalizing (uppercase, trimmed) prevents duplicate tickers that differ only by case. The version suffix allows a ticker to be re-listed. Deployment is admin-gated so no one can squat a ticker.

### D2. Share multiplier for splits, no rebasing
**Why:** Strata pools and the Nexus vault track token balances. If `balanceOf` changed without a `Transfer` event, their accounting would drift and the difference could be skimmed.

**Caveats:**
- `balanceOf` never changes because of a split. `sharesPerToken` is applied only in pricing, redemption, the reserve check and dividend maths.
- The multiplier and the oracle price must change together. The ticker is paused across a split until both are updated.
- Redemptions must convert to whole shares.

### D3. Market-calendar-aware staleness
**Why:** NGX trades only on weekdays, within a short daily session. A fixed 24-hour heartbeat would mark every price stale over each weekend.

**Caveats:**
- Weekends are handled in code. Public holidays need an admin-maintained mapping, and Nigerian holidays are often declared at short notice, so this is a standing operational duty.
- Each update is also checked against a maximum deviation from the previous price.
- Gap risk at Monday's open cannot be removed, only priced in (low LTV in Nexus).

### D4. Single chain first (Ethereum Sepolia)
**Why:** Proof of reserve is only sound if one chain can see the entire supply. Across three chains, each mint check would see only its local supply.

**Caveats:**
- A future CCIP expansion must make Sepolia the canonical mint chain, with burn/mint lanes to other chains (reusing the Nexus CCIP design). Per-chain attestations would not be meaningful.

### D5. Dividends in xNGN via a `rewardPerToken` accumulator
**Why:** Paying cash dividends in xNGN keeps holders on naira rails and creates organic demand for xNGN. The accumulator makes distribution O(1) regardless of holder count.

**Caveats:**
- Both sender and receiver must be settled in `_update` before balances change.
- The accumulator is scaled by 1e27 and rounding dust is tracked.
- The custodian converts naira to xNGN, so an xNGN depeg changes the real value holders receive.
- `claim()` follows checks-effects-interactions (CEI) ordering.

### D6. Dividend routing for protocol-held tokens
**Why:** Contracts such as pools and vaults cannot claim dividends on behalf of their depositors without extra machinery. Rather than letting dividends sit unclaimed inside them, each protocol routes them to its own treasury.

**How:** `setDividendRecipient(holder, treasury)` redirects a holder's accrual. Configured routes:
- Nexus vault → Nexus treasury
- Strata pools → Strata treasury
- `VantaRedemptionManager` → `VantaTreasury`

**Caveats:**
- LPs and borrowers do not receive dividends on deposited tokens. Expect liquidity to dip around qualification dates.
- Treasuries should be built so they can later pass dividends through pro-rata.
- Adding a route is an admin call, not an upgrade.

### D7. Compliance module, starting in KYC-at-the-edges mode
**Why:** KYC is enforced where real shares enter (mint) and leave (redeem), while transfers in between stay free so DeFi composability is preserved. A full allowlist can be switched on later without migrating tokens.

**Caveats:**
- In `EDGES_ONLY` mode, secondary holders are not identified, and a securities regulator may not accept that.
- Before switching to `FULL_ALLOWLIST`, every protocol contract and liquidator path must be allowlisted first.

### D8. Withholding tax computed on-chain at a flat 10%
**Why:** Nigerian dividends carry 10% withholding tax, deducted at source. The custodian therefore only ever receives the net amount. Having the contract compute that net amount from the announced gross makes every distribution checkable.

**Caveats:**
- Holders entitled to the 7.5% treaty rate are under-paid on-chain. Treaty relief is the holder's responsibility off-chain.
- Only tokenized shares receive dividends. Dividends on any custodian buffer belong to the custodian.

### D9. Entitlement recorded at the qualification date, funded on payment day
**Why:** This mirrors the NGX register, where entitlement is fixed at the qualification date. It removes the front-running and wrong-recipient problems of accruing on payment day. It also gives Nexus an on-chain claim to offset the ex-dividend price drop.

**Caveats:**
- Entitlements exist before the xNGN does, so funding status and a deadline are tracked per dividend.
- There may be at most one unfunded dividend per ticker at a time.
- A brief transfer pause around the recording transaction closes the remaining front-running window.

---

## 5. Token mechanics

### Units

- **Token decimals:** 18
- **`sharesPerToken`:** 18-decimal fixed point, starting at `1e18` (1 token = 1 share)
- **Prices:** NGN per share, 18 decimals (matching xNGN)

```solidity
function toShares(uint256 tokens) public view returns (uint256) {
    return tokens * sharesPerToken / 1e18;   // 18-decimal share amount
}
```

### Minting

`mint(to, amount, tradeRef)` (restricted to `MINTER_ROLE`):

1. Checks that the ticker is not paused.
2. Checks `compliance.canMint(to)`, which requires a KYC-verified recipient in both modes.
3. Checks that the latest attestation is no older than `maxAttestationAge`.
4. Checks `toShares(totalSupply + amount) ≤ attestedShares × 1e18`.
5. Mints and emits `Minted(to, amount, tradeRef)`. `tradeRef` links the mint to the custodian's off-chain NGX purchase.

### Splits and reverse splits

`executeSplit(numerator, denominator)` (restricted to `CORPORATE_ACTIONS_ROLE`; the ticker must be paused):

- `sharesPerToken = sharesPerToken × numerator / denominator`
- No balance changes and no `Transfer` events.
- The ticker stays paused until `VantaOracle` has a post-split price, so the adapter never pairs a new multiplier with an old price.

**Worked example:** DANGCEM trades at ₦500 per share. A holder owns 100 tokens worth ₦50,000. After a 2-for-1 split, the share price is ₦250 and `sharesPerToken = 2e18`. The holder still owns 100 tokens, but each token now represents 2 shares. The token price is 2 × ₦250 = ₦500, so the position is still worth ₦50,000.

### Redemption

1. The holder calls `requestRedemption(token, amount, settlementRef)`. The holder must be KYC-verified, `toShares(amount)` must be a whole number of shares, and the tokens are moved into escrow.
2. The custodian moves the real shares to the holder's CSCS account (or sells them and pays out) off-chain.
3. `processRedemption(id)` burns the escrowed tokens. Alternatively, `rejectRedemption(id, reason)` returns them.
4. While tokens are in escrow, their dividends route to `VantaTreasury` (D6).

---

## 6. Dividends

### Lifecycle

```mermaid
sequenceDiagram
    participant Co as Listed company (off-chain)
    participant Cu as Custodian / Distributor
    participant T as VantaEquityToken
    participant H as Holder
    Co->>Cu: Declares ₦26 gross per share, qualification date, payment date
    Cu->>T: pause() shortly before qualification
    Cu->>T: recordEntitlement(grossPerShare, whtBps=1000, deadline)
    Cu->>T: unpause()
    Note over T: Entitlement fixed for current holders;<br/>later buyers inherit nothing
    Co->>Cu: Pays net dividend (WHT deducted at source)
    Cu->>Cu: Converts NGN → xNGN
    Cu->>T: fundDividend(id) pulls exact net xNGN
    H->>T: claim() receives xNGN
```

### Maths

```
netPerShare  = grossPerShare × (10_000 − whtBps) / 10_000
netPerToken  = netPerShare × sharesPerToken / 1e18
netTotal     = netPerToken × totalSupply / 1e18
rewardPerToken += netPerToken × 1e9          // scaled to 1e27
```

**Worked example (using MTN Nigeria's 2026 interim dividend):**

| Item | Value |
|---|---|
| Gross per share | ₦26.00 |
| WHT (10%) | ₦2.60 |
| Net per share | ₦23.40 |
| Total supply | 1,000,000 tokens (`sharesPerToken = 1`) |
| xNGN the custodian must fund | 23,400,000 |
| Holder with 500 tokens can claim | 11,700 xNGN |

### Settlement with one unfunded dividend

Each account tracks:
- `userRewardPerTokenPaid`, its last checkpoint;
- `owedFunded`, which is claimable now;
- `owedPending` together with `pendingDividendId`, which becomes claimable once that dividend is funded.

On every settlement:
- The part of the accrued delta that comes from the single unfunded dividend goes to `owedPending`.
- Everything else goes to `owedFunded`.

Because there is at most one unfunded dividend per ticker, this split can always be computed exactly.

### Records

Each dividend stores `grossPerShare`, `whtBps`, `netPerToken`, `netTotal`, `sharesPerTokenAtRecord`, `recordedAt`, `fundingDeadline` and `funded`. If funding is still missing after the deadline, the contract emits `DividendFundingOverdue(id)`.

---

## 7. Oracle and market calendar

- **Time zone:** West Africa Time (UTC+1), which has **no daylight saving**, so session maths is a fixed offset.
- **Session times:** configurable (`sessionOpen` and `sessionClose`, as seconds after midnight WAT), not hardcoded. Confirm the current NGX session hours before deployment.
- **Freshness rule:** a price is fresh if `updatedAt ≥ lastSessionClose(now) − tolerance`, or if it was updated during the current session.
- **`lastSessionClose(now)`** walks back day by day, skipping Saturdays, Sundays and dates where `holidays[dayIndex] == true`. The walk is bounded to 10 days and reverts with `CalendarMisconfigured` past that.
- **Deviation bound:** an update that moves more than `maxDeviationBps` from the last price reverts unless it is submitted with `CIRCUIT_BREAKER_ROLE` (for example after a split, or a genuine large move). NGX applies daily price limits, so the bound can be derived from them.
- **Consumers decide what to do with staleness.** `VantaOracle` reports `(price, updatedAt, isFresh)`. Nexus decides what a stale price means for borrowing, repayment and liquidation.

---

## 8. Compliance model

| Action | `EDGES_ONLY` (v1 default) | `FULL_ALLOWLIST` |
|---|---|---|
| Mint (recipient) | KYC required | KYC required |
| Redeem (requester) | KYC required | KYC required |
| Transfer | Free | Both parties must be allowlisted |
| Claim dividends | Open | Holder is already allowlisted |

- KYC verification happens off-chain (BVN/NIN-based for Nigerian residents). `COMPLIANCE_ADMIN_ROLE` records the result on-chain as `verified[account] = expiry`.
- Protocol addresses (Nexus vault, Strata pools, treasuries, `VantaRedemptionManager`) are allowlisted from day one, so switching modes never strands them.
- Switching modes is a single admin call, emitted as `ComplianceModeChanged`.

---

## 9. Roles and permissions

Role hashes are always read from the deployed contract (`MINTER_ROLE()` and so on), never typed by hand.

| Role | Contract | Holder (target) | Powers |
|---|---|---|---|
| `DEFAULT_ADMIN_ROLE` | all | Timelock + multisig | Grant/revoke roles, upgrades (UUPS), beacon ownership |
| `MINTER_ROLE` | Token | Custodian minting key | `mint` |
| `ATTESTOR_ROLE` | Attestation | **Separate** key (auditor or second custodian signer) | `postAttestation` |
| `PRICE_UPDATER_ROLE` | Oracle | Price keeper | `updatePrice` within deviation bounds |
| `CIRCUIT_BREAKER_ROLE` | Oracle | Multisig | Out-of-bounds price updates |
| `CALENDAR_ADMIN_ROLE` | Oracle | Ops key | Holidays and session times |
| `DISTRIBUTOR_ROLE` | Token | Custodian treasury key | `recordEntitlement`, `fundDividend` |
| `CORPORATE_ACTIONS_ROLE` | Token | Multisig | `executeSplit`, `setDividendRecipient` |
| `PAUSER_ROLE` | Token, Factory | Ops key + multisig | `pause` / `unpause` |
| `COMPLIANCE_ADMIN_ROLE` | Compliance | KYC provider key | `setVerified`, allowlist |
| `REDEMPTION_PROCESSOR_ROLE` | RedemptionManager | Custodian | `processRedemption`, `rejectRedemption` |

**Separation rule:** `MINTER_ROLE` and `ATTESTOR_ROLE` must never be held by the same key. If one key both attests and mints, the reserve check can be defeated.

---

## 10. System invariants

These are checked as Foundry invariant tests.

1. `toShares(totalSupply) ≤ latestAttestedShares × 1e18` holds after every mint.
2. `Σ balanceOf` is unchanged by `executeSplit`.
3. Total claimable xNGN (`owedFunded` across all holders plus unsettled funded accrual) ≤ the token's xNGN balance.
4. A dividend's `netTotal` equals the sum of what all holders (and redirected treasuries) can claim from it, minus rounding dust.
5. At most one unfunded dividend exists per ticker.
6. In `FULL_ALLOWLIST` mode, no non-allowlisted address ever receives tokens.
7. A ticker's token address equals the factory's predicted CREATE2 address and never changes.

---

## 11. Integrations

### Nexus Protocol (collateral)
- `VantaCollateralAdapter` exposes `latestRoundData()` with answer = `pricePerShare × sharesPerToken / 1e18`, in NGN.
- **Nexus changes required:**
  1. An **NGN-priced collateral path.** Existing collateral (USDC, WETH) is priced in USD and converted through the USD/NGN feed. Vanta collateral is already in NGN.
  2. A **per-collateral staleness policy** that reads the adapter's calendar-aware freshness instead of a fixed heartbeat.
  3. Stale-price behaviour: block new borrowing, allow repayment, and block liquidation.
- **Suggested parameters:** low LTV, per-ticker debt ceilings, and only the most liquid large caps at first.
- Dividends on vault-held tokens route to the Nexus treasury (D6).

### Strata Exchange (trading)
- Every pair is quoted as `VANTA-TICKER / xNGN`.
- Dividends on pool-held tokens route to the Strata treasury (D6).
- Strata's oracle-priced swaps should read the same calendar-aware freshness and pause pricing when the market is closed.

---

## 12. Trust assumptions and known limitations

- **Custodian trust.** The chain can verify that attestations cover supply, but not that the shares exist. The attestation is only as good as the attestor's independence.
- **Centralized price updates.** There is no Chainlink feed for NGX equities. Prices come from a keeper under `PRICE_UPDATER_ROLE`, constrained by deviation bounds and staleness checks.
- **Holiday maintenance.** An unrecorded holiday makes prices look stale. An incorrectly recorded holiday makes stale prices look fresh.
- **No voting rights** pass through in v1.
- **Naira/xNGN basis.** The value of dividends depends on xNGN holding its peg.
- **Testnet only.** v1 uses simulated custodians, simulated prices and testnet xNGN.

---

## 13. Regulatory assumptions

This is a portfolio and research project, not an offering of securities.

- Tokenized securities in Nigeria fall under the SEC Nigeria's digital-asset rules. In 2026 the SEC approved tokenized securities trading on the **NASD OTC Securities Exchange** and admitted tokenized-product platforms to its **ARIP** sandbox.
- A production version of Vanta would need SEC registration or sandbox admission, a licensed custodian and broker, and an agreement covering the CSCS custody chain.
- Withholding tax is handled at source by registrars. Vanta assumes it receives net dividends and treats the 10% rate as final for distribution purposes.
- Nothing here is legal or tax advice.

---

## 14. Repository layout (planned)

```
vanta-equities/
├── src/
│   ├── VantaFactory.sol
│   ├── VantaEquityToken.sol
│   ├── VantaAttestationRegistry.sol
│   ├── VantaOracle.sol
│   ├── VantaCompliance.sol
│   ├── VantaRedemptionManager.sol
│   ├── VantaTreasury.sol
│   ├── VantaCollateralAdapter.sol
│   ├── modules/        VantaSplits.sol · VantaDividends.sol
│   ├── libraries/      MarketCalendar.sol · VantaErrors.sol · VantaEvents.sol
│   └── interfaces/     IVantaEquityToken.sol · IVantaAttestation.sol · IVantaOracle.sol · IVantaCompliance.sol
├── test/
│   ├── unit/           one file per contract
│   ├── fuzz/
│   ├── invariant/      handlers + invariant suites
│   ├── integration/    full lifecycle (mint → dividend → split → redeem)
│   ├── fork/           Sepolia xNGN + Nexus
│   └── mocks/          MockXNGN · MockCustodian
├── script/             Deploy*.s.sol · ConfigureRoles.s.sol · Seed*.s.sol
├── deployments/        sepolia.json
└── docs/               WORKFLOW.md · COMPARISON.md · DECISIONS.md
```

---

## 15. Tooling and getting started

**Stack:**
- Foundry (Forge, Cast)
- OpenZeppelin Contracts Upgradeable (UUPS, Beacon, AccessControl, Pausable, ERC-7201)
- Chainlink `AggregatorV3Interface`
- Aderyn for static analysis
- Alchemy as the RPC provider

```bash
git clone https://github.com/Bomski-bit/vanta-equities
cd vanta-equities
forge install
forge build --skip test --skip script     # CI build (avoids initcode limit on fork tests)
forge test                                # unit + fuzz + invariant
forge test --match-path "test/fork/*" -j 1 --fork-block-number <pinned>
aderyn .
```

Deployment steps are in [`docs/WORKFLOW.md`](docs/WORKFLOW.md).

---

## 16. Roadmap

| Phase | Scope |
|---|---|
| **v1 (Sepolia)** | Everything in this README: factory, tokens, attestation, oracle, compliance, dividends, splits, redemption, Nexus adapter |
| **v1.1** | Nexus NGN-collateral path live; first Strata `VANTA/xNGN` pools |
| **v2** | CCIP expansion (Sepolia as canonical mint chain), pass-through of treasury dividends to LPs and depositors, optional `FULL_ALLOWLIST` |
| **Later** | Rights issues and bonus shares, mergers and delistings, governance signalling (proxy voting) |

---

## 17. Further documentation

- [`docs/WORKFLOW.md`](docs/WORKFLOW.md): build, test and deploy order, with the contents of each contract
- [`docs/COMPARISON.md`](docs/COMPARISON.md): how Vanta compares with live tokenized-equity platforms

---

*Part of the NEXUS portfolio by [@Bomski-bit](https://github.com/Bomski-bit).*
