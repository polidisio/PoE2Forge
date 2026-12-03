import SwiftUI

@main
struct PoE2ForgeApp: App {
    private let loaded = Result { try GameData() }
    @State private var store = BuildStore()

    var body: some Scene {
        WindowGroup {
            Group {
                switch loaded {
                case .success(let data):
                    MainTabView(data: data)
                case .failure(let error):
                    ContentUnavailableView("Game data failed to load", systemImage: "exclamationmark.triangle",
                                           description: Text(String(describing: error)))
                }
            }
            .environment(store)
            .preferredColorScheme(.dark)
        }
    }
}
