# Code Review Report: PoE2Forge
Generated: 2026-12-13T00:14:10.783450

I've reviewed 16 source files (scripts/, Services/, App/, Models/, Views/, Tests/). The build succeeds and the Python tests pass. Here are the findings.

---

_CRITICAL findings withheld from this public PR pending verification against the source code._

# 2. HIGH issues

### H1. `DataSync.update()` reuses the *seed* directory as the "local" copy**`Services/DataSync.swift:63-70`**

`current = try load()` returns `(bundled, seed)` when the downloaded set is missing or older. The reuse check then reads `current.directory/<name>.json` — i.e. the **read-only app bundle**. When the bundle happens to hash-match the manifest entry, the update "installs" a copy of the bundled file into the data directory instead of downloading. It also means the download is skipped for exactly the files that need to change relative to the bundle in other install states.

**Fix:** compute the "local" candidate only from `directory` (the real download dir), never from `seed`:
```swift
let local = (current.directory == seed) ? nil : try? Data(contentsOf: current.directory.appending(path: "\(name).json"))
```

### H2. Codable default values are not applied when decoding — one bad file discards *all* builds
**`Models/Build.swift:4,79`**, **`Services/BuildStore.swift:14-21`**

Swift's synthesized `init(from:)` calls `decode(...)` for every non-optional property even when it has a default value, so `Build.id`, `Build.name`, `Build.level`, `SkillSetup.id`, `GearItem.modIds` etc. are all *required* keys in the JSON. Any `builds.json` written by an older schema (or hand-edited) fails to decode as a whole, and `BuildStore.init` then moves the entire file aside — the user silently loses every build, not just the broken one.

**Fix:** give `Build`/`SkillSetup` custom `init(from:)` with `decodeIfPresent` + defaults for the defaulted fields, or version the file (`{"version": 2, "builds": [...]}`) and migrate. Also consider decoding per-element so one bad build doesn't nuke the rest.

### H3. Full dataset is decoded 4× per update, on the main actor
**`Services/DataSync.swift:48-55, 63, 88, 95`**, **`Services/DataLibrary.init`**

`load()` decodes the seed (≈3 MB of JSON: `tree.json` 1.3 MB + `gems.json` 1.1 MB), `update()` calls `load()` again, then decodes the staging set to validate it, then decodes the installed set. `DataLibrary.init` does this synchronously on the main actor at launch → visible startup hang, and `GameData(directory: staging)` is also a main-thread 3 MB decode during `refresh()`.

**Fix:** decode once and reuse; validate the staged set off the main actor (`await Task.detached { try GameData(directory: staging) }.value`), and cache the decoded `GameData` instead of re-decoding the bundle.

### H4. Passive tree redraws the entire tree on every frame
**`Views/PassiveTreeView.swift:38-60`**

`visible` filters all 5 592 nodes on every body evaluation, and the `Canvas` closure iterates every node and all of its links (~20 k path segments) on every drag/zoom frame. `found` additionally calls `data.describe(_:for:)` per node (each does a linear class/ascendancy lookup) on every keystroke.

**Fix:** cache `visible` in a `@State`/precomputed array keyed by the tree; in the Canvas, skip nodes outside the viewport bounds before building paths; precompute a class/ascendancy lookup once instead of per node.

---

# 3. MEDIUM issues

### M1. `ItemMod.canSpawn` rebuilds the base's tag set for every mod
**`Models/GameModels.swift:64-68`**, called from `Views/ItemsView.swift:125`

```swift
let tags = Set(base.tags)
```
Called once per mod (1 590 mods) on each render → 1 590 set constructions. Hoist `Set(base.tags)` out of the filter and pass it in.

### M2. `build_mods` / `build_bases` index dictionaries directly — a KeyError kills the whole refresh
**`scripts/update_data.py:166,172,175,132,136,188`**

`mod["spawn_weights"]`, `mod["required_level"]`, `properties["physical_damage_min"]` (only `physical_damage_max` is checked), `augment["categories"]` — all direct subscripts on third-party data. `1000 / properties["attack_time"]` also raises `ZeroDivisionError` if `attack_time` is 0. Any upstream schema change aborts the daily refresh with a traceback instead of a clear message.

**Fix:** use `.get(...)` with defaults, wrap the per-source build in `try/except (KeyError, IndexError, ValueError)` and report which source failed.

### M3. `parse_unique` can raise `IndexError` on out-of-range variant numbers
**`scripts/update_data.py:113`**

`variants[n - 1]` is indexed by a number parsed out of the PoB text; a malformed `{variant:9}` crashes the refresh.

**Fix:** bounds-check `n - 1 < len(variants)` and skip the line otherwise.

### M4. `node_set` derives the shared ascendancy tree by stripping trailing letters
**`scripts/update_data.py:244`**

```python
return ascendancy_id if ascendancy_id in drawn else ascendancy_id.rstrip("abcdefg")
```
`rstrip` removes *any* trailing characters from that set, so an id like `"Witch3b"` → `"Witch3"` works by luck, but `"Marauder2g"` → `"Marauder2"` and any future id ending in `a`–`g` is silently truncated to the wrong tree, with the `check()` assertion failing later with a confusing message.

**Fix:** use an explicit mapping (`{"Witch3b": "Witch3"}`) or `re.sub(r"[a-g]$", "", ascendancy_id)` with a whitelist of known variant ids.

### M5. `patch` is derived from a GitHub commit message
**`scripts/update_data.py:302`**

```python
patch = json.loads(fetch(GGG_COMMITS))[0]["commit"]["message"].split("\n")[0]
```
The patch string is whatever the latest upstream commit message says (currently `"1.0.0 preview"`). A merge commit, a "fix typo" commit or a rebase changes the app's displayed patch and breaks the app's `updated`/patch comparison logic.

**Fix:** parse a version tag from the upstream repo (`git ls-remote --tags`) or store a dedicated `version` field upstream; ignore commit messages.

### M6. Unauthenticated GitHub API +24 sequential fetches can fail the daily job
**`scripts/update_data.py:13-16, 122`**

`api.github.com` without a token is rate-limited to 60 req/h per IP, and the commit message is only used for the fragile patch string (M5). `build_uniques` issues 24 sequential HTTPS requests with no retry and no error handling; a single 404/timeout aborts the refresh.

**Fix:** drop the commits API (see M5), add a retry/backoff wrapper around `fetch`, and parallelize the PoB slot downloads with a small thread pool.

### M7. `publish()` wipes the whole `cloud/public` directory
**`scripts/publish.py:99`**

```python
shutil.rmtree(public, ignore_errors=True)
```
Anything hand-placed under `cloud/public` (an `index.html`, a `_redirects`, a custom 404 page) is deleted on every publish, and `ignore_errors=True` hides failures that leave stale hashed files behind.

**Fix:** remove only the `v1` subdirectory and the files the manifest owns; keep static assets intact.

### M8. `scripts/publish.py` writes `Resources/content.json` unconditionally
**`scripts/publish.py:96-98`**

The generated `content.json` is rewritten on every run, producing spurious git churn in the seed commit (`.github/workflows/data.yml` does `git add Resources`).

**Fix:** write only if the content differs.

### M9. `update_data.py` writes the seed files one by one, non-atomically
**`scripts/update_data.py:308-311`**

The docstring promises "Nothing is written unless every source parses and passes the checks", but once writing starts an interrupted run leaves a half-updated `Resources/` (e.g. new `tree.json` with old `classes.json`).

**Fix:** write to a temp directory and swap it in, or write all files to `.tmp` names and rename them together.

---

# 4. MINOR suggestions

- **`scripts/update_data.py:266-277`** — `check()` uses bare `assert`, which is stripped under `python -O` and gives a poor failure message. Use explicit `raise SystemExit(...)` with the failing counts.
- **`Services/GameData.swift:6`** — `Bundle.main.resourceURL!` force-unwraps; use `Bundle.main.resourceURL ?? URL(fileURLWithPath: "/")` or `fatalError` with context.
- **`Services/BuildStore.swift:24-40`** — every keystroke in the build editor triggers `store.save` → full-array JSON encode + atomic disk write (`Views/BuildsView.swift:115-119`). Debounce writes (e.g. 0.5 s) or coalesce on scene-phase change.
- **`Services/BuildStore.swift:11`** — `builds.json` lives in Documents and is therefore backed up to iCloud; consider excluding it (`URLResourceValues.isExcludedFromBackup`).
- **`Services/DataSync.swift:68`** — the manifest path check only rejects `"/"`. Also reject `".."` and require the path to match `^[A-Za-z0-9._-]+$` before fetching.
- **`Services/DataSync.swift:75-77`** — staging directories are created next to the target and only removed on the success path; a crash leaves `staging-<uuid>` folders in Application Support. Sweep them at startup.
- **`Services/DataSync.swift:39-44`** — the default `fetch` accepts any response with no body-size limit; add `expectedContentLength`/streaming cap for `tree.json`.
- **`Services/DataLibrary.swift:118-127`** — refresh failures are shown only as a status string in `ItemsView`; a user in another tab sees nothing. Consider surfacing failures in a shared banner or `alert`.
- **`App/PoE2ForgeApp.swift:20`** — `.task { await library.refresh() }` re-runs on every re-appear of the window; move it to a `.backgroundTask`/scene-phase trigger or guard on last-check time.
- **`Views/BuildsView.swift:57-60`** — `navigationDestination(for: UUID.self)` renders nothing if the build was deleted; show an "unavailable" state instead of an empty view.
- **`Models/Build.swift:103-110`** — `PassiveTree.roots` does a full 5 592-node scan on every access, and `canAllocate`/`pruned` call it per node. Precompute the ascendancy-start node once per tree.
- **`Views/ItemsView.swift:120-127`** — `ModList` filters all 1 590 mods on every keystroke and re-derives the string on each item; index the mods by text once.
- **`scripts/test_publish.py`** — good coverage of the failure path, but no test for: `notes` filename validation, duplicate build ids, `manifest.json` schema/paths, or the `_headers` output. Add those; they're cheap.
- **`scripts/test_publish.py:20`** — the test copies the real `Resources/*.json` (~3 MB) on every test; use a small fixture so the suite stays fast and doesn't depend on the seed data.
- **`.github/workflows/data.yml`** — the workflow commits directly to `main` and publishes to Cloudflare from `main` with no branch protection or environment gate; consider requiring the PR/branch flow for content changes.

---

## SummaryNothing here indicates a data-corruption or remote-exploit path — the SHA-256 verification of downloads, the staging-then-validate flow, the schema check and the publish-time validation are all sound. The two things I would fix first are **C1** (remote data can hard-crash the app instead of erroring) and **C2** (`replaceItemAt` is the wrong primitive for swapping a directory on iOS, and its return value is discarded, so updates can silently no-op). **H1/H2** are correctness bugs that produce wrong user-visible behaviour (installing bundle content as "downloaded" data; losing an entire build list to one bad record). The rest is maintainability and performance.