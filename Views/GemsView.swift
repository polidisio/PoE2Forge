import SwiftUI

struct GemsView: View {
    let data: GameData

    var body: some View {
        NavigationStack {
            GemList(data: data, types: ["active", "spirit", "support"], onPick: nil)
                .navigationTitle("Gems")
        }
    }
}

/// Searchable gem list. With `onPick` it works as a picker, otherwise rows open the detail.
struct GemList: View {
    let data: GameData
    let types: [String]
    var suggested: [String] = []
    let onPick: ((Gem) -> Void)?

    @State private var query = ""
    @State private var type: String?
    @State private var tag: String?

    private var filtered: [Gem] {
        data.gems.filter { gem in
            types.contains(gem.type)
                && (type == nil || gem.type == type)
                && (tag == nil || gem.tags.contains(tag!))
                && (query.isEmpty || ([gem.name, gem.description] + gem.tags + gem.stats)
                    .joined(separator: " ").matches(query))
        }
    }

    private var allTags: [String] {
        Set(data.gems.filter { types.contains($0.type) }.flatMap(\.tags)).sorted()
    }

    var body: some View {
        let gems = filtered
        List {
            if !suggested.isEmpty && query.isEmpty && tag == nil {
                Section("Recommended") {
                    ForEach(suggested.compactMap { data.gemsById[$0] }) { row($0) }
                }
            }
            Section("\(gems.count) gems") {
                ForEach(gems) { row($0) }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Name, tag or effect")
        .toolbar {
            Menu {
                if types.count > 1 {
                    Picker("Type", selection: $type) {
                        Text("All types").tag(String?.none)
                        ForEach(types, id: \.self) { Text($0.capitalized).tag(String?.some($0)) }
                    }
                }
                Picker("Tag", selection: $tag) {
                    Text("All tags").tag(String?.none)
                    ForEach(allTags, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                .pickerStyle(.menu)
            } label: {
                Label("Filter", systemImage: type == nil && tag == nil
                      ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            }
        }
    }

    @ViewBuilder
    private func row(_ gem: Gem) -> some View {
        if let onPick {
            Button { onPick(gem) } label: { GemRow(gem: gem) }
                .tint(.primary)
        } else {
            NavigationLink { GemDetailView(data: data, gem: gem) } label: { GemRow(gem: gem) }
        }
    }
}

struct GemRow: View {
    let gem: Gem

    var body: some View {
        HStack {
            Circle().fill(Color.gem(gem.color)).frame(width: 10, height: 10)
                .accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(gem.name)
                Text(gem.tags.filter { $0 != "grants_active_skill" }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

struct GemDetailView: View {
    let data: GameData
    let gem: Gem

    var body: some View {
        List {
            Section(gem.type.capitalized) {
                Text(gem.description.isEmpty ? "No description." : gem.description)
                Text(gem.tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
            if !gem.stats.isEmpty {
                Section("At level 20") {
                    ForEach(gem.stats, id: \.self) { Text($0) }
                }
            }
            if !gem.supports.isEmpty {
                Section("Recommended supports") {
                    ForEach(gem.supports.compactMap { data.gemsById[$0] }) { support in
                        NavigationLink { GemDetailView(data: data, gem: support) } label: { GemRow(gem: support) }
                    }
                }
            }
        }
        .navigationTitle(gem.name)
    }
}
