import SwiftUI

// MARK: - Saved searches (4.5)
//
// A search you run often (like "Drew AND garbage AND Sewage") saved with a name, so it's one click away:
// in the sidebar under Saved Searches, and in the ⌘K command bar. Kept on this Mac in UserDefaults.

struct SavedSearch: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var query: String
}

@MainActor @Observable
final class SavedSearches {
    static let shared = SavedSearches()
    private static let key = "savedSearches"

    private(set) var all: [SavedSearch] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let list = try? JSONDecoder().decode([SavedSearch].self, from: data) {
            all = list
        }
    }

    /// The saved search for exactly this text, if there is one.
    func matching(_ query: String) -> SavedSearch? {
        let q = query.trimmingCharacters(in: .whitespaces)
        return all.first { $0.query == q }
    }

    func add(name: String, query: String) {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, matching(q) == nil else { return }
        let n = name.trimmingCharacters(in: .whitespaces)
        all.append(SavedSearch(name: n.isEmpty ? q : n, query: q))
        save()
    }

    func rename(_ s: SavedSearch, to name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, let i = all.firstIndex(where: { $0.id == s.id }) else { return }
        all[i].name = n
        save()
    }

    func remove(_ s: SavedSearch) {
        all.removeAll { $0.id == s.id }
        save()
    }

    func move(from: IndexSet, to: Int) {
        all.move(fromOffsets: from, toOffset: to)
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}

/// The "Save search" button shown next to "Clear search" while search results are on screen.
/// It asks for a name (it suggests the search itself), or shows "Saved" if this search is saved already.
struct SaveSearchButton: View {
    @Environment(AppModel.self) private var model
    private var store = SavedSearches.shared
    @State private var asking = false
    @State private var name = ""

    var body: some View {
        if let saved = store.matching(model.searchText) {
            Menu {
                Button("Remove “\(saved.name)” from Saved Searches", role: .destructive) { store.remove(saved) }
            } label: {
                Label("Saved", systemImage: "bookmark.fill")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.small)
            .help("This search is saved. It's in the sidebar under Saved Searches, and in ⌘K.")
        } else {
            Button {
                name = model.searchText.trimmingCharacters(in: .whitespaces)
                asking = true
            } label: {
                Label("Save search", systemImage: "bookmark")
            }
            .controlSize(.small)
            .help("Keep this search one click away, in the sidebar and in ⌘K")
            .popover(isPresented: $asking, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Save this search").font(.headline)
                    Text(model.searchText).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                    TextField("Name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                        .onSubmit(save)
                    HStack {
                        Spacer()
                        Button("Cancel") { asking = false }.keyboardShortcut(.cancelAction)
                        Button("Save", action: save).keyboardShortcut(.defaultAction)
                    }
                }
                .padding(14)
            }
        }
    }

    private func save() {
        store.add(name: name, query: model.searchText)
        asking = false
    }
}

/// One saved search in the search tips card: its name and the search itself. Click to run it.
struct SavedSearchTipRow: View {
    let search: SavedSearch
    let run: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: run) {
            HStack(spacing: 8) {
                Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor).font(.caption)
                Text(search.name).lineLimit(1)
                if search.name != search.query {
                    Text(search.query).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "return").font(.caption2).foregroundStyle(.secondary).opacity(hovering ? 1 : 0)
            }
            .padding(.vertical, 4).padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)                 // keeps the cursor in the search box
        .onHover { hovering = $0 }
        .help("Run this search: \(search.query)")
    }
}

/// The sidebar's Saved Searches rows: click to run, right-click to rename or remove, drag to reorder.
struct SavedSearchRows: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SidebarItem?
    private var store = SavedSearches.shared
    @State private var renaming: SavedSearch?
    @State private var newName = ""

    init(selection: Binding<SidebarItem?>) { _selection = selection }

    var body: some View {
        ForEach(store.all) { s in
            let on = model.searchResults != nil && model.searchText.trimmingCharacters(in: .whitespaces) == s.query
            Button {
                selection = .mail
                Task { await model.runSaved(s) }
            } label: {
                Label(s.name, systemImage: "magnifyingglass")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 2).padding(.horizontal, 6)
            .background(on ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            .help(s.query)
            .contextMenu {
                Button("Rename…") { newName = s.name; renaming = s }
                Button("Remove", role: .destructive) { store.remove(s) }
            }
        }
        .onMove { store.move(from: $0, to: $1) }
        .alert("Rename saved search", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let r = renaming { store.rename(r, to: newName) }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }
}

// MARK: - Show All Emails from This Sender (7.7)

extension AppModel {
    /// Right-click a sender → Show All Emails from …: makes a saved search for them (in the sidebar, under
    /// your saved searches) and opens it straight away. Right-click the saved search to rename or remove it.
    func showAllFrom(address: String, name: String) {
        let a = MIME.address(address).lowercased()
        guard !a.isEmpty else { return }
        let query = "from:\(a)"
        let store = SavedSearches.shared
        let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        store.add(name: "From \(clean.isEmpty || clean.contains("@") ? a : clean)", query: query)
        guard let s = store.matching(query) else { return }
        showMailRequest += 1
        Task { await runSaved(s) }
    }
}

/// "Show All Emails from Anna" for a right-click menu.
struct ShowAllFromItem: View {
    @Environment(AppModel.self) private var model
    let address: String
    let name: String

    var body: some View {
        if !address.isEmpty {
            let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            Button("Show All Emails from \(clean.isEmpty ? address : clean)") {
                model.showAllFrom(address: address, name: name)
            }
        }
    }
}
