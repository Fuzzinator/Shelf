import SwiftUI

// Settings › Advanced › Server tools › Scan library. Asks the server to look for new and changed files, then
// reloads the library here once it's done. "Refresh library" only reloads what the server already knows about.
struct ScanLibraryRow: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("offline") private var offline = false
    @State private var scanning = false
    @State private var message: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        Group {
            Button { start() } label: {
                HStack {
                    SettingLabel("Scan library", symbol: "externaldrive.fill.badge.checkmark", color: .orange)
                    if scanning { Spacer(); ProgressView() }
                }
            }
            .foregroundStyle(.primary).disabled(scanning || offline)
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
        .onDisappear { task?.cancel() }
    }

    private func start() {
        scanning = true
        message = "Asking your server to scan…"
        task = Task {
            defer { scanning = false }
            let before = try? await store.server.books().count
            do { try await store.server.scanLibrary() }
            catch {
                Log.warn(.library, "Couldn’t start a library scan: \(Log.describe(error))")
                message = "Couldn’t start a scan. \(error.localizedDescription)"
                return
            }
            Log.info(.library, "Asked the server to scan the library")
            message = "Scanning…"
            let finished = await wait()
            store.revision += 1
            let after = try? await store.server.books().count
            message = summary(finished: finished, before: before, after: after)
        }
    }

    // Waits for the scan, and says whether it saw it finish. A server that reports scanning is followed until it
    // stops; one that doesn't gets a short wait, since there's nothing to follow.
    private func wait() async -> Bool {
        let started = Date()
        var sawScanning = false
        while !Task.isCancelled, Date().timeIntervalSince(started) < 300 {
            try? await Task.sleep(for: .seconds(3))
            guard let now = await store.server.isScanning() else {
                try? await Task.sleep(for: .seconds(12))
                return false
            }
            if now { sawScanning = true }
            else if sawScanning || Date().timeIntervalSince(started) > 9 { return true }
        }
        return false
    }

    private func summary(finished: Bool, before: Int?, after: Int?) -> String {
        var line = finished ? "Scan finished." : "Scan started. Large libraries can take a while, and new books show up as the server finds them."
        if let before, let after {
            let change = after - before
            if change > 0 { line += " \(change) new \(change == 1 ? "book" : "books") so far." }
            else if change < 0 { line += " \(-change) \(change == -1 ? "book is" : "books are") no longer on the server." }
            else if finished { line += " Nothing new." }
        }
        return line
    }
}
