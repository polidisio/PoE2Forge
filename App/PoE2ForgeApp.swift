import SwiftUI

@main
struct PoE2ForgeApp: App {
    @State private var library = DataLibrary()
    @State private var store = BuildStore()

    var body: some Scene {
        WindowGroup {
            Group {
                switch library.data {
                case .success(let data):
                    MainTabView(data: data)
                case .failure(let error):
                    ContentUnavailableView("Game data failed to load", systemImage: "exclamationmark.triangle",
                                           description: Text(String(describing: error)))
                }
            }
            .task { await library.refresh() }
            .environment(library)
            .environment(store)
            .preferredColorScheme(.dark)
        }
    }
}
