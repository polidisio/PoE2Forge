import SwiftUI

struct BuildsListView: View {
    let data: GameData
    @Environment(BuildStore.self) private var store
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let message = store.errorMessage {
                    Text(message).foregroundStyle(.red)
                }
                Section("My builds") {
                    if store.builds.isEmpty {
                        Text("Tap + to create one.").foregroundStyle(.secondary)
                    }
                    ForEach(store.builds) { build in
                        NavigationLink(value: build.id) { BuildRow(build: build) }
                    }
                    .onDelete { store.delete(at: $0) }
                }
                if !data.content.builds.isEmpty {
                    Section("Recommended") {
                        ForEach(data.content.builds) { entry in
                            NavigationLink {
                                RecommendedBuildView(data: data, entry: entry) { copy in
                                    store.save(copy)
                                    path = [copy.id]
                                }
                            } label: { BuildRow(build: entry.build) }
                        }
                    }
                }
                if !data.content.notes.isEmpty {
                    Section("Notes") {
                        ForEach(data.content.notes) { note in
                            NavigationLink { NoteView(note: note) } label: {
                                VStack(alignment: .leading) {
                                    Text(note.title)
                                    Text(note.date).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Builds")
            .navigationDestination(for: UUID.self) { id in
                if let build = store.builds.first(where: { $0.id == id }) {
                    BuildEditorView(data: data, initial: build)
                }
            }
            .toolbar {
                Button("New build", systemImage: "plus") {
                    let build = Build(name: "Build \(store.builds.count + 1)")
                    store.save(build)
                    path.append(build.id)
                }
            }
        }
    }
}

struct BuildRow: View {
    let build: Build

    var body: some View {
        VStack(alignment: .leading) {
            Text(build.name)
            Text("\(build.className) · level \(build.level)")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct RecommendedBuildView: View {
    let data: GameData
    let entry: RecommendedBuild
    let onCopy: (Build) -> Void

    var body: some View {
        List {
            Section("Patch \(entry.patch)") {
                Text(entry.summary)
                Button("Copy to my builds", systemImage: "doc.on.doc") {
                    var copy = entry.build
                    copy.id = UUID()
                    onCopy(copy)
                }
            }
            Section("Details") {
                Text(data.summary(of: entry.build)).font(.footnote).textSelection(.enabled)
            }
        }
        .navigationTitle(entry.build.name)
    }
}

struct NoteView: View {
    let note: Note

    var body: some View {
        ScrollView {
            // Inline Markdown only (bold, links...); line breaks are kept as written.
            Text((try? AttributedString(markdown: note.body, options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(note.body))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(note.title)
    }
}

struct BuildEditorView: View {
    let data: GameData
    @Environment(BuildStore.self) private var store
    let initial: Build
    @State private var pickingSkill = false

    /// Reads and writes the store directly: every change is saved at once, even from pushed screens.
    private var binding: Binding<Build> {
        Binding(get: { store.builds.first { $0.id == initial.id } ?? initial },
                set: { store.save($0) })
    }

    private var build: Build {
        get { binding.wrappedValue }
        nonmutating set { binding.wrappedValue = newValue }
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: binding.name)
                // A new class starts elsewhere on the tree, so its passives are cleared.
                Picker("Class", selection: Binding(get: { build.className }, set: {
                    guard $0 != build.className else { return }
                    var changed = build
                    changed.className = $0
                    changed.ascendancyId = nil
                    changed.nodes = []
                    build = changed
                })) {
                    ForEach(data.classes) { Text($0.name).tag($0.name) }
                }
                Picker("Ascendancy", selection: Binding(get: { build.ascendancyId }, set: {
                    var changed = build
                    changed.ascendancyId = $0
                    changed.nodes = data.passiveTree(for: changed).pruned(changed.nodes)
                    build = changed
                })) {
                    Text("None").tag(String?.none)
                    ForEach(data.characterClass(build.className)?.ascendancies ?? []) {
                        Text($0.name).tag(String?.some($0.id))
                    }
                }
                Stepper("Level \(build.level)", value: binding.level, in: 1...100)
            }

            Section("Skills") {
                ForEach(binding.skills) { $setup in
                    NavigationLink {
                        SkillSetupView(data: data, setup: $setup)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(data.gemsById[setup.gemId]?.name ?? "Missing gem")
                            Text(setup.supportIds.compactMap { data.gemsById[$0]?.name }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { build.skills.remove(atOffsets: $0) }
                Button("Add skill", systemImage: "plus") { pickingSkill = true }
            }

            Section("Gear") {
                ForEach(GearSlot.allCases) { slot in
                    NavigationLink {
                        GearSlotView(data: data, slot: slot, item: binding.gear[slot.rawValue])
                    } label: {
                        LabeledContent(slot.title, value: itemName(build.gear[slot.rawValue]))
                    }
                }
            }

            Section("Passive tree") {
                let points = data.passiveTree(for: build).points(build.nodes)
                NavigationLink {
                    PassiveTreeView(data: data, build: binding)
                } label: {
                    LabeledContent("Open tree", value: "\(points.passive) + \(points.ascendancy) asc.")
                }
            }

            Section("Notes") {
                TextField("Notes", text: binding.notes, axis: .vertical).lineLimit(3...12)
            }
        }
        .navigationTitle(build.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu("Share", systemImage: "square.and.arrow.up") {
                ShareLink("Share as text", item: data.summary(of: build))
                ShareLink("Export JSON", item: data.export(build))
            }
        }
        .sheet(isPresented: $pickingSkill) {
            NavigationStack {
                GemList(data: data, types: ["active", "spirit"]) { gem in
                    build.skills.append(SkillSetup(gemId: gem.id))
                    pickingSkill = false
                }
                .navigationTitle("Add skill")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private func itemName(_ item: GearItem?) -> String {
        if let unique = item?.uniqueId.flatMap({ data.uniquesById[$0] }) { return unique.name }
        if let base = item?.baseId.flatMap({ data.basesById[$0] }) { return base.name }
        return "Empty"
    }
}

struct SkillSetupView: View {
    let data: GameData
    @Binding var setup: SkillSetup
    @State private var picking = false

    var body: some View {
        let gem = data.gemsById[setup.gemId]
        List {
            if let gem {
                NavigationLink("Skill details") { GemDetailView(data: data, gem: gem) }
            }
            Section("Supports") {
                ForEach(setup.supportIds.compactMap { data.gemsById[$0] }) { support in
                    NavigationLink { GemDetailView(data: data, gem: support) } label: { GemRow(gem: support) }
                }
                .onDelete { setup.supportIds.remove(atOffsets: $0) }
                Button("Add support", systemImage: "plus") { picking = true }
            }
        }
        .navigationTitle(gem?.name ?? "Skill")
        .sheet(isPresented: $picking) {
            NavigationStack {
                GemList(data: data, types: ["support"], suggested: gem?.supports ?? []) { support in
                    if !setup.supportIds.contains(support.id) { setup.supportIds.append(support.id) }
                    picking = false
                }
                .navigationTitle("Add support")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

struct GearSlotView: View {
    let data: GameData
    let slot: GearSlot
    @Binding var item: GearItem?
    @State private var showingBases = false
    @State private var query = ""

    var body: some View {
        List {
            if let unique = item?.uniqueId.flatMap({ data.uniquesById[$0] }) {
                Section("Equipped") {
                    NavigationLink { UniqueDetailView(unique: unique) } label: { UniqueRow(unique: unique) }
                    Button("Remove", role: .destructive) { item = nil }
                }
            } else if let base = item?.baseId.flatMap({ data.basesById[$0] }) {
                Section("Equipped") {
                    BaseRow(base: base)
                    ForEach((item?.modIds ?? []).compactMap { data.modsById[$0] }) { Text($0.text).font(.footnote) }
                    NavigationLink("Choose modifiers") {
                        ModList(data: data, base: base, selected: Binding(
                            get: { item?.modIds ?? [] }, set: { item?.modIds = $0 }))
                    }
                    Button("Remove", role: .destructive) { item = nil }
                }
            }
            Section {
                Picker("Kind", selection: $showingBases) {
                    Text("Uniques").tag(false)
                    Text("Bases").tag(true)
                }
                .pickerStyle(.segmented)
                if showingBases {
                    ForEach(data.bases.filter {
                        slot.itemClasses.contains($0.itemClass)
                            && (query.isEmpty || "\($0.name) \($0.itemClass)".matches(query))
                    }) { base in
                        Button { item = GearItem(baseId: base.id) } label: { BaseRow(base: base) }.tint(.primary)
                    }
                } else {
                    ForEach(data.uniques.filter {
                        slot.uniqueSlots.contains($0.slot)
                            && (query.isEmpty || ([$0.name, $0.base] + $0.mods).joined(separator: " ").matches(query))
                    }) { unique in
                        Button { item = GearItem(uniqueId: unique.id) } label: { UniqueRow(unique: unique) }
                    }
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
        .navigationTitle(slot.title)
    }
}
