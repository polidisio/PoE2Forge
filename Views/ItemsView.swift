import SwiftUI

struct ItemsView: View {
    enum Kind: String, CaseIterable { case uniques = "Uniques", bases = "Bases", augments = "Augments" }

    let data: GameData
    @Environment(DataLibrary.self) private var library
    @State private var kind = Kind.uniques
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                Picker("Kind", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                HStack {
                    VStack(alignment: .leading) {
                        Text("Data: patch \(data.version.patch), updated \(data.version.updated)")
                        if let status = library.status { Text(status) }
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("Check for updates") { Task { await library.refresh() } }
                        .font(.caption).buttonStyle(.borderless)
                        .disabled(library.isChecking)
                }

                switch kind {
                case .uniques:
                    ForEach(data.uniques.filter { matches([$0.name, $0.base, $0.slot] + $0.implicits + $0.mods) }) { unique in
                        NavigationLink { UniqueDetailView(unique: unique) } label: { UniqueRow(unique: unique) }
                    }
                case .bases:
                    ForEach(data.bases.filter { matches([$0.name, $0.itemClass] + $0.implicits) }) { base in
                        NavigationLink { BaseDetailView(data: data, base: base) } label: { BaseRow(base: base) }
                    }
                case .augments:
                    ForEach(data.augments.filter { matches([$0.name, $0.kind] + $0.effects) }) { augment in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(augment.name)
                            Text("\(augment.kind) · level \(augment.level)").font(.caption).foregroundStyle(.secondary)
                            ForEach(augment.effects, id: \.self) { Text($0).font(.footnote) }
                        }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Name, type or modifier")
            .navigationTitle("Items")
        }
    }

    private func matches(_ fields: [String]) -> Bool {
        query.isEmpty || fields.joined(separator: " ").matches(query)
    }
}

struct UniqueRow: View {
    let unique: Unique

    var body: some View {
        VStack(alignment: .leading) {
            Text(unique.name).foregroundStyle(Color.unique)
            Text("\(unique.base) · \(unique.slot)").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct BaseRow: View {
    let base: ItemBase

    var body: some View {
        VStack(alignment: .leading) {
            Text(base.name)
            Text("\(base.itemClass) · level \(base.level)").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct UniqueDetailView: View {
    let unique: Unique

    var body: some View {
        List {
            Section(unique.base) {
                ForEach(Array(unique.implicits.enumerated()), id: \.offset) { Text($0.element).foregroundStyle(.secondary) }
            }
            Section("Modifiers") {
                ForEach(Array(unique.mods.enumerated()), id: \.offset) { Text($0.element) }
            }
        }
        .navigationTitle(unique.name)
    }
}

struct BaseDetailView: View {
    let data: GameData
    let base: ItemBase

    var body: some View {
        List {
            Section(base.itemClass) {
                Text("Level \(base.level) · Str \(base.str) · Dex \(base.dex) · Int \(base.int)")
                ForEach(base.stats, id: \.self) { Text($0) }
                ForEach(base.implicits, id: \.self) { Text($0).foregroundStyle(.secondary) }
            }
            NavigationLink("Possible modifiers") { ModList(data: data, base: base, selected: nil) }
        }
        .navigationTitle(base.name)
    }
}

/// Modifiers that can roll on a base. With `selected` it toggles them for a build item.
struct ModList: View {
    let data: GameData
    let base: ItemBase
    let selected: Binding<[String]>?

    @State private var query = ""

    var body: some View {
        let mods = data.mods.filter {
            $0.canSpawn(on: base) && (query.isEmpty || "\($0.text) \($0.name) \($0.group)".matches(query))
        }
        List {
            ForEach(["prefix", "suffix"], id: \.self) { kind in
                Section(kind.capitalized) {
                    ForEach(mods.filter { $0.kind == kind }) { row($0) }
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
        .navigationTitle("Modifiers")
    }

    @ViewBuilder
    private func row(_ mod: ItemMod) -> some View {
        let label = HStack {
            VStack(alignment: .leading) {
                Text(mod.text)
                Text("\(mod.name) · item level \(mod.level)").font(.caption).foregroundStyle(.secondary)
            }
            if selected?.wrappedValue.contains(mod.id) == true {
                Spacer()
                Image(systemName: "checkmark").foregroundStyle(Color.forge)
            }
        }
        if let selected {
            Button {
                if let index = selected.wrappedValue.firstIndex(of: mod.id) {
                    selected.wrappedValue.remove(at: index)
                } else {
                    selected.wrappedValue.append(mod.id)
                }
            } label: { label }
            .tint(.primary)
        } else {
            label
        }
    }
}
