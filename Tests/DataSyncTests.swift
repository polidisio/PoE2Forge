import XCTest
@testable import PoE2Forge

final class DataSyncTests: XCTestCase {
    private let base = URL(string: "https://example.invalid/v1/")!

    /// A fake server that publishes the seed with `changes` applied.
    private func sync(changes: [String: Data] = [:], tamper: String? = nil, schema: Int = 1) throws -> DataSync {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var served: [String: Data] = [:]
        var entries: [String: Manifest.Entry] = [:]
        for name in DataSync.files {
            let data = try changes[name] ?? Data(contentsOf: GameData.bundled.appending(path: "\(name).json"))
            served["\(name).json"] = name == tamper ? Data("x".utf8) : data
            entries[name] = .init(path: "\(name).json", sha256: DataSync.hash(data))
        }
        let version = try GameData().version
        served["manifest.json"] = try JSONEncoder().encode(
            Manifest(schema: schema, patch: version.patch, updated: version.updated, files: entries))
        let files = served
        var sync = DataSync(baseURL: base, directory: folder.appending(path: "data"))
        sync.fetch = { url in
            guard let data = files[url.lastPathComponent] else { throw SyncError.server(404) }
            return data
        }
        return sync
    }

    private let note = Data(#"{"builds":[],"notes":[{"id":"n","date":"2026-12-03","title":"New","body":""}]}"#.utf8)

    func testSameDataIsUpToDate() async throws {
        let result = try await sync().update()
        XCTAssertNil(result)
    }

    func testNewContentIsInstalledAndSurvivesReload() async throws {
        let sync = try sync(changes: ["content": note])
        let updated = try await sync.update()
        XCTAssertEqual(updated?.content.notes.map(\.title), ["New"])
        XCTAssertEqual(try sync.load().data.content.notes.map(\.title), ["New"])
        let again = try await sync.update()
        XCTAssertNil(again)
    }

    func testBadDownloadsInstallNothing() async throws {
        for sync in [try sync(changes: ["content": note], tamper: "content"),
                     try sync(changes: ["content": Data("{}".utf8)]),
                     try sync(changes: ["content": note], schema: 2)] {
            do {
                _ = try await sync.update()
                XCTFail("should have thrown")
            } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: sync.directory.path))
        }
    }
}
