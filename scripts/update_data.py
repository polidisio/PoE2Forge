#!/usr/bin/env python3
"""Download real PoE2 game data and write trimmed JSON into Resources/.

Usage: python3 scripts/update_data.py
Nothing is written unless every source parses and passes the checks.
"""
import json
import re
import time
import urllib.error
import urllib.request
from datetime import date
from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "Resources"
REPOE = "https://repoe-fork.github.io/poe2/{}.min.json"
GGG_TREE = "https://raw.githubusercontent.com/grindinggear/poe2-skilltree-export/HEAD/data.json"
GGG_COMMITS = "https://api.github.com/repos/grindinggear/poe2-skilltree-export/commits?per_page=1"
POB = "https://raw.githubusercontent.com/PathOfBuildingCommunity/PathOfBuilding-PoE2/HEAD/src/Data/Uniques/{}.lua"
# PoB split shield.lua into buckler/crestshield/targe/towershield (2026-12).
POB_SLOTS = ("amulet axe belt body boots bow buckler claw crestshield crossbow dagger flail flask "
             "focus gloves helmet jewel mace quiver ring sceptre soulcore spear staff sword "
             "talisman targe towershield").split()
EQUIPMENT = {
    "Amulet", "Ring", "Belt", "Helmet", "Body Armour", "Gloves", "Boots", "Shield", "Buckler",
    "Focus", "Quiver", "Bow", "Crossbow", "Wand", "Staff", "Warstaff", "Sceptre", "Spear",
    "One Hand Mace", "Two Hand Mace", "One Hand Sword", "Two Hand Sword", "One Hand Axe",
    "Two Hand Axe", "Dagger", "Claw", "Flail", "Talisman", "LifeFlask", "ManaFlask",
    "UtilityFlask", "Jewel",
}
POB_HEADER = re.compile(
    r"^(Variant|Source|League|Selected [\w ]*Variant|Has Alt Variant[\w ]*|Sockets|Requires[\w ]*|"
    r"LevelReq|Limited to|Radius|Item Level|Quality|Upgrade|Talisman Tier|Crafted|Unreleased):"
)


def fetch(url, attempts=5):
    # Sources rate-limit bursts (raw.githubusercontent.com answers 429 when
    # the unique slots are fetched back to back); retry with backoff.
    for attempt in range(attempts):
        request = urllib.request.Request(url, headers={"User-Agent": "poe2-data-updater"})
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                return response.read().decode("utf-8")
        except urllib.error.HTTPError as error:
            if error.code not in (429, 500, 502, 503, 504) or attempt == attempts - 1:
                raise
            retry_after = error.headers.get("Retry-After") if error.headers else None
            delay = float(retry_after) if retry_after and retry_after.isdigit() else 2 ** attempt * 5
            time.sleep(min(delay, 120))
        except urllib.error.URLError:
            if attempt == attempts - 1:
                raise
            time.sleep(2 ** attempt * 5)


def repoe(name):
    return json.loads(fetch(REPOE.format(name)))


def clean(text):
    """'[Projectile|Projectiles]' -> 'Projectiles', '[Fire]' -> 'Fire'."""
    return re.sub(r"\[(?:[^\]|]*\|)?([^\]]*)\]", r"\1", text or "").replace("\r", "").strip()


def lines(texts):
    out = []
    for text in texts:
        for line in clean(text).split("\n"):
            if line and line not in out:
                out.append(line)
    return out


def gem_stats(skill):
    texts = []
    for stat_set in skill.get("stat_sets") or []:
        texts += ((stat_set.get("static") or {}).get("stat_text") or {}).values()
        per_level = stat_set.get("per_level") or {}
        levels = [int(k) for k in per_level if int(k) <= 20]
        if levels:
            texts += (per_level[str(max(levels))].get("stat_text") or {}).values()
    return lines(texts)


def build_gems(gems, skills):
    released = {
        key: gem for key, gem in gems.items()
        if (gem.get("base_item") or {}).get("release_state") == "released"
        and not re.search(r"DNT|UNUSED|Coming Soon", gem["base_item"]["display_name"])
        and "SkillGemUnique" not in key  # skills granted by uniques, not pickable gems
    }
    out = []
    for key, gem in released.items():
        granted = [skills[s] for s in gem.get("grants_skills") or [] if s in skills]
        first = granted[0] if granted else {}
        description = gem.get("support_text") or (first.get("active_skill") or {}).get("description")
        out.append({
            "id": key,
            "name": gem["base_item"]["display_name"],
            "type": gem["gem_type"],
            "color": gem.get("color", "w"),
            "tags": gem.get("tags") or [],
            "description": clean(description),
            "stats": lines(t for skill in granted for t in gem_stats(skill)),
            "supports": [s for s in gem.get("recommended_supports") or [] if s in released],
        })
    return sorted(out, key=lambda g: g["name"])


def parse_unique(block, slot):
    raw = [line.strip() for line in block.strip().split("\n") if line.strip()]
    name, base, rest = raw[0], raw[1], raw[2:]
    variants = [line.split(":", 1)[1].strip() for line in rest if line.startswith("Variant:")]
    # ponytail: items with alternate variants (player picks several) list every option, labelled.
    multi = any(line.startswith("Has Alt Variant") for line in rest)
    implicits, explicits, pending = [], [], 0
    for line in rest:
        if line.startswith("Implicits:"):
            pending = int(line.split(":")[1])
            continue
        if POB_HEADER.match(line):
            continue
        is_implicit = pending > 0
        pending -= 1
        tag = re.search(r"\{variant:([\d,]+)\}", line)
        text = clean(re.sub(r"\{[^}]*\}", "", line))
        if tag:
            numbers = [int(n) for n in tag.group(1).split(",")]
            if multi:
                text = f"[{' / '.join(variants[n - 1] for n in numbers)}] {text}"
            elif len(variants) not in numbers:
                continue
        (implicits if is_implicit else explicits).append(text)
    return {"name": name, "base": base, "slot": slot, "implicits": implicits, "mods": explicits}


def build_uniques():
    out = []
    for slot in POB_SLOTS:
        for block in re.findall(r"\[\[(.*?)\]\]", fetch(POB.format(slot)), re.S):
            out.append(parse_unique(block, slot))
    return sorted(out, key=lambda u: u["name"])


def base_stats(properties):
    labels = {"armour": "Armour", "evasion": "Evasion", "energy_shield": "Energy Shield"}
    out = [f"{label}: {properties[k]['max']}" for k, label in labels.items() if k in properties]
    if "physical_damage_max" in properties:
        out.append(f"Physical Damage: {properties['physical_damage_min']}-{properties['physical_damage_max']}")
    if "critical_strike_chance" in properties:
        out.append(f"Critical Hit Chance: {properties['critical_strike_chance'] / 100:g}%")
    if "attack_time" in properties:
        out.append(f"Attacks per Second: {1000 / properties['attack_time']:.2f}")
    return out


def build_bases(items, mods):
    out = []
    for key, item in items.items():
        if item["release_state"] != "released" or item["item_class"] not in EQUIPMENT:
            continue
        requirements = item.get("requirements") or {}
        out.append({
            "id": key,
            "name": item["name"],
            "itemClass": item["item_class"],
            "level": item.get("drop_level", 0),
            "str": requirements.get("strength", 0),
            "dex": requirements.get("dexterity", 0),
            "int": requirements.get("intelligence", 0),
            "stats": base_stats(item.get("properties") or {}),
            "implicits": lines(mods[m].get("text") for m in item.get("implicits") or [] if m in mods),
            "tags": item.get("tags") or [],
        })
    return sorted(out, key=lambda b: (b["itemClass"], b["level"], b["name"]))


def build_mods(mods):
    out = []
    for key, mod in mods.items():
        if mod["domain"] != "item" or mod["generation_type"] not in ("prefix", "suffix") or not mod.get("text"):
            continue
        if not any(w["weight"] > 0 for w in mod["spawn_weights"]):
            continue
        out.append({
            "id": key,
            "name": mod.get("name", ""),
            "kind": mod["generation_type"],
            "level": mod["required_level"],
            "group": mod.get("type", ""),
            "text": clean(mod["text"]),
            "weights": [[w["tag"], w["weight"]] for w in mod["spawn_weights"]],
        })
    return sorted(out, key=lambda m: (m["kind"], m["group"], m["level"]))


def build_augments(augments, items):
    out = []
    for key, augment in augments.items():
        item = items.get(key)
        if not item or item["release_state"] != "released":
            continue
        effects = [
            f"{category}: {'; '.join(lines(value.get('stat_text') or []))}"
            for category, value in augment["categories"].items()
        ]
        out.append({"id": key, "name": item["name"], "kind": clean(augment.get("type_name")),
                    "level": augment.get("required_level", 0), "effects": effects})
    return sorted(out, key=lambda a: (a["kind"], a["name"]))


def build_tree(data):
    nodes = {k: v for k, v in data["nodes"].items() if k != "root"}
    links = {k: set() for k in nodes}
    for key, node in nodes.items():
        for other in (node.get("out") or []) + (node.get("in") or []):
            other = str(other)
            if other in nodes and other != key:
                links[key].add(other)
                links[other].add(key)

    def kind(node):
        if node.get("classStartIndex"):
            return "classStart"
        for flag, name in (("isAscendancyStart", "ascendancyStart"), ("isKeystone", "keystone"),
                           ("isNotable", "notable"), ("isJewelSocket", "jewel"), ("isMastery", "mastery")):
            if node.get(flag):
                return name
        return "small"

    out = []
    for key, node in nodes.items():
        if "x" not in node:
            continue
        constraint = node.get("unlockConstraint") or {}
        out.append({
            "id": key,
            "name": node.get("name") or "",
            "x": node["x"],
            "y": node["y"],
            "kind": kind(node),
            "stats": lines(node.get("stats") or []),
            "ascendancy": node.get("ascendancyId"),
            "requiresAscendancy": constraint.get("ascendancy"),
            "choiceParent": str(node["multipleChoiceParent"]) if "multipleChoiceParent" in node else None,
            "links": sorted(links[key]),
        })

    def overrides(pairs):
        found = {}
        for node_id, skill in (pairs or {}).items():
            replacement = data["skillOverrides"].get(str(skill))
            if replacement:
                found[node_id] = {"name": replacement.get("name") or "", "stats": lines(replacement.get("stats") or [])}
        return found

    drawn = {n.get("ascendancyId") for n in nodes.values()}

    def node_set(ascendancy_id):
        """Variants such as 'Witch3b' reuse the nodes of 'Witch3' with overrides."""
        return ascendancy_id if ascendancy_id in drawn else ascendancy_id.rstrip("abcdefg")

    classes = []
    for index, cls in enumerate(data["classes"]):
        ascendancies = [
            {"id": a["id"], "name": a["name"], "tree": node_set(a["id"]),
             "overrides": overrides(a.get("overridePairs"))}
            for a in cls.get("ascendancies") or [] if a.get("name")
        ]
        if not ascendancies:
            continue  # not playable yet; appears by itself once GGG exports its ascendancies
        start = next(k for k, n in nodes.items() if index in (n.get("classStartIndex") or []))
        classes.append({"name": cls["name"], "str": cls["base_str"], "dex": cls["base_dex"],
                        "int": cls["base_int"], "startNode": start,
                        "ascendancies": ascendancies, "overrides": overrides(cls.get("overridePairs"))})
    return out, classes


def check(files):
    minimum = {"gems": 900, "uniques": 300, "bases": 1000, "mods": 1500, "augments": 100,
               "tree": 4000, "classes": 8}
    for name, count in minimum.items():
        assert len(files[name]) >= count, f"{name}: only {len(files[name])}, expected >= {count}"
    ids = {n["id"] for n in files["tree"]}
    assert all(link in ids for n in files["tree"] for link in n["links"]), "tree link to missing node"
    drawn = {n["ascendancy"] for n in files["tree"]}
    assert all(a["tree"] in drawn for c in files["classes"] for a in c["ascendancies"]), "ascendancy without nodes"
    assert all(c["startNode"] in ids for c in files["classes"]), "class without start node"
    gem_ids = {g["id"] for g in files["gems"]}
    assert all(s in gem_ids for g in files["gems"] for s in g["supports"]), "unknown support gem"
    empty = [u["name"] for u in files["uniques"] if not (u["mods"] or u["implicits"])]
    assert len(empty) <= 3, f"uniques without mods: {empty[:5]}"  # Tabula Rasa really has none
    leftovers = [u["name"] for u in files["uniques"] if any("{" in m for m in u["mods"])]
    assert not leftovers, f"unparsed PoB tags in {leftovers[:5]}"


def encode(content):
    return json.dumps(content, ensure_ascii=False, separators=(",", ":"))


def main():
    items, mods = repoe("base_items"), repoe("mods")
    tree, classes = build_tree(json.loads(fetch(GGG_TREE)))
    files = {
        "gems": build_gems(repoe("skill_gems"), repoe("skills")),
        "uniques": build_uniques(),
        "bases": build_bases(items, mods),
        "mods": build_mods(mods),
        "augments": build_augments(repoe("augments"), items),
        "tree": tree,
        "classes": classes,
    }
    check(files)
    patch = json.loads(fetch(GGG_COMMITS))[0]["commit"]["message"].split("\n")[0]
    texts = {name: encode(content) for name, content in files.items()}
    OUT.mkdir(exist_ok=True)
    version = OUT / "version.json"
    unchanged = version.exists() and json.loads(version.read_text())["patch"] == patch and all(
        (OUT / f"{n}.json").exists() and (OUT / f"{n}.json").read_text(encoding="utf-8") == t
        for n, t in texts.items())
    if unchanged:
        print("no changes, patch", patch)
        return
    texts["version"] = encode({"patch": patch, "updated": date.today().isoformat()})
    for name, text in texts.items():
        (OUT / f"{name}.json").write_text(text, encoding="utf-8")
        print(f"{name:10} {len(text) // 1024:6} KB")
    print("patch", patch)


if __name__ == "__main__":
    main()
