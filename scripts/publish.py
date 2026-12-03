#!/usr/bin/env python3
"""Build content.json from content/ and the folder Cloudflare serves (cloud/public/v1).

Usage: python3 scripts/publish.py
Malformed content fails. References to things a patch removed only warn.
"""
import hashlib
import json
import re
import shutil
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESOURCES = ROOT / "Resources"
CONTENT = ROOT / "content"
PUBLIC = ROOT / "cloud" / "public"
SCHEMA = 1  # bump only when the app can no longer read the files
DATA_FILES = ["gems", "uniques", "bases", "mods", "augments", "tree", "classes", "version"]
SLOTS = {"weapon", "offhand", "helmet", "body", "gloves", "boots", "belt", "amulet", "ring1", "ring2",
         "lifeFlask", "manaFlask", "charm"}


def expect(condition, where, message):
    if not condition:
        raise ValueError(f"{where}: {message}")


def strings(value):
    return isinstance(value, list) and all(isinstance(v, str) for v in value)


def check_build(entry, where):
    """The app decodes everything at once, so one bad file would block every update."""
    expect(isinstance(entry.get("summary"), str) and isinstance(entry.get("patch"), str),
           where, "needs 'summary' and 'patch' strings")
    build = entry.get("build")
    expect(isinstance(build, dict), where, "needs a 'build' object")
    for key in ("id", "name", "className", "notes"):
        expect(isinstance(build.get(key), str), where, f"build.{key} must be a string")
    uuid.UUID(build["id"])
    expect(isinstance(build.get("level"), int), where, "build.level must be a number")
    expect(isinstance(build.get("ascendancyId", ""), (str, type(None))), where, "bad ascendancyId")
    expect(strings(build.get("nodes")), where, "build.nodes must be a list of ids")
    expect(isinstance(build.get("skills"), list), where, "build.skills must be a list")
    for skill in build["skills"]:
        uuid.UUID(skill["id"])
        expect(isinstance(skill.get("gemId"), str) and strings(skill.get("supportIds")), where, "bad skill")
    expect(isinstance(build.get("gear"), dict) and set(build["gear"]) <= SLOTS, where, "bad gear slot")
    for item in build["gear"].values():
        expect(strings(item.get("modIds")), where, "gear item needs 'modIds'")
        expect(all(isinstance(item.get(k, ""), (str, type(None))) for k in ("uniqueId", "baseId")),
               where, "bad gear item")


def missing_references(build, data):
    gems = {g["id"] for g in data["gems"]}
    known = {
        "gem": gems,
        "unique": {f"{u['name']}|{u['base']}" for u in data["uniques"]},
        "base": {b["id"] for b in data["bases"]},
        "mod": {m["id"] for m in data["mods"]},
        "node": {n["id"] for n in data["tree"]},
        "class": {c["name"] for c in data["classes"]},
    }
    used = [("class", build["className"])]
    for skill in build["skills"]:
        used += [("gem", g) for g in [skill["gemId"], *skill["supportIds"]]]
    for item in build["gear"].values():
        used += [("unique", item.get("uniqueId")), ("base", item.get("baseId"))]
        used += [("mod", m) for m in item["modIds"]]
    used += [("node", n) for n in build["nodes"]]
    return [f"{kind} {ref}" for kind, ref in used if ref and ref not in known[kind]]


def build_content(folder, data):
    builds, notes, warnings = [], [], []
    for path in sorted((folder / "builds").glob("*.json")):
        entry = json.loads(path.read_text(encoding="utf-8"))
        check_build(entry, path.name)
        warnings += [f"{path.name}: unknown {m}" for m in missing_references(entry["build"], data)]
        builds.append({k: entry[k] for k in ("summary", "patch", "build")})
    ids = [b["build"]["id"] for b in builds]
    expect(len(ids) == len(set(ids)), "content/builds", "two builds share an id")
    for path in sorted((folder / "notes").glob("*.md"), reverse=True):
        match = re.fullmatch(r"(\d{4}-\d{2}-\d{2})-[\w-]+\.md", path.name)
        expect(match, path.name, "name notes YYYY-MM-DD-slug.md")
        title, _, body = path.read_text(encoding="utf-8").partition("\n")
        expect(title.startswith("# "), path.name, "first line must be '# Title'")
        notes.append({"id": path.stem, "date": match.group(1), "title": title[2:].strip(), "body": body.strip()})
    return {"builds": builds, "notes": notes}, warnings


def publish(resources, content_folder, public):
    data = {n: json.loads((resources / f"{n}.json").read_text(encoding="utf-8")) for n in DATA_FILES}
    content, warnings = build_content(content_folder, data)
    (resources / "content.json").write_text(
        json.dumps(content, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    shutil.rmtree(public, ignore_errors=True)
    target = public / "v1"
    target.mkdir(parents=True)
    files = {}
    for name in [*DATA_FILES, "content"]:
        raw = (resources / f"{name}.json").read_bytes()
        digest = hashlib.sha256(raw).hexdigest()
        filename = f"{name}.{digest[:12]}.json"
        (target / filename).write_bytes(raw)
        files[name] = {"path": filename, "sha256": digest, "size": len(raw)}
    manifest = {"schema": SCHEMA, **data["version"], "files": files}
    (target / "manifest.json").write_text(json.dumps(manifest, indent=1), encoding="utf-8")
    # Hashed names never change; the manifest keeps the default revalidate-always.
    rules = "".join(f"/v1/{f['path']}\n  Cache-Control: public, max-age=31536000, immutable\n"
                    for f in files.values())
    (public / "_headers").write_text(rules, encoding="utf-8")
    return manifest, content, warnings


if __name__ == "__main__":
    manifest, content, warnings = publish(RESOURCES, CONTENT, PUBLIC)
    for warning in warnings:
        print("::warning::" + warning)
    print(f"patch {manifest['patch']}: {len(content['builds'])} builds, {len(content['notes'])} notes")
