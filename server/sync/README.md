# Atrium's sync service

It passes sealed changes between the owner's devices, through a Cloudflare Worker and a D1 database ([ADR 0024](../../docs/decisions/0024-sync-through-cloudflare-d1.md)). It decides which edit wins and can't read any of them.

**It only runs on this Mac.** It has no login yet, so it answers every request with 503 unless `ATRIUM_LOCAL_ONLY` is `yes`. Only the tests and `pnpm dev` set that. `wrangler.toml` never does.

## Run it
You need Node 24 and pnpm.

| Command | What it does |
|---|---|
| `make test-sync-service` | Installs what the lockfile lists, then checks the types and runs the tests on Cloudflare's own runtime. |
| `pnpm dev` | Runs the service at `http://localhost:8787`, with its database in `.wrangler/`. Delete that folder to start over. |
| `pnpm wrangler …` | Runs any other Wrangler command. Wrangler is Cloudflare's developer tool. |

Always run Wrangler through these commands. They read `local.env`, which keeps it from sending usage figures, looking for updates, and asking Cloudflare where this Mac is.

| File | What it holds |
|---|---|
| `schema.sql` | The tables, and what each is for |
| `src/service.ts` | Routes, limits, errors and the log |
| `src/request.ts` | Every rule for what a device may send |
| `src/sync.ts` | Edits, erases, pages and rewinds |
| `src/kept.ts` | Text that lost a conflict, and the daily job that clears it |

## The contract
Both routes take a `POST` with `content-type: application/json`.

### `POST /v1/sync`
Every request has an `epoch` and a `mark`, both `""` on a new device. It also has exactly one of `edits`, `erases` and `since`.

**Edits** come as whole items. Send all of an item's unsent fields in one push, or another device may read half an item.
```json
{ "epoch": "…", "mark": "…",
  "edits": [{ "table": "sealedNotes", "id": "…",
    "fields": [{ "column": "title", "time": "…", "value": "hq1.…", "signature": "…", "base": "…" }] }] }
```
- `base` is the edit time of what the edit replaced on screen, or `""` if there was nothing or the device couldn't show it.
- To bring back an erased item, send all its fields. The `base` of at least one must be the time of the erase. Other edits to an erased item don't count.

**Erases** name what their author had seen.
```json
{ "epoch": "…", "mark": "…",
  "erases": [{ "table": "sealedNotes", "id": "…", "time": "…", "seen": "{\"title\":\"…\"}", "signature": "…" }] }
```
- `seen` is the exact text the device signed: a JSON object from column to edit time, or to `""` for a value the device couldn't show.

**A page** holds the items that changed after a cursor. Start at 0. `limit` is 1 to 1,000 items, or 200 if you leave it out.
```json
{ "epoch": "…", "mark": "…", "since": 0, "limit": 200 }
```

**The reply** has a `status`, the `epoch`, and `now`, the service's clock in milliseconds.

| Status | What it means | What the device does |
|---|---|---|
| `ok` | The push was judged, or here is the page. | Takes the `items` and remembers the `mark`. |
| `startAgain` | The device is new, or the database went back in time. Nothing was written. | Keeps the new `epoch`, forgets its mark and cursor, offers everything it has and reads everything. |
| `ahead` | An edit or erase is dated over 10 minutes ahead of `now`. Nothing was written. | Checks its clock against `now`. |

An `ok` reply also has `mark` and `items`, and a page has `cursor` and `more`:
```json
{ "status": "ok", "epoch": "…", "now": 1798000000000, "mark": "12:…",
  "items": [
    { "table": "sealedNotes", "id": "…", "fields": [{ "column": "title", "time": "…", "value": "hq1.…", "signature": "…" }] },
    { "table": "sealedNotes", "id": "…", "erased": { "time": "…", "seen": "{…}", "signature": "…" } }
  ],
  "cursor": 57, "more": false }
```
- **An item is live or erased.** It has `fields` or `erased`, never both.
- **A push is answered only with what the service decided differently,** as whole items. An empty list means everything counted. An erased item answers an edit that didn't name its erase. A live item answers an erase that was refused.
- **An erase that loses to a fuller one isn't answered.** The item is erased either way.
- **Marks:** remember the one with the highest number before the colon. It can be `""` while the database is empty.
- **Sending a push again is safe,** for when the reply never came.

### `POST /v1/kept`
Values that lost to an edit or erase whose author hadn't seen them. A kept value can also be null or an item's ID, so show only the ones that open as text.

- **List:** `{ "since": null, "limit": 200 }` answers `{ "kept": [{ "table", "id", "column", "time", "value", "signature" }], "cursor": …, "more": … }`. For the next page, send the cursor back as `since`.
- **Remove:** `{ "remove": [{ "table", "id", "column", "time" }] }` answers `{}`. Removing one that's gone already is fine.

Each day, a job removes what was kept for items erased over 30 days ago.

### What each part must look like
| Part | Rule |
|---|---|
| Table and column | ASCII letters, digits and underscores, not starting with a digit, up to 64 |
| ID | A UUID in lowercase, with hyphens |
| Edit time | 13 digits (milliseconds), `-`, 6 digits (a counter), `-`, 16 lowercase hex digits (random, and new each time Atrium opens its database) |
| Value | `null`, an item's ID, or sealed text: `hq` or `hqr`, a version number, `.`, then ASCII with no spaces |
| Signature | 1 to 200 ASCII characters with no spaces |
| `seen` | JSON with no spaces outside its strings and no column twice |

A push can't hold the same item twice, or an item the same field twice. One mistake refuses the whole request.

### Errors
Anything but 200 comes with `{ "error": "<code>" }`, which never quotes the request.

| Code | Error |
|---|---|
| 400 | `badJSON`, `badRequest` (not exactly one thing asked), `repeatedItem`, `repeatedField`, or the part that broke a rule: `badEpoch`, `badMark`, `badSince`, `badLimit`, `badEdits`, `badErases`, `badFields`, `badRemove`, `badTable`, `badID`, `badColumn`, `badTime`, `badValue`, `badBase`, `badSeen`, `badSignature` |
| 404, 405, 415 | `notFound`, `postOnly`, `jsonOnly` |
| 413 | `tooLarge` |
| 500 | `failed`. Nothing was written, so try again later. |
| 503 | `notReady` |

### Sizes
- **A request** holds at most 1,900,000 bytes. A push goes to D1 as one value, and D1 takes up to 2,000,000 bytes in one. The local runtime doesn't enforce D1's limit, so the tests can't show it.
- **Aim for pushes of about 1 MB.** An item isn't split, so its unsent fields must fit in one request together. A sealed value is at most about 700 KB, so an item can hold two of the longest at once, and not three.
- **A page** stops once it holds about 2 MB. An item larger than that comes alone. Kept values are paged the same way.
- **The answer to a push has no pages.** It holds every item decided differently, whole.

## For the edit times and signatures (S4)
- The rules above for times, `seen` and signatures are what this service accepts. A change to one starts in `src/request.ts`.
- SQLite's `json_group_object` already writes `seen` the way it must be.

## For the sync engine (S6)
- **Made-up time:** `answer(request, env, now)` takes the time from its caller. A test Worker of a few lines can pass one from a header, so the service itself needs no test routes.
- **Rewinds:** `test/service.ts` copies the database and puts it back through the harness.
- **An erase that was refused:** the item in the answer is newer than what the erase had seen, so take it and drop the erase.
- **A lost reply can leave a spare copy.** If another device replaces a text before its push is sent again, the text is kept, though the owner had seen it. The service can't tell the two apart.

## Before it goes online (S8)
- The login replaces the check for `ATRIUM_LOCAL_ONLY`.
- `wrangler.toml` needs a real database ID, from private settings.
- Cloudflare's free plan allows 10 ms of processor time for each request. Measure a 1 MB push there first.
