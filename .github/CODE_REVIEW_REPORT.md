# Code Review Report: PoE2Forge
Generated: 2026-12-04T00:06:32.625121

I've read all 14 source files. Here's the review.

---

# Code Review: PoE2Forge

**Scope:** `scripts/` (3), `App/` (1), `Services/` (3), `Models/` (2), `Views/` (5), `Tests/` (2). Dataset sizes measured: 5152 tree nodes / 6069 links, 1655 mods, 1071 gems, 3.0 MB of JSON.

---

_CRITICAL findings withheld from this public PR pending verification against the source code._

## 2. HIGH issues

### H1 — Main-thread JSON decoding of the whole 3 MB dataset,4× per update check
`Services/DataSync.swift:49`, `:63`, `:88`, `:95` + `Services/DataSync.swift:120`

`DataLibrary` is `@MainActor`, and `.task { await library.refresh() }` (`App/PoE2ForgeApp.swift:19`) inherits the main actor. So every `GameData(directory:)` call — full decode of gems/bases/mods/tree/classes — runs on the UI thread.

Worse, the work is duplicated:
- `load()` (`:49-50`) decodes **both** the bundle and the downloaded copy, then throws one away.
- `update()` calls `load()` again (`:63`), then `_ = try GameData(directory: staging)` (`:88`), then `try GameData(directory: directory)` (`:95`) — 2 more full decodes.

That's 4 full parses of 3 MB JSON on the main thread per update check, plus a launch-time parse in `DataLibrary.init` (`:120`). Expect a multi-hundred-ms UI freeze.

**Fix:** decode off the main actor (`Task.detached` / a dedicated actor, with the result marked `Sendable`), and stop decoding datasets just to compare versions — read `version.json` alone. In `update()`, the staging decode (`:88`) can reuse the final decode (`:95`) since the bytes are identical; keep only one.

### H2 — `Dictionary(uniqueKeysWithValues:)` crashes the app on duplicate ids
`Services/GameData.swift:36-40`

Four of the five dictionaries use `uniqueKeysWithValues:`, which traps (`fatalError`) on a duplicate key. The data is generated from source dicts so ids are unique *today*, but `scripts/update_data.py:262-277` (`check()`) never asserts id uniqueness, and the app's failure mode is a launch crash, not a graceful degradation. A single upstream data regression bricks the app for every user.

Note the inconsistency: uniques already use `uniquingKeysWith: { first, _ in first }` (`:38`), so the codebase clearly knows about the hazard.

**Fix:** use `uniquingKeysWith` everywhere, and add an id-uniqueness assertion to `check()` in `update_data.py` so the problem is caught at build time rather than at runtime.

### H3 — `BuildStore` can silently destroy the user's builds while claiming a backup exists
`Services/BuildStore.swift:18-21`

```swift
let backup = url.appendingPathExtension("\(Int(Date().timeIntervalSince1970)).bak")
try? FileManager.default.moveItem(at: url, to: backup)
errorMessage = "Could not read saved builds; kept a copy at \(backup.lastPathComponent)."
```

The backup name has one-second granularity. Two decode failures within the same second (or a leftover `.bak` from a previous run) make `moveItem` throw — swallowed by `try?`. The original file stays at `url`, `builds` stays `[]`, and the *next* `write()` overwrites `url` with an empty array. The user is told a copy was kept; it wasn't.

This matters because the most likely cause of a decode failure is a `Build` schema change (a new non-optional field), i.e. exactly when the backup matters most.

**Fix:** use `UUID().uuidString` in the backup name, check `FileManager.fileExists` first, and only set the "kept a copy" message when the move actually succeeded — otherwise report the real reason.

---

## 3. MEDIUM issues

### M1 — A stale server date permanently blocks content updates
`Services/DataSync.swift:64`

```swift
guard manifest.updated >= current.data.version.updated else { return nil }
```

`manifest.updated` comes from `version.json`, which only changes when `update_data.py` runs — not when new recommended builds are published. If the server's `updated` is ever older than the bundled seed's (failed CI run, user on a newer app bundle), this early return fires *before* the per-file hash check, so `content.json` differences are never fetched. The app silently never updates again.

**Fix:** gate only the *game data* files on the version comparison; let `content` through the per-file hash path regardless (the hash check is the real freshness test).

### M2 — Unknown class name silently resolves to an arbitrary class
`Services/GameData.swift:43-45`

```swift
func characterClass(_ name: String) -> CharacterClass? {
    classes.first { $0.name == name } ?? classes.first
}
```

A build with a stale or misspelled `className` gets the *first* class in the list — an arbitrary fallback. The user sees a plausible-looking but completely wrong passive tree, ascendancy list, and point count. There is no error surfaced anywhere.

**Fix:** return `nil` for an unknown name and surface a "class not found" state in the editor; keep a separate explicit fallback only where a default is genuinely wanted.

### M3 — No point-budget validation anywhere`Models/Build.swift:145-149`, `Views/PassiveTreeView.swift:128`, `:159-161`

`PassiveTree.points` counts nodes, and the UI displays `Ascendancy \(points.ascendancy)/8` — but nothing enforces the 8-point cap. A user can allocate an entire ascendancy tree (37 distinct ascendancy node groups exist in the tree). The passive budget is likewise unenforced: `Level` (`Views/BuildsView.swift:158`) is cosmetic, and `canAllocate` (`Models/Build.swift:120-128`) never consults a budget. The app will happily produce a build that is impossible in game.

**Fix:** pass a budget into `canAllocate`/`points` and disable allocation past the cap; at minimum, grey out the "Allocate" button and flag over-budget builds in the export/summary.

### M4 — `pruned()` doesn't enforce the mutual-exclusion of choice nodes
`Models/Build.swift:120-128` vs `:131-143`

`canAllocate` correctly refuses a second node sharing a `choiceParent` (15 such nodes exist), but `pruned()` only checks reachability. A build that arrives from `content/builds/*.json` — which the app trusts and loads directly — can contain two siblings of the same choice group, and pruning will not remove the extra one. It also silently inflates the count, since choice nodes are excluded from `points()` via the `choiceParent == nil` filter.

**Fix:** make `pruned()` also drop all but one node per `choiceParent` group, and count choice nodes toward the ascendancy budget.

### M5 — Offhand slot offers every weapon class as a base
`Models/Build.swift:38`

```swift
case .offhand: Set(Self.weapons + ["Shield", "Buckler", "Focus", "Quiver"])
```

The offhand base list therefore includes Bow, Wand, Staff, Sceptre, Warstaff, etc. (confirmed present in `Resources/bases.json`). A user can equip a Bow in the offhand slot and the app reports it happily.

**Fix:** offhand bases should be only `Shield`/`Buckler`/`Focus`/`Quiver`. Related: `Jewel` bases (8 in the data) have no slot at all in `GearSlot` and are unreachable; and `lifeFlask`/`manaFlask`/`charm` all share `uniqueSlots == ["flask"]`, so a life flask unique is offered as a charm.

### M6 — Every keystroke re-encodes and rewrites the entire builds file
`Views/BuildsView.swift:122-130` + `:135`, `:197` + `Services/BuildStore.swift:24-31`

`binding.name` and `binding.notes` route through `store.save(_:)`, which JSON-encodes the whole `[Build]` array and does an atomic disk write — synchronously, on the main thread, per keystroke. A long note in a build with many skills/nodes means a multi-KB encode + fsync per character.

**Fix:** debounce writes (e.g. 0.5 s), or keep the draft in `@State` and commit on blur/background.

### M7 — The passive-tree canvas redraws ~6000 line segments on every frame of a pan
`Views/PassiveTreeView.swift:17-20`, `:37-50`

`visible` re-filters all 5152 nodes on every body evaluation, and the `Canvas` draws all 6069 links — with no viewport culling for links (only the node circles are bounds-checked, `:57`). Each drag frame re-runs the filter, re-computes `screen()` for both endpoints of every link, and re-strokes the whole path. On an iPhone this will not hold 60 fps.

Separately, the search filter (`:26-29`) calls `data.describe(_:for:)` — two dictionary lookups plus a `stats` array copy — for all 5152 nodes on every keystroke.

**Fix:** compute `visible` once and cache it (it only changes with `showingAscendancy`/class); cull links whose endpoints are outside the viewport before stroking; build the search index (lowercased name + stats) once per build rather than per keystroke.

### M8 — `GameData.export` swallows encoding failures
`Services/GameData.swift:65-70`

```swift
return (try? String(decoding: encoder.encode(entry), as: UTF8.self)) ?? ""
```

On failure the user gets a `ShareLink` that shares an **empty string**, with no error. `encoder.encode` on a `Build` cannot realistically fail, but the `try?` makes a silent wrong result possible.

**Fix:** make `export` throwing, or return an optional and disable the `ShareLink` (`.disabled(exported == nil)`) when encoding fails.

### M9 — `update_data.py` writes the dataset non-atomically
`scripts/update_data.py:307-310`

```python
texts["version"] = encode({"patch": patch, "updated": date.today().isoformat()})
for name, text in texts.items():
    (OUT / f"{name}.json").write_text(text, encoding="utf-8")
```

Each file is written in place. A crash, a disk-full, or an interrupt between `gems.json` and `tree.json` leaves `Resources/` with a mix of old and new files — and `version.json` (written last) may already advertise the new patch. The docstring claims "Nothing is written unless every source parses and passes the checks", which is true of the *checks* but not of the *writes*.

**Fix:** write into a temp directory and swap it in atomically (rename), matching the staging approach the Swift client already uses.

### M10 — `publish.py` deletes the deploy directory before rebuilding it
`scripts/publish.py:99-101`

```python
shutil.rmtree(public, ignore_errors=True)
target = public / "v1"
target.mkdir(parents=True)
```

`cloud/public` is destroyed first. If `build_content` or the copy loop then fails, the directory is empty or partial and `wrangler deploy` (the next CI step) publishes a broken site. `ignore_errors=True` also hides a failed removal, after which `mkdir` fails confusingly.

**Fix:** build into `public.tmp` and `os.replace` it into place.

### M11 — Inconsistent error types in `publish.py`'s validation
`scripts/publish.py:41`, `:47`, `:79`

The validator is designed to raise `ValueError` with a helpful `where`/`message`, but several paths bypass it:
- `uuid.UUID(build["id"])` (`:41`) raises `ValueError` with a raw UUID message, or `KeyError` if `id` is absent.
- `uuid.UUID(skill["id"])` (`:47`) raises `KeyError` for a skill without an `id`.
- `json.loads(path.read_text(...))` (`:79`) raises `JSONDecodeError` for a malformed build file.

Only `expect` produces an actionable error like `a.json: build.level must be a number`. The existing test (`scripts/test_publish.py:43-45`) only exercises the `expect` path.

**Fix:** wrap these in `expect`-style checks so every malformed-content failure reports the file and the field.

### M12 — Fragile indexing in the PoB unique parser
`scripts/update_data.py:93-117`

- `name, base, rest = raw[0], raw[1], raw[2:]` — `IndexError` on a block with fewer than 2 lines.
- `pending = int(line.split(":")[1])` — `ValueError` on a non-numeric `Implicits:` count.
- `variants[n - 1]` (`:113`) — `IndexError` if a `{variant:N}` tag exceeds the declared variant count; `n == 0` silently indexes the *last* variant.

**Fix:** guard each of these with an explicit error that names the unique, and skip malformed blocks with a warning rather than aborting the whole run.

### M13 — `StopIteration` in `build_tree` for a class without a start node
`scripts/update_data.py:255`

```python
start = next(k for k, n in nodes.items() if index in (n.get("classStartIndex") or []))
```

`next()` on an exhausted generator raises `StopIteration`, which surfaces as an opaque traceback rather than "class X has no start node". The `if not ascendancies: continue` guard above (`:253-254`) filters some classes, but a class *with* ascendancies and no `classStartIndex` still hits this.

**Fix:** use `next((...), None)` and raise a descriptive error, or skip the class with a warning.

### M14 — `rstrip("abcdefg")` for ascendancy variants can mangle an id
`scripts/update_data.py:244`

```python
return ascendancy_id if ascendancy_id in drawn else ascendancy_id.rstrip("abcdefg")
```

`rstrip` strips *any* trailing character in the set, not just a suffix letter. An id ending in `a`–`g` (e.g. a hypothetical `Fire`) becomes `Fir`. Current ids (`Witch1`…`Witch3`) are safe only by coincidence of their trailing digit.

**Fix:** strip a suffix with an explicit regex, e.g. `re.sub(r"[a-g]$", "", ascendancy_id)`.

---

## 4. MINOR suggestions

- **`Services/DataSync.swift:86`** — `try contents!.write(...)` force-unwraps `contents`, which is guaranteed non-nil by the branch above but only by inspection. Restructure to avoid the `!` (`if let contents { ... }` / `guard let`).
- **`Services/DataSync.swift:68`** — `!entry.path.contains("/")` blocks traversal but still permits `..` and `.`. The SHA-256 check makes this non-exploitable, but reject `""`, `"."`, `".."` and require a `.json` suffix for defence in depth.
- **`Services/GameData.swift:6`** — `Bundle.main.resourceURL!` force-unwraps. Use `Bundle.main.resourceURL ?? Bundle.main.bundleURL`, or `fatalError` with a clear message.
- **`Services/GameData.swift:38`** — `uniquesById` drops duplicate `name|base` ids silently. `Unique.id` (`Models/GameModels.swift:22`) has no variant discriminator, so PoB variants of the same unique would collide. Consider including the variant in the id.
- **`Models/Build.swift:145-149`** — `points()` excludes choice nodes from the ascendancy count. Confirm whether PoE2 charges a point for choice nodes; if so, the "8" cap is miscounted.
- **`Views/BuildsView.swift:56`** — `"Build \(store.builds.count + 1)"` collides after a deletion. Use the lowest unused suffix.
- **`Views/BuildsView.swift:292-304`** — the gear picker filters all 1655 bases / 427 uniques with a string join on every keystroke. Precompute a lowercased search field per item once.
- **`Views/ItemsView.swift:32-41`, `Views/GemsView.swift:26-36`** — `String.matches` (`Views/MainTabView.swift:42-46`) does a `localizedCaseInsensitiveContains` per query word over a freshly joined string per item. Use `folding`/`range(of:options:)` on precomputed lowercase keys.
- **`scripts/update_data.py:262-277`** — `check()` uses bare `assert`, which is stripped under `python -O`. Use explicit `if ...: raise` so the guard survives optimization.
- **`scripts/update_data.py:143`, `:164`, `:184`** — direct dict indexing (`item["release_state"]`, `mod["spawn_weights"]`) raises `KeyError` on upstream schema drift. Use `.get()` with defaults.
- **`scripts/update_data.py:48-55`** — `lines()` does an O(n²) dedupe (`line not in out`). Fine at current sizes; use a set alongside the list if the inputs grow.
- **`Services/BuildStore.swift:6`** — `BuildStore` is `@Observable` but not `@MainActor`, unlike `DataLibrary`. Add `@MainActor` for consistency and to make the main-thread file I/O explicit.
- **`Views/PassiveTreeView.swift:89-94`** — the tap handler maps over all 5152 nodes (allocating 5152 tuples) to find the nearest. Break early once the best distance falls below the 24 pt hit threshold.

---

## Overall

The architecture is sound: a schema-versioned, hash-verified data pipeline with an atomic-swap client, offline seed fallback, and a real separation between generated data and hand-written content. The security posture is good — no secrets, no code execution from remote data, integrity checked end to end.

The main risks are **not** security but **robustness at the data boundary**: the app trusts upstream JSON in ways that can crash it (`Dictionary(uniqueKeysWithValues:)`) or silently give wrong answers (`characterClass` fallback, `export` returning `""`, missing point-budget checks), and the **main-thread decoding of the 3 MB dataset (H1)** will be the first thing users notice. I'd fix H1–H3 and M1–M3 before shipping; M2 and M3 in particular produce *plausible but incorrect* builds, which is the worst failure mode for a planning tool.