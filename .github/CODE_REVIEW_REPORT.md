# Code Review Report: PoE2Forge
Generated: 2026-12-08T00:06:37.981055

I read the 19 source files in `scripts/`, `Tests/`, `App/`, `Models/`, `Services/`, and `Views/` (plus `project.yml` and the CI workflow). Report below.

---

# Code Review: PoE2Forge

_CRITICAL findings withheld from this public PR pending verification against the source code._

## 2. HIGH

### H1 — The `replaceItemAt` code path (every update after the first) is untested
**`Services/DataSync.swift:90-95`**

```swift
if manager.fileExists(atPath: directory.path) {
    _ = try manager.replaceItemAt(directory, withItemAt: staging)
} else {
    try manager.moveItem(at: staging, to: directory)
}
```

The `else` branch is what `Tests/DataSyncTests.swift` exercises (the test's data directory never exists yet). The `replaceItemAt` branch — taken on *every* subsequent update in production — is never reached by any test: in `testNewContentIsInstalledAndSurvivesReload` the second `update()` returns `nil` early because all hashes match.

Two problems compound here:
- `replaceItemAt` is documented to place the resulting item at a **possibly different URL** and return it; the code discards the return value (`_ =`) and then reads `directory` on line 95, which is not guaranteed to point at the new data.
- `replaceItemAt` is primarily a *file*-replacement API; if it misbehaves with directories, `update()` throws on every real-world update and the app silently never updates (`DataLibrary.refresh` just sets a status string).

**Fix:** capture the returned URL and use it (`let installed = try manager.replaceItemAt(...)` → use `installed ?? directory`), and add a test that installs a second time with different content.

### H2 — `publish.py` deletes the entire `cloud/public` tree
**`scripts/publish.py:99`** — `shutil.rmtree(public, ignore_errors=True)`

Anything hand-written under `cloud/public/` (a landing page, an icon, a redirect file) is **silently destroyed** on every publish, and `ignore_errors=True` hides a partial delete. Only the generated `v1/` and `_headers` should be regenerated.

**Fix:** delete only `public/v1` and rewrite `_headers`; leave the rest of `public` alone.

### H3 — Every keystroke re-encodes and rewrites the whole builds file on the main thread
**`Services/BuildStore.swift:38-45`** + **`Views/BuildsView.swift:135,197`**

`BuildEditorView` binds the Name and Notes text fields to a `Binding<Build>` whose setter calls `store.save($0)` → `write()` → `JSONEncoder().encode(builds)` + atomic disk write. Typing one character in Notes therefore performs a full encode-and-write of every build, synchronously, on the main actor. With many builds this is a visible UI hitch on every keystroke.

**Fix:** debounce saves (e.g. persist on `onSubmit`, on scene backgrounding, or via a `Task` with a short delay), or move the write off the main actor.

### H4 — The passive tree redraws all ~5,150 nodes / ~15,000 links on every frame
**`Views/PassiveTreeView.swift:34-67`**

The `Canvas` body rebuilds two `Path` objects from scratch on every drag and every zoom frame, iterating all visible nodes and all their links, with two `screen()` transforms per segment. All of it happens on the main actor during the gesture. This is the most expensive code path in the app and the most likely source of dropped frames.

Compounding it: `visible` (line 17-20) filters `data.nodes.values` (5,152 entries) on every body evaluation, and the search filter (line 26-29) calls `data.describe(_:for:)` per node, which does a linear `classes.first` scan each time.

**Fix:** precompute the node/link list once per (tree, ascendancy) change and cache it; only rebuild the paths when the visible set changes, and transform the cached geometry by the current pan/zoom.

---

## 3. MEDIUM

| # | Location | Issue |
|---|---|---|
| M1 | `Services/GameData.swift:6` | `Bundle.main.resourceURL!` — force unwrap crashes if nil, and `Bundle.main` in a unit-test context is the *test runner* bundle, so `GameData.bundled` silently depends on the host app. Use `Bundle(for:)`/a search-path fallback. |
| M2 | `Services/GameData.swift:44` | `characterClass` silently falls back to `classes.first` for an unknown name. `passiveTree` then uses `classStart = ""`, so `roots` = `{""}`, `pruned` returns empty, and the user's passives vanish without any message. Return `nil` and surface an error instead. |
| M3 | `Services/DataSync.swift:64` | `manifest.updated >= current.data.version.updated` compares dates as raw strings, relying on ISO-8601 lexicographic ordering. A server change in format silently disables all updates. Parse into `Date`. |
| M4 | `Services/DataSync.swift:69` | Every candidate file is read fully into memory to compute its SHA-256 (~3 MB total, ~15 MB peak with downloads). Use the incremental `SHA256.update(_:)` API over a file handle. |
| M5 | `Services/DataSync.swift:79-87` | Up to 9 files are downloaded strictly sequentially — 9 serial round trips. Use a `TaskGroup` with a concurrency cap. |
| M6 | `Views/ItemsView.swift:124-126` + `Models/GameModels.swift:64-67` | `canSpawn(on:)` allocates a `Set(base.tags)` **per mod**, so the modifier list allocates ~1,655 sets on every body evaluation. Hoist the tag set out of the filter. |
| M7 | `scripts/publish.py:46,79` | `skill["id"]` raises a bare `KeyError` (not the intended `ValueError` with a filename) when a skill lacks an id; `json.loads` on a malformed build raises a `JSONDecodeError` with no path context. Wrap both to report the offending file. |
| M8 | `scripts/publish.py:42` | `isinstance(build.get("level"), int)` accepts `True` (bool is an int in Python), so `"level": true` passes validation and decodes as level 1 in Swift. Add `and not isinstance(..., bool)`. |
| M9 | `scripts/update_data.py:33-36, 120-125` | `fetch()` has no retry/backoff — one transient 5xx from `raw.githubusercontent.com` fails the whole daily job. `build_uniques()` also issues 21 sequential requests. Add bounded retries with backoff and fetch the slots concurrently. |
| M10 | `scripts/update_data.py:262-277, 255` | Validation uses `assert`, which is stripped under `python -O` and gives no context in CI logs — use explicit `raise ValueError(...)`. Separately, `next(k for k, n in nodes.items() ...)` at line 255 raises a bare `StopIteration` if a class has no start node, and `data["skillOverrides"]`, `item["release_state"]`, `mod["domain"]`, `augment["categories"]` raise context-free `KeyError`s. |
| M11 | `.github/workflows/data.yml` | CI runs the Python tests only — the Swift target is never built and `xcodebuild test` never runs, so a Swift compile error or a data-shape break lands on `main` unnoticed. |
| M12 | `scripts/update_data.py:308-310` | `Resources/*.json` are written one by one, non-atomically. A crash midway leaves a mixed tree/classes/gems set in the working tree (the daily CI job then aborts before publishing, but a local run of `publish.py` would publish the mixture). Write to a temp directory and swap, or write `version.json` last with a completeness marker. |

---

## 4. MINOR

- **`Views/BuildsView.swift:56`** — `Build(name: "Build \(store.builds.count + 1)")` produces duplicate names after deleting a build.
- **`Services/GameData.swift:65-70`** — `export` returns `""` if encoding fails, so "Export JSON" silently shares an empty file. Surface the error.
- **`Models/Build.swift:86`** — `nodes` is a `Set<String>`; `JSONEncoder` writes it in arbitrary order, so exported builds are not byte-stable and produce noisy diffs. Sort on export.
- **`Services/BuildStore.swift:18`** — the `.bak` name uses second-granularity timestamps; two failures in the same second collide and the second `moveItem` fails silently (`try?`).
- **`Tests/DataSyncTests.swift:9-10`** — temp directories are created but never removed.
- **`Views/PassiveTreeView.swift:159`** — the Allocate action inserts the node unconditionally; it is currently unreachable (the button is disabled when `!possible`), but the action should re-check `canAllocate` defensively.
- **`Views/PassiveTreeView.swift:18-19`** — with `showingAscendancy == true` but no ascendancy chosen, `wanted` is `nil` and the main tree is shown under the "Ascendancy" label.
- **`Models/Build.swift:31-33`** — the weapon list includes `Warstaff`, but `uniqueSlots` has no warstaff entry, so warstaff uniques can never be equipped.
- **`scripts/publish.py:112-114`** — `_headers` only covers `/v1/<file>`; the manifest relies on the platform's default `revalidate-always`. Add an explicit `Cache-Control: no-cache` rule for `/v1/manifest.json`.
- **`Services/GameData.swift:36-40`** — the four `Dictionary(uniqueKeysWithValues:)` calls also rebuild the whole dictionary on every `GameData` init; consider caching by file modification date.

---

## Overall assessment

The code is well-organised and generally careful — the staging-directory design in `DataSync.update()`, the checksum verification, the `.bak` preservation of unreadable build files, and the `pruned`/`canAllocate` tree rules are all sound in principle. The build-answering discipline described in `CLAUDE.md` is well supported by the `check()`/validation layer.

The two issues worth fixing before anything else are **C1** (duplicate IDs trap the app and nothing upstream catches them) and **H1** (the `replaceItemAt` branch that every real update depends on has no test coverage and discards the API's return URL). H2 (data loss in the publish step) and H4 (whole-tree redraw per frame) are the next most impactful.