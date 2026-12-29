import SwiftUI

// Sign in to an Audiobooktalehold server, pick a library, and switch to it.
struct AudiobooktaleholdSignIn: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    var done: () -> Void = {}
    @AppStorage("absAddress") private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var serverID = ""
    @State private var libraries: [Library] = []
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Form {
            if libraries.isEmpty {
                Section {
                    TextField("https://books.example.com", text: $address)
                        .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Username", text: $username)
                        .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $password).textContentType(.password)
                } footer: {
                    Text("Away from home, use an https address. Plain http only works on your local network.")
                }
                Button("Sign in") { signIn() }.disabled(address.isEmpty || username.isEmpty || busy)
            } else {
                Section("Which library holds your audiobooks?") {
                    ForEach(libraries) { l in Button(l.title) { pick(l) } }
                }
            }
            if busy { ProgressView() }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Audiobooktalehold").navigationBarTitleDisplayMode(.inline)
    }
    private func signIn() {
        Task {
            busy = true; error = nil
            do {
                let found = try await store.audiobooktalehold.signIn(address: address, username: username, password: password)
                serverID = found.serverID; libraries = found.libraries
                password = ""
                if libraries.isEmpty { error = "No audiobook libraries on this server." }
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
    private func pick(_ library: Library) {
        guard let source = store.add(library, onAudiobooktalehold: serverID) else { return }
        // Signing in again to the library you're using just needs a reload.
        if source.id == store.sourceID && store.server.kind == source.kind { store.revision += 1 }
        else { switchLibrary(to: source, store: store, player: player, downloads: downloads) }
        done()
    }
}
