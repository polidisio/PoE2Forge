import SwiftUI

struct PassiveTreeView: View {
    let data: GameData
    @Binding var build: Build

    @State private var showingAscendancy = false
    @State private var center = CGPoint.zero   // world point in the middle of the screen
    @State private var zoom: CGFloat = 0.06    // screen points per world unit
    @State private var dragOrigin: CGPoint?
    @State private var zoomOrigin: CGFloat?
    @State private var selectedId: String?
    @State private var query = ""

    private var tree: PassiveTree { data.passiveTree(for: build) }

    private var visible: [TreeNode] {
        let wanted = showingAscendancy ? tree.ascendancyId : nil
        return data.nodes.values.filter { $0.ascendancy == wanted && tree.isVisible($0) }
    }

    var body: some View {
        let tree = tree
        let nodes = visible
        let owned = build.nodes.union(tree.roots)
        let found = query.count < 3 ? [] : nodes.filter {
            let info = data.describe($0, for: build)
            return ([info.name] + info.stats).joined(separator: " ").matches(query)
        }
        let foundIds = Set(found.map(\.id))

        GeometryReader { geometry in
            let size = geometry.size
            Canvas { context, _ in
                var idle = Path()
                var active = Path()
                for node in nodes {
                    for link in node.links where node.id < link {
                        guard let other = data.nodes[link], other.ascendancy == node.ascendancy,
                              tree.isVisible(other),
                              // Class and ascendancy starts are hubs; only draw paths leaving them.
                              !(node.kind == "classStart" && other.kind == "classStart") else { continue }
                        let on = owned.contains(node.id) && owned.contains(link)
                        if on {
                            active.move(to: screen(node, size)); active.addLine(to: screen(other, size))
                        } else {
                            idle.move(to: screen(node, size)); idle.addLine(to: screen(other, size))
                        }
                    }
                }
                context.stroke(idle, with: .color(.gray.opacity(0.35)), lineWidth: 1)
                context.stroke(active, with: .color(.forge), lineWidth: 3)

                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -20, dy: -20)
                for node in nodes {
                    let point = screen(node, size)
                    guard bounds.contains(point) else { continue }
                    let radius = max(2, radius(of: node) * zoom)
                    let circle = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius,
                                                        width: radius * 2, height: radius * 2))
                    context.fill(circle, with: .color(owned.contains(node.id) ? .forge : color(of: node)))
                    if foundIds.contains(node.id) || selectedId == node.id {
                        let ring = Path(ellipseIn: CGRect(x: point.x - radius - 4, y: point.y - radius - 4,
                                                          width: radius * 2 + 8, height: radius * 2 + 8))
                        context.stroke(ring, with: .color(selectedId == node.id ? .white : .green), lineWidth: 2)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture()
                    .onChanged { value in
                        let origin = dragOrigin ?? center
                        dragOrigin = origin
                        center = CGPoint(x: origin.x - value.translation.width / zoom,
                                         y: origin.y - value.translation.height / zoom)
                    }
                    .onEnded { _ in dragOrigin = nil }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        let origin = zoomOrigin ?? zoom
                        zoomOrigin = origin
                        zoom = min(0.6, max(0.01, origin * value.magnification))
                    }
                    .onEnded { _ in zoomOrigin = nil }
            )
            .onTapGesture { location in
                let nearest = nodes
                    .map { ($0, hypot(screen($0, size).x - location.x, screen($0, size).y - location.y)) }
                    .min { $0.1 < $1.1 }
                selectedId = (nearest?.1 ?? .infinity) < 24 ? nearest?.0.id : nil
            }
        }
        .background(Color.black)
        .clipped()
        .safeAreaInset(edge: .top) { header(found: found) }
        .safeAreaInset(edge: .bottom) {
            if let node = selectedId.flatMap({ data.nodes[$0] }) { card(node) }
        }
        .navigationTitle("Passive tree")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onAppear(perform: recenter)
        .onChange(of: showingAscendancy) { recenter() }
    }

    private func screen(_ node: TreeNode, _ size: CGSize) -> CGPoint {
        CGPoint(x: (node.x - center.x) * zoom + size.width / 2,
                y: (node.y - center.y) * zoom + size.height / 2)
    }

    private func header(found: [TreeNode]) -> some View {
        let points = tree.points(build.nodes)
        return VStack(spacing: 6) {
            HStack {
                TextField("Search stats (3+ letters)", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { jump(to: found) }
                if query.count >= 3 {
                    Button("\(found.count) ›") { jump(to: found) }.monospacedDigit()
                }
            }
            HStack {
                Text("Passives \(points.passive) · Ascendancy \(points.ascendancy)/8")
                    .font(.footnote).monospacedDigit()
                Spacer()
                Button("Recenter", systemImage: "scope", action: recenter).labelStyle(.iconOnly)
            }
            if build.ascendancyId != nil {
                Picker("Tree", selection: $showingAscendancy) {
                    Text("Main").tag(false)
                    Text("Ascendancy").tag(true)
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(8)
        .background(.bar)
    }

    private func card(_ node: TreeNode) -> some View {
        let info = data.describe(node, for: build)
        let isAllocated = build.nodes.contains(node.id)
        return VStack(alignment: .leading, spacing: 6) {
            Text(info.name).font(.headline)
            Text(node.kind.capitalized).font(.caption).foregroundStyle(.secondary)
            ForEach(info.stats, id: \.self) { Text($0).font(.footnote) }
            if isAllocated {
                Button("Remove", role: .destructive) {
                    build.nodes = tree.pruned(build.nodes.subtracting([node.id]))
                }
                .buttonStyle(.bordered)
            } else if !tree.roots.contains(node.id) {
                let possible = tree.canAllocate(node.id, allocated: build.nodes)
                Button(possible ? "Allocate" : "Not connected") { build.nodes.insert(node.id) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!possible)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.bar)
    }

    private func recenter() {
        let rootNodes = tree.roots.compactMap { data.nodes[$0] }
        if showingAscendancy, let start = rootNodes.first(where: { $0.ascendancy != nil }) {
            let cluster = visible
            center = CGPoint(x: cluster.map(\.x).reduce(0, +) / Double(max(cluster.count, 1)),
                             y: cluster.map(\.y).reduce(0, +) / Double(max(cluster.count, 1)))
            zoom = 0.15
            selectedId = start.id
        } else if let start = data.nodes[tree.classStart] {
            center = CGPoint(x: start.x, y: start.y)
            zoom = 0.1
            selectedId = nil
        }
    }

    /// Cycles through the search results.
    private func jump(to found: [TreeNode]) {
        let ordered = found.sorted { $0.id < $1.id }
        guard !ordered.isEmpty else { return }
        let current = ordered.firstIndex { $0.id == selectedId } ?? -1
        let next = ordered[(current + 1) % ordered.count]
        selectedId = next.id
        center = CGPoint(x: next.x, y: next.y)
        zoom = max(zoom, 0.1)
    }

    private func radius(of node: TreeNode) -> CGFloat {
        switch node.kind {
        case "keystone", "classStart", "ascendancyStart": 120
        case "notable": 85
        default: 50
        }
    }

    private func color(of node: TreeNode) -> Color {
        switch node.kind {
        case "keystone": .unique
        case "notable": .yellow
        case "jewel": .cyan
        case "classStart", "ascendancyStart": .white
        default: .gray
        }
    }
}
