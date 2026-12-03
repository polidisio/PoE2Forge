import Foundation

struct SkillSetup: Codable, Identifiable, Hashable {
    var id = UUID()
    var gemId: String
    var supportIds: [String] = []
}

enum GearSlot: String, Codable, CaseIterable, Identifiable {
    case weapon, offhand, helmet, body, gloves, boots, belt, amulet, ring1, ring2, lifeFlask, manaFlask, charm
    var id: String { rawValue }

    var title: String {
        switch self {
        case .weapon: "Weapon"
        case .offhand: "Off-hand"
        case .helmet: "Helmet"
        case .body: "Body Armour"
        case .gloves: "Gloves"
        case .boots: "Boots"
        case .belt: "Belt"
        case .amulet: "Amulet"
        case .ring1: "Ring 1"
        case .ring2: "Ring 2"
        case .lifeFlask: "Life Flask"
        case .manaFlask: "Mana Flask"
        case .charm: "Charm"
        }
    }

    private static let weapons = ["Bow", "Crossbow", "Wand", "Staff", "Warstaff", "Sceptre", "Spear",
                                  "One Hand Mace", "Two Hand Mace", "One Hand Sword", "Two Hand Sword",
                                  "One Hand Axe", "Two Hand Axe", "Dagger", "Claw", "Flail", "Talisman"]

    var itemClasses: Set<String> {
        switch self {
        case .weapon: Set(Self.weapons)
        case .offhand: Set(Self.weapons + ["Shield", "Buckler", "Focus", "Quiver"])
        case .helmet: ["Helmet"]
        case .body: ["Body Armour"]
        case .gloves: ["Gloves"]
        case .boots: ["Boots"]
        case .belt: ["Belt"]
        case .amulet: ["Amulet"]
        case .ring1, .ring2: ["Ring"]
        case .lifeFlask: ["LifeFlask"]
        case .manaFlask: ["ManaFlask"]
        case .charm: ["UtilityFlask"]
        }
    }

    /// Path of Building file names the uniques come from.
    var uniqueSlots: Set<String> {
        let weapons: Set<String> = ["axe", "bow", "claw", "crossbow", "dagger", "flail", "mace", "sceptre",
                                    "spear", "staff", "sword", "talisman", "wand"]
        return switch self {
        case .weapon: weapons
        case .offhand: weapons.union(["shield", "focus", "quiver"])
        case .helmet: ["helmet"]
        case .body: ["body"]
        case .gloves: ["gloves"]
        case .boots: ["boots"]
        case .belt: ["belt"]
        case .amulet: ["amulet"]
        case .ring1, .ring2: ["ring"]
        case .lifeFlask, .manaFlask, .charm: ["flask"]
        }
    }
}

/// An equipped item: a unique (`uniqueId`) or a base with the wished mods (`baseId` + `modIds`).
struct GearItem: Codable, Hashable {
    var uniqueId: String?
    var baseId: String?
    var modIds: [String] = []
}

struct Build: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var className = "Witch"
    var ascendancyId: String?
    var level = 1
    var skills: [SkillSetup] = []
    var gear: [String: GearItem] = [:]  // GearSlot.rawValue
    var nodes: Set<String> = []
    var notes = ""
}

/// Allocation rules for one build's view of the passive tree.
struct PassiveTree {
    let nodes: [String: TreeNode]
    let classStart: String
    let ascendancyId: String?

    func isVisible(_ node: TreeNode) -> Bool {
        node.kind != "mastery"
            && (node.ascendancy == nil || node.ascendancy == ascendancyId)
            && (node.requiresAscendancy == nil || node.requiresAscendancy == ascendancyId)
    }

    /// The class start and the chosen ascendancy start: always owned, never cost points.
    var roots: Set<String> {
        var result: Set<String> = [classStart]
        if let ascendancyId,
           let start = nodes.values.first(where: { $0.kind == "ascendancyStart" && $0.ascendancy == ascendancyId }) {
            result.insert(start.id)
        }
        return result
    }

    private func isTakeable(_ node: TreeNode) -> Bool {
        isVisible(node) && node.kind != "classStart" && node.kind != "ascendancyStart"
    }

    private func neighbours(of node: TreeNode) -> [TreeNode] {
        node.links.compactMap { nodes[$0] }.filter { $0.ascendancy == node.ascendancy }
    }

    func canAllocate(_ id: String, allocated: Set<String>) -> Bool {
        guard let node = nodes[id], isTakeable(node), !allocated.contains(id) else { return false }
        if let parent = node.choiceParent,
           allocated.contains(where: { nodes[$0]?.choiceParent == parent }) {
            return false
        }
        let owned = allocated.union(roots)
        return neighbours(of: node).contains { owned.contains($0.id) }
    }

    /// Drops everything no longer connected to a root (after removing a node or changing class).
    func pruned(_ allocated: Set<String>) -> Set<String> {
        var reached: Set<String> = []
        var queue = Array(roots)
        while let id = queue.popLast() {
            guard let node = nodes[id] else { continue }
            for next in neighbours(of: node)
            where allocated.contains(next.id) && isTakeable(next) && !reached.contains(next.id) {
                reached.insert(next.id)
                queue.append(next.id)
            }
        }
        return reached
    }

    func points(_ allocated: Set<String>) -> (passive: Int, ascendancy: Int) {
        let taken = allocated.compactMap { nodes[$0] }
        return (taken.filter { $0.ascendancy == nil }.count,
                taken.filter { $0.ascendancy != nil && $0.choiceParent == nil }.count)
    }
}
