# Code Review Report: PoE2Forge
Generated: 2026-12-21T00:06:52.807117

I've read all 16 source files (scripts, App, Models, Views, Services, Tests). Here's the report.

---

# PoE2Forge Code Review

**Scope:** `scripts/` (3 files), `App/`, `Models/` (2), `Views/` (5), `Services/` (3), `Tests/` (2) — 2052 lines total.

**Overall:** No critical security vulnerabilities; the data pipeline is defensively written (SHA-256 verification, atomic staging installs, schema versioning, "write nothing unless everything parses"). The main weaknesses are **main-thread decoding of 3.4 MB of JSON at launch**, **O(n) work recomputed per frame in the passive tree**, **a silent `Save` on every keystroke**, and **fragility in the nightly Python pipeline that can fail the whole job on one upstream data change**.

---

## 1. CRITICAL (must fix)

None found. The app has no path-traversal, no arbitrary code execution, no insecure storage, and no unauthenticated trust of remote content (manifest hashes are checked before install; Markdown is rendered with `.inlineOnlyPreservingWhitespace` so notes cannot inject HTML/links).

---

## 2. HIGH (should fix)

### H1. Main-thread decode of the entire dataset at launch
`Services/DataSync.swift:111-121` — `DataLibrary.init` runs `try sync.load().data` synchronously inside a `@MainActor` initializer. `GameData.init` (`Services/GameData.swift:23-41`) decodes 3.4 MB of JSON (tree.json alone is 1.3 MB / 5592 nodes) plus 4 `Dictionary(uniqueKeysWithValues:)` builds, blocking the first frame on every launch.

**Fix:** make the initial load async — build `DataLibrary` with a `Result` that starts as `.failure`/loading, and load in `.task`; or decode off the main actor (`await Task.detached { try GameData(...) }.value`). Keep the sync `load()` for the pure-I/O path.

### H2. Passive tree re-filters 5592 nodes and re-walks ~20k links on every frame
`Views/PassiveTreeView.swift:17-20` (`visible` filters `data.nodes.values` on every `body` evaluation) and `:34-50` (Canvas iterates all nodes × all links each frame to rebuild two `Path`s). Panning changes `center`, which re-evaluates `body` at 60 fps.

**Fix:** compute `visible` once and hoist it into `@State`/`@StateObject` invalidated by `data`/`showingAscendancy`; build the link paths once per node-set change and only transform them with the zoom/pan matrix (SwiftUI `Path` supports `transform`/`.scale`/`.translate`).

### H3. Every keystroke rewrites the whole builds file
`Views/BuildsView.swift:122-125` — `binding` calls `store.save($0)` on every set, and `Services/BuildStore.swift:38-45` encodes the entire `[Build]` array and writes it atomically. `TextField("Name", text: binding.name)` and the Notes field fire on each character.

**Fix:** debounce writes (e.g. 0.5 s task) or keep an in-memory model and persist on `scenePhase` change / app backgrounding.

### H4. `GameData` dictionaries crash the app on duplicate ids
`Services/GameData.swift:36-40` — `Dictionary(uniqueKeysWithValues:)` traps at runtime if the JSON contains a duplicate `id`. `uniquesById` already uses the safe `uniquingKeysWith:` variant, so the inconsistency is a smell: a single bad publish (duplicate gem/base/mod/node id) becomes a hard crash for every user, with no in-app recovery path.

**Fix:** use `Dictionary(_:uniquingKeysWith:)` everywhere, and add a duplicate-id check to `check()` in `scripts/update_data.py:262`.

---

## 3. MEDIUM (consider fixing)

### M1. Changing class silently deletes all allocated passives
`Views/BuildsView.swift:137-144` — switching class wipes `nodes` with no confirmation and no undo.

**Fix:** confirm with an alert ("Changing class clears 42 passives"), or keep the nodes and re-run `PassiveTree.pruned` like the ascendancy picker does.

### M2. `FileManager.replaceItemAt` for a directory is unreliable on iOS
`Services/DataSync.swift:90-94` — `replaceItemAt` on a *directory* is known to be flaky on iOS (it stages the original in a temp location and can leave the destination inconsistent if the process is killed mid-operation).

**Fix:** move the old directory to a temp name, `moveItem(staging → directory)`, then delete the temp; fall back to `replaceItemAt` only if the moves fail.

### M3. `characterClass` silently substitutes a different class
`Services/GameData.swift:43-45` — `classes.first { $0.name == name } ?? classes.first` means an unknown/renamed class quietly shows the first class's tree, and `passiveTree` then uses `cls?.startNode ?? ""` (`:51`), i.e. no root at all, so nothing is allocatable and the user's saved nodes vanish from view.

**Fix:** return `nil` and surface "unknown class" in the editor; don't fall back silently.

### M4. `export` swallows encoding failures
`Services/GameData.swift:65-70` — `try? ... ?? ""` means a failed export shares an **empty string** to the user with no error.

**Fix:** make `export` throwing and show an error in the Share menu.

### M5. `canSpawn` rebuilds a `Set` for every mod on every keystroke
`Models/GameModels.swift:64-67` + `Views/ItemsView.swift:124-126` — `ModList` filters 1590 mods, and each `canSpawn` call constructs `Set(base.tags)` from scratch.

**Fix:** hoist the tag set once per base and pass it in, or precompute `modsByBase` when `GameData` is built.

### M6. `PassiveTree.roots` is an O(nodes) scan, recomputed per allocation check
`Models/Build.swift:103-110` and `:126` — `roots` scans all 5592 nodes to find the ascendancy start, and `canAllocate` copies the whole allocated set via `allocated.union(roots)` on every call.

**Fix:** resolve the ascendancy start node once when constructing `PassiveTree` (it already receives `ascendancyId`).

### M7. `PASSIVE`/`ASCENDANCY` point counts are not validated against the tree
`Models/Build.swift:145-149` counts any allocated node with `ascendancy == nil` as a passive point, including nodes belonging to another class's tree, and there is no cap against the character's level-based point budget (`Stepper` allows level 1–100 but points are free).

**Fix:** count only nodes reachable from the roots (`pruned`), and surface a warning when points exceed the level budget.

### M8. Local server testing over HTTP will fail ATS
`project.yml` sets no `NSAppTransportSecurity` / `NSAllowsLocalNetworking` exception, so the documented `DATA_BASE_URL` override (`Services/DataSync.swift:113-116`) cannot point at a plain-HTTP localhost server.

**Fix:** add an `NSAllowsLocalNetworking` exception for the Debug configuration.

### M9. Nightly pipeline aborts on a single malformed upstream record
`scripts/update_data.py` — several unguarded accesses that raise and kill the whole job (no per-record skip, no retry):
- `:96` `name, base, rest = raw[0], raw[1], raw[2:]` → `IndexError` if a PoB unique block has <2 lines.
- `:111-113` `variants[n - 1]` → `IndexError` if a mod references a variant index beyond the declared `Variant:` lines.
- `:166` `mod["spawn_weights"]` / `w["weight"]` → `KeyError` if a mod lacks them.
- `:235` `data["skillOverrides"]` → `KeyError` if GGG changes the export shape.
- `:255` `next(...)` → `StopIteration` if a class has no `classStartIndex`.
- `:62` `int(k)` → `ValueError` on a non-numeric `per_level` key.

**Fix:** wrap each record in a `try/except` that skips and warns (the script's own docstring promises "Nothing is written unless every source parses" — make the failure granular), and add retries with backoff to `fetch`.

### M10. GitHub API rate limit can break the nightly run
`scripts/update_data.py:297` — `fetch(GGG_COMMITS)` hits the unauthenticated GitHub API (60 req/h per IP); the daily job plus CI can exhaust it and crash the pipeline.

**Fix:** use a `GITHUB_TOKEN` secret, or fall back to a previous `version.json` patch string if the API call fails.

### M11. `assert` used for data validation in the pipeline
`scripts/update_data.py:262-277` — `check()` uses `assert`, which is stripped under `python -O`. CI runs plain `python3`, so it works today, but the validation is silently disabled under any optimized invocation.

**Fix:** raise `ValueError` explicitly, or use `if ... : raise`.

---

## 4. MINOR (nice to have)

- **`Services/GameData.swift:6`** — `Bundle.main.resourceURL!` force-unwrap in a `static let`; a missing resource crashes at first touch instead of producing the intended `ContentUnavailableView`. Make it optional and surface it in `DataLibrary.init`.
- **`Services/DataSync.swift:69`** — the local-file cache lookup uses `current.directory`, which is the *seed* directory whenever `load()` falls back to the bundle (`Services/DataSync.swift:48-55`). Previously downloaded files are then ignored and re-fetched. Use `directory` (the install target) for the lookup, and `current.directory` only for the version comparison.
- **`Services/DataSync.swift:86`** — `try contents!.write(...)`: replace the force unwrap with a `guard let`.
- **`Services/DataSync.swift:41-44`** — the fetch closure ignores non-HTTP responses; a 200 with an HTML body surfaces as a confusing JSON decode error rather than "bad manifest".
- **`scripts/publish.py:41,47`** — `uuid.UUID(...)` and `skill["id"]` raise raw `ValueError`/`KeyError` instead of the module's `expect()` helper, so failures lack the `file: message` format used everywhere else. Same for `publish.py:49-53` where a non-dict gear item yields `AttributeError`.
- **`scripts/publish.py:56-73`** — `missing_references` never checks `build["ascendancyId"]` against the known ascendancy ids, so a removed ascendancy is not reported as a warning.
- **`scripts/publish.py:42`** — `isinstance(build.get("level"), int)` accepts `True`/`False` (bool is an int subclass). Use `type(...) is int`.
- **`Views/BuildsView.swift:173`** — `build.skills.remove(atOffsets:)` mutates a computed non-mutating setter path; it works via `Binding`, but `store.save` is triggered per delete with no undo.
- **`Views/GemsView.swift:29`** — `tag!` force unwrap inside the filter; safe by the `tag == nil ||` short-circuit but fragile — prefer `tag.map { gem.tags.contains($0) } ?? true`.
- **`Views/MainTabView.swift:44-46`** — `matches` splits the query on every comparison, so a keystroke in a list of 1348 gems re-splits hundreds of times. Split the query once and pass the tokens down.
- **`Services/DataSync.swift:136`** — the sync status string is only rendered in the Items tab (`Views/ItemsView.swift:21`); a failed update is invisible elsewhere. Surface it in a common place.
- **`scripts/update_data.py:120-125`** — `build_uniques()` issues 24 sequential HTTP downloads with no parallelism; slow but correct. Consider `concurrent.futures.ThreadPoolExecutor` for the fetch step.
- **`Tests/DataSyncTests.swift:8-28`** — the fake server serves `Data("x")` for the tampered file, so the hash mismatch path is covered, but there is no test for a manifest with a missing file entry (the `badManifest` branch at `Services/DataSync.swift:68`) or for a path containing `/` (the traversal guard). Both are easy wins for coverage.
- **`Tests/PoE2ForgeTests.swift`** — no test covers `PassiveTree.pruned` after a *class* change, `points()` accounting, or `ItemMod.canSpawn` precedence across multiple matching tags (the "first weight whose tag the base has decides" rule is only tested for one base).
- **`.github/workflows/data.yml:32-38`** — the CI pushes to `main` with `cancel-in-progress: false`; a concurrent human push during the job causes the push to fail and the job to be marked red even though the data was published. Add `git pull --rebase` before pushing.
- **`scripts/publish.py:99`** — `shutil.rmtree(public, ignore_errors=True)` silently swallows failures; if the rmtree partially fails, stale files from a previous publish remain in `cloud/public/v1` and get deployed.

---

### Priority order
1. **H1** (launch-time main-thread decode) and **H2** (per-frame tree recomputation) — the two that users actually feel.
2. **H3** (write amplification) and **H4** (duplicate-id crash) — cheap fixes, real risk.
3. **M9/M10** — the nightly job currently has several single-point-of-failure crash paths; the fix is mechanical.
4. Everything else is polish.

If you want, I can implement H1–H4 and the M9 hardening as a focused change set.