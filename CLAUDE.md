# CLAUDE.md: Atrium

Living guide for Claude (and any agent) working in this repo. **Keep it current.** See [Maintaining this file](#maintaining-this-file).

## What this is
Atrium is a personal, single-user command center for **Mac, iPhone and iPad** (Apple Watch later). It brings these into one sleek dark "glass & depth" app:
- AI chats
- journal
- tasks & notes
- planner & habits
- calendar
- booking links
- email
- news
- important notifications
- workouts
- brain training

Each module is a tab in the left sidebar, and a **Today** dashboard is home. It is built for one owner and is not an App Store product.

## ⚠️ This repo is public
Nothing personal may be committed, pushed, or written in a commit message, PR, issue or any other public place ([ADR 0001](docs/decisions/0001-public-repo-private-owner-area.md)).
- **Owner context lives in `private/`.** It's gitignored and exists only on the owner's Mac:
  - `private/OWNER.md`: the owner's accounts, plans, budget, devices, goals, decisions and to-dos. **Read it before planning or making product decisions.**
  - `private/research/`: the 11 research reports and their index. Cite them; don't re-research without reason.
  - `private/gym/` and any other samples: the owner's real data, for building importers. Never copy it into fixtures.
  - `private/denylist.txt`: the terms the hooks block. Add new identifying terms here.
  - If `private/` is missing (a fresh clone or a cloud session), ask the owner instead of guessing.
- **In public files, write "the owner"** and keep details generic. Never write:
  - the owner's name, email, accounts, employer or subscriptions
  - budget figures
  - their location or time zone, or their schedule
  - health, fitness, mood or brain-training data
  - device details
  - absolute paths containing a username
- **The public app name is "Atrium"** ([ADR 0023](docs/decisions/0023-rename-to-atrium.md)). It was "HQ", which ADRs 0001 to 0022 still use. The owner's devices show the same name. Their first name, for greetings, comes from gitignored config.
- **Fixtures, screenshots and snapshot images use made-up data only.** The check can't read images, so review them before committing.
- **Hooks:**
  - Run `make bootstrap` once per clone.
  - The pre-commit, commit-msg and pre-push hooks run `scripts/privacy-check.sh`. It also checks file names and pushed branch names, and keeps the git login out of everything but commit authorship.
  - It fails without `private/denylist.txt`. Only where that file can't exist (a cloud session) set `ATRIUM_PRIVACY_ALLOW_NO_DENYLIST=1`, knowing personal terms then go unchecked.
  - **Never use `--no-verify`.** Fix a false positive in the script, in a reviewed commit, with a case in `scripts/test-privacy-check.sh` (`make test-scripts`).
- **Commit identity:** the repo's local git config uses the owner's GitHub login and GitHub no-reply email. Don't change it.
- **Outside services** (web searches, APIs, issue trackers) never get the owner's details.

## Status (update at every milestone)
- **Phase:** Plan approved 2026-12-17 ([`docs/PLAN.md`](docs/PLAN.md) v1.4, with voice added 2026-12-20, the name Atrium on 2026-12-22 and sync through Cloudflare on 2026-12-25). Decisions are in [`docs/decisions/`](docs/decisions/README.md). The public repo and privacy hooks are set up. **Phase 0 (Foundations) is in progress** on the `phase-0/foundations` branch.
- **Done in Phase 0:**
  - the toolchain (XcodeGen, `make`, swift-format)
  - design system v1 and the Design Gallery
  - the app shell: sidebar, iPhone tabs, ⌘K, `atrium://` links, menu bar, and Settings with Privacy & data
  - the Today dashboard, with placeholder cards
  - spike C7, the module contract ([ADR 0015](docs/decisions/0015-module-contract.md)), with per-window navigation
  - spike C6, the change-to-screenshot loop: `make shot` ([ADR 0016](docs/decisions/0016-change-to-screenshot-loop.md))
  - the test lanes: Mac, Docker ([ADR 0014](docs/decisions/0014-tests-in-docker-where-they-fit.md)), snapshots and the privacy check's own tests (`make check`)
  - spike C5 on a mock CloudKit: the encryption design for synced data ([ADR 0017](docs/decisions/0017-encrypting-synced-data.md), approved)
  - data layer, step 1: the sealed-value format (`Sealing`, [spec](docs/privacy/encryption-format.md)) and Atrium's database with its sealing SQL functions (`Persistence`)
  - data layer, step 2: the sealed mirror (`SealedMirror`). Each synced table's triggers are generated from its description, which is checked against the schema at launch. Rows that can't be opened wait in a local list, and a pass opens them, parents first.
  - data layer, step 3 ([ADR 0018](docs/decisions/0018-encryption-keys-and-recovery-code.md)):
    - keys in iCloud Keychain (`KeyManager`, `KeychainKeyStore`)
    - the recovery code and the locked copy of the keys (`hqr1`)
    - the setup, waiting and recovery screens, Today's notices, and Settings › Encryption (`Encryption`)
    - opening waiting rows in batches, off the main thread, when keys arrive
    - `-AtriumEncryption` shows every screen.
  - signed builds for the Mac and iPhone (step S0 of the sync plan). In them, a made-up key made on the Mac arrived on the iPhone through iCloud Keychain. `make iphone` installs the app.
  - the decision to sync through Cloudflare D1 instead of iCloud ([ADR 0024](docs/decisions/0024-sync-through-cloudflare-d1.md)), after a prototype whose random tests lost nothing typed
  - step S2 of the sync plan: the data layer no longer depends on iCloud sync. Erasing a list leaves its items with no list, and they return if it does.
  - step S3 of the sync plan: the trash in the data layer. Deleted items wait there until the owner erases them. The Trash screen comes with the first module that has items.
  - step S4 of the sync plan: edit times and signatures ([spec](docs/privacy/encryption-format.md)), and the change log (`ChangeLog`), which records what each device has to send. Nothing sends it yet.
  - step S5 of the sync plan: the sync service, in `server/sync/`. It runs only on a Mac and has no login yet, so it can't go online.
  - step S7 of the sync plan: the backup file and restore (`Backup`, [spec](docs/privacy/encryption-format.md)). With only the file and the recovery code, an empty Atrium gets everything back. Nothing in the app makes backups yet.
  - spike B2 on paper ([ADR 0019](docs/decisions/0019-google-rules-for-ai-tools.md), approved): Google's rules for AI tools apply to Atrium from Phase 3. The answer is go, with Google access split by purpose (rule 11). The live check comes in Phase 3.
  - spike C1, built ([ADR 0020](docs/decisions/0020-chatgpt-and-claude-tabs.md)): the Assistant shows ChatGPT and Claude in tabs, each with its own saved sign-in on the device (`EmbeddedSites`, `WebEmbedding`, `AIHub`). The tabs handle uploads, the microphone and sign-in windows such as Apple's, which the owner's test tries on the real sites. Atrium never scripts the pages. A sign-in record of dates only feeds More › Sign-in Test, and `make signin-test-app` builds the Mac copy that runs the 30-day test.
  - spike C2, the note editor ([ADR 0021](docs/decisions/0021-tiptap-for-notes-and-journal.md)): Notes and the Journal will use Tiptap in a web view, chosen after a blind test on the Mac. The same page passes the editor's 81 shared behaviors on the iPhone simulator. Phase 1B builds it in the `Editor` target.
  - spike C3, legible and smooth glass ([ADR 0022](docs/decisions/0022-legible-and-smooth-glass.md)): text on glass meets WCAG AA on the iPhone and iPad simulators, at both ends of the Liquid Glass slider. Cards no longer cast a shadow, which barely showed on the dark canvas but nearly doubled the system's time to draw a scroll's slowest frames on the Mac. A follow-up found what still made gallery scrolls late at 120 Hz: the primary button's `.shadow` gave each layer inside the button a shadow of its own. Its glow is now a shadow of its fill alone, and scrolling met the budget in 14 of 16 recordings. `make contrast` and `make hitches` measure both.
  - the name Atrium, the app icon and the Mac menu bar symbol ([ADR 0023](docs/decisions/0023-rename-to-atrium.md))
- **Next:**
  1. The owner's setup steps in PLAN.md §18.
  2. **Data-layer step 4, sync,** in the steps of `private/plans/sync-d1/PLAN.md`, which the owner approved on 2026-12-25. Steps S0 (signing), S1 (ADR 0024), S2 to S5, and S7 are done.
     - S6: the sync engine. Waiting rows also open after each page it reads. Its Settings › Sync screens and Today notices follow the mockup the owner approved on 2026-12-26 (`docs/design/sync-mockup.html`).
     - S8: sign-in and the first deploy. The `keyBackup` row syncs, so the recovery code works on another device, and a device detects whether Atrium was set up before (ADR 0018, Consequences).
     - S9: daily backups, a week on three devices with made-up data (spike C5), then real data once the owner says go
  3. The rest of Phase 0:
     - C1's 30-day sign-in test, which the owner runs in the Mac test copy, then on iPhone and iPad
     - C2's feel test on iPhone and iPad
     - C3's follow-ups:
       - hitches as a scroll starts, which put 2 of 16 gallery recordings just over budget: the system took 7.3–9.5 ms to draw a scroll's first frames, in the old code too
       - opening ⌘K and changing the time of day, which still hitch on the Mac, where Atrium's own work takes 7–9 ms a frame
       - hitches on iPhone and iPad, measured on the devices
     - spikes C9 and C10

## Working agreement with the owner
- **Quality over speed.** Thorough research is welcome.
- **Plan before building.**
  - Ask clarifying questions and present a plan.
  - Get approval before each phase.
  - Mock up major new screens and get sign-off before building them.
- **Questions.** Every question comes with a recommendation. Explain trade-offs in plain language.
- **Scope.**
  - Apple-only, single user.
  - Running costs stay within the owner's monthly budget (`private/OWNER.md`). The $99/yr Apple Developer Program is separate.
- **Git.**
  - Commit or push only when asked.
  - Work on feature branches; `main` holds reviewed work.
  - Never commit secrets (`.env`, keys, `.p8`, `credentials*.json`, `.claude/settings.local.json`) or anything from `private/`.

## Key documents
| Path | What |
|---|---|
| `docs/PLAN.md` | The plan: modules, architecture, roadmap, costs, risks, decisions |
| `docs/decisions/` | ADRs, one per accepted decision (template in its README) |
| `docs/design/` | The approved mockups (`dashboard-mockup.html`, `encryption-mockup.html`, `sync-mockup.html`) and `tokens.md` (design tokens and theming rules) |
| `docs/privacy/data-map.md` | Every place Atrium's data can go: who can read it, how long it's kept, and the owner's controls |
| `docs/privacy/encryption-format.md` | Atrium's sealed-value format (`hq1`): keys, padding, encryption and test vectors |
| `private/` | Owner context, research and samples. Local only (see above). |

## Architecture (accepted; see ADRs 0002–0006 and 0024)
- **Client:**
  - **Platform:** SwiftUI multiplatform for iOS/iPadOS/macOS 27 (watchOS 27 later), in **Swift 6** language mode.
  - **Code layout:**
    - One local SwiftPM package, `Packages/AtriumKit`, with platform targets: `Core`, `Sealing`, `ModuleKit`, `DesignSystem`, `Persistence`, `Encryption`, `Sync`, `Integrations`, `AI`, `EmbeddedSites`, `WebEmbedding`, `Editor` and `Voice`.
    - Feature targets live under `Features/` (Dashboard, AIHub, Journal, TasksNotes, Planner, Calendar, Booking, Email, News, NotificationCenter, Gym, BrainTraining, Settings).
    - **Built so far:** `Core`, `DesignSystem`, `ModuleKit` and `Shell` (the app chrome: sidebar, tabs, ⌘K, Settings). `Sealing` seals and opens synced values, dates and signs edits, and holds the recovery code's format. `Persistence` opens Atrium's SQLiteData database, adds the sealing SQL functions to it, keeps each synced table's sealed copy in step, and looks after the keys. `Encryption` is the model and screens for the key and the recovery code, which the shell shows over every window, in Settings and as notices on Today. `EmbeddedSites` describes the websites Atrium shows in tabs: where each navigation goes, which pages are sign-ins, and the sign-in record. `WebEmbedding` runs a site in a `WKWebView` by those rules (`WebTab`). The features are `Dashboard`, `AIHub` (the Assistant, with the ChatGPT and Claude tabs), `DesignGallery`, and `Placeholders` (the "arrives in Phase N" screens). `AppModules` lists the modules the app registers (`AppModules.all`), so tests check the real list.
    - **Portable targets** (today `Core`, `Sealing` and `EmbeddedSites`) import only Foundation, so they're also tested on Linux in Docker ([ADR 0014](docs/decisions/0014-tests-in-docker-where-they-fit.md)). Apple-only APIs go behind `#if canImport(...)`, as in `Log.swift`. Linux's Foundation lacks some newer shortcuts, such as `URL.applicationSupportDirectory`, so portable code uses the `FileManager` forms. `Sealing`'s encryption needs CryptoKit, so its key tests run only on the Mac. On Linux, `Package.swift` declares only the portable targets. New logic that needs no Apple framework goes in a portable target.
    - Thin app targets: Atrium, AtriumWidgets, AtriumShare (AtriumWatch later).
  - **Module contract:**
    - Each feature implements `AtriumModule`, which covers the descriptor, root view, URL routes (`atrium://<module>/<route>`), dashboard tiles, search provider, palette commands, AI tools, notification sources, settings pane, namespaced migrations and synced tables.
    - **Feature modules never import each other.** They communicate only through ModuleKit and the link graph.
  - **State:** `@Observable @MainActor` models plus pointfreeco/swift-dependencies. Not TCA.
    - `AppModel` holds what every window shares: the modules, the owner's details and the clock.
    - Each window has its own `WindowModel`: its selection, iPhone tabs, ⌘K and route requests.
  - **Route requests:** a link or command reaches its module as a `RouteRequest` with an origin. Only `.inApp` is the owner's own request. `.external` (an `atrium://` link from outside) and `.launchArgument` are untrusted, so an action they ask for needs the owner's confirmation (rule 5).
  - **Navigation:** NavigationSplitView on Mac and iPad; `TabView` with `.sidebarAdaptable` on iPhone.
  - **Mac extras:** a `MenuBarExtra`, a ⌘K panel, and a global hotkey (sindresorhus/KeyboardShortcuts).
- **Persistence and sync** ([ADR 0024](docs/decisions/0024-sync-through-cloudflare-d1.md)):
  - **Personal data** lives in SQLite on each device, through Point-Free's **SQLiteData** and GRDB. Atrium's own engine syncs it through a Cloudflare Worker with a D1 database, in the owner's account. SQLiteData's CloudKit sync goes unused. The service is built in `server/sync/`, whose README holds the contract between it and the devices. The engine isn't built yet.
  - **Nothing destroys work it hadn't seen.** The service decides every conflict, field by field, and the latest edit shows. Text that loses is kept. Deleted items wait in a trash that only the owner empties.
  - **Encryption** ([ADR 0017](docs/decisions/0017-encrypting-synced-data.md)): the app reads and writes plaintext tables that never leave the device. A sealed copy of each table syncs, which triggers keep in step. The triggers are generated from one description of each table.
    - Each value is sealed in the `hq1` format ([spec](docs/privacy/encryption-format.md)) by the SQL functions `atrium_seal`, `atrium_open` and `atrium_opens`, which `AtriumDatabase` adds to every connection.
    - `SealedMirror` lists the synced tables (`SyncedTable`), parents first. At every launch, `AtriumDatabase.open` checks them against the schema and creates their triggers on the connection that writes.
    - A synced row that can't be opened waits in `unopenedRows`, and its last good copy stays. That happens before the key arrives, for a damaged value or a newer format, and while its parent hasn't arrived or waits too. `SealedMirror.openWaitingRows(in:batchSize:)` opens what it can, parents first, in batches that are each a write of their own.
    - `erasedRows` lists the rows erased for good. An item whose list is there opens with no list. Its sealed copy keeps the list's ID, so it returns if the list does.
    - **The trash** (`Trash.swift`): an item is in it while its `deletedAt` holds a date. What belongs to the item is hidden with it and returns with it. `SealedMirror` has `moveToTrash`, `putBack` and `erase`. Erasing also takes what the owner sees inside the item, and passes over anything that waits to be opened.
    - **The change log** (`ChangeLog`): the triggers record each edit as they seal it. `versions` holds each field's last edit: its time, what it replaced on screen (`base`), and whether it was sent. `erasedRows` holds the same for an erase, with the edits its author had seen.
      - An edit is always later than what it replaces, even if the clock was set back (`EditTime`).
      - To find what to send, write `"state" <> 0` word for word, or SQLite reads the whole table.
      - Signing happens when a change is sent, not in the database, so erasing works without the key. `Keyring.sign` and `check` take a `SignedChange`. `.cannotTellYet` means the key or an update may still arrive.
    - `SealingKeys` holds the keys. They may arrive after the database opens: until then, saving fails with `KeyUnavailableError` and values wait.
    - **Keys** ([ADR 0018](docs/decisions/0018-encryption-keys-and-recovery-code.md)): `KeyManager`, an actor, reads them from a `KeyStore` (`KeychainKeyStore` in the app, `InMemoryKeyStore` in tests and demos) and gives them to `SealingKeys`. The oldest key seals; the others only open.
      - When keys arrive, it opens the waiting rows in the background.
      - It makes the first key, and locks a copy of every key with the recovery code into the one-row `keyBackup` table.
      - It never deletes a key.
    - **A backup** (`Backup`) is one encrypted file, in the `ab1` format, that the recovery code alone can open. It copies the sealed tables, `versions` and `erasedRows`, so a restored device acts like one that was offline since the backup was made.
      - It restores only into an empty Atrium, all of it or none.
      - A new table that syncing needs joins `Backup.tables`. Its columns are text or integers, because SQLite's JSON rounds a real and turns a blob into NULL.
    - **The database file** is `AtriumDatabase.defaultURL()`: `Application Support/Atrium/Atrium.sqlite`. Its folder, `DeviceFolder.url()`, is excluded from device backups on iPhone and iPad, so plaintext never reaches iCloud Backup. Other files that must stay on the device go there too, such as the Assistant's sign-in record.
  - **Search:** FTS5. A content-addressed blob store lives in the App Group container.
  - **Revisions:** an append-only `revisions` table for long text.
- **Server** (in `server/`, built in Phase 3; [ADR 0004](docs/decisions/0004-companion-server.md)):
  - **Stack:** TypeScript on Node LTS with **Hono**, SQLite, and Litestream backups to R2/B2. It runs on one Fly.io machine behind Cloudflare.
  - **Modules:** api, booking, watchers (Gmail, Graph, IMAP), triage, google-ai (the client for Google's MCP servers, rule 11), push (APNs), scheduler, vault (KMS), relay, and later mcp.
  - **Holds only integration data:** OAuth tokens, email metadata/triage (30-day TTL), bookings and news.
  - **API contract:** OpenAPI generates both the Swift client and the TS types.
- **AI** ([ADR 0005](docs/decisions/0005-ai-models-and-spending.md)):
  - **On device:** FoundationModels `LanguageModelSession` over interchangeable models: on-device `SystemLanguageModel`, Private Cloud Compute, Claude via **anthropics/ClaudeForFoundationModels** (beta; `.appAttest` in release builds, `.apiKey` in development), and OpenAI.
  - **Server jobs:** the official `@anthropic-ai/sdk` with the Messages API. Batch is only for public news.
- **Tooling:**
  - XcodeGen `project.yml`; the generated `.xcodeproj` is gitignored.
  - `make` targets, swift-snapshot-testing, and Xcode MCP (`xcrun mcpbridge`).
  - Xcode Cloud → TestFlight (internal), with a **weekly scheduled build** because builds expire after 90 days.

## Non-negotiable rules

### Privacy & security
1. **Personal content is encrypted on the device before it syncs** ([ADR 0013](docs/decisions/0013-owner-owns-and-controls-all-data.md)):
   - This covers journal, notes, tasks, habits, workouts, brain scores and AI chats. Use CryptoKit AES-GCM, with keys in iCloud Keychain plus a recovery key.
   - The sync service sees only metadata: random IDs, item and field names, edit times and which device made them, rough sizes, links between items, and when and from where a device connects ([ADR 0024](docs/decisions/0024-sync-through-cloudflare-d1.md)).
   - Notifications never show journal text.
2. **Health data:**
   - Never store HealthKit data, or values derived from it (HRV, sleep, readiness), in iCloud (App Store Guideline 5.1.3(ii)), the sync service or its backups.
   - The Mac gets aggregates only, through the E2E-encrypted relay.
   - HealthKit is iPhone/Watch only.
3. **A server holds personal content only as ciphertext it can't open.**
   - The sync service holds journal, tasks, notes, habits, workouts, brain scores and AI chats that way, and never Apple Health data.
   - The companion server holds none of these.
4. **Cloud AI never receives journal text** without a per-request opt-in ([ADR 0006](docs/decisions/0006-journal-cloud-ai-opt-in.md)). Default to the on-device model for personal text.
5. **AI proposes, the owner confirms:**
   - Every write or outbound action from AI is a **proposal** with an exact preview, undo and an audit-log entry.
   - Untrusted content (email, booking notes, web, news) is read only by a quarantined call with **no tools** and schema-constrained output.
   - Once a session has read untrusted content, outbound tools need fresh confirmation.
6. **No analytics or telemetry SDKs.** Logs never contain email bodies, subjects or tokens.
7. **No secrets in the repo or the app binary:**
   - Claude uses App Attest.
   - User-entered keys go in the Keychain.
   - Server secrets live in the platform secret store.
   - Refresh tokens never leave the server vault.
8. **Everything is exportable.** Disconnecting an account revokes its tokens and deletes everything Atrium holds from it, on the server and on every device. Items the owner made from it, such as tasks, are listed so the owner can keep or delete them ([ADR 0019](docs/decisions/0019-google-rules-for-ai-tools.md)).
9. **The owner's details stay private.** Keep them out of every public file and every request to an outside service (see "This repo is public").
10. **The owner owns and controls all of their data** ([ADR 0013](docs/decisions/0013-owner-owns-and-controls-all-data.md)):
    - Every service runs in an account the owner owns. Never set anything up in another account.
    - AI runs only under no-training terms. Personal data never goes to provider features that store content (files, batches, managed agents, playgrounds). OpenAI calls send `store: false`.
    - **A change that adds an integration, or a new place data can go, updates [`docs/privacy/data-map.md`](docs/privacy/data-map.md) and the in-app Privacy & data list in the same commit.**
11. **Google's rules for AI tools** ([ADR 0019](docs/decisions/0019-google-rules-for-ai-tools.md)). These bind Atrium once it calls Google's APIs, in Phase 3, and cover Gmail, Google Calendar and any later Google service.
    - **Two OAuth clients:**
      - Ordinary features use the sync client and Google's REST APIs.
      - Anything an AI reads or does in Google goes through Google's MCP servers. It uses the agent client, which is marked "Use this client for an AI-powered agent", and only the server calls them.
    - **What never reaches AI:**
      - Atrium's synced copies of Google mail and events never reach a model, cloud or on-device.
      - They never reach Atrium's own MCP extension or connector either.
      - From Phase 3, Google calendars that Apple's calendar store syncs count as Google data. Until then AI may read them, as the owner chose. The AI's calendar input sits behind one adapter, so Phase 3 can switch its source.
    - **Owner control:**
      - Each AI feature that uses Google data starts off. Turning it on shows what it reads, which AI provider gets it and why, immediately before an explicit "Turn on". The API terms require that opt-in.
      - Each AI action is a proposal first. When Google's server asks for approval, that request is the proposal.
    - **Retention and storage:**
      - Mail and events are kept only while connected and only as features need, encrypted at rest.
      - Anything derived from them is deleted within 30 days, whether AI or ordinary code made it: triage labels, summaries, sender statistics, search indexes, and chat turns that used them.
      - Triage feedback becomes rules the owner confirms, never training.
      - Atrium's copies of Google mail and events stay out of iCloud and the sync service.
    - **Cost:** Atrium stays on Google's free Standard tier.
    - **The ADR's "Readings" section** lists the judgment calls behind these rules. Check it before relaxing any of them.

### Claude API
- **Before writing Claude API code,** load the `claude-api` skill and read its TypeScript README. Use the official SDKs only: `@anthropic-ai/sdk` on the server, and Anthropic's Claude for Foundation Models package in Swift. Never use OpenAI-compatible shims for Claude.
- **Default model:** `claude-opus-5-5` for every cloud AI job (the "Max" preset, ADR 0005), unless the owner has chosen otherwise for that feature. Record changes in an ADR. **Never downgrade a model for cost on your own.**
- **Required request patterns:**
  - Adaptive thinking (Opus 5.5 thinking can't be disabled; control depth with `output_config.effort` and set it explicitly, because the default is `medium`).
  - `output_config.format` for structured output. No forced `tool_choice`, which returns 400 on 5.5 models.
  - Server-side `fallbacks: "default"` (beta `server-side-fallback-2026-07-01`).
  - Prompt caching with stable prefixes.
- **Cost logging:** log `usage` on every call and price it locally. Enforce the monthly hard cap (its value lives in private config).

### Design
- **Liquid Glass on chrome only:** the sidebar, toolbars, tab bar, ⌘K palette and inspector.
- **Content surfaces are "smoked" cards:** a white 6–9% fill and a hairline stroke, over a dark MeshGradient canvas (`canvas.base #07080C`) whose palette follows time of day.
  - No surface casts a shadow. On the dark canvas a shadow barely shows, yet it nearly doubled the system's time to draw a scroll's slowest frames ([ADR 0022](docs/decisions/0022-legible-and-smooth-glass.md)).
  - No view takes the `.shadow` modifier, which gives each layer inside the view a shadow of its own, the text too. The gallery's 16 primary buttons had 48 such shadows, and they made its scrolls late. A glow is a shadow of one shape's fill, as the primary button's is: `.fill(color.shadow(.drop(...)))`. `make lint` refuses `.shadow(` but allows `.shadow(.`.
- **Use semantic tokens from `DesignSystem`, never literals.** The `DesignSystem` target is the source of truth; [`docs/design/tokens.md`](docs/design/tokens.md) explains the values.
  - Spacing and sizes come from `theme.spacing` and `theme.metrics`. A size only one view needs gets a named constant.
  - Accent text on anything brighter than a card (a tint, a control, the hero) uses `accentOnTint`. Secondary text on a fill or on glass uses `secondaryOnFill`, because glass brightens whatever is under it ([ADR 0022](docs/decisions/0022-legible-and-smooth-glass.md)).
- **Themeable** ([ADR 0012](docs/decisions/0012-themeable-design-system.md)): values come from the current `Theme`, and "Glass & depth" is the default. A theme can't weaken contrast or accessibility behavior.
- **Accent colors:** each module has one. Color is never the only signal.
- **Text contrast:** ≥ 4.5:1, or ≥ 3:1 for large text (≥ 18 pt, or ≥ 14 pt bold). Aim for 7:1 on small text. Token tests can't see glass, so `make contrast` measures every word in `make shots`' images.
- **Accessibility settings must work:** Reduce Transparency (opaque fills, solid canvas), Increase Contrast and Reduce Motion (crossfades only).
- **Layouts adapt to width and text size:** a row of buttons, chips or indicators uses `FlowStack`, so it wraps instead of squeezing, and `ViewThatFits` picks a shorter form. Text never breaks mid-word.
  - Actions pinned to the bottom of a screen scroll with its content at accessibility text sizes, where they'd cover much of the screen (the encryption screens' `ScreenLayout`).
- **The dashboard is finite** and its numbers are computed in code. The AI only phrases facts it is given.

### Swift conventions and gotchas
- **Swift 6 mode:** set `SWIFT_VERSION = 6` explicitly; Xcode's template defaults to 5.0. Use `@concurrent` for heavy work and keep UI models on `@MainActor`.
- **SDK 27 changes:** `@State` is a macro in SDK 27, and `@ContentBuilder` replaces some older builders. Check current docs before assuming older SwiftUI APIs.
- **SQLiteData schema rules:**
  - UUID primary keys, no UNIQUE constraints.
  - **Additive migrations only.**
  - Last-writer-wins per column.
  - Long text goes in `revisions`.
  - SQLite compiles every trigger into each statement it prepares, so bulk writes go through SQLiteData's query builder or one reused statement. Raw SQL prepared per row is about 14 times slower.
  - Never set `eraseDatabaseOnSchemaChange`, even in debug builds: the owner's real data may be in them. Never log SQL with its values (`expandedDescription`).
  - `AtriumDatabase.open(at:)` gives tests and previews a temporary database, as SQLiteData does. To test the real file, wrap it in `withDependencies { $0.context = .live }`.
  - **Synced tables** follow the rules that `SealedMirror` checks at launch (`SyncSchemaError` lists them):
    - Both copies are `STRICT`.
    - Neither copy has a `CHECK`.
    - Each `NOT NULL` plaintext column has a default of its own type.
    - Both copies have a `deletedAt TEXT` column, which descriptions never name.
    - Each plaintext reference is optional text, with no default, `ON DELETE SET NULL` and an index that starts with it. Sealed tables have no foreign keys.
    - A reference is `belongsTo` (the item is hidden and erased with its parent, like a task in a list) or `refersTo` (it isn't).
    - A table that doesn't sync may refer to a synced row only with `ON DELETE CASCADE`, or `SET NULL` on a column that can be NULL. Anything else would stop an erase.
    - To add a synced table, a migration creates both `x` and `sealedX`, and a `SyncedTable` joins the mirror's list after its parents.
  - **Only `AtriumDatabase.open` may open Atrium's database for writing.** The triggers are temporary and live on its writer, so edits from another connection would never sync.
  - **Nothing that runs while Atrium saves a synced change may fail.** The engine will save a page of changes in one transaction, so one failure would block the page.
    - Inside a trigger, SQLite swaps `OR IGNORE` and `OR REPLACE` for the policy of the statement that fired it, and an upsert's update makes that `ABORT`.
    - So triggers use upsert clauses (`ON CONFLICT … DO …`) and `WHERE` conditions instead.
  - **Delete an item with `moveToTrash`.** A plain `DELETE` of a synced row fails.
  - **List items from the table's generated view,** such as `visibleTasks`. The table itself also holds what's in the trash.
  - **Never `INSERT OR REPLACE` into a synced table.** Replacing a list deletes it first, which takes its items out of it on this device. Use an upsert.
- **The `hq1` format, `as1` signatures, edit times, the recovery code and the `hqr1` locked copy are frozen.** Data already sealed, edits already signed and codes on paper depend on them. A change needs a new version (`hq2`, `as2`, `hqr2`), and [the spec](docs/privacy/encryption-format.md) changes with it. Edit times have no version, so they never change. Their known-answer tests come from an independent implementation (`scripts/sealing-reference.py`); don't regenerate them from Atrium's own code. Its labels still say `HQ` and `hq` on purpose, because they're inputs to the encryption, so never rename them ([ADR 0023](docs/decisions/0023-rename-to-atrium.md)). The backup format (`ab1`) freezes with the first real backup, in step S9.
- **Macros:** SQLiteData's dependencies (swift-structured-queries, swift-perception) use Swift macros.
  - Opening the project in Xcode asks to "Trust & Enable" them once.
  - `make` passes `-skipMacroValidation` to `xcodebuild`, which otherwise stops at that prompt.
  - Xcode Cloud will need `defaults write com.apple.dt.Xcode IDESkipMacroFingerprintValidation -bool YES` in `ci_scripts/ci_post_clone.sh`.
- **Web views (`WKWebView`):**
  - Google sign-in is blocked inside them, so ChatGPT and Claude tabs need email or Apple sign-in. Atrium explains the refusal and never changes its user agent to get past it.
  - Never script vendor pages: no user scripts, `evaluateJavaScript` or message handlers ([ADR 0020](docs/decisions/0020-chatgpt-and-claude-tabs.md)).
  - Atrium's own editor page is the one page Swift may script ([ADR 0021](docs/decisions/0021-tiptap-for-notes-and-journal.md)). It ships in the app and loads only through its own URL schemes. Its content security policy allows nothing else, Atrium refuses every navigation, and it talks to Swift through one message handler.
  - Never log or store a tab's address: chat addresses hold conversation IDs. `Log.web` logs error domains and codes only.
  - An embedded site's `dataStoreID` never changes, or its tab starts signed out. A new site gets a new random one.
  - `webView.url` shows the provisional address while a page loads. Read it only when `isLoading` is false, or in `didCommit` and `didFinish`.
  - WebKit raises if a page dialog's completion handler is never called. `WebDialog` answers "no" in an `isolated deinit` when the owner doesn't.
  - WebKit drops a `mailto:` navigation that a script starts (a click, `location` or `window.open`) before asking the delegate, so tests can't exercise one. The navigation rules' unit tests cover mail links.
  - WebKit works in `swift test` and on the iOS simulator. Tests load pages with `loadHTMLString(_:baseURL:)`, with no network, into `.nonPersistent()` stores, so they leave nothing on disk.
  - WebKit runs a page's frames (`requestAnimationFrame`) close to 60 times a second, even on a faster display, and not at all while the window is off screen. `performance.now()` counts whole milliseconds, so time a page's work from Swift, or average many samples.
  - A page that Atrium ships needs a `viewport` tag (`width=device-width, initial-scale=1`). Without one, iOS lays the page out 980 pixels wide and shrinks it to fit.
  - On iPhone and iPad, `Library/WebKit` (where the tabs' sign-ins live) is excluded from device backups before a tab loads.
  - The Mac sandbox needs `network.client` for web views, `device.audio-input` for the microphone, and `files.user-selected.read-only` for uploads.
  - Switching modules on the Mac and iPad rebuilds a module's view, so the Assistant's tabs reload. Keeping them alive is a Phase 1B item.
  - HTML email uses a non-persistent data store, JS off, remote content blocked via `WKContentRuleList`, and sanitized HTML.
- **120 Hz on iPhone:** `Info.plist` sets `CADisableMinimumFrameDurationOnPhone`. Without it, iPhone runs an app's own animations at 60 Hz at most ([Apple's ProMotion guide](https://developer.apple.com/documentation/quartzcore/optimizing-iphone-and-ipad-apps-to-support-promotion-displays)). iPad and the Mac ignore it.
- **Usage descriptions** in `project.yml` (camera, microphone, Face ID) are unconditional. One limited to `[sdk=iphone*]` leaves the Mac's value empty, which the Mac build warns about.
- **On-device model limits:** about a 4K-token context. Keep its prompts small.
- **Signing and names:** `Config/Atrium.xcconfig` holds generic defaults (ad-hoc signing, the name "Atrium"). The owner's team goes in the gitignored `Config/Private.xcconfig` (see `Private.xcconfig.example`), and the team ID is in the denylist.
  - The bundle ID `app.personalatrium.atrium` is permanent. The keychain, passkeys and TestFlight depend on it.
  - The Mac's sandbox permissions are build settings in `project.yml`. `Atrium.entitlements` holds only the keychain group, and applies only when `ATRIUM_ENTITLEMENTS` names it: macOS kills an app that claims a group without a team's signature.
  - macOS ties an app's data folder to its signature. When the signature changes, macOS holds the app at launch, before any of its code runs, until the owner answers a prompt. Other programs, such as a terminal, can't read a signed app's folder.
- **Launch arguments** (for screenshots and design review; they never touch data):
  - `-AtriumDayPhase morning|day|evening|night` pins the clock's time of day. It isn't a preview, so the hero shows no "Back to now".
  - `-AtriumGenericOwner YES` uses made-up owner details. `make shots` always passes it.
  - `-AtriumReduceTransparency YES`, `-AtriumIncreaseContrast YES`, `-AtriumReduceMotion YES`
  - `-AtriumModule <id>`, `-AtriumLink atrium://<module>/<path>` (for example `atrium://gallery/controls`), `-AtriumOpenPalette YES`
  - `-AtriumEncryption <state>` (`ready`, `setup`, `code`, `check`, `waiting`, `recover`, `banner`, `finish` or `unavailable`) uses a made-up key in memory and a throwaway database, never the keychain or the owner's data. An unknown value shows `ready`. `make shot` and `make shots` pass `ready` unless told otherwise.
  - `-AtriumTour YES` runs the smoothness tour (`SmoothnessTour`) in the first window. It waits up to 20 seconds for Instruments, and 5 more because signposts switch on before Instruments records them. Then it scrolls, opens ⌘K, previews each time of day and switches modules, and quits Atrium on the Mac. On a display faster than 120 Hz, it first moves its window to a slower display, and moves it back before it quits. `make hitches` passes it.
  - Opening an `atrium://` link with `simctl openurl` shows an "Open in Atrium?" prompt that can't be tapped from a script, so use `-AtriumLink`.
  - simctl has no command for Reduce Transparency or the Liquid Glass slider, but a simulator's defaults do, and apps read them when they launch. `make shots` sets them with `simctl spawn <udid> defaults write`, then puts them back.
    - Reduce Transparency is `com.apple.Accessibility EnhancedBackgroundContrastEnabled`. `ReduceTransparencyEnabled` does nothing.
    - The slider is `com.apple.UIKit UIViewGlassTintAmount`: 0 is Clear, 0.5 the default and 1 Tinted.
- **The canvas on iOS:** a `NavigationStack` paints an opaque background over anything behind it, so a stack's root view applies `atriumNavigationCanvas()`, which draws the canvas with `containerBackground(for: .navigation)`. That placement doesn't exist on macOS. A sheet is a window of its own, so a sheet's stack passes `inSheet: true`, which draws the canvas on the Mac too.
- **Sidebar selection:** iPadOS fills the selected row with the tint, which is a bright blue that white text can't meet 4.5:1 on. The sidebar sets `.tint(style.selection)`.
- **Text:** `Text + Text` is deprecated in SDK 26+. Use interpolation.
- **`String(format:)`:** `%d` takes 32 bits, so it cuts today's milliseconds since 1970. Use `%ld`, or `String(_:)`.
- **`onAppear` order:** a view drawn before a state change can run its `onAppear` after the change. Don't infer state from it. (A detail pane's late `onAppear` once undid the iPad's launch module.) Only modules pushed onto an iPhone stack report themselves visible.
- **`@State` in SDK 27** may evaluate its initial value again on each re-init, so model `init`s have no side effects. `WindowModel.start(with:)` runs once, on appear.
- **Bars over scrolling content** (such as the sidebar's Settings footer) use `safeAreaBar`, not `safeAreaInset`, so rows fade under them instead of drawing through.
- **URLs:** `URLComponents` leaves `&`, `=` and `+` unencoded in query values. `Route` encodes them itself.
- **Swift Testing:** a closure whose only `try` is inside `#expect(try …)` isn't inferred as throwing. Write `{ db throws in`.
- **A test stand-in that waits for the test** (as `StubOwnerCheck` does while it holds) gives up after ten seconds and records an issue, so a bug fails the tests instead of hanging them.
- **Typed throws in closures:** inside a closure, a `catch` sees `any Error` even when the `do` calls only functions with typed throws. Write `do throws(KeyManagerError) { … }` to keep the type.
- **The keychain without entitlements** doesn't fail a read: it finds nothing, as if there were no key. Only writes fail (`errSecMissingEntitlement`). `KeychainKeyStore` checks whether it could write before it reports "no key", so the app never offers setup when it couldn't keep the key. Xcode gives simulator builds a stand-in `application-identifier` entitlement, so the simulator's keychain works. A Mac build has a keychain only when a team signs it, and shows "Not available in this build" otherwise.
- **Presented sheets and covers** don't reliably inherit Atrium's design environment, so they apply `atriumDesignRoot` again (as `encryptionScreens(_:in:)` does).
- **`isSceneCaptured`** (screen recording or sharing) exists only on iOS. A view that hides a secret also hides it when `scenePhase` isn't `.active`, so the app switcher's picture never holds it.
- **Inside a `Form`, a `Label` puts its icon in the form's icon column,** far from its title. A component that must look the same everywhere sets its own `LabelStyle`, as `AtriumStatusLabel` does.
- **A text field on glass sets its prompt's color** (`TextField(_:text:prompt:)` with a styled `Text`). The system's placeholder gray measured 2.4:1 on the ⌘K palette.
- **`NSApp` is nil in `swift test`,** so Mac code that tests reach writes `NSApp?`.
- **Tests of synced tables** use `MirrorFixture`. `edit` writes as the owner does. `fromSync` writes as the sync engine will, by setting `WriteOrigin.isSyncing`. `eraseFromSync` also lists the erase, because a device can hear of one for a row it never had. `ChangeLog.$clock` sets the clock that dates edits.
- **The sync service** (`server/sync/`):
  - Run Wrangler, Cloudflare's developer tool, only through its `pnpm` scripts. They read `local.env`, which stops usage figures and a request that asks Cloudflare where the Mac is. Don't use Cloudflare's `cf` CLI, which Wrangler suggests to agents.
  - The local D1 doesn't enforce D1's limit of 2,000,000 bytes in a value, so a passing test doesn't prove that a push fits.
  - Keep the `CROSS JOIN`s in its SQL. They make SQLite read what was pushed first. Its own order once read 6.5 million rows for 100 notes.
  - Its log never holds a body, an ID or an error's text, which can quote what a device sent.
- **Snapshot tests:**
  - They run only on the iOS simulator (`make snapshots`), which needs Developer Mode (`DevToolsSecurity -enable`, an admin password).
  - `assertAtriumSnapshot` (`SnapshotSupport.swift`) pins dark mode, English, UTC and the accessibility settings. `.phone` shows a whole iPhone screen, and `.tallPhone` all of a screen that scrolls.
  - Outside a scene, `scenePhase` is `.background`, so a view that hides while Atrium isn't in front needs `.environment(\.scenePhase, .active)`.
  - The simulator can't load a test bundle from inside `~/Documents` ("Failed to create a bundle instance"), so `make snapshots` uses Xcode's default DerivedData, not `build/`.
  - If every snapshot fails with "you don't have permission", macOS is refusing the simulator access to `~/Documents`. It started after the rename to Atrium gave the package a new folder. The owner can allow it in System Settings › Privacy & Security › Files & Folders. Until then, run `make snapshots` in a clone outside `~/Documents`, and copy the images back.
  - Don't put a `.snapshots(record:)` trait on a suite: it overrides `RECORD`.
  - They allow 0.5% of an image to differ, so a changed word can still pass. After changing text that many screens share, run `make snapshots RECORD=all`, read the images, and keep only the ones that changed.
  - Give each view a fixed date, calendar and time zone (UTC), so images don't depend on the machine.
  - Liquid Glass doesn't render in them. `make shots` covers the chrome.
  - Capsule outlines show faint slivers at their ends in the images. The app draws them cleanly, so ignore them.
- **Screenshots cover the iPhone and iPad simulators only** ([ADR 0016](docs/decisions/0016-change-to-screenshot-loop.md)). Capturing a Mac window needs Screen Recording, and Mac UI tests need Automation Mode. Neither is on, so the owner checks the Mac app by hand.
- **Instruments** ([ADR 0022](docs/decisions/0022-legible-and-smooth-glass.md)):
  - `make hitches` records with only the Hitches and Points of Interest instruments, attached to Atrium. The Animation Hitches template wrote 84 GB in 90 seconds, and recording every process made a trace take over 10 minutes to save.
  - Atrium launched by `xctrace record --launch` didn't run its tour, so the script starts Atrium itself.
  - A trace names the Mac and its model. Keep traces in `build/`.
  - Release builds compile both Mac architectures unless `ONLY_ACTIVE_ARCH=YES`, which `make hitches` passes.
  - Instruments records only the frames the screen shows. While Atrium's window is covered, or the Mac is locked or asleep, it records almost none of Atrium's frames and finds no hitches. That spoiled 10 of 21 recordings in one day. So `make hitches` won't start on a locked Mac, the tour logs when its window is hidden, and the report refuses a recording with too few of Atrium's frames.
  - The tour's frame clock asks for the display's full rate but gets 120 frames a second at most. A faster display then shows some frames twice, and Instruments counts each as a hitch. So the tour moves its window to a display of 120 Hz or less, if there is one, and the report won't judge the budget on a faster one.
  - Compare builds within one session, alternating their recordings. The same build's GPU time varied by about 1.2 ms a frame between sessions, enough to move the old code's gallery scroll from 8.3–16.6 ms of hitches a second to 0–2.8.
  - Instruments sometimes leaves up to 3 in 10 of Atrium's frames out of its updates table, while the system still draws a new frame on nearly every refresh. Count the system's renders on Atrium's display before believing Atrium skipped frames.
- **Formatting:** `make lint` must pass. `.swift-format` doesn't indent `#if` blocks.
  - It mangles an `#if` inside a modifier chain, so platform-specific modifiers go in a small `ViewModifier`.
  - Its `NeverForceUnwrap` rule skips only files that `import Testing`, so test support files import it too.
- **Module boundaries:** `make test` builds with `--explicit-target-dependency-import-check error`, so importing a module a target doesn't declare fails the build.

## Commands
| Command | What it does |
|---|---|
| `make help` | Lists the commands. |
| `make bootstrap` | Turns on the privacy git hooks. Run once per clone. |
| `make privacy-check` | Checks staged files and the git identity for personal data and secrets (the pre-commit hook runs this too). |
| `make gen` | Generates `Atrium.xcodeproj` from `project.yml` (XcodeGen). The build targets run it first. |
| `make build` | Builds for Mac, iPhone and iPad (also `build-mac`, `build-ios`, `build-ipad`). |
| `make test` | Runs the unit tests on the Mac (`swift test` in `Packages/AtriumKit`, with the import check). |
| `make test-ios` | Runs the tests that need iOS (Core's and WebEmbedding's, such as keeping folders out of device backups) on the iPhone simulator. |
| `make test-scripts` | Tests the privacy check against throwaway repos, with macOS's bash 3.2. |
| `make test-docker` | Runs the portable Swift tests and the script tests in a Linux container (`swift:6.4.4-noble`, read-only source, no network). Needs Docker running. |
| `make test-sync-service` | Installs the sync service's packages from the lockfile, checks its types and runs its tests on Cloudflare's local runtime. Needs Node 24 and pnpm, and no account. |
| `make restore-drill` | Backs up 50,000 made-up items, deletes them, and restores them with only the file and the recovery code. The files stay in `build/restore-drill/`. The first Release build takes about four minutes. |
| `make snapshots` | Runs the snapshot tests on the iPhone 18 Pro simulator. `make snapshots RECORD=all` re-records them; review every image before committing. |
| `make shot` | Builds, then screenshots one screen on the iPhone simulator into `build/shots/`, e.g. `make shot SHOT=controls ARGS="-AtriumLink atrium://gallery/controls"`. `ATRIUM_SHOT_DEVICE` and `ATRIUM_SHOT_PHASE` pick another simulator or time of day. |
| `make shots` | Builds, then screenshots each time of day, the palette, the gallery, the encryption screens, Reduce Transparency, Increase Contrast, a large text size and both ends of the Liquid Glass slider on iPhone and iPad, into `build/shots/`. |
| `make contrast` | Lists the words in `make shots`' images that measure under 4.5:1, read from the pixels. WCAG exempts some of them, such as disabled buttons, so read the list. |
| `make hitches` | Builds a Release copy for this Mac and records Atrium's smoothness tour with Instruments, which takes about a minute with Atrium's window in front. It reports the hitches in each step, and fails when scrolling goes over 5 ms of hitches a second. `ARGS="..."` passes launch arguments. |
| `make iphone` | Builds Atrium (Release) and installs it on the paired iPhone, keeping its data. Needs the owner's team in `Config/Private.xcconfig`. |
| `make signin-test-app` | Builds the Mac copy that runs spike C1's 30-day sign-in test, "Atrium Sign-in Test", into `~/Applications`. Its sign-ins live apart from Atrium's. Rebuild it only to fix the test ([ADR 0020](docs/decisions/0020-chatgpt-and-claude-tabs.md)). |
| `make lint` / `make format` | Checks or applies swift-format. `make lint` also refuses the `.shadow` modifier ([ADR 0022](docs/decisions/0022-legible-and-smooth-glass.md)). |
| `make check` | Runs every automated check: lint, Mac tests, script tests, Docker tests, the sync service's tests, iOS tests, snapshots and the three builds. Run it before a commit. |

Planned: `release`. **When a command starts working, add it here with a one-line description.**

## Environment
- **Requirements:** macOS 27, Xcode 27.3+ (Swift 6.4), iOS 27 simulators. Node 24 LTS + pnpm for the sync service, and later the companion server. Install a watchOS runtime before any Watch work. The owner's machine specifics are in `private/OWNER.md`.
- ⚠️ **If `xcodebuild` complains that it needs Xcode,** `xcode-select` points at the Command Line Tools. Either run `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`, or prefix the command with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`, which needs no sudo.
- **Sudo:** ask for the owner's password through a secure prompt, never in chat.

## Workflow for every change
1. **Confirm scope** against PLAN.md and the current phase. If scope changes, update PLAN.md (with the owner's OK).
2. **Implement** in small vertical slices inside module boundaries.
3. **Verify before saying "done":**
   - Run `make check`: lint, the Mac, script, Docker, sync service and iOS tests, the snapshots and the builds for Mac, iPhone and iPad.
   - Look at real screenshots (`make shots`) in dark mode, Increase Contrast, Reduce Transparency and a large text size.
   - Check the performance budgets in PLAN.md §13.
4. **Keep it public-safe.** The hooks must pass. Review any new image for personal data.
5. **Report honestly.** If tests fail or a step was skipped, say so.
6. **Record decisions** as ADRs in `docs/decisions/NNNN-title.md`.
7. **Update this file:** status, commands, gotchas and conventions.

## Maintaining this file
- **Update CLAUDE.md in the same change** whenever a decision is accepted, a convention or command is added, a gotcha is discovered, or the phase changes.
- **Keep it short and high-signal.** Move detail into PLAN.md, ADRs or `private/OWNER.md` (for anything personal), and link to them.
- **Delete anything that stops being true.** Stale guidance is worse than none.
