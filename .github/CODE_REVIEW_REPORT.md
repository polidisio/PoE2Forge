# Code Review Report: PoE2Forge
Generated: 2026-12-25T00:10:18.689907

I've read all 16 source files (the whole non-generated codebase). Here's the review.

---

# Code Review — PoE2Forge

**Scope:** `scripts/` (3), `Services/` (3), `Models/` (2), `Views/` (5), `App/` (1), `Tests/` (2). Excluded `Resources/*.json` (generated), `cloud/public` (generated), assets, `.pbxproj`.

Overall the code is well-structured and unusually disciplined for a small app: errors are surfaced as user-visible strings, the update path is transactional (staging dir + checksum + decode-before-install), and the publish pipeline validates content before it can break the app. The issues below are mostly robustness against upstream data changes and SwiftUI render performance.

---

_CRITICAL findings withheld from this public PR pending verification against the source code._

## 2. HIGH issues

### 2.1 `scripts/update_data.py:136` — `ZeroDivisionError` on `attack_time == 0`; `:132` — `KeyError` on missing `physical_damage_min`

```python
if "physical_damage_max" in properties:
    out.append(f"Physical Damage: {properties['physical_damage_min']}-{properties['physical_damage_max']}")
if "attack_time" in properties:
    out.append(f"Attacks per Second: {1000 / properties['attack_time']:.2f}")
```

`base_stats` guards the *max* key but not `min`, and divides by `attack_time` without checking it is non-zero. Both are plausible upstream shapes (a base with a max but no min; a base with a zero or placeholder attack time). This aborts the entire nightly refresh with a raw traceback, so the app silently keeps serving stale data and no one notices until a user reports it.

**Fix:**
```python
if "physical_damage_max" in properties:
    lo = properties.get("physical_damage_min", properties["physical_damage_max"])
    out.append(f"Physical Damage: {lo}-{properties['physical_damage_max']}")
attack_time = properties.get("attack_time")
if attack_time:
    out.append(f"Attacks per Second: {1000 / attack_time:.2f}")
```

### 2.2 `scripts/update_data.py:255` — `StopIteration` when a class has no start node

```python
start = next(k for k, n in nodes.items() if index in (n.get("classStartIndex") or []))
```

`next()` without a default raises `StopIteration`, which escapes as an opaque traceback with no indication of which class was missing. This is exactly the situation the surrounding comment anticipates ("not playable yet; appears by itself once GGG exports its ascendancies") — GGG renumbering or reordering `classStartIndex` would kill the pipeline.

**Fix:** collect all matching starts and fail with a named error:
```python
starts = [k for k, n in nodes.items() if index in (n.get("classStartIndex") or [])]
if not starts:
    continue  # or raise ValueError(f"class {cls['name']} has no start node")
```

### 2.3 `scripts/update_data.py:113` — `IndexError` on PoB variant tags

```python
text = f"[{' / '.join(variants[n - 1] for n in numbers)}] {text}"
```

`numbers` come from a `{variant:1,3}` tag in the upstream Lua; if the tag references a variant index that has no `Variant:` line, this raises `IndexError` and aborts the whole uniques build.

**Fix:** guard the index (`if 1 <= n <= len(variants)`) and skip or fall back to the raw text.

### 2.4 `Services/DataSync.swift:88,95` + `Services/GameData.swift:23-41` — full dataset decoded on the main actor

`DataLibrary.refresh()` is `@MainActor`; `DataSync.update()` is `async` but not `nonisolated`, so the two `GameData(directory:)` calls (staging validation, then post-install) decode all 3.4 MB of JSON **synchronously on the main thread** — twice per successful update. `DataLibrary.init` (`Services/DataSync.swift:120`) also decodes the whole seed synchronously during app launch, before the first frame.

Measured payload: `tree.json` 1.3 MB, `gems.json` 1.0 MB, plus ~1.1 MB of the rest. That is a visible launch hitch and a multi-hundred-millisecond UI freeze during every update check.

**Fix:** move decoding off the main actor:
```swift
let data = try await Task.detached(priority: .userInitiated) {
    try GameData(directory: staging)
}.value
```
and make `DataLibrary.init` seed `data` from a cached/decoded instance loaded off the main thread (or decode lazily on first access).

### 2.5 `Services/DataSync.swift:68` — path validation on manifest entries is too weak

```swift
guard let entry = manifest.files[name], !entry.path.contains("/") else { throw SyncError.badManifest }
```

Rejecting `/` blocks `../x` but still allows `..`, `.`, names with query/fragment characters, or an absolute-looking path. `URL.appending(path:)` does not percent-encode `..`, so a hostile or corrupted manifest can steer the request outside `/v1/`. Impact is limited (the manifest is served from the same trusted origin over HTTPS, and the response must still match the SHA-256), but this is the only untrusted-input validation in the app.

**Fix:** validate against an allow-list:
```swift
let ok = entry.path.range(of: #"^[A-Za-z0-9._-]+\.json$"#, options: .regularExpression) != nil
guard let entry = manifest.files[name], ok else { throw SyncError.badManifest }
```

### 2.6 `Views/PassiveTreeView.swift:17-49` — full-tree recomputation and unculled link drawing on every frame

Three compounding problems with 5 592 tree nodes:

- `visible` (line 17) filters all of `data.nodes.values` on **every** body evaluation, and body is re-evaluated on every drag event.
- `found` (line 26) calls `data.describe($0, for: build)` per node when searching; each call does `characterClass(build.className)` → `classes.first { $0.name == name }`, a linear scan of the class list — so a search is O(nodes × classes) per keystroke.
- The `Canvas` draws **every** link of **every** node each frame (~11 k segments) with no viewport culling. Circles are culled against `bounds` (line 57) but links are not.

During a pan this redraws the entire tree graph per touch event; on an older iPhone this will not hold 60 fps.

**Fix:**
- Cache `visible` in `@State` recomputed only when `build.ascendancyId` / `showingAscendancy` changes, not per frame.
- Add `classesByName: [String: CharacterClass]` to `GameData` and use it in `characterClass(_:)` (`Services/GameData.swift:43-45`).
- Cull links the same way circles are culled: skip a link when both endpoints fall outside the viewport rect.

---

## 3. MEDIUM issues

### 3.1 `scripts/update_data.py:33-36` — no retries or backoff on network fetches

`fetch()` does a single `urlopen` with a 120 s timeout and no retry. The pipeline makes ~29 HTTP requests; a single transient failure or a `429` from `raw.githubusercontent.com` aborts the whole nightly refresh. `GGG_COMMITS` (line 297) hits `api.github.com`, which is rate-limited to 60 requests/hour unauthenticated per IP — and a rate-limit response is a JSON *object*, so `json.loads(...)[0]` (line 297) raises `KeyError: 0` rather than a clear "rate limited" message.

**Fix:** add a retry loop with exponential backoff and a descriptive error; handle the GitHub API response explicitly:
```python
resp = json.loads(fetch(GGG_COMMITS))
if isinstance(resp, dict):   # e.g. {"message": "API rate limit exceeded"}
    raise RuntimeError(f"GitHub API: {resp.get('message')}")
patch = resp[0]["commit"]["message"].split("\n")[0]
```

### 3.2 `scripts/update_data.py:308-310` — non-atomic write of the resource set

```python
for name, text in texts.items():
    (OUT / f"{name}.json").write_text(text, encoding="utf-8")
```

The docstring promises "Nothing is written unless every source parses and passes the checks" — true for *parsing*, but the write itself is not atomic. A crash, a full disk, or a signal mid-loop leaves `Resources/` with a new `gems.json` and an old `version.json`, i.e. a silently inconsistent bundle that the CI then commits.

**Fix:** write to `*.tmp` files and `os.replace()` them into place after all writes succeed.

### 3.3 `scripts/update_data.py:262-277` — validation relies on `assert`, which is stripped under `python3 -O`

`check()` is entirely `assert`-based. Anyone running the updater with `-O` (or `PYTHONOPTIMIZE=1`) silently disables every sanity check, and `assert` statements are also removed by some Python optimizers at build time.

**Fix:** raise explicit exceptions (`raise ValueError(...)`) instead of asserting.

### 3.4 `scripts/update_data.py:263-266` — hard-coded minimum counts are brittle

```python
minimum = {"gems": 900, "uniques": 300, "bases": 1000, "mods": 1500, "augments": 100, "tree": 4000, "classes": 8}
```

Current actuals are gems 1348, uniques 488, bases 1738, **mods 1590**, tree 5592. `mods` clears its threshold by only 90 — a patch that removes 100 item mods (very plausible when GGG prunes a league) fails the whole refresh for a reason that has nothing to do with data corruption.

**Fix:** make the thresholds relative (e.g. ≥ 80 % of the previous run's count) or keep an explicit per-file floor well below the real value with a separate check that the drop isn't catastrophic.

### 3.5 `scripts/publish.py:47,50-51` — `KeyError`/`AttributeError` escape instead of the intended `ValueError`

```python
for skill in build["skills"]:
    uuid.UUID(skill["id"])                                    # KeyError if "id" is missing
    expect(isinstance(skill.get("gemId"), str) ...)            # AttributeError if skill is not a dict
```

`check_build`'s whole purpose is to fail with a located, human-readable `ValueError` ("one bad file would block every update"). A missing `skill.id` instead produces an unhandled `KeyError` with no filename in the message. Same for a non-dict gear item at line 50-51 (`item.get(...)` on a non-dict).

**Fix:** route every access through the `expect` helper:
```python
expect(isinstance(skill, dict) and isinstance(skill.get("id"), str), where, "skill needs an 'id' string")
uuid.UUID(skill["id"])
```

### 3.6 `scripts/publish.py:79` — malformed JSON in `content/builds/` fails without the filename

```python
entry = json.loads(path.read_text(encoding="utf-8"))
```

A `JSONDecodeError` shows the line/column of the *file* but not which build file it was, in a directory that may hold many. **Fix:** wrap in try/except and re-raise with `path.name`.

### 3.7 `Services/DataSync.swift:90-94` — `replaceItemAt` on a directory is fragile on iOS

```swift
if manager.fileExists(atPath: directory.path) {
    _ = try manager.replaceItemAt(directory, withItemAt: staging)
} else {
    try manager.moveItem(at: staging, to: directory)
}
```

`replaceItemAt` on a directory is documented as unreliable on iOS (it can fail with `NSFileWriteUnknownError`, and it is not atomic). A failure here means the app cannot install updates at all.

**Fix:** use an explicit swap with a fallback:
```swift
let old = directory.deletingLastPathComponent().appending(path: "old-\(UUID().uuidString)")
try? manager.moveItem(at: directory, to: old)
do { try manager.moveItem(at: staging, to: directory) }
catch { try? manager.moveItem(at: old, to: directory); throw error }
try? manager.removeItem(at: old)
```

### 3.8 `Services/GameData.swift:6` — force-unwrapped `Bundle.main.resourceURL`

`Bundle.main.resourceURL!` is nil for any non-file bundle (and the API is optional for a reason). It also means `GameData.bundled` cannot be pointed at a test fixture directory.

**Fix:** make it `static var bundled: URL { Bundle.main.resourceURL ?? URL(fileURLWithPath: "/") }` — or better, make the bundle directory injectable with a default so tests can supply their own.

### 3.9 `Views/ItemsView.swift:124-126` — `Set(base.tags)` allocated once per mod, per render

```swift
let mods = data.mods.filter { $0.canSpawn(on: base) && ... }
```
`canSpawn(on:)` (`Models/GameModels.swift:64-67`) builds `Set(base.tags)` on every call — 1 590 `Set` allocations per body evaluation, and `ModList` is re-evaluated on every search keystroke.

**Fix:** hoist the tag set out of the closure:
```swift
let tags = Set(base.tags)
let mods = data.mods.filter { ($0.weights.first { tags.contains($0.tag) }?.value ?? 0) > 0 && ... }
```
Better still: add `func canSpawn(tags: Set<String>) -> Bool` alongside the existing overload.

### 3.10 `Views/GemsView.swift:25-37` — full-string joins on every keystroke

`filtered` concatenates name + description + tags + stats for all 1 348 gems and lowercases/matches each one, on every character typed. `allTags` (line 35) rebuilds a `Set` from all gems' tags and sorts it on every render.

**Fix:** precompute a lowercased search blob per gem once (store it in `GameData` at load time), and memoize `allTags` in `@State` keyed on `data`.

### 3.11 `Views/BuildsView.swift:122-125` — stale-snapshot fallback silently resurrects deleted builds

```swift
Binding(get: { store.builds.first { $0.id == initial.id } ?? initial },
        set: { store.save($0) })
```
If the build is deleted while its editor is open (possible via the list's swipe-to-delete), the getter falls back to the `initial` snapshot and the next write re-inserts it into the store.

**Fix:** make the getter return `nil`-safe: bind to an optional and dismiss the editor when the build disappears.

---

## 4. MINOR suggestions

- **`Views/PassiveTreeView.swift:90-93`** — the tap handler maps *all* visible nodes to screen coordinates and takes the nearest, so a tap far from any node can still select an off-screen node (no distance cap other than 24 pt, but the search is O(n) with two `screen()` calls per node). Consider culling by viewport first.
- **`Views/PassiveTreeView.swift:26`** — `query.count < 3` is a grapheme count; a query of two emoji counts as ≥3. Use `query.count < 3` on the *word* count or a trimmed length check.
- **`Services/GameData.swift:65-70`** — `export()` swallows the encoding error with `try?` and returns `""`, so "Export JSON" can silently share an empty string. Return `String?` and disable the `ShareLink` on failure.
- **`Services/BuildStore.swift:13-21`** — the corrupt-file backup (`builds.json.<ts>.bak`) is never offered back to the user, and the UI shows an empty build list. Consider surfacing a "Restore backup" action.
- **`Services/BuildStore.swift:24-31`** — every `save()` re-encodes the whole array to disk. Fine at this scale, but a debounce would avoid a write per keystroke in the name field.
- **`scripts/publish.py:20-21` / `Models/Build.swift:9-10`** — `SLOTS` and `GearSlot` duplicate the same list of slots in two languages with no shared source of truth. A new slot added to Swift but not to `SLOTS` will be silently rejected at publish time.
- **`scripts/publish.py:18` / `Services/DataSync.swift:32`** — `SCHEMA = 1` is duplicated in Python and Swift. A comment cross-referencing both (CLAUDE.md does mention this) or a generated constant would prevent a missed bump.
- **`scripts/publish.py:99`** — `shutil.rmtree(public, ignore_errors=True)` deletes the whole `cloud/public` tree. It is currently safe (`cloud/public/` is gitignored and holds only generated files), but a comment noting that constraint would prevent a future mistake.
- **`Views/BuildsView.swift:106-107`** — `AttributedString(markdown:)` with `.inlineOnlyPreservingWhitespace` still turns `https://…` into a tappable link, so a note can open an arbitrary URL. Notes are self-authored today, but restricting to `https` would be cheap insurance.
- **`Tests/`** — coverage is thin where the risk is highest: there are no tests for the `update_data.py` parsers (the functions with all the crash modes in §2.1-2.3), and `test_publish.py` exercises only one of the many malformed-build shapes. A table-driven test over `check_build` (missing `id`, non-dict skill, unknown slot, bad UUID) would lock in the error messages.
- **`Tests/DataSyncTests.swift:46-56`** — `catch {}` swallows all errors, so the test would also pass if `update()` threw for the *wrong* reason. Assert on the specific `SyncError` case.

---

## Summary

| Severity | Count | Theme |
|---|---|---|
| CRITICAL | 1 | Duplicate-ID trap on remote data (`GameData.swift:36-40`) |
| HIGH | 6 | Upstream-data crash modes in `update_data.py`; main-thread JSON decode; weak manifest path validation; passive-tree render cost |
| MEDIUM | 11 | Network fragility, non-atomic writes, brittle thresholds, error-message quality, per-render allocations |
| MINOR | 11 | Duplicated constants, test coverage, UI polish |

The single most valuable follow-up is **§2.4 + §2.6** together: the passive tree is the app's headline feature and it currently does full-tree work per frame on the main actor. The most urgent robustness item is **§2.1-2.3**, because those three crash modes in `update_data.py` will each abort a nightly refresh the first time GGG's export changes shape.