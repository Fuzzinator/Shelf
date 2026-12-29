import SwiftUI

// Settings › Libraries: every server and library you can reach, each switched on or off.
struct LibrariesSettings: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @State private var adding = false
    @State private var busy = false
    @State private var unreachable: [String] = []

    private var known: [Source] { store.sources + store.offSources }
    private var serverIDs: [String] {
        let ids: [String] = known.map(\.server)
        return Set(ids).sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }
    private func name(_ server: String) -> String { known.first { $0.server == server }?.serverName ?? "" }
    private func libraries(on server: String) -> [Source] {
        let list: [Source] = known.filter { $0.server == server }
        return list.sorted { $0.libraryTitle.localizedStandardCompare($1.libraryTitle) == .orderedAscending }
    }
    private func isOn(_ s: Source) -> Bool { store.sources.contains { $0.id == s.id } }
    // The only server or library still on can't be switched off.
    private func isLast(_ list: [Source]) -> Bool {
        let ids = Set(list.map(\.id))
        return !store.sources.isEmpty && store.sources.allSatisfy { ids.contains($0.id) }
    }

    var body: some View {
        Form {
            ForEach(serverIDs, id: \.self) { server in section(server) }
            Section {
                Button("Add a server") { adding = true }
                if busy { ProgressView() }
            } footer: { Text(footer) }
        }
        .navigationTitle("Libraries").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $adding) { AddSourceView() }
        .task { await discover() }
        .refreshable { await discover() }
    }
    private var footer: String {
        var text = "Only libraries that are on appear in Talehold. Turning one off keeps its downloads."
        if !unreachable.isEmpty { text += " Couldn’t reach: " + unreachable.joined(separator: ", ") + "." }
        return text
    }
    private func section(_ server: String) -> some View {
        let list = libraries(on: server)
        let anyOn = list.contains { isOn($0) }
        let whole = Binding<Bool>(get: { anyOn }, set: { on in
            // Turning a server on starts with just its first library.
            set(on ? Array(list.prefix(1)) : list, on)
        })
        return Section(name(server)) {
            Toggle("Use this server", isOn: whole).disabled(anyOn && isLast(list))
            ForEach(list) { s in row(s) }
        }
    }
    private func row(_ s: Source) -> some View {
        let binding = Binding<Bool>(get: { isOn(s) }, set: { set([s], $0) })
        return Toggle(s.libraryTitle, isOn: binding)
            .padding(.leading)
            .disabled(isOn(s) && isLast([s]))
    }
    private func set(_ list: [Source], _ on: Bool) {
        let wasMerged = store.isMerged
        // Going from one library to several moves saved data, so nothing can be playing or downloading.
        if on && !wasMerged { player.stop(); downloads.stopAll() }
        if !on, let book = player.book, list.contains(where: { book.id.hasPrefix(MergedServer.tag(for: $0.id) + "~") }) {
            player.stop()
        }
        store.setEnabled(list, on)
        if wasMerged != store.isMerged { player.loadSaved(); downloads.load() }
    }

    // Looks for libraries that aren't listed yet. Anything new starts off.
    private func discover() async {
        if busy || Prefs.offline { return }
        busy = true
        defer { busy = false }
        var failed: [String] = []
        var checked: Set<String> = []
        if store.plex.accountToken != nil, let servers = try? await store.plex.servers() {
            for server in servers {
                checked.insert(server.id)
                do {
                    let found = try await store.plex.reach(server)
                    let libraries = try await store.plex.libraries(at: found.0, token: found.1)
                    for l in libraries {
                        store.discovered(Source(server: server.id, serverName: server.name, library: l.id, libraryTitle: l.title,
                                                base: found.0, token: found.1, owned: server.owned == true, kind: .plex))
                    }
                } catch { failed.append(server.name) }
            }
        }
        // Other kinds of server are asked using a library that's already saved.
        for saved in known where !checked.contains(saved.server) {
            checked.insert(saved.server)
            do {
                for l in try await store.detached(saved).libraries() {
                    var s = saved
                    s.library = l.id; s.libraryTitle = l.title
                    if !isKnown(s) { store.discovered(s) }
                }
            } catch { failed.append(saved.serverName) }
        }
        unreachable = failed
    }
    private func isKnown(_ s: Source) -> Bool { known.contains { $0.id == s.id } }
}
