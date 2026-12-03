import CryptoKit
import Foundation
import Observation

/// What the server publishes at `v1/manifest.json` (see scripts/publish.py).
struct Manifest: Codable {
    struct Entry: Codable {
        let path: String
        let sha256: String
    }

    let schema: Int
    let patch: String
    let updated: String
    let files: [String: Entry]
}

enum SyncError: LocalizedError {
    case appTooOld, badManifest, corrupt(String), server(Int)

    var errorDescription: String? {
        switch self {
        case .appTooOld: "The new data needs a newer version of the app."
        case .badManifest: "The server sent an invalid manifest."
        case .corrupt(let name): "Downloaded \(name) is damaged."
        case .server(let status): "The server answered \(status)."
        }
    }
}

struct DataSync {
    static let schema = 1
    static let files = ["gems", "uniques", "bases", "mods", "augments", "tree", "classes", "version", "content"]

    var baseURL: URL
    var directory: URL  // where downloaded data lives
    var seed: URL = GameData.bundled
    var fetch: (URL) async throws -> Data = { url in
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
            throw SyncError.server(status)
        }
        return data
    }

    /// Downloaded data if it is readable and not older than the seed, otherwise the seed.
    func load() throws -> (data: GameData, directory: URL) {
        let bundled = try GameData(directory: seed)
        if let downloaded = try? GameData(directory: directory),
           downloaded.version.updated >= bundled.version.updated {
            return (downloaded, directory)
        }
        return (bundled, seed)
    }

    /// Returns the new data, or nil if already up to date. Nothing is replaced unless
    /// every file matches its checksum and the whole set decodes.
    func update() async throws -> GameData? {
        let manifest = try JSONDecoder().decode(Manifest.self, from: await fetch(baseURL.appending(path: "manifest.json")))
        guard manifest.schema == Self.schema else { throw SyncError.appTooOld }

        let current = try load()
        guard manifest.updated >= current.data.version.updated else { return nil }

        var wanted: [(name: String, entry: Manifest.Entry, local: Data?)] = []
        for name in Self.files {
            guard let entry = manifest.files[name], !entry.path.contains("/") else { throw SyncError.badManifest }
            let local = try? Data(contentsOf: current.directory.appending(path: "\(name).json"))
            wanted.append((name, entry, local.flatMap { Self.hash($0) == entry.sha256 ? $0 : nil }))
        }
        guard wanted.contains(where: { $0.local == nil }) else { return nil }

        let manager = FileManager.default
        let staging = directory.deletingLastPathComponent().appending(path: "staging-\(UUID().uuidString)")
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }

        for item in wanted {
            var contents = item.local
            if contents == nil {
                let downloaded = try await fetch(baseURL.appending(path: item.entry.path))
                guard Self.hash(downloaded) == item.entry.sha256 else { throw SyncError.corrupt(item.name) }
                contents = downloaded
            }
            try contents!.write(to: staging.appending(path: "\(item.name).json"))
        }
        _ = try GameData(directory: staging)

        if manager.fileExists(atPath: directory.path) {
            _ = try manager.replaceItemAt(directory, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: directory)
        }
        return try GameData(directory: directory)
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The data the UI is showing, and how the last update check went.
@MainActor @Observable
final class DataLibrary {
    private(set) var data: Result<GameData, Error>
    private(set) var status: String?
    private(set) var isChecking = false
    private let sync: DataSync

    init() {
        var base = URL(string: "https://poe2forge-data.jmaudisio.workers.dev/v1/")!
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["DATA_BASE_URL"].flatMap(URL.init(string:)) {
            base = override
        }
        #endif
        let sync = DataSync(baseURL: base, directory: URL.applicationSupportDirectory.appending(path: "data"))
        self.sync = sync
        data = Result { try sync.load().data }
    }

    func refresh() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        status = "Checking for updates…"
        do {
            if let new = try await sync.update() {
                data = .success(new)
                status = "Data updated."
            } else {
                status = "Up to date."
            }
        } catch {
            status = "Not updated: \(error.localizedDescription)"
        }
    }
}
