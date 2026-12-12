import AgenthesiaCore
import SwiftUI

/// The sidebar: the open sessions in a list with the search field, the Working and Settled shelves pinned below
/// (ADR-0039).
struct SessionSidebarColumn: View {
    let model: SessionWindowModel
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var previous = LiveRows()

    /// What the list shows in place of rows: the search's No Results, or `No open sessions` when no open session is
    /// in the list or on the Working shelf.
    enum Placeholder { case noResults, noOpenSessions }

    static func placeholder(_ sidebar: SessionSidebar) -> Placeholder? {
        if sidebar.isFiltered && sidebar.rows.isEmpty { return .noResults }
        return sidebar.section(.active) == nil && sidebar.section(.working) == nil ? .noOpenSessions : nil
    }

    /// The spring of a row's move between the list and the Working shelf; none under Reduce Motion or while a search
    /// filters.
    static func moveAnimation(reduceMotion: Bool, filtered: Bool) -> Animation? {
        filtered ? nil : SidebarShelves.animation(reduceMotion: reduceMotion)
    }

    /// Each List animates its own insertions and removals. On a transfer the outgoing row can already be clipped
    /// while the incoming one is still transparent. Show the destination at once, including the first Working
    /// header, and leave the spring on the source. Compare IDs because two sessions can trade places.
    struct LiveRows: Equatable {
        var active: [AnyHashable] = []
        var working: [AnyHashable] = []

        func arrivals(from previous: Self) -> (active: Bool, working: Bool) {
            guard working != previous.working else { return (false, false) }
            let toList = !previous.working.isEmpty && !Set(previous.working).isDisjoint(with: active)
            let toShelf =
                !working.isEmpty && (previous.working.isEmpty || !Set(working).isDisjoint(with: previous.active))
            return (toList, toShelf)
        }
    }

    static func liveRows(_ sidebar: SessionSidebar) -> LiveRows {
        LiveRows(
            active: sidebar.section(.active)?.rows.map(\.id) ?? [],
            working: sidebar.section(.working)?.rows.map(\.id) ?? []
        )
    }

    var body: some View {
        let sidebar = model.sidebar
        let rows = Self.liveRows(sidebar)
        let arrivals = rows.arrivals(from: previous)
        List(selection: Bindable(model).sidebarSelection) {
            SessionSidebarList(model: model, section: sidebar.section(.active))
        }
        .overlay {
            switch Self.placeholder(sidebar) {
            case .noResults: ContentUnavailableView.search(text: model.sidebarQuery)
            case .noOpenSessions: Text("No open sessions").foregroundStyle(.secondary)
            case nil: EmptyView()
            }
        }
        .transaction { if arrivals.active { $0.animation = nil } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SidebarShelves(model: model, sidebar: sidebar)
                .transaction { if arrivals.working { $0.animation = nil } }
        }
        // A search filters at once, also when it is cleared: this inner modifier wins over the spring.
        .animation(nil, value: model.sidebarQuery)
        .animation(
            Self.moveAnimation(reduceMotion: reduceMotion, filtered: sidebar.isFiltered),
            value: rows
        )
        .onChange(of: rows, initial: true) { previous = rows }
        .searchable(text: Bindable(model).sidebarQuery, placement: .sidebar, prompt: "Search")
        .searchFocused($searchFocused)
        .onChange(of: model.searchFocusRequests) { searchFocused = true }
    }
}
