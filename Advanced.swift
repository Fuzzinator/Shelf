import SwiftUI

// Settings › Advanced: the things most people never need to open. Setup that rarely changes, tools for
// people who own the server, and the log for tracking down problems.
struct AdvancedSettings: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("offline") private var offline = false
    @AppStorage("autoRefresh") private var autoRefresh = true
    @AppStorage("detailedLogging") private var detailed = false
    @AppStorage("askCriticalReport") private var askReport = true
    @State private var size: Int64 = 0
    @State private var export: ExportFile?
    @State private var clearing = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $autoRefresh) { SettingLabel("Automatic library refresh", symbol: "arrow.triangle.2.circlepath", color: .blue) }
                Button { store.revision += 1 } label: { SettingLabel("Refresh library", symbol: "arrow.clockwise", color: .gray) }
                    .foregroundStyle(.primary).disabled(offline)
            } header: { Text("Library") } footer: {
                Text("When on, Talehold occasionally checks your server for new books while it’s open, and when you come back to it. Refresh library does it right now.")
            }
            if store.isOwner {
                Section {
                    if let folders = store.server.foldersPath {
                        NavigationLink { BrowseView(title: "Folders", path: folders) } label: {
                            SettingLabel("Folders", symbol: "folder.fill", color: .cyan)
                        }
                    }
                    if store.server.canScan { ScanLibraryRow() }
                    NavigationLink { LibraryHealthView() } label: { SettingLabel("Library health", symbol: "stethoscope", color: .pink) }
                    NavigationLink { SuggestedView() } label: { SettingLabel("Suggested collections", symbol: "rectangle.stack.badge.plus", color: .purple) }
                    NavigationLink { FixAllView() } label: { SettingLabel("Fix matches", symbol: "wand.and.stars", color: .mint) }
                } header: { Text("Server tools") } footer: { Text("Only you see these, because you own this server.") }
            }
            Section {
                NavigationLink { StorageSettings() } label: { SettingLabel("Storage", symbol: "internaldrive.fill", color: .gray) }
            } footer: { Text("What takes up room on this iPhone, and clearing the parts Talehold can rebuild.") }
            Section {
                Toggle(isOn: $askReport) { SettingLabel("Ask to report critical errors", symbol: "exclamationmark.triangle.fill", color: .red) }
                Toggle(isOn: $detailed) { SettingLabel("Detailed logging", symbol: "text.append", color: .indigo) }
                    .onChange(of: detailed) { Log.info(.app, "Detailed logging turned \(detailed ? "on" : "off")") }
                NavigationLink { DiagnosticLogView() } label: { SettingLabel("View log", symbol: "doc.text.magnifyingglass", color: .teal) }
                Button { export = Log.exportFile().map { ExportFile(url: $0) } } label: {
                    SettingLabel("Export logs", symbol: "square.and.arrow.up", color: .blue)
                }.foregroundStyle(.primary)
                Button(role: .destructive) { clearing = true } label: {
                    HStack { Text("Clear logs"); Spacer(); Text(size.formatted(.byteCount(style: .file))).foregroundStyle(.secondary) }
                }
            } header: { Text("Diagnostics") } footer: {
                Text("Talehold keeps a log of what it’s doing and what went wrong, on this iPhone only. Each day starts a fresh log, and yesterday’s is kept until the next day. It’s never sent anywhere unless you export it or report an issue. If Talehold hits an error it can’t recover from, it can ask whether to send a report. Passwords, sign-in tokens and server addresses are removed, and books are noted by number, not title. Detailed logging also records each request Talehold makes, and makes the log fill up faster. Turn it on only if you’re chasing a problem.")
            }
        }
        .navigationTitle("Advanced").navigationBarTitleDisplayMode(.inline)
        .task { size = await Task.detached { Log.size() }.value }
        .sheet(item: $export) { ShareSheet(url: $0.url) }
        .confirmationDialog("Clear logs?", isPresented: $clearing, titleVisibility: .visible) {
            Button("Clear logs", role: .destructive) { Log.clear(); Task { size = await Task.detached { Log.size() }.value } }
        } message: { Text("The saved log is deleted from this iPhone. It can’t be brought back.") }
    }
}

// The newest part of the log, to read on the phone.
struct DiagnosticLogView: View {
    @State private var lines: [String] = []
    @State private var problemsOnly = false
    private var shown: [String] {
        let kept = problemsOnly ? lines.filter { $0.contains(" [W] ") || $0.contains(" [E] ") || $0.contains("Session started") } : lines
        return Array(kept.suffix(400))
    }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if lines.isEmpty { Text("The log is empty.").foregroundStyle(.secondary) }
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(line.contains(" [E] ") ? Color.red : line.contains(" [W] ") ? Color.orange : Color.primary)
                            .textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: shown.count) { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: problemsOnly) { proxy.scrollTo("end", anchor: .bottom) }
        }
        .navigationTitle("Log").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Warnings and errors only", isOn: $problemsOnly)
                    Button { UIPasteboard.general.string = shown.joined(separator: "\n") } label: { Label("Copy these lines", systemImage: "doc.on.doc") }
                    Button { Task { await load() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .task { await load() }
    }
    private func load() async {
        let text = await Task.detached { Log.contents() }.value
        lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }
}

// MARK: - Reporting an issue

struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL
}

// The Settings row. The same report the critical-error prompt sends: see IssueReporter.
struct ReportIssueButton: View {
    var body: some View {
        Button { IssueReporter.send() } label: { SettingLabel("Report an issue", symbol: "exclamationmark.bubble.fill", color: .orange) }
            .foregroundStyle(.primary)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
