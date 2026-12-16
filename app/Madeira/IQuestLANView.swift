// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct IQuestLANView: View {
    private static let syncer = LANGameSync()
    static let gamePath = "Games/EverQuest Legends"

    private var hasInterruptedInstall: Bool {
        FileManager.default.fileExists(atPath: LibraryEntry.hostDrive.appendingPathComponent(Self.gamePath)
            .appendingPathComponent(LANGameSync.incompleteMarker).path)
    }
    let canImport: () -> Bool
    let play: (LibraryEntry) -> Void
    @ObservedObject private var library = LibraryModel.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("iquest.lanAddress") private var address = ""
    @State private var code = ""
    @State private var status = ""
    @State private var failure = false
    @State private var transfer: Task<Void, Never>?
    @State private var progress: Double = 0

    private var installed: LibraryEntry? {
        library.entries.first {
            $0.relativePath.lowercased() == (Self.gamePath + "/eqgame.exe").lowercased()
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Update from computer") {
                    TextField("http://192.168.1.50:8765", text: $address)
                        .keyboardType(.URL).textContentType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Pairing code", text: $code)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .privacySensitive()
                    Button("Download update", action: start)
                        .disabled(transfer != nil || address.isEmpty || code.isEmpty)
                    if transfer != nil {
                        ProgressView(value: progress)
                        Button("Cancel", role: .cancel) { transfer?.cancel() }
                    }
                    if !status.isEmpty {
                        Text(status).foregroundStyle(failure ? Color.red : Color.secondary)
                    }
                }
                Section {
                    if let installed {
                        Button("Play EverQuest Legends") { play(installed) }
                            .disabled(transfer != nil || hasInterruptedInstall)
                    }
                    if hasInterruptedInstall {
                        Text("An installation was interrupted. Run Download update again before playing.")
                    }
                } footer: {
                    Text("Patch the game on your computer, close the launcher, then run iQuest Share on the same trusted network.")
                }
                Section("Credits") {
                    Text("Includes work from BCD by thebcd69 (https://github.com/thebcd69/bcd-games)")
                }
            }
            .navigationTitle("iQuest")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(transfer != nil)
                }
            }
        }
        .interactiveDismissDisabled(transfer != nil)
        .onAppear { IQuest.importing = true }
        .onDisappear { IQuest.importing = false }
    }

    private func start() {
        guard transfer == nil, canImport() else {
            status = "Close the running Windows session before updating."
            failure = true
            return
        }
        let host = address, pairing = code
        failure = false
        progress = 0
        status = "Checking the game files…"
        transfer = Task { @MainActor in
            defer { transfer = nil }
            do {
                let drive = LibraryEntry.hostDrive
                try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
                let report: @MainActor @Sendable (Int, Int) -> Void = { completed, total in
                    guard self.transfer != nil else { return }
                    self.progress = Double(completed) / Double(max(1, total))
                }
                let result = try await Self.syncer.sync(address: host, pairingCode: pairing,
                                                        wineDriveC: drive, gameDirectory: Self.gamePath) { completed, total in
                    Task { @MainActor in report(completed, total) }
                }
                var entry: LibraryEntry
                if let installed {
                    entry = installed
                } else {
                    entry = try LibraryModel.inspect(result.executable)
                    entry.title = "EverQuest Legends"
                }
                if !entry.arguments.split(whereSeparator: \.isWhitespace).contains("patchme") {
                    entry.arguments = entry.arguments.isEmpty ? "patchme" : entry.arguments + " patchme"
                }
                library.save(entry)
                code = ""
                status = "Ready. \(result.downloaded) files downloaded, \(result.unchanged) already up to date."
            } catch {
                failure = true
                status = Task.isCancelled ? "Update cancelled. Run it again to finish syncing." : error.localizedDescription
            }
        }
    }
}
