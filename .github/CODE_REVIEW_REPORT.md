# Code Review Report: PoE2Forge
Generated: 2026-12-27T00:03:39.578481

I've read all the source files. Here's my review.

---

# Code Review — PoE2Forge

**Scope reviewed:** `scripts/` (3 files), `Tests/` (2), `App/` (1), `Services/` (3), plus `Models/` and `Views/` for context (12 source files, ~2050 LOC). Data/asset files excluded.

**Verdict: no CRITICAL issues.** The code is well-structured, defensive in the right places (atomic writes, staging directories, checksum verification, "nothing is replaced unless everything decodes"), and honestly better than most app-sized Swift codebases. The issues below are real but none will silently destroy data on the current code path.

---

## 1. CRITICAL issues

None found.

---

## 2. HIGH issues (should fix)

### H1 — Trapping dictionary initializers on network-supplied data → remote crash
`Services/GameData.swift:36-40`

```swift
nodes = Dictionary(uniqueKeysWithValues: tree.map { ($0.id, $0) })
gemsById = Dictionary(uniqueKeysWithValues: gems.map { ($0.id, $0) })
```

`Dictionary(uniqueKeysWithValues:)` **traps** (fatal error, unrecoverable) on duplicate keys. This data comes from the network: `DataSync.update()` validates by calling `GameData(directory: staging)` (`Services/DataSync.swift:88`), so a duplicate `id` in a published file crashes the app *during refresh* rather than throwing — the user can't even fall back to the seed.

Note the inconsistency: `uniquesById` (line 38) already uses `uniquingKeysWith: { first, _ in first }`, so the author knew duplicates happen (`Unique.id` is `name|base`, which can collide across slots).

Worse, `scripts/update_data.py:262-277` (`check()`) never validates id uniqueness, so CI would happily publish a bad file.

**Fix:** use `Dictionary(_:uniquingKeysWith:)` for all four maps, and add an uniqueness assertion to `check()` in `update_data.py`.

### H2 — `replaceItemAt` result URL discarded → update can silently not apply
`Services/DataSync.swift:90-95`

```swift
if manager.fileExists(atPath: directory.path) {
    _ = try manager.replaceItemAt(directory, withItemAt: staging)
} else {
    try manager.moveItem(at: staging, to: directory)
}
return try GameData(directory: directory)
```

Apple's docs for `replaceItemAt(_:withItemAt:...)`: *"the resulting item URL is returned, **which may be different from the original URL**."* The result is thrown away, and the code then reads back from the original `directory` path. If the replacement lands elsewhere (common on iOS when the OS needs a temp name), `GameData(directory: directory)` returns the **old** data — the app reports "Data updated." while showing stale content.

`replaceItemAt` is also documented as unreliable on iOS in several places.

**Fix:** capture the result (`let result = try manager.replaceItemAt(...)`) and read from it; or use the more predictable rename-swap (move old aside → move new in → delete old).

### H3 — `SCHEMA` bump breaks every installed app, contrary to the documented design
`scripts/publish.py:18,109` ↔ `Services/DataSync.swift:32,61`

`CLAUDE.md` states an incompatible JSON change "needs a `SCHEMA` bump (publish.py and `DataSync.schema`) **and a new path, so old apps keep working**". But `publish()` writes *everything* to `public/v1/` with a single global `schema` value, and the app does `guard manifest.schema == Self.schema else { throw .appTooOld }`.

Following the documented procedure (bump both) therefore **permanently freezes every already-installed app on its seed** — there is no `v2/` path mechanism. The bump also has to be made in two places by hand with nothing checking they agree, and the Swift tests never cover a schema mismatch.

**Fix:** version by *path*, not by number — publish to `public/v1/` and `public/v2/` (each with its own manifest), and have the app request `v{DataSync.schema}/manifest.json`. Then bumping is additive. Add a test asserting `publish.SCHEMA == DataSync.schema`, and change the app's check to `manifest.schema <= Self.schema` so an older server stays usable.

### H4 — Silent fallback to the wrong character class
`Services/GameData.swift:43-45`

```swift
func characterClass(_ name: String) -> CharacterClass? {
    classes.first { $0.name == name } ?? classes.first
}
```

If a build references a class that no longer exists (renamed/removed by a patch), the app **silently substitutes the first class in the list**. The user then sees a different class's tree and can allocate points on it, believing it is their own. `summary(of:)` (`GameData.swift:74`) likewise labels the export with the wrong class name.

`scripts/publish.py:81` makes this reachable on purpose: unknown references only *warn*, and the stale build still ships.

**Fix:** return `nil` for an unknown name, and surface a visible "class no longer exists — pick another" state in `BuildEditorView` instead of silently switching. Keep the `?? classes.first` fallback only for the empty/unset case.

### H5 — Every keystroke re-encodes and rewrites the entire build list to disk
`Views/BuildsView.swift:122-135` → `Services/BuildStore.swift:24-31`

```swift
private var binding: Binding<Build> {
    Binding(get: { ... }, set: { store.save($0) })
}
...
TextField("Name", text: binding.name)
```

The binding's setter writes on every character change. `save()` encodes **all** builds and does an atomic (temp-file + rename) write to `Documents/`. Typing a 20-character build name performs 20 full JSON encodes + 20 filesystem writes, and the writes land on the main thread.

**Fix:** debounce the persistence (e.g. a `Task` with a 0.5 s delay, or save on scene-phase change / on navigation away), and keep the in-memory model separate from the disk write. At minimum, skip the write when the encoded bytes are unchanged.

### H6 — `update_data.py` has no retry/backoff and depends on a rate-limited GitHub API
`scripts/update_data.py:33-36,297`

```python
def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "poe2-data-updater"})
    with urllib.request.urlopen(request, timeout=120) as response:
```

`GGG_COMMITS` hits `api.github.com`, which is **60 requests/hour per IP unauthenticated**. GitHub-hosted runners share egress IPs, so the daily `data.yml` job will intermittently fail with HTTP 403 and abort the entire pipeline (`python3 scripts/update_data.py` is step 1, so nothing publishes that day). There is no retry, and a transient failure on any of the ~30 fetches kills the run.

**Fix:** retry with exponential backoff on 403/429/5xx, and use `If-None-Match`/ETag caching or the `raw.githubusercontent.com` commit SHA endpoint instead of the API for the patch string.

---

## 3. MEDIUM issues (consider fixing)

### M1 — `scripts/update_data.py`: unguarded indexing on upstream data
`update_data.py:94-95, 111-113, 166, 235, 255`

Upstream format drift turns into opaque crashes instead of a clear message:

- `raw[0], raw[1]` — `IndexError` if a PoB unique block has fewer than 2 lines.
- `variants[n - 1]` — `IndexError` if a `{variant:N}` tag exceeds the variant count.
- `mod["spawn_weights"]`, `augment["categories"]`, `data["skillOverrides"]` — `KeyError` if the field disappears.
- `next(k for k, n in nodes.items() if index in (n.get("classStartIndex") or []))` — bare `next()` raises `StopIteration` with no indication of which class failed.

**Fix:** use `.get()` with defaults, validate `raw` length before unpacking, and replace the bare `next()` with `next(..., None)` plus an explicit error naming the class.

### M2 — `check()` uses `assert`, which is stripped under `python -O`
`scripts/update_data.py:262-277`

Every data-integrity guarantee the pipeline relies on is an `assert`. Run with `PYTHONOPTIMIZE=1` (or `-O`) and the checks silently vanish while the script still writes files — the docstring's promise ("Nothing is written unless every source parses and passes the checks") becomes false.

**Fix:** raise `ValueError` explicitly (matching `publish.py`'s `expect()` helper), or `raise AssertionError` instead of using the `assert` statement.

### M3 — `Resources/*.json` are written non-atomically
`scripts/update_data.py:308-310`

Each file is written with a separate `write_text`. A crash or a full disk mid-run leaves `Resources/` with a **mix of old and new** files, and the next `publish.py` run publishes that mixture as a coherent release. `update_data.py` also computes `unchanged` by comparing every file's text, so a partial write can make the next run think there are changes (benign) — but the published state can be inconsistent (not benign).

**Fix:** write to a temp directory and swap it in, or write all files to `.tmp` names and rename them together.

### M4 — `publish.py`: JSON/UUID errors lose their file context
`scripts/publish.py:79, 41, 47`

`json.loads(path.read_text(...))` raises a bare `JSONDecodeError` with no filename, and `uuid.UUID(build["id"])` raises a bare `ValueError`. The `expect()` helper exists precisely to add `where`, but these two paths bypass it — so a malformed build file produces a stack trace instead of "`a.json`: needs a UUID".

**Fix:** wrap both in `try/except` and re-raise as `ValueError(f"{where}: ...")` consistent with the rest of the file.

### M5 — `DataSync` validates the manifest path only against `/`
`Services/DataSync.swift:68`

```swift
guard let entry = manifest.files[name], !entry.path.contains("/") else { throw SyncError.badManifest }
```

`..` is not rejected. A malicious or compromised manifest could set `path` to `..` and the fetch would target the parent directory. In practice the sha256 check would then fail, so this is defence-in-depth rather than an exploitable path today — but the check should be a whitelist, not a blocklist.

**Fix:** require the path to match `^[A-Za-z0-9._-]+\.json$` and reject any name containing `..`.

### M6 — Eager decoding of ~3.5 MB of JSON at app launch
`Services/GameData.swift:23-41` (called from `DataLibrary.init`, `Services/DataSync.swift:120`)

`gems.json` (1.0 MB), `tree.json` (1.3 MB), `bases.json` (0.5 MB) and `mods.json` are all decoded into memory and indexed into four dictionaries before the first frame — on every launch and on every successful update.

**Fix:** decode lazily per section (the Gems tab doesn't need `bases`/`mods`; the Items tab doesn't need `tree`), or at minimum build the id→object maps on first use rather than in `init`.

### M7 — `PassiveTreeView`: per-node work that scales with dataset size on every keystroke
`Views/PassiveTreeView.swift:26-29, 145-147`

`data.describe($0, for: build)` is called once **per tree node** on every keystroke in the search field (5 592 nodes today). `describe` (`Services/GameData.swift:55-57`) calls `characterClass(build.className)` — a linear scan over `classes` — and an `ascendancies.first` scan, for *each* of those nodes. `tree` (`PassiveTreeView.swift:15`) recomputes `passiveTree(for:)` again on each access, and `visible` (line 17-20) re-filters the whole `nodes` dictionary on every body evaluation, including every drag frame.

**Fix:** hoist `characterClass`/`ascendancy` lookup out of `describe` (pass them in, or compute once and reuse), and cache `visible` / the class lookup in `@State` or a computed property computed once per body pass.

### M8 — `String.matches` uses `localizedCaseInsensitiveContains` in hot filter loops
`Views/MainTabView.swift:44-46`

```swift
func matches(_ query: String) -> Bool {
    query.split(separator: " ").allSatisfy { localizedCaseInsensitiveContains($0) }
}
```

`localizedCaseInsensitiveContains` bridges to `NSString` and is significantly slower than a folded `String` comparison. It is called for every field of every item on every keystroke: `ItemsView.swift:32-40` filters 488 uniques × (name + base + slot + implicits + mods), and `GemsView.swift:30-32` filters 1 348 gems × (name + description + tags + stats).

**Fix:** use `range(of:options: [.caseInsensitive, .diacriticInsensitive])` on a pre-folded haystack, or precompute a lowercased search blob per item when the data loads.

### M9 — `BuildStore` backup filename can collide
`Services/BuildStore.swift:18-19`

```swift
let backup = url.appendingPathExtension("\(Int(Date().timeIntervalSince1970)).bak")
try? FileManager.default.moveItem(at: url, to: backup)
```

The timestamp has one-second resolution; two failures in the same second make `moveItem` throw (silently swallowed by `try?`), leaving the original in place — and it would then be **overwritten by the next save**, defeating the stated purpose of the backup.

**Fix:** use `UUID().uuidString` (or add a counter) in the backup name, and surface a failure to move rather than swallowing it.

### M10 — CI: unpinned third-party action and npm package with deploy secrets
`.github/workflows/data.yml`

`actions/checkout@v5` and `npx --yes wrangler@4` are major-version tags, and `wrangler` is fetched from the npm registry *in the same step that holds `CLOUDFLARE_API_TOKEN`*. A compromised or typosquatted package in the `wrangler@4` range would exfiltrate the token and the account ID.

**Fix:** pin `wrangler` to an exact version (`npx --yes wrangler@4.27.0`) or, better, resolve and cache it in a prior step with an integrity check; pin `actions/checkout` to a commit SHA.

### M11 — `update_data.py` writes to `OUT` with `exist_ok=True` but no `parents=True`
`scripts/update_data.py:299`

`OUT.mkdir(exist_ok=True)` fails if `Resources/`'s parent doesn't exist. Minor today (the directory is checked in), but `parents=True` is the safer habit.

---

## 4. MINOR suggestions (nice to have)

- **`Services/DataSync.swift:64`** — `manifest.updated >= current.data.version.updated` compares ISO date strings lexicographically. That is correct *only* because the format is fixed at `YYYY-MM-DD`. Add a comment stating the invariant, or compare `Date` values.
- **`Services/DataSync.swift:51`** — the same lexicographic comparison selects the downloaded vs. bundled dataset. Same comment applies.
- **`Services/DataSync.swift:61`** — `manifest.schema == Self.schema` should probably be `manifest.schema <= Self.schema`, so a server rollback to an older schema still works.
- **`Services/DataSync.swift:86`** — `try contents!.write(...)` uses a force unwrap immediately after the nil check. Restructure so the compiler proves non-nil.
- **`Services/DataSync.swift:88`** — `_ = try GameData(directory: staging)` discards the validated object and re-reads everything from disk at line 95. Reuse the staged instance.
- **`Services/GameData.swift:6`** — `Bundle.main.resourceURL!` is a force unwrap of an implicitly-unwrapped optional; `Bundle.main.resourceURL ?? Bundle.main.bundleURL` is safer.
- **`Services/GameData.swift:69`** — `export` returns `""` on encode failure, which the UI then shares as an empty file. Prefer throwing or returning `nil` so the ShareLink can be disabled.
- **`App/PoE2ForgeApp.swift:16`** — `Text(String(describing: error))` on a `DecodingError` dumps a multi-paragraph internal description to the user. Show a short message and log the details.
- **`Models/Build.swift:4, 79`** — `var id = UUID()` gives a false impression that `id` is optional on decode. **Swift's synthesized `Decodable` does *not* apply default values for missing keys** — I verified this against the toolchain: decoding `{"name":"x"}` into a struct with `var id = UUID()` throws `keyNotFound`. Today every write path includes `id`, but a future schema change to `Build` would make the *entire* `builds.json` undecodable, at which point `BuildStore` moves it to `.bak` and the user appears to lose every build. Consider a custom `init(from:)` that defaults `id` to a fresh UUID.
- **`Models/Build.swift:86`** — `Set<String>` encodes to a JSON array in **nondeterministic order**, so `data.export(build)` produces a different byte string on every export. Sorting before encoding would make exported builds diffable.
- **`Views/BuildsView.swift:56`** — `Build(name: "Build \(store.builds.count + 1)")` can produce a duplicate name after a delete. Use a monotonic counter or a uniquing suffix.
- **`Views/BuildsView.swift:49-53`** — `navigationDestination(for: UUID.self)` looks the build up in `store.builds`; if the build is deleted while it is on the navigation stack, the destination renders nothing. Add a fallback view.
- **`Views/BuildsView.swift:123`** — the binding falls back to `initial` when the build is missing from the store, so a later write re-inserts a deleted build. Prefer making the editor read-only when the build is gone.
- **`Models/Build.swift:145-149`** — `points()` counts every node as 1 point; in PoE2 notables and keystones cost more. If that is a deliberate simplification, a comment saying so would help.
- **`Tests/DataSyncTests.swift:9`** — temp directories are created but never removed; they accumulate in `FileManager.default.temporaryDirectory` across test runs.
- **`Tests/DataSyncTests.swift:52`** — `catch {}` swallows the error, so a test failure reports "should have thrown" without saying what was thrown. Capture and assert on the error.
- **`scripts/test_publish.py:19`** — the test copies the *real* `Resources/*.json` into a temp dir, so it is slow and couples the unit test to the current dataset. A minimal fixture would be faster and more focused.
- **`scripts/publish.py:99`** — `shutil.rmtree(public)` wipes all of `cloud/public`, including anything hand-added there. Only `public/v1` and `public/_headers` are regenerated.

---

## What's good

Worth calling out, since these are the parts most projects get wrong:

- `DataSync.update()` stages every download, verifies each SHA-256, decodes the whole set, and only then swaps it in — the app never sees a half-updated dataset (`Services/DataSync.swift:74-95`).
- `BuildStore` moves an undecodable `builds.json` aside rather than overwriting it (`Services/BuildStore.swift:16-21`), and `PoE2ForgeTests.swift:39-50` covers that.
- `publish.py`'s `check_build` exists specifically because "the app decodes everything at once, so one bad file would block every update" — and it correctly matches Swift's stricter-than-usual synthesized `Decodable` requirements (all non-optional keys must be present).
- `update_data.py` parses and validates everything before writing anything, and skips the write entirely when nothing changed.
- `GameData.uniquesById` uses `uniquingKeysWith` — the right instinct, just not applied consistently (see H1).
- `PassiveTree.pruned` / `canAllocate` correctly implement the mutually-exclusive-choice and reachability rules, and are tested.

**Recommended order:** H1 → H3 → H2 → H4 → H5 → H6, then the M-list.