import Foundation

/// Read-only game data bundled with the app.
struct GameData {
    let gems: [Gem]
    let uniques: [Unique]
    let bases: [ItemBase]
    let mods: [ItemMod]
    let augments: [Augment]
    let classes: [CharacterClass]
    let nodes: [String: TreeNode]
    let version: DataVersion

    let gemsById: [String: Gem]
    let uniquesById: [String: Unique]
    let basesById: [String: ItemBase]
    let modsById: [String: ItemMod]

    init(bundle: Bundle = .main) throws {
        func load<T: Decodable>(_ name: String) throws -> T {
            guard let url = bundle.url(forResource: name, withExtension: "json") else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(name).json"])
            }
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        }
        gems = try load("gems")
        uniques = try load("uniques")
        bases = try load("bases")
        mods = try load("mods")
        augments = try load("augments")
        classes = try load("classes")
        version = try load("version")
        let tree: [TreeNode] = try load("tree")
        nodes = Dictionary(uniqueKeysWithValues: tree.map { ($0.id, $0) })
        gemsById = Dictionary(uniqueKeysWithValues: gems.map { ($0.id, $0) })
        uniquesById = Dictionary(uniques.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        basesById = Dictionary(uniqueKeysWithValues: bases.map { ($0.id, $0) })
        modsById = Dictionary(uniqueKeysWithValues: mods.map { ($0.id, $0) })
    }

    func characterClass(_ name: String) -> CharacterClass? {
        classes.first { $0.name == name } ?? classes.first
    }

    func passiveTree(for build: Build) -> PassiveTree {
        let cls = characterClass(build.className)
        return PassiveTree(nodes: nodes,
                           classStart: cls?.startNode ?? "",
                           ascendancyId: cls?.ascendancies.first { $0.id == build.ascendancyId }?.tree)
    }

    /// Name and stats of a node, with class/ascendancy replacements applied.
    func describe(_ node: TreeNode, for build: Build) -> (name: String, stats: [String]) {
        let cls = characterClass(build.className)
        let ascendancy = cls?.ascendancies.first { $0.id == build.ascendancyId }
        if let replaced = ascendancy?.overrides[node.id] ?? cls?.overrides[node.id] {
            return (replaced.name, replaced.stats)
        }
        return (node.name, node.stats)
    }

    /// Plain-text summary, meant to be pasted somewhere for review.
    func summary(of build: Build) -> String {
        let cls = characterClass(build.className)
        let ascendancy = cls?.ascendancies.first { $0.id == build.ascendancyId }?.name
        var out = ["# \(build.name)", "POE2 \(version.patch) · \(build.className)"
                   + (ascendancy.map { " / \($0)" } ?? "") + " · level \(build.level)", "", "## Skills"]
        for setup in build.skills {
            let supports = setup.supportIds.compactMap { gemsById[$0]?.name }
            out.append("- \(gemsById[setup.gemId]?.name ?? setup.gemId)"
                       + (supports.isEmpty ? "" : " + " + supports.joined(separator: ", ")))
        }
        out += ["", "## Gear"]
        for slot in GearSlot.allCases {
            guard let item = build.gear[slot.rawValue] else { continue }
            if let unique = item.uniqueId.flatMap({ uniquesById[$0] }) {
                out.append("- \(slot.title): \(unique.name) (\(unique.base))")
            } else if let base = item.baseId.flatMap({ basesById[$0] }) {
                out.append("- \(slot.title): \(base.name)")
                out += item.modIds.compactMap { modsById[$0] }.map { "  - \($0.text)" }
            }
        }
        let tree = passiveTree(for: build)
        let points = tree.points(build.nodes)
        out += ["", "## Passives (\(points.passive) + \(points.ascendancy) ascendancy)"]
        let taken = build.nodes.compactMap { nodes[$0] }
            .filter { $0.kind != "small" || $0.ascendancy != nil }
        out += taken.map { describe($0, for: build) }.sorted { $0.name < $1.name }
            .map { "- \($0.name): \($0.stats.joined(separator: "; "))" }
        if !build.notes.isEmpty { out += ["", "## Notes", build.notes] }
        return out.joined(separator: "\n")
    }
}
