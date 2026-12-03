import SwiftUI

struct MainTabView: View {
    let data: GameData

    var body: some View {
        TabView {
            GemsView(data: data)
                .tabItem { Label("Gems", systemImage: "wand.and.stars") }
            ItemsView(data: data)
                .tabItem { Label("Items", systemImage: "shield") }
            BuildsListView(data: data)
                .tabItem { Label("Builds", systemImage: "person.3") }
        }
        .tint(.forge)
    }
}

extension Color {
    static let forge = Color(hex: "e07020")
    static let unique = Color(hex: "d97a34")

    init(hex: String) {
        var value: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&value)
        self.init(.sRGB,
                  red: Double(value >> 16 & 0xFF) / 255,
                  green: Double(value >> 8 & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
    }

    static func gem(_ code: String) -> Color {
        switch code {
        case "r": .red
        case "g": .green
        case "b": .blue
        default: .gray
        }
    }
}

extension String {
    /// True if every word of `query` appears in the string.
    func matches(_ query: String) -> Bool {
        query.split(separator: " ").allSatisfy { localizedCaseInsensitiveContains($0) }
    }
}
