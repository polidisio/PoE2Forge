# Code Review Report: PoE2Forge
Generated: 2026-12-18T00:24:58.453217

The app builds cleanly and runs in the simulator (no launch crash). Python tests pass (3/3). The Swift test bundle could not be executed here — the simulator's test runner fails to establish a connection in this sandbox (`DTServiceHubClient failed to bless service hub`), not a code failure.

---

# Code Review — PoE2Forge

**Scope:** `scripts/`, `Tests/`, `App/`, `Services/` (+ `Models/`, `Views/` where they interact with the above). 15 source files, all read.

---

_CRITICAL findings withheld from this public PR pending verification against the source code._

## 2. HIGH

### H1 · Non-optional fields with default values are *not* optional during decoding → one bad build loses everything
**File:** `Models/Build.swift:72-88` (`GearItem`, `Build`, `SkillSetup`)

Swift's synthesized `Decodable` ignores default values and requires the key to be present. Verified:

```
DecodingError.keyNotFound: Key 'notes' not found in keyed decoding container
```

Consequences:
- A `builds.json` missing one key (e.g. a field added in a future app version, or a `GearItem` without `modIds`) makes the **whole array** undecodable → `BuildStore` moves it to `.bak` and the user starts with zero builds.
- `content.json` is decoded as part of `GameData.init` (`Services/GameData.swift:34`); one published build with a missing key fails the whole file → the entire app shows "Game data failed to load", not just the recommended-builds section.

**Fix:** write explicit `init(from:)` using `decodeIfPresent` + defaults for `Build`/`GearItem`/`SkillSetup`, and/or add a `schema` field to `builds.json`/`content.json` and migrate.

### H2 · Manifest is unauthenticated; SHA-256 only detects corruption, not a hostile server
**File:** `Services/DataSync.swift:60-96`

`manifest.json` and the per-file digests come from the same TLS connection, so the SHA-256 check proves only that the download wasn't truncated — a server/CDN/proxy that can serve the manifest can also serve matching digests and arbitrary payloads. Combined with C1, that is a remote crash. There is also no pinning of the manifest's `patch`/`updated` fields.

**Fix:** sign the manifest (Ed25519 via CryptoKit, which is already imported) and verify with a public key embedded in the app; treat a bad signature as `SyncError.badManifest`.

### H3 · Incomplete path validation on manifest entries
**File:** `Services/DataSync.swift:68`

```swift
guard let entry = manifest.files[name], !entry.path.contains("/") else { throw SyncError.badManifest }
```
Only `/` is rejected. `".."` (no slash) passes and is appended to the base URL; `"a..b.json"` and absolute-ish forms are accepted too.

**Fix:** require the path to match `^[A-Za-z0-9._-]+\.json$` and explicitly reject any component equal to `..`.

### H4 · `characterClass` silently substitutes a different class
**File:** `Services/GameData.swift:43-45`

```swift
func characterClass(_ name: String) -> CharacterClass? {
    classes.first { $0.name == name } ?? classes.first   // → "Witch"
}
```
A build whose class was renamed/removed by a patch silently renders **Witch's** tree, start node and stat overrides — the user sees plausible but wrong passives with no error. `passiveTree(for:)` (line 47-52) then also uses `cls?.startNode ?? ""`, producing an unusable tree with an empty class start.

**Fix:** return `nil` and let the UI say "Unknown class"; don't fall back to `classes.first`.

### H5 · `node_set` strips *all* trailing letters a–g
**File:** `scripts/update_data.py:242-244`

```python
return ascendancy_id if ascendancy_id in drawn else ascendancy_id.rstrip("abcdefg")
```
`rstrip` removes a whole run of characters, not one variant letter. Today it happens to work (all ids end in a digit: `Witch3`, `Witch3b`), but an id such as `Shadow2aa` or a future id ending in a name-like suffix would be truncated wrongly, and `check()` (`update_data.py:270`) would then fail with a confusing "ascendancy without nodes".

**Fix:** `re.sub(r"[a-g]$", "", ascendancy_id)` — strip exactly one trailing variant letter.

### H6 · Every keystroke rewrites the whole `builds.json`
**File:** `Services/BuildStore.swift:24-45` + `Views/BuildsView.swift:122-131`

`BuildEditorView.binding`'s setter calls `store.save(_:)` on **every** character typed in Name/Notes, and `write()` re-encodes the entire array and performs an atomic write (temp file + rename) each time. Cost grows linearly with the number of saved builds.

**Fix:** debounce persistence (e.g. a `Task` cancelled/rescheduled on change, or save on `onDisappear`/scene phase change), or write only the changed build.

---

## 3. MEDIUM

### M1 · `check_build` raises the wrong exception types
**File:** `scripts/publish.py:33-53`
`skill["id"]` on a non-dict skill raises `TypeError`/`KeyError`, not the `ValueError` the docstring and tests imply; `isinstance(level, int)` also accepts `True`/`False`. **Fix:** use `.get()` with explicit type checks and reject `bool` for `level`.

### M2 · Seed files are written non-atomically
**File:** `scripts/update_data.py:307-310`
Files are written one by one; an interrupted run leaves a mix of old and new JSON in `Resources/`, and `publish.py` then publishes that inconsistent mix (and commits it via `git add Resources`). **Fix:** write to `*.tmp` and rename, or write into a temp directory and swap.

### M3 · `parse_unique` indexes without bounds checks
**File:** `scripts/update_data.py:93-117`
`raw[1]` (IndexError on a malformed block) and `variants[n - 1]` (IndexError when the `{variant:…}` index exceeds the variant list) crash with a raw traceback instead of a clear message. **Fix:** guard with length checks and raise a descriptive `ValueError`.

### M4 · `shutil.rmtree(..., ignore_errors=True)` hides failures
**File:** `scripts/publish.py:99`
If the delete partially fails, a stale file can survive into the deploy with a fresh manifest. **Fix:** check the result and fail loudly.

### M5 · `export` swallows the encoding error
**File:** `Services/GameData.swift:65-70`
`(try? …) ?? ""` means a failed export silently shares an **empty** string with the user. **Fix:** throw / return a `Result` and disable the ShareLink on failure.

### M6 · Backup file name can collide; the message can lie
**File:** `Services/BuildStore.swift:17-20`
`"\(Int(Date().timeIntervalSince1970)).bak"` has one-second granularity — two corruptions in the same second make `moveItem` fail (swallowed by `try?`), leaving the original corrupt file to be overwritten by the next save, while `errorMessage` still claims a copy was kept. **Fix:** use a UUID suffix and set the message from the actual move result.

### M7 · `canSpawn(on:)` rebuilds the base tag set for every mod
**File:** `Views/ItemsView.swift:124-126` + `Models/GameModels.swift:64-67`
`canSpawn` constructs `Set(base.tags)` on each call; the list body evaluates it for all ~1590 mods on every render, including every keystroke of the search field. **Fix:** compute the tag set once per base and pass it in.

### M8 · Passive tree recomputes everything on every frame
**File:** `Views/PassiveTreeView.swift:17-30, 34-50`
- `visible` filters all 5592 nodes into a new array on every body evaluation.
- `found` calls `data.describe` (a dictionary lookup + string join) for every node on every keystroke.
- The Canvas redraws ~11k links per frame and recomputes `screen(node, size)` once per link endpoint.

**Fix:** precompute a `[String: (name, stats)]` search index once per data version; cache projected points per (center, zoom) change; filter nodes once outside `body`.

### M9 · 3.4 MB of JSON decoded synchronously on the main actor at launch
**File:** `Services/GameData.swift:23-41` + `App/PoE2ForgeApp.swift:5-6`
`DataLibrary.init` → `sync.load()` → `GameData(directory: seed)` decodes gems/bases/mods/tree/uniques (3.4 MB) before the first frame. **Fix:** load off the main actor and show a placeholder until ready.

### M10 · Ascendancy points are counted as nodes, and nothing enforces the budget
**File:** `Models/Build.swift:145-149` + `Views/PassiveTreeView.swift:128`
`points.ascendancy` counts allocated ascendancy **nodes**, but the header renders it as `Ascendancy N/8` (points). In the current tree an ascendancy notable grants 2 points, so the counter under-reports; nothing prevents allocating past the budget (the UI happily shows `9/8`). `canAllocate` (line 120-128) ignores both budgets entirely. **Fix:** count points per node kind and disable allocation past the limit.

### M11 · Swift code is never compiled or tested in CI
**File:** `.github/workflows/data.yml`
The workflow runs only the Python scripts; the Xcode target is never built. A change that doesn't compile is published happily (and this is exactly the kind of change `xcodegen` + `xcodebuild test` would catch). **Fix:** add `xcodegen generate && xcodebuild test -scheme PoE2Forge -destination 'platform=iOS Simulator,name=…'` as a job.

### M12 · Two hardcoded file lists that must stay in sync
**File:** `scripts/publish.py:19` (`DATA_FILES`) ↔ `Services/DataSync.swift:33` (`files`)
If they diverge, every update fails permanently with `badManifest` (the old app demands an entry for a file the server doesn't publish, and vice versa). Nothing checks it. **Fix:** have `publish.py` write the list into the manifest and assert it in a Swift test, or generate the Swift constant from the Python one.

---

## 4. MINOR

- **`Views/MainTabView.swift:23-30`** — `Scanner(string:).scanHexInt64(&value)`'s result is ignored; an invalid hex silently becomes black. Check the returned `Bool`.
- **`Services/DataSync.swift:51, 64`** — `version.updated` is compared as a string (`>=`). Works for `YYYY-MM-DD`, but silently misbehaves if the server ever sends a timestamp or a different format. Parse as `Date`.
- **`scripts/update_data.py:255`** — `next(k for k, n in nodes.items() if …)` inside a generator raises `RuntimeError` (PEP 479) instead of `StopIteration` when a class has no start node; message is opaque.
- **`Models/Build.swift:96-99`** — `isVisible` hides a node with `requiresAscendancy` set but `ascendancy == nil`; if the export ever produces such a node it becomes invisible and unallocatable.
- **`Models/Build.swift:103-110`** — `roots` scans all 5592 nodes on every access; it is called from `canAllocate` and from every body evaluation. Cache it.
- **`scripts/publish.py:88-90`** — note `title[2:]` assumes exactly `"# "`; a title of `"#"` (no space) yields an empty title rather than an error.
- **Tests** — no coverage for the manifest path validation (H3), the schema-mismatch path beyond one case, or `publish.py`'s `DATA_FILES` ↔ `DataSync.files` agreement (M12).

---

**Summary:** the code is generally well organized and the offline/remote data pipeline is thoughtful (staging directory, full-set decode before install, per-file checksums). The one thing I'd fix before anything else is **C1** — a duplicate id in an updated data file permanently bricks the app — followed by **H1** (strict decoding) and **H2/H3** (manifest authenticity), since together they turn "the server published something odd" into "the user loses their builds or the app won't launch".