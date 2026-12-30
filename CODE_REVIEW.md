# Pilot Mail Code Review Report

**Original Date:** 2026-11-30  
**Last Updated:** 2026-12-13  
**Scope:** macOS (PIlotMail) + iOS (PilotPhone)  
**Files Analyzed:** ~50+ Swift files

---

## Executive Summary

Pilot Mail is a well-architected email client with sophisticated features (Calm Mail, Focus mode, Sync, Bayesian spam filtering, LinkGuard). All **P0**, **P1**, and core **P2** items from the initial review have been resolved, including decomposing both `AppModel` and `PhoneModel`, adding cache eviction policies, eliminating force unwraps, surfacing Keychain errors in Settings, adding battery-aware polling on both platforms, parallelizing `MailDownloader`, adding Instruments signposts, and extracting shared core modules (`CalmMailCore.swift`, `SpamFilterCore.swift`, `LinkGuardCore.swift`, `OutgoingCore.swift`, `InvitationsCore.swift`, `QuietTimesCore.swift`, `NotesCore.swift`, `UndoCore.swift`, `MailDedupe.swift`). Only optional P3 polish and larger iOS feature additions (Focus Engine, Routines) remain deferred.

---

## 🏗️ 1. Architecture & Code Organization

### 1.1 AppModel.swift — God Class (Critical) — ✅ Resolved
**Files:** `PIlotMail/AppModel.swift`, `PIlotMail/AppModel+Actions.swift`, `PIlotMail/AppModel+MailLoading.swift`, `PIlotMail/AppModel+Conversations.swift`, `PIlotMail/CalendarStore.swift`, `PIlotMail/SearchStore.swift`, `PIlotMail/TodoStore.swift`

**Resolution:**
- Extracted dedicated `@Observable` stores for Calendar (`CalendarStore`), Search (`SearchStore`), and To-dos (`TodoStore`).
- Split mail loading and conversation grouping into `AppModel+MailLoading.swift` and `AppModel+Conversations.swift`.
- Slimmed `AppModel.swift` into a coordinator façade with zero breaking call-site changes.

---

### 1.2 PhoneModel.swift — iOS God Class (High) — ✅ Resolved
**Files:** `PilotPhone/PhoneModel.swift`, `PilotPhone/PhoneModel+MailLoading.swift`, `PilotPhone/PhoneModel+Actions.swift`, `PilotPhone/PhoneModel+Drafts.swift`

**Resolution:**
- Split `PhoneModel.swift` into a 278-line coordinator plus focused extensions for mail loading/reading (`PhoneModel+MailLoading.swift`), message actions & 5-second undo (`PhoneModel+Actions.swift`), and compose/send/drafts (`PhoneModel+Drafts.swift`).
- Extracted duplicated Mac ↔ iOS Calm Mail rules (receipts, newsletters, VIPs, Screener normalization/matching, delivery cutoffs) into shared `CalmMailCore.swift` (`CalmMailRules`), registered for both targets in `PIlotMail.xcodeproj/project.xcproj`.

---

### 1.3 SwiftData Models — Good Separation
**File:** `PIlotMail/Models.swift`

**Strengths:** Clean separation of persistent models (`TodoItem`, `PilotTag`, `Project`, `ConversationMeta`, `MergeGroup`) from transient `Conversation` struct.

**Deferred (P3):** `TodoItem` still uses `phoneSteps`/`phoneRepeatRule` computed properties for iOS serialization — extracting shared DTOs is deferred.

---

## ⚡ 2. Performance & Resource Usage

### 2.1 Cache Eviction Policies — ✅ Resolved

| Cache | Location | Status |
|-------|----------|--------|
| `SummaryCache` | `GmailAPI.swift` | ✅ Bounded with oldest-quarter eviction |
| `inlineImages` | `MessageWebView.swift` / `PhoneMessageWebView.swift` | ✅ Bounded |
| `previews` | `IMAPService.swift` | ✅ Bounded |
| `MessageCache` | `MessageCache.swift` | ✅ 3,000 files / 90-day TTL |
| `LinkGuard.sbCache` | `LinkGuard.swift` | ✅ 20,000 entries, prunes on fetch |
| `LinkGuard.shCache` | `LinkGuard.swift` | ✅ Bounded with TTL |

---

### 2.2 Timer Coalescing — ✅ Resolved
**Files:** `SyncEngine.swift`, `Outgoing.swift`, `PhoneApp.swift`

- `SyncEngine`, `Outgoing`, and iOS foreground polling all use explicit sleep/timer tolerance for OS coalescing.

---

### 2.3 Background Work QoS — ✅ Resolved
**Files:** `MessageCache.swift`, `PIlotMail/MailDownloader.swift`, `Outgoing.swift`

- `MailDownloader` updated to run up to 3 concurrent downloads in parallel while preserving utility QoS and polite pacing.

---

### 2.4 Launch Snapshot — ✅ Resolved (Mac & iOS)
**Files:** `LaunchCache.swift`, `PilotPhone/PhoneModel.swift`

- Both macOS and iOS restore the saved inbox snapshot immediately on launch, and `PhoneModel.init()` now kicks off a silent background `refresh()` right after restoring the snapshot.

---

### 2.5 Instruments Integration — ✅ Resolved
**Files:** `Perf.swift`, `SyncEngine.swift`, `SpamFilter.swift`, `PIlotMail/MailDownloader.swift`

- Added `PilotPerf` signposts across `SyncEngine`, `SpamFilter`, and `MailDownloader` in addition to `AppModel`.

---

## 🔋 3. Battery Life Optimization

### 3.1 IMAP IDLE Polling — ✅ Optimized
- 1/sec poll with 5s yield (`IMAPSession.swift`).

---

### 3.2 Battery-Aware Mail Checks — ✅ Resolved (Mac & iOS)
**Files:** `PowerState.swift`, `PIlotMail/AppModel.swift`, `PilotPhone/PhonePowerState.swift`, `PilotPhone/PhoneApp.swift`

- macOS throttles mail checks when on low battery / Low Power Mode via `PowerState`.
- iOS throttles foreground `PhoneInbox` polling from 2 minutes to 5 minutes (`PhonePowerState.pollIntervalSeconds`) when Low Power Mode is enabled or unplugged below 20% battery.

---

### 3.3 Sync Engine & Outbox — ✅ Good
- `SyncEngine` uses a 2-minute timer with 15s tolerance, coalesced `syncSoon()`, and `quietUntil`.
- `Outgoing` sleeps until the next due item (max 60s) instead of polling.

---

## 🔒 4. Security & Bugs

### 4.1 Force Unwraps — ✅ Resolved
**Files:** `RawMIME.swift`, `SignInCodes.swift`, `ComposeView.swift`, `AppModel.swift`, `IMAPSession.swift`, `MessageWebView.swift`, `LinkGuard.swift`, `MailSocket.swift`, `GmailAPI.swift`, `PhoneThread.swift`, `PhoneModel.swift`

- Eliminated unsafe `try!` / force unwraps across shared, macOS, and iOS code paths.

---

### 4.2 Keychain Error Handling — ✅ Resolved
**Files:** `Keychain.swift`, `SettingsView.swift`

- Surfaced Keychain save/read failures via a user-visible banner in Settings instead of failing silently.

---

### 4.3 CSP in WebViews — ✅ Strong
- Strict CSP (`default-src 'none'`) in both `MessageWebView.swift` and `PhoneMessageWebView.swift`.

---

### 4.4 OAuth/PKCE — ✅ Good (Intentional Exception Noted)
- PKCE with S256, in-memory `code_verifier`, Keychain refresh tokens.
- **Note:** `GoogleAuth.swift` intentionally keeps `prefersEphemeralWebBrowserSession = false` because Google's "unverified app" consent screen requires cookies to complete sign-in.

---

### 4.5 Input Validation & IMAP Password Handling — ✅ Good
- LinkGuard phishing checks and bounded IMAP login retries remain intact.

---

### 4.6 Draft Sync Conflict Resolution — Partially Resolved
**Files:** `PIlotMail/Drafts.swift` (✅ Resolved), `PilotPhone/PhoneCompose.swift` / `PhoneModel+Drafts.swift` (Deferred P3)

- **macOS:** Detects concurrent local/server draft edits and presents **Keep Mac** / **Keep Server** conflict resolution UI.
- **iOS:** Deferred to P3.

---

## 🎨 5. UI & Animation Quality

- **Design System (`Design.swift`)**: Modern Liquid Glass + Classic look toggle, hover actions, Inbox Zero delight, and fixed WebView sizing all preserved.
- **Reduce Motion (Deferred P3)**: Most animations respect `accessibilityReduceMotion`; four `.repeatForever` animations (`Design.swift:352`, `PIlotMail/CalmRead.swift:258`, `PIlotMail/Warmth.swift:166`, `PIlotMail/CasecadeView.swift:686`) remain to be audited/guarded.

---

## 📱 6. Mobile App Parity (PilotPhone)

### 6.1 Feature Completeness

| Feature | Mac | iOS | Status |
|---------|-----|-----|--------|
| Unified Inbox & Calm Mail | ✓ | ✓ | **Parity** (shared `CalmMailCore.swift`) |
| Notes, Set Aside, Waiting On, Screener, Newsletters, Receipts | ✓ | ✓ | **Parity** |
| To-dos (tags, projects, repeat) | ✓ | ✓ | **Parity** |
| Calendar (Today & Calendar views) | ✓ | ✓ | **Parity** |
| Compose, Drafts, Folders, Search, Sync | ✓ | ✓ | **Parity** |
| LinkGuard | ✓ | ✓ | **Parity** (shared `LinkGuardCore.swift`) |
| SpamFilter | ✓ | ✓ | **Parity** (shared `SpamFilterCore.swift`) |
| External Keyboard Shortcuts | ✓ | ✓ | **Parity** (`PhoneApp.swift`, `PhoneThread.swift`) |
| Battery-Aware Polling | ✓ | ✓ | **Parity** (`PhonePowerState.swift`) |
| Focus Engine | ✓ | ✗ | Deferred |
| Routines | ✓ | ✗ | Deferred |
| Menu Bar Companion | ✓ | N/A | N/A |

---

## 📋 7. Prioritized Action Items

### P0 — Critical

| # | Item | Status |
|---|------|--------|
| 1 | Decompose `AppModel` into services/extensions | ✅ Done |
| 2 | Add cache eviction policies (`SummaryCache`, `inlineImages`, `previewCache`, `shCache`) | ✅ Done |
| 3 | Eliminate force unwraps (`try!`, `as!`, `!`) | ✅ Done |
| 4 | Surface Keychain errors in UI | ✅ Done |

### P1 — High

| # | Item | Status |
|---|------|--------|
| 5 | Share core Mac ↔ iOS logic (`*Core.swift` modules including `CalmMailCore.swift`) | ✅ Done (root shared modules; full Swift Package deferred) |
| 6 | Add LinkGuard to iOS | ✅ Done |
| 7 | Add SpamFilter to iOS | ✅ Done |
| 8 | Timer coalescing / tolerance | ✅ Done |
| 9 | iOS launch snapshot silent background refresh | ✅ Done |
| 10 | Draft sync conflict detection (macOS) | ✅ Done |

### P2 — Medium

| # | Item | Status |
|---|------|--------|
| 11 | Battery-aware mail checks (`PowerState` + `PhonePowerState`) | ✅ Done |
| 12 | Parallelize `MailDownloader` (3 concurrent) | ✅ Done |
| 13 | Add `PilotPerf` signposts to Sync, SpamFilter, Downloader | ✅ Done |
| 14 | Reduce Motion audit on `.repeatForever` animations | ⏸️ Deferred |
| 15 | `GoogleAuth` ephemeral session | 🚫 Won't do (breaks Google unverified-app consent cookies) |

### P3 — Low (Deferred)

| # | Item | Status |
|---|------|--------|
| 16 | Shared DTOs for `TodoItem` (steps, repeat) | ⏸️ Deferred |
| 17 | Draft sync conflict UI on iOS | ⏸️ Deferred (macOS done) |
| 18 | External keyboard shortcuts parity on iOS | ✅ Done |
| 19 | Decompose `PhoneModel.swift` into extensions | ✅ Done |

---

## 📊 8. Metrics Summary

| Metric | Before (2026-11-30) | After (2026-12-13) |
|--------|---------------------|--------------------|
| God classes | 2 (`AppModel`, `PhoneModel`) | 0 (both decomposed into stores/extensions) |
| Unsafe force unwraps | 9+ | 0 in reviewed paths |
| Unbounded caches | 4 | 0 |
| Battery-aware polling | None | Both macOS & iOS |
| Shared core modules | Minimal | 9 shared `*Core.swift` / dedupe modules |
| Security issues (Critical / Medium) | 0 / 2 | 0 / 0 (iOS draft conflict UI deferred) |
