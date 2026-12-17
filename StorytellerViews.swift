import SwiftUI

// Sign in to a Storyteller server and switch to its audiobooks.
struct StorytellerSignIn: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    var done: () -> Void = {}
    @AppStorage("stAddress") private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField("https://storyteller.example.com", text: $address)
                    .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Username or email", text: $username)
                    .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.password)
            } footer: {
                Text("Away from home, use an https address. Plain http only works on your local network.")
            }
            Button("Sign in") { signIn() }.disabled(address.isEmpty || username.isEmpty || busy)
            if busy { ProgressView() }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Storyteller").navigationBarTitleDisplayMode(.inline)
    }
    private func signIn() {
        Task {
            busy = true; error = nil
            defer { busy = false }
            do {
                let found = try await store.storyteller.signIn(address: address, username: username, password: password)
                password = ""
                guard let library = found.libraries.first, let source = store.add(library, onStoryteller: found.serverID) else { return }
                if source.id == store.sourceID && store.server.kind == source.kind { store.revision += 1 }
                else { switchLibrary(to: source, store: store, player: player, downloads: downloads) }
                done()
            } catch { self.error = error.localizedDescription }
        }
    }
}
