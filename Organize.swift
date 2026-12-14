import SwiftUI

struct CollectionSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let ids: [String]
    let suggested: String
    @State private var existing: [Node] = []
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("New collection") {
                    TextField("Name", text: $name)
                    Button("Create and add") { save { try await store.server.createCollection(name, books: ids) } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section("Add to existing") {
                    ForEach(existing) { c in
                        Button(c.title) { save { try await store.server.add(ids, toCollection: c.ratingKey ?? "") } }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("\(ids.count) book\(ids.count == 1 ? "" : "s")")
            .onAppear { if name.isEmpty { name = suggested } }
            .toolbar { Button("Cancel") { dismiss() } }
            .task { existing = (try? await store.server.browse(store.server.collectionsPath)) ?? [] }
        }
    }
    private func save(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work(); store.revision += 1; dismiss() }
            catch { self.error = "Couldn’t save. \(error.localizedDescription)" }
        }
    }
}

