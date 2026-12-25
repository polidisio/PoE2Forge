# Code Review Report: PoE2Forge
Generated: 2026-12-26T00:28:15.489383

I've reviewed all 17 source files (services, models, views, scripts, tests) and verified several findings against the real data. The script tests pass (`3 tests OK`).

# Code Review: PoE2Forge

_CRITICAL findings withheld from this public PR pending verification against the source code._

## 2. HIGH

### H1. Manifest path traversal: untrusted server path used to build the request URL
**`Services/DataSync.swift:68`**

```swift
guard let entry = manifest.files[name], !entry.path.contains("/") else { throw SyncError.badManifest }
```

The only validation is "no slash". `".."` passes. I verified `URL.appending(path: "..")` yields `https://host/v1/..`, whose standardized form is `https://host/` — i.e. the request escapes the `/v1/` prefix. `"."` and absolute-looking names are likewise accepted. The path comes from the network, so it is untrusted input driving a URL.

**Fix:** whitelist instead of blacklist — require the path to be exactly the expected filename:

```swift
guard entry.path == "\(name).json" || entry.path.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil,
      entry.path != "..", entry.path != "." else { throw SyncError.badManifest }
```

(The sha256 check limits the impact to "download fails", so this is not a data-integrity hole — but the URL should not be attacker-controlled.)

### H2. Full file rewrite on every keystroke
**`Services/BuildStore.swift:24-45` + `Views/BuildsView.swift:135, 197`**

The `Name` and `Notes` text fields bind straight to `store.save($0)`, and `save()` re-encodes **all** builds and rewrites `builds.json` atomically to disk. Typing one character in the name field = one full JSON encode + disk write + `fsync`-ish atomic replace. Same for every passive-node allocation (each writes the whole store).

**Fix:** debounce persistence (e.g. a `Task` scheduled 0.5 s after the last edit, cancelled on the next edit) and flush on scene-background/termination. Also write to a temp file and `rename` rather than `.atomic` on every keystroke.

### H3. The passive-tree Canvas rebuilds every path segment on every frame
**`Views/PassiveTreeView.swift:34-68`**

Each frame (including every drag/magnify change) walks ~5,500 nodes and their links, calls `screen()` twice per link, and rebuilds two `Path`s from scratch. `screen()` is recomputed for the same node many times. On a 5.5k-node tree this is easily tens of thousands of path segments per frame → visibly janky panning.

**Fix:** cache the layout (node → screen point) keyed by `(center, zoom, size)`; precompute the link list once per node-set (not per frame); split into two `Canvas` layers (static links, dynamic overlay) so the link layer is only invalidated on transform change.

### H4. Seed data is written non-atomically; a failed update can brick the app
**`scripts/update_data.py:299-310`**

```python
for name, text in texts.items():
    (OUT / f"{name}.json").write_text(text, encoding="utf-8")
```

Files are written one by one, in place, with no temp-file+rename. If the process dies mid-loop (disk full, CI cancel), `Resources/` ends up with a mix of old and new files — e.g. a truncated `tree.json`. That is committed to the repo by the workflow (`git add Resources`) and shipped as the app's offline seed; `DataLibrary.init` then fails and the app shows only "Game data failed to load" with no recovery path.

**Fix:** write each file to `name.json.tmp` and `os.replace()` it into position; better, build the whole set in a temp directory and swap it in.

---

## 3. MEDIUM

### M1. Unknown class silently falls back to the first class
**`Services/GameData.swift:43-45`** — `classes.first { $0.name == name } ?? classes.first`. A typo'd or renamed class shows the *Witch* tree instead of erroring. Same fallback feeds `describe(_:for:)` and `passiveTree(for:)`. *Fix:* return `nil` and have callers handle a missing class explicitly.

### M2. `export` swallows its error and shares an empty file
**`Services/GameData.swift:65-70`** — `try? String(decoding:…) ?? ""`. If encoding fails the user gets a blank "Export JSON" file with no message. *Fix:* return `Result<String, Error>` (or `throws`) and show an alert.

### M3. Linear scans over the whole tree on hot paths
**`Models/Build.swift:103-110`** (`roots` scans all 5,592 nodes for the ascendancy start), **`Services/GameData.swift:43-45`** (`characterClass` is a linear scan, called once per node by `describe`), **`Views/PassiveTreeView.swift:17-20`** (`visible` filters the whole dictionary per body evaluation). `PassiveTree` is also re-created on every access, so nothing is cached. *Fix:* precompute a `[String: TreeNode]` for ascendancy starts and a `className → CharacterClass` map in `GameData`; make `roots` a stored/computed-once property.

### M4. Search re-joins strings for every item on every keystroke
**`Views/ItemsView.swift:32,36,40,55-57`; `Views/GemsView.swift:25-33`; `Views/ItemsView.swift:124-126`**

`fields.joined(separator: " ")` is rebuilt for all 1,738 bases / 1,348 gems per keystroke, and `ItemMod.canSpawn` (`Models/GameModels.swift:64-67`) constructs a fresh `Set(base.tags)` **per mod** — 1,590 set allocations per render. *Fix:* precompute a lowercase searchable string per item at load time; compute the base's tag set once and pass it in.

### M5. Whole dataset decoded synchronously on the main thread at launch
**`Services/DataSync.swift:111-121`** — `DataLibrary.init` runs `sync.load()` inline; that's 3.4 MB of JSON (tree.json alone is 1.3 MB) parsed on the main actor during app launch. *Fix:* keep `DataLibrary.data` as a `Result` that starts as "loading" and decode off the main actor.

### M6. `update()` parses the entire dataset three times
**`Services/DataSync.swift:59-95`** — `load()` (full parse) → `GameData(directory: staging)` (full parse) → `GameData(directory: directory)` (full parse), plus every unchanged file is read into memory and re-written into staging. *Fix:* reuse the already-parsed staging `GameData` as the return value instead of re-parsing the destination.

### M7. `replaceItemAt` on a directory is unreliable on iOS
**`Services/DataSync.swift:90-94`** — `FileManager.replaceItemAt(_:withItemAt:)` on directories is a known source of copy-on-write weirdness on iOS. *Fix:* move the old directory aside to `data.old`, move staging into place, then delete the old one — with a fallback to `replaceItemAt`.

### M8. Schema mismatch always reports "app too old"
**`Services/DataSync.swift:61`** — `guard manifest.schema == Self.schema else { throw SyncError.appTooOld }`. If the server ever ships an *older* schema, the message is wrong. *Fix:* compare and report "the server's data needs a different app version".

### M9. Adding a field to `Build`/`GearItem`/`SkillSetup` silently discards every saved build
**`Models/Build.swift:72-88`** — Swift's synthesized `Decodable` ignores default values for missing keys (only `Optional` gets `nil`). `GearItem.modIds` and `SkillSetup.supportIds` are non-optional arrays with defaults, so a `builds.json` written by an older app version fails to decode → `BuildStore` throws away the whole file (backing it up as `.bak`). *Fix:* give those properties explicit `init(from:)` with `decodeIfPresent ?? []`, or make them `Optional`.

### M10. Destructive `rmtree` of the deployed site directory
**`scripts/publish.py:99`** — `shutil.rmtree(public, ignore_errors=True)` deletes `cloud/public` before writing the new content. If any later step fails (disk, partial write), the CI deploy publishes an empty/partial site and the app's data updates stop working. *Fix:* build into `public.tmp` and swap directories.

### M11. Missing context in error messages
**`scripts/publish.py:79`** (`json.loads` → `JSONDecodeError` with no filename), **`:47`** (`uuid.UUID(skill["id"])` → `KeyError`, not the intended `ValueError`), **`scripts/update_data.py:95`** (`raw[1]` → `IndexError` if a PoB unique block has fewer than two lines) and **`:113`** (`variants[n - 1]` → `IndexError` if a variant index exceeds the list). *Fix:* wrap each in try/except and re-raise with the file/block context; the publish script should report *which* content file is malformed.

### M12. Daily updater can fail on the GitHub API rate limit
**`scripts/update_data.py:16,297`** — `https://api.github.com/repos/.../commits` is called unauthenticated (60 req/h per IP) with no retry/backoff; a 403 aborts the whole update. *Fix:* tolerate failure and keep the previous patch, or use a token if available.

### M13. Slot/file lists are duplicated across languages and will drift
`SLOTS` in **`scripts/publish.py:20-21`** duplicates `GearSlot.allCases`; `DataSync.files` (**`Services/DataSync.swift:33`**) duplicates `DATA_FILES` + `"content"` in `publish.py:19`. Adding a gear slot or a data file in one place and not the other fails silently (publish rejects builds with "bad gear slot"; the app silently ignores unknown manifest entries). *Fix:* generate the Swift constants from the Python source at build time, or add a test asserting they match.

### M14. `publish.py` note filename rules reject legitimate slugs and don't validate dates
**`scripts/publish.py:86-90`** — `[\w-]+` is ASCII-only (a note named `2026-12-03-año.md` fails the whole publish), and `2026-99-99-slug.md` passes the date group unchecked. *Fix:* validate the date with `datetime.date.fromisoformat` and allow Unicode word characters.

---

## 4. MINOR

- **`Services/GameData.swift:6`** — `Bundle.main.resourceURL!` force-unwrap crashes if the resource folder is missing. Use `??` with a fallback/error.
- **`Services/DataSync.swift:60-71`** — `manifest.updated` is compared lexicographically against `version.updated`; both are `YYYY-MM-DD` today so it works, but it silently breaks if the format ever changes to a timestamp. Parse with `Date` instead.
- **`Views/BuildsView.swift:122-124`** — the binding getter falls back to `initial` when the build is no longer in the store, so editing a deleted build resurrects a stale copy.
- **`Views/PassiveTreeView.swift:128`** — "Ascendancy X/8" hardcodes the cap; and `PassiveTree.points` counts ascendancy nodes via `choiceParent == nil` (`Models/Build.swift:145-149`), which under-counts for variant trees that share nodes (`Witch3`/`Witch3b` both map to tree `Witch3`).
- **`Services/GameData.swift:96-99`** — `summary` filters out `small` nodes from the listing but `points.passive` counts them, so the header count and the list disagree.
- **`scripts/update_data.py:299`** — `OUT.mkdir(exist_ok=True)` should be `parents=True`.
- **`scripts/update_data.py:297`** — the "patch" is taken from the last commit message of the skill-tree export repo, which may be an unrelated data commit rather than a game patch.
- **`scripts/update_data.py:262-277`** — validation uses bare `assert`, which is stripped under `python -O`; use explicit raises.
- **`Services/DataSync.swift:131-137`** — `DataLibrary.status` is only surfaced in `ItemsView`; a failed update is invisible from the other tabs.
- **`Views/MainTabView.swift:25`** — `Scanner.scanHexInt64` leaves `value == 0` (black) on an invalid hex string; no validation.

---

**Overall:** the code is well structured and the security posture around *data integrity* is good (SHA-256 verification per file, staging directory, decode-before-install, path checks). The main risks are the **crash trap in `GameData`** (C1), the **path traversal gap** (H1), **write amplification on every keystroke** (H2), and the **non-atomic data generation** (H4). The Python scripts are the weakest area overall: destructive directory handling, missing error context, and unvalidated upstream-data parsing.