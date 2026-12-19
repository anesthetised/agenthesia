import AgenthesiaCore
import SwiftUI

/// Overview (⌘0) puts decisions first. Working sessions and results fit in compact rows below.
struct SessionBoard: View {
    let model: SessionWindowModel
    @State private var width: CGFloat = 0

    static let cardMinWidth: CGFloat = 280
    static let maxColumns = 3
    static let spacing: CGFloat = 12
    static let padding: CGFloat = 20

    /// The columns a grid `width` wide holds: as many cards of at least 280 pt as fit, one to three.
    static func columnCount(width: CGFloat) -> Int {
        max(1, min(maxColumns, Int((width + spacing) / (cardMinWidth + spacing))))
    }

    /// One unfiltered order for the visual sections and keyboard navigation. Between queued turns the
    /// sidebar keeps the session on the Working shelf, and the board follows it.
    @MainActor private struct Sections {
        let needsYou: [SessionSidebar.Row]
        let working: [SessionSidebar.Row]
        let finished: [SessionSidebar.Row]

        init(_ model: SessionWindowModel) {
            let sidebar = SessionSidebar(
                projects: model.projects,
                history: [],
                owners: model.sessions.owners,
                activity: model.lastActivity
            )
            needsYou = sidebar.needsYou
            working = sidebar.section(.working)?.rows ?? []
            finished = Array((sidebar.section(.active)?.rows ?? []).dropFirst(needsYou.count))
        }
    }

    static func rows(_ model: SessionWindowModel) -> [SessionSidebar.Row] {
        let sections = Sections(model)
        return sections.needsYou + sections.working + sections.finished
    }

    var body: some View {
        let sections = Sections(model)
        if model.sessions.owners.isEmpty {
            ContentUnavailableView {
                Label("No agents running", systemImage: "square.grid.2x2")
            } actions: {
                Button("New Session") { model.showingSetup = true }.disabled(!model.canStart)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !sections.needsYou.isEmpty {
                        let columns = Array(
                            repeating: GridItem(.flexible(), spacing: Self.spacing, alignment: .top),
                            count: Self.columnCount(width: width)
                        )
                        VStack(alignment: .leading, spacing: Self.spacing) {
                            heading("Needs You", count: sections.needsYou.count)
                            LazyVGrid(columns: columns, spacing: Self.spacing) {
                                ForEach(sections.needsYou) { card($0) }
                            }
                        }
                    }
                    compactSection("Working", rows: sections.working)
                    compactSection("Finished", rows: sections.finished)
                }
                .coordinateSpace(name: "board")
                .padding(Self.padding)
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 - 2 * Self.padding }
        }
    }

    private func heading(_ title: LocalizedStringKey, count: Int) -> some View {
        HStack {
            Text(title).font(.headline)
            Text(count, format: .number).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func compactSection(_ title: LocalizedStringKey, rows: [SessionSidebar.Row]) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                heading(title, count: rows.count).padding(.bottom, 8)
                ForEach(rows) { row in
                    Divider()
                    card(row)
                }
            }
        }
    }

    @ViewBuilder private func card(_ row: SessionSidebar.Row) -> some View {
        if case .live(let owner) = row.source {
            SessionCard(content: .init(owner: owner, row: row, model: model)) { model.sidebarSelection = row.id }
                .contextMenu { SessionRowMenu(model: model, row: row) }
        }
    }
}
