# Code Review Report: PoE2Forge
Generated: 2026-12-05T00:05:30.550005

I've read all 9 files in scope (plus `Models/`, `Views/`, and the CI workflow for context). Here's the review.

---

# Code Review: PoE2Forge

**Scope:** `scripts/` (3), `tests/` (2), `app/` (1), `Services/` (3). `Models/` and `Views/` were read only for context.

**Overall:** The design is solid — checksum-verified atomic-ish updates, decode-before-install, path validation, and a decent test suite. The issues below are mostly crash/data-loss edge cases and main-thread performance.

---

## 1. CRITICAL issues

**None found.** No unauthenticated remote code path, no credential handling, no obvious injection. The two closest candidates (path validation and directory replacement) are downgraded below because the blast radius is limited by the fixed local filename set and the checksum gate.

---

## 2. HIGH issues

### H1. Entire dataset is parsed on the main thread at launch
`Services/DataSync.swift:120` (`DataLibrary.init`, `@MainActor`) → `sync.load()` → `GameData(directory:)` → `Services/GameData.swift:25` loads 9 JSON files synchronously. `Resources/` totals ~3.1 MB (`tree.json` alone is 1.2 MB). The app freezes at launch while parsing it.

**Fix:** Load off the main actor and publish into `DataLibrary` when ready:
```swift
data = .failure(DataError.loading)   // show a spinner
Task.detached(priority: .userInitiated) { try sync.load().data }
    .value -> back on MainActor via await
```
Keep the bundled data in memory as a fallback so the first frame is instant.

### H2. `replaceItemAt` + a `defer` that deletes the freshly downloaded data
`Services/DataSync.swift:75-94`. Two problems in one block:
- `FileManager.replaceItemAt(_:withItemAt:)` is a known-unreliable API on iOS for directories (it can fail or leave the destination partially replaced) — and it is not the "atomic swap" it looks like.
- `defer { try? manager.removeItem(at: staging) }` runs on *every* exit path, including a failed `replaceItemAt`. So when the swap fails, the freshly downloaded, hash-verified data is deleted and the user must re-download everything next time.

**Fix:** Swap manually and only delete the staging copy on success:
```swift
let old = directory.deletingLastPathComponent().appending(path: "old-\(UUID().uuidString)")
if manager.fileExists(atPath: directory.path) { try manager.moveItem(at: directory, to: old) }
do { try manager.moveItem(at: staging, to: directory); try? manager.removeItem(at: old) }
catch { try? manager.moveItem(at: old, to: directory); throw error }  // roll back
```
And move the `defer` cleanup so it only fires when the staging copy was not consumed.

### H3. `Dictionary(uniqueKeysWithValues:)` traps at runtime on duplicate IDs
`Services/GameData.swift:36-40`. `gemsById`, `basesById`, `modsById` and `nodes` all use `uniqueKeysWithValues:`, which is a **fatal error** (crash), not an exception, if the source data contains one duplicate key. Note `uniquesById` on line 38 already uses `uniquingKeysWith:` — the author hit duplicates there but left the other four unguarded. A single duplicated `id` in an upstream dataset bricks the app on launch.

**Fix:** Use `uniquingKeysWith: { first, _ in first }` consistently (or fail the load with a thrown error rather than trapping).

### H4. `publish.py` destroys the deploy directory before rebuilding it
`scripts/publish.py:99` — `shutil.rmtree(public, ignore_errors=True)` wipes `cloud/public` (including `v1/manifest.json`) *before* the new files are written. Any failure between line 99 and line 110 leaves a half-built directory; if that is then deployed, every client gets a 404 manifest and the app stops updating.

**Fix:** Build into a sibling temp dir (`public.tmp`), and only after the manifest is written swap it in (`os.replace` on the directory, or `shutil.move` of the old one aside).

### H5. `update_data.py` crashes on ordinary upstream data changes
Several places assume the upstream schema without guarding:
- `scripts/update_data.py:166` — `mod["spawn_weights"]` / `w["weight"]` → `KeyError` if a mod lacks weights.
- `scripts/update_data.py:96` — `raw[1]` → `IndexError` if a PoB unique block has one line; `:113` `variants[n - 1]` → `IndexError` if a variant index exceeds the list.
- `scripts/update_data.py:255` — `next(k for k, n in nodes.items() if ...)` → `StopIteration` (surfaced as a confusing `RuntimeError`) if GGG changes `classStartIndex`.
- `scripts/update_data.py:244` — `ascendancy_id.rstrip("abcdefg")` strips *any* trailing `a`–`g`; an ID like `Witch3b` → `Witch3` is the intent, but an ID ending in a real letter (e.g. `...Raider`) would be mangled.

**Fix:** Use `.get(...)` with defaults and skip/flag malformed records instead of crashing, and make the variant-stripping explicit (e.g. strip a trailing single letter only when the shortened ID is in the `drawn` set).

---

## 3. MEDIUM issues

### M1. The whole dataset is decoded three times per update
`Services/DataSync.swift:63` (`load()`), `:88` (staging), `:95` (final directory). Each pass parses ~3 MB of JSON. A single `refresh()` therefore does 3× the decoding work, plus the H1 main-thread cost.

**Fix:** Validate staging by decoding only the manifest-listed files' *structure* (or a single `version.json` probe), then decode the final directory once; or cache the decoded `GameData` and reuse it.

### M2. Manifest path validation is incomplete
`Services/DataSync.swift:68` — `!entry.path.contains("/")` blocks subdirectories but still allows `..`, `.`, and empty strings. `baseURL.appending(path: "..")` escapes the `/v1/` prefix. The impact is low (the response is still hash-checked and written to a fixed local filename), but the check is easy to make correct:

**Fix:** Require the path to match `^[A-Za-z0-9._-]+\.json$` and reject `.`/`..`.

### M3. A failed initial load is unrecoverable
`App/PoE2ForgeApp.swift:14-17` — a decode failure at launch shows a static `ContentUnavailableView` with no retry, and `DataLibrary` has no `reload()` API. The user must kill and relaunch the app.

**Fix:** Add a "Try again" button that calls a `DataLibrary.reload()` which re-runs `sync.load()` and replaces `data`.

### M4. `Bundle.main.resourceURL!` is a force unwrap
`Services/GameData.swift:6`. If resources are ever missing from the bundle (bad build config), this is an immediate launch crash rather than a graceful error.

**Fix:** `guard let url = Bundle.main.resourceURL else { ... }` and surface it through the same error path as M3.

### M5. BuildStore's backup name collides and can silently drop the user's file
`Services/BuildStore.swift:18-19` — the backup name uses second-resolution time (`builds.<epoch>.bak`). Two corrupt-save events in the same second produce the same name; `moveItem` then fails, the `try?` swallows it, and the corrupt file stays in place — where the next `write()` (`builds.json`, `.atomic`) **overwrites it**. The original data is lost with no copy.

**Fix:** Use a UUID in the backup name, and if the destination exists, append a counter. Verify the move succeeded before continuing.

### M6. `assert` used as the data-validation gate in CI
`scripts/update_data.py:266-277` — bare `assert` statements are stripped under `python -O` and produce no useful message. The whole point of `check()` is to fail the daily pipeline.

**Fix:** Raise `ValueError` with the same messages (the function already builds good ones), as `scripts/publish.py` does with `expect()`.

### M7. Unauthenticated GitHub API call in CI
`scripts/update_data.py:16,297` — `api.github.com/.../commits` is fetched without a token; the unauthenticated limit is 60 req/h per IP and shared across CI runners. This is a routine source of flaky nightly failures.

**Fix:** Use `GITHUB_TOKEN` (`${{ secrets.GITHUB_TOKEN }}` is available by default), or read the patch from the raw tree JSON / a release feed instead of the commits API.

### M8. `passiveTree(for:)` / `PassiveTree.roots` are recomputed on every access
`Services/GameData.swift:47` and `Models/Build.swift:103-110`. `roots` scans all ~4000 tree nodes to find the ascendancy start; `canAllocate` (`Build.swift:126`) calls `roots` on every invocation, and `PassiveTreeView` calls it per node per render. That is O(nodes²) per interaction.

*(Outside the requested scope, but it lives in the model `Services/` returns.)*

**Fix:** Precompute the ascendancy start id once in `PassiveTree`'s initializer and store it as a `let`.

---

## 4. MINOR suggestions

- **`Services/DataSync.swift:86`** — `contents!` force unwrap. Restructure to `if let contents = item.local { ... } else { download }` so the unwrap disappears.
- **`Services/DataSync.swift:68`** — `entry.path.contains("/")` also rejects a legitimate `""`; combine with M2's regex.
- **`Services/DataSync.swift:64`** — `manifest.updated >= current.data.version.updated` compares ISO date strings lexicographically. That is only correct while `updated` stays `YYYY-MM-DD`; a format change silently disables updates. Parse as `Date` with a fallback.
- **`Services/DataSync.swift:19`** — `cachePolicy: .reloadIgnoringLocalCacheData` means every `.task` re-appear hits the network for the manifest. Fine at this scale, but consider `ETag`/`If-None-Match` with a 304.
- **`Services/GameData.swift:69`** — `export` swallows the encoding error and returns `""`; the user gets an empty file with no explanation. Return a `Result` or throw.
- **`Services/GameData.swift:44`** — `characterClass(_:)` silently falls back to `classes.first` for an unknown class name, so a typo'd class name silently becomes the first class. Distinguish "unknown" (return `nil`) from "default".
- **`Services/BuildStore.swift:11`** — `write()` fails with `errorMessage` if the Documents directory doesn't exist; create it defensively in `init`.
- **`scripts/publish.py:50-53`** — `build["gear"].values()` assumes each value is a dict; a non-dict value raises `AttributeError` instead of the intended `ValueError` with a useful message. Add `isinstance(item, dict)` to the checks.
- **`scripts/publish.py:79`** — `json.loads` on a malformed build file raises a `JSONDecodeError` with no filename attached. Wrap it to include `path.name`.
- **`scripts/publish.py:41,47`** — `uuid.UUID(...)` raises a bare `ValueError` ("badly formed hexadecimal UUID string") with no context. Catch and re-raise with the file name and field.
- **`scripts/test_publish.py`** — no test covers the *partial* update path (one file already matching, another changed), the manifest path validation, or the schema-mismatch error type. The `update()` happy path is only exercised through `DataSyncTests`.
- **`App/PoE2ForgeApp.swift:16`** — `Text(String(describing: error))` shows raw internal error text (file paths, decoding internals). Prefer `error.localizedDescription`.
- **`App/PoE2ForgeApp.swift:19`** — `.task { await library.refresh() }` re-fires on every re-appear, so the app can hit the network for a manifest several times per session.

---

### What I'd fix first
H2 (data loss on failed swap) and H3 (crash on duplicate IDs) are cheap, contained fixes. H1 (main-thread parse) is the one users will actually feel — ~3 MB of JSON on the launch path. H4/H5 protect the nightly pipeline.