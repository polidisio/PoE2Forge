# Code Review Report: PoE2Forge
Generated: 2026-12-14T00:03:28.854394

I've read the in-scope sources (`scripts/`, `Tests/`, `App/`, `Services/`) plus `Models/`/`Views/` for context. Here's the review.

---

# Code Review: PoE2Forge

**Scope:** `scripts/update_data.py`, `scripts/publish.py`, `scripts/test_publish.py`, `App/PoE2ForgeApp.swift`, `Services/{DataSync,GameData,BuildStore}.swift`, `Tests/*.swift` (~750 lines).

**Overall:** the code is unusually careful for its size — the sync path stages downloads, verifies SHA-256 per file, validates that the whole set decodes before swapping directories in, and `BuildStore` writes atomically. The defects below are mostly in the *edges*: the Python validator is laxer than the Swift decoder, the swap-in code path is both risky and untested, and the launch path decodes 3.5 MB of JSON on the main thread.

---

## 1. CRITICAL issues

**None.** I did not find a remotely-triggerable crash, data-corruption, or injection path in the reviewed code. The download path validates checksums and refuses to install a set that doesn't decode.

---

## 2. HIGH issues (should fix)

### H1. `publish.py` accepts UUIDs that the app cannot decode → a published build bricks the app for every user
`scripts/publish.py:41,47`

`uuid.UUID(build["id"])` is far more permissive than Swift's `UUID(uuidString:)`:
- `uuid.UUID("3db97c0a4d6a4a6d8d91d1196248ad91")` (no dashes) → **accepted** by Python, **rejected** by Swift (`DecodingError.dataCorrupted`).
- Swift's synthesized `init(from:)` for `Build`/`SkillSetup` requires the key and does *not* fall back to the `= UUID()` default, so the whole `content.json` fails to decode.
- `GameData.init` throws → `DataLibrary.data == .failure` → `PoE2ForgeApp` shows only "Game data failed to load". Not a content-level degradation; the **entire app** is dead.

**Fix:** validate the canonical 36-char form in `publish.py`:
```python
UUID_RE = re.compile(r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
expect(isinstance(build.get("id"), str) and UUID_RE.match(build["id"]), where, "build.id must be a dashed UUID")
```
and the same for `skill["id"]`.

### H2. The directory swap-in ignores its own result, and is the one untested path
`Services/DataSync.swift:90-94`

```swift
if manager.fileExists(atPath: directory.path) {
    _ = try manager.replaceItemAt(directory, withItemAt: staging)   // result discarded
} else {
    try manager.moveItem(at: staging, to: directory)
}
```
`replaceItemAt` returns an *optional* URL; on failure it returns `nil` without throwing (Apple also documents it as unreliable for directory destinations). The `_ =` swallows that, so `update()` can report "Data updated." while the app keeps serving the **old** files — the user sees no change and no error. Worse: the `defer` then deletes the staging directory, so the new data is lost.

**Fix:** use the reliable move-aside pattern and check every step:
```swift
let backup = directory.deletingLastPathComponent().appending(path: "old-\(UUID().uuidString)")
try manager.moveItem(at: directory, to: backup)
do { try manager.moveItem(at: staging, to: directory) }
catch { try? manager.moveItem(at: backup, to: directory); throw error }
try? manager.removeItem(at: backup)
```
Note this is the **normal** path in production (every update after the first) and it is **not covered by any test** — see H6.

### H3. `Dictionary(uniqueKeysWithValues:)` crashes the app on duplicate ids from server data
`Services/GameData.swift:36-40`

`gemsById`, `basesById`, `modsById` and `nodes` use `uniqueKeysWithValues:`, which calls `fatalError` on a duplicate key. The author already used `uniquingKeysWith:` for `uniquesById` (line 38) — the other four were missed. Since this data comes from the network, one bad publish (two mods sharing an id, a duplicated tree node) turns a data error into a **process kill**, including inside the staging validation at `DataSync.swift:88` (a `fatalError` there cannot be caught by `try`).

**Fix:** use `uniquingKeysWith: { first, _ in first }` for all four, so bad data throws a decodable error instead of terminating the app.

### H4. The whole dataset is decoded synchronously on the main thread at launch
`Services/DataSync.swift:120` → `Services/GameData.swift:23-41`

`Resources/` holds ~3.5 MB of JSON (`tree.json` 1.3 MB, `gems.json` 1.0 MB, `bases.json` 0.5 MB, `mods.json` 0.4 MB). `DataLibrary.init` → `sync.load()` → `GameData(directory:)` decodes it all and builds five dictionaries **on the main actor**, inside `@State`'s initializer, before the first frame. That's a guaranteed launch-time stall.

**Fix:** load off the main actor and publish the result:
```swift
data = .success(nil)  // or an explicit .loading state
Task.detached(priority: .userInitiated) { try sync.load().data }
    .map { data = .success($0) }   // hop back to MainActor
```
and have `PoE2ForgeApp` render a `ProgressView` while `data` is loading.

### H5. If the backup move fails, the next save destroys the user's builds
`Services/BuildStore.swift:18-20`

```swift
try? FileManager.default.moveItem(at: url, to: backup)
```
The comment says "so the next save cannot destroy it" — but `try?` swallows the failure. If the move fails (disk full, permissions, or a same-second timestamp collision), the corrupt `builds.json` stays in place, and the next `write()` (line 40) overwrites it atomically. The user's builds are gone, with the error message still claiming a backup exists.

**Fix:** check the result and refuse to overwrite:
```swift
do { try FileManager.default.moveItem(at: url, to: backup) }
catch {
    errorMessage = "Could not read saved builds; could not keep a copy (\(error.localizedDescription))."
    return   // leave the file alone; do not let the next save clobber it
}
```
Also make the backup name collision-proof (the current `Int(Date().timeIntervalSince1970)` suffix repeats within a second).

### H6. Test coverage misses the risky paths
`Tests/DataSyncTests.swift`, `Tests/PoE2ForgeTests.swift`

- `replaceItemAt` (H2) is **never exercised**: in `testNewContentIsInstalledAndSurvivesReload` the directory doesn't exist yet, so `update()` takes the `moveItem` branch; the follow-up `update()` returns `nil` before reaching the swap. There is no test for "update twice with new data".
- `update_data.py` has **no tests at all** — `parse_unique`, `clean`, `node_set` and `check()` are only exercised by the live daily download. `scripts/test_publish.py` covers `publish.py` alone.
- No test for the manifest path-traversal guard (`DataSync.swift:68`), nor for `GameData` decoding a duplicate id (H3).

**Fix:** add a test that seeds the directory and then pushes a second data set (exercising the swap), plus unit tests for `update_data.py`'s pure functions using small fixtures.

---

## 3. MEDIUM issues (consider fixing)

### M1. `assert` is used for data validation in `update_data.py`
`scripts/update_data.py:262-277` — `check()` validates counts and cross-references with `assert`, which is **stripped under `python -O`**. A CI runner invoked with `-O` would publish unvalidated data.

**Fix:** raise `ValueError` explicitly (or call `check()` with `python3 -OO` disabled and add `-O` to a CI guard).

### M2. No retries or error context on ~30 network fetches
`scripts/update_data.py:33-36,120-125` — `fetch()` has a 120 s timeout but no retry; `build_uniques()` issues 25 sequential downloads to raw.githubusercontent.com. One transient 502 aborts the whole daily job with an opaque traceback. `GGG_COMMITS` also hits the unauthenticated GitHub API (60 req/h) and can return 403.

**Fix:** wrap `fetch()` in a small retry loop (3 attempts, exponential backoff) and surface the failing URL in the exception message; fall back to the last known patch string when the commits API rate-limits.

### M3. Direct dict indexing against third-party schemas
`scripts/update_data.py:143,150,164,172,175,186-191,235` — `item["name"]`, `mod["spawn_weights"]`, `mod["required_level"]`, `augment["categories"]`, `data["skillOverrides"]` all raise `KeyError` if upstream renames a field, aborting the update with no clue which schema changed.

**Fix:** use `.get()` with sensible defaults and wrap each builder in a `try/except KeyError` that names the offending source file.

### M4. Silent fallbacks hide real errors
`Services/GameData.swift:43-45` — `characterClass(_:)` returns `classes.first` when the requested class doesn't exist. A build saved with a class name that a patch removed silently becomes a different class (wrong tree, wrong stats) with no warning.
`Services/GameData.swift:65-70` — `export()` returns `""` when encoding fails, so the user shares an empty file with no error.

**Fix:** make `characterClass` return `nil` and let callers show "class not found (patch changed)"; make `export` throw and surface the error in the UI.

### M5. The "up to date" decision relies on string date comparison
`Services/DataSync.swift:51,64` — `updated` is compared as a lexicographic string (`"2026-12-13" >= "2026-12-9"` is wrong for single-digit months/days). It works only because `update_data.py` always writes `date.today().isoformat()` (zero-padded). It also means the app considers itself current whenever the *dates* match, even if the seed's JSON files differ from the manifest's.

**Fix:** parse both into `Date` (`ISO8601DateFormatter`) before comparing, and rely on the per-file SHA-256 comparison (which already happens at line 70) as the real source of truth.

### M6. `publish.py` raises the wrong exception types for malformed input
`scripts/publish.py:41,47` — `uuid.UUID(123)` raises `AttributeError`, not `ValueError`; a skill without an `"id"` raises `KeyError`. The test suite only asserts `ValueError`, so these paths escape the intended error contract and print a traceback.

**Fix:** validate with `expect(isinstance(x, str) ...)` before calling `uuid.UUID`, and wrap the `UUID(...)` calls so all malformed-content failures surface as `ValueError`.

### M7. `isinstance(True, int)` is `True` — `level: true` passes validation
`scripts/publish.py:42` — a build with `"level": true` passes `expect(isinstance(build.get("level"), int), ...)`, but Swift's `Int` decode of a JSON `true` throws → per H1, the whole `content.json` fails to decode and the app dies.

**Fix:** `expect(isinstance(build.get("level"), int) and not isinstance(build.get("level"), bool), where, "build.level must be a number")`.

### M8. `publish()` deletes the whole served folder
`scripts/publish.py:99` — `shutil.rmtree(public, ignore_errors=True)` wipes `cloud/public`, including anything hand-added there (an `index.html`, a favicon). Today the directory is generated-only, but the deletion is unconditional.

**Fix:** remove only `public/v1` and rewrite `_headers`, or list the managed files explicitly.

### M9. Warnings are the only defence against dangling references
`scripts/publish.py:81` — a build referencing a mod removed by a patch produces a GitHub `::warning::` and is still published; the app then renders the item with no mods. The docstring says this is intentional, but there's no way to tell a warning from a note in the Actions UI.

**Fix:** keep warning for notes, but fail (or at least annotate the build entry) when a **build** references something unknown, or record the warnings in `content.json` so the app can badge affected builds.

### M10. The seed and the deployed data can drift
`.github/workflows/data.yml` — the Cloudflare deploy happens *before* the `git add Resources` commit. If the push fails, the served data is newer than the app bundle, and the next app release ships stale seed data (the app then relies on the download path for every user).

**Fix:** commit and push the seed first, then deploy; or make the deploy step re-run on push failure.

---

## 4. MINOR suggestions

- **`Services/DataSync.swift:68`** — `!entry.path.contains("/")` blocks traversal but allows `..` or `?`; prefer validating with a strict filename regex (`^[A-Za-z0-9._-]+$`).
- **`Services/DataSync.swift:38-45`** — no response-size cap or content-type check on the download. Low risk (own server), but a runaway response would be buffered whole in memory.
- **`Services/DataSync.swift:79-87`** — the nine files are fetched sequentially; `withThrowingTaskGroup` would cut the update latency roughly proportionally.
- **`Services/GameData.swift:6`** — `Bundle.main.resourceURL!` force-unwrapped; a missing resource directory would crash at first access rather than degrade.
- **`scripts/update_data.py:244`** — `ascendancy_id.rstrip("abcdefg")` strips *any* trailing a–g characters, so an id like `Deadeye` becomes `Dead`. The later `check()` catches it, but with a confusing "ascendancy without nodes" message. Use an explicit suffix strip or a regex.
- **`scripts/update_data.py:72`** — `re.search(r"DNT|UNUSED|Coming Soon", ...)` is case-sensitive; `Dnt`/`Unreleased` slip through.
- **`scripts/update_data.py:308-310`** — `write_text` is not atomic; an interrupted run leaves a truncated JSON file that CI then commits to the seed. Write to `name.json.tmp` and `os.replace` (note this only matters for the seed, since the app-side download path already stages and validates).
- **`scripts/update_data.py:100-116`** — `parse_unique` assumes `raw[0]`/`raw[1]` exist (`IndexError` on a short block) and `int(line.split(":")[1])` on the `Implicits:` line can raise `ValueError`; both should be skipped with a warning rather than aborting 25 files' worth of parsing.
- **`Tests/DataSyncTests.swift:9-11`** — the temp folders are never deleted; each test run litters `NSTemporaryDirectory()`.
- **`Tests/PoE2ForgeTests.swift:14`** — `data.nodes[root]!` force-unwraps inside an assertion; a data regression would crash the test process instead of reporting a failure.
- **`App/PoE2ForgeApp.swift:15-16`** — `String(describing: error)` shows raw `DecodingError` internals to the user; a friendlier message plus a "copy details" affordance would be better.

---

### Files read
`scripts/update_data.py`, `scripts/publish.py`, `scripts/test_publish.py`, `App/PoE2ForgeApp.swift`, `Services/DataSync.swift`, `Services/GameData.swift`, `Services/BuildStore.swift`, `Tests/DataSyncTests.swift`, `Tests/PoE2ForgeTests.swift` — plus `Models/Build.swift`, `Models/GameModels.swift`, `Views/BuildsView.swift`, `.github/workflows/data.yml`, `project.yml` for context. `Views/` was read only to confirm how remote content is rendered (inline Markdown via `AttributedString`, no HTML/JS evaluation — no injection concern there).