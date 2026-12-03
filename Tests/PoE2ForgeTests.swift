import XCTest
@testable import PoE2Forge

final class PoE2ForgeTests: XCTestCase {
    func testBundledDataDecodesAndTreeRulesHold() throws {
        let data = try GameData()
        XCTAssertGreaterThan(data.gems.count, 900)

        for cls in data.classes {
            for ascendancy in cls.ascendancies {
                let tree = data.passiveTree(for: Build(className: cls.name, ascendancyId: ascendancy.id))
                XCTAssertEqual(tree.roots.count, 2, "\(ascendancy.name) has no start node")
                for root in tree.roots {
                    XCTAssertTrue(data.nodes[root]!.links.contains { tree.canAllocate($0, allocated: []) },
                                  "nothing reachable from \(root) for \(ascendancy.name)")
                }
            }
        }

        // Two steps out, then removing the first step must drop the second.
        let tree = data.passiveTree(for: Build(className: "Witch"))
        let first = try XCTUnwrap(data.nodes[tree.classStart]!.links.first { tree.canAllocate($0, allocated: []) })
        let second = try XCTUnwrap(data.nodes[first]!.links.first {
            tree.canAllocate($0, allocated: [first]) && !data.nodes[tree.classStart]!.links.contains($0)
        })
        XCTAssertFalse(tree.canAllocate(second, allocated: []))
        XCTAssertEqual(tree.pruned([first, second]), [first, second])
        XCTAssertEqual(tree.pruned([second]), [])
    }

    func testModsRespectBaseTags() throws {
        let data = try GameData()
        let bow = try XCTUnwrap(data.bases.first { $0.itemClass == "Bow" })
        let texts = data.mods.filter { $0.canSpawn(on: bow) }.map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("Physical Damage") })
        XCTAssertFalse(texts.contains { $0.contains("Movement Speed") })
    }

    func testBuildsPersistAndCorruptFileIsKept() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "builds.json")

        BuildStore(url: url).save(Build(name: "Spark"))
        XCTAssertEqual(BuildStore(url: url).builds.map(\.name), ["Spark"])

        try Data("garbage".utf8).write(to: url)
        XCTAssertNotNil(BuildStore(url: url).errorMessage)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasSuffix(".bak") })
    }
}
