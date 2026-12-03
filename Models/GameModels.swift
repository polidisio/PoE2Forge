import Foundation

// Mirrors the JSON written by scripts/update_data.py.

struct Gem: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let type: String   // active, support, spirit
    let color: String  // r, g, b, w
    let tags: [String]
    let description: String
    let stats: [String]
    let supports: [String]
}

struct Unique: Codable, Identifiable, Hashable {
    let name: String
    let base: String
    let slot: String
    let implicits: [String]
    let mods: [String]
    var id: String { "\(name)|\(base)" }
}

struct ItemBase: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let itemClass: String
    let level: Int
    let str: Int
    let dex: Int
    let int: Int
    let stats: [String]
    let implicits: [String]
    let tags: [String]
}

struct ItemMod: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let kind: String   // prefix, suffix
    let level: Int
    let group: String
    let text: String
    let weights: [Weight]

    /// Encoded as `["tag", weight]`.
    struct Weight: Codable, Hashable {
        let tag: String
        let value: Int
        init(from decoder: Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            tag = try pair.decode(String.self)
            value = try pair.decode(Int.self)
        }
        func encode(to encoder: Encoder) throws {
            var pair = encoder.unkeyedContainer()
            try pair.encode(tag)
            try pair.encode(value)
        }
    }

    /// Game rule: the first weight whose tag the base has decides.
    func canSpawn(on base: ItemBase) -> Bool {
        let tags = Set(base.tags)
        return (weights.first { tags.contains($0.tag) }?.value ?? 0) > 0
    }
}

struct Augment: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let kind: String
    let level: Int
    let effects: [String]
}

struct NodeOverride: Codable, Hashable {
    let name: String
    let stats: [String]
}

struct Ascendancy: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let tree: String   // ascendancy id the nodes are tagged with; variants share another's
    let overrides: [String: NodeOverride]
}

struct CharacterClass: Codable, Identifiable, Hashable {
    let name: String
    let str: Int
    let dex: Int
    let int: Int
    let startNode: String
    let ascendancies: [Ascendancy]
    let overrides: [String: NodeOverride]
    var id: String { name }
}

struct TreeNode: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let x: Double
    let y: Double
    let kind: String  // small, notable, keystone, jewel, mastery, classStart, ascendancyStart
    let stats: [String]
    let ascendancy: String?
    let requiresAscendancy: String?
    let choiceParent: String?
    let links: [String]
}

/// A build published from `content/builds`.
struct RecommendedBuild: Codable, Identifiable {
    let summary: String
    let patch: String
    let build: Build
    var id: UUID { build.id }
}

struct Note: Codable, Identifiable {
    let id: String
    let date: String
    let title: String
    let body: String
}

struct Content: Codable {
    let builds: [RecommendedBuild]
    let notes: [Note]
}

struct DataVersion: Codable {
    let patch: String
    let updated: String
}
