import Foundation
import Observation

/// The user's builds, kept as JSON in Documents.
@Observable
final class BuildStore {
    private(set) var builds: [Build] = []
    private(set) var errorMessage: String?
    private let url: URL

    init(url: URL = URL.documentsDirectory.appending(path: "builds.json")) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            builds = try JSONDecoder().decode([Build].self, from: Data(contentsOf: url))
        } catch {
            // Keep the unreadable file aside so the next save cannot destroy it.
            let backup = url.appendingPathExtension("\(Int(Date().timeIntervalSince1970)).bak")
            try? FileManager.default.moveItem(at: url, to: backup)
            errorMessage = "Could not read saved builds; kept a copy at \(backup.lastPathComponent)."
        }
    }

    func save(_ build: Build) {
        if let index = builds.firstIndex(where: { $0.id == build.id }) {
            builds[index] = build
        } else {
            builds.append(build)
        }
        write()
    }

    func delete(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) { builds.remove(at: index) }
        write()
    }

    private func write() {
        do {
            try JSONEncoder().encode(builds).write(to: url, options: .atomic)
            errorMessage = nil
        } catch {
            errorMessage = "Could not save: \(error.localizedDescription)"
        }
    }
}
