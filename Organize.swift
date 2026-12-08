import SwiftUI

struct CollectionSheet: View {
    @Environment(Plex.self) private var plex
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
                    Button("Create and add") { save { try await plex.createCollection(name, books: ids) } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section("Add to existing") {
                    ForEach(existing) { c in
                        Button(c.title) { save { try await plex.add(ids, toCollection: c.ratingKey ?? "") } }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("\(ids.count) book\(ids.count == 1 ? "" : "s")")
            .onAppear { if name.isEmpty { name = suggested } }
            .toolbar { Button("Cancel") { dismiss() } }
            .task { existing = (try? await plex.browse("/library/sections/\(plex.library ?? "")/collections")) ?? [] }
        }
    }
    private func save(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work(); plex.revision += 1; dismiss() }
            catch { self.error = "Couldn’t save. \(error.localizedDescription)" }
        }
    }
}

