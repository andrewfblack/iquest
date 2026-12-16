// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation

/// Import into an app-owned BCD Wine drive with the game stopped.
actor LANGameSync {
    static let incompleteMarker = ".iquest-incomplete"
    struct Result: Sendable {
        let downloaded: Int
        let unchanged: Int
        let executable: URL
    }

    enum Failure: LocalizedError {
        case invalidPairing, busy, invalidManifest, wrongManifest, badResponse(Int)
        case unsafePath(String), corruptFile(String)

        var errorDescription: String? {
            switch self {
            case .invalidPairing: return "Enter the private LAN address and pairing code shown by iQuest Share."
            case .busy: return "An update is already running."
            case .invalidManifest: return "The PC supplied an invalid game file list."
            case .wrongManifest: return "The file list does not match the pairing code. Check the code on the host."
            case .badResponse(401): return "Pairing expired or was entered incorrectly. Check the code on the host."
            case .badResponse(409): return "The game files changed on the host. Finish patching and restart iQuest Share."
            case .badResponse(let code): return "The transfer failed (HTTP \(code))."
            case .unsafePath(let path): return "Cannot safely write \(path) in the game folder."
            case .corruptFile(let path): return "The downloaded file did not match the host’s file list: \(path)."
            }
        }
    }

    private struct Manifest: Decodable {
        let version: Int
        let files: [Entry]
    }

    private struct Entry: Decodable {
        let id: String
        let path: String
        let size: Int64
        let sha256: String
    }

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private let fm = FileManager.default
    private var active = false
    private static let manifestLimit = 8 * 1024 * 1024

    /// wineDriveC must be BCD's app-owned drive_c URL, never a URL entered by the user.
    /// gameDirectory is the relative path for the BCD library entry, e.g. "Games/EverQuest Legends".
    func sync(address: String, pairingCode: String, wineDriveC: URL, gameDirectory: String,
              progress: @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> Result {
        guard !active else { throw Failure.busy }
        active = true
        defer { active = false }

        let (origin, token, fingerprint) = try Self.parsePairing(address, pairingCode)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        func request(_ path: String) -> URLRequest {
            var req = URLRequest(url: origin.appendingPathComponent(path))
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }

        let (bytes, response) = try await session.bytes(for: request("v1/manifest"))
        try Self.check(response)
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.manifestLimit else { throw Failure.invalidManifest }
            data.append(byte)
        }
        guard Self.hex(SHA256.hash(data: data)) == fingerprint else { throw Failure.wrongManifest }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            throw Failure.invalidManifest
        }
        try Self.validate(manifest)

        guard let executable = manifest.files.first(where: { $0.path.lowercased() == "eqgame.exe" })?.path else {
            throw Failure.invalidManifest
        }
        guard try itemType(wineDriveC) == .typeDirectory else { throw Failure.unsafePath("drive_c") }
        let gameRoot = try directory(under: wineDriveC, parts: Self.parts(gameDirectory), create: true)
        let staging = wineDriveC.appendingPathComponent(".iquest-sync-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        var staged: [(entry: Entry, url: URL)] = []
        var unchanged = 0
        let files = manifest.files.filter { !Self.isLocalFile($0.path) }

        for (index, entry) in files.enumerated() {
            try Task.checkCancellation()
            let (target, exists) = try destination(entry.path, gameRoot: gameRoot, createParents: false)
            if exists, try matches(target, entry) {
                unchanged += 1
            } else {
                let (temporary, fileResponse) = try await session.download(for: request("v1/files/\(entry.id)"))
                // Claim the URLSession temporary file before the next suspension.
                let candidate = staging.appendingPathComponent(entry.id)
                try fm.moveItem(at: temporary, to: candidate)
                try Self.check(fileResponse)
                guard try matches(candidate, entry) else { throw Failure.corruptFile(entry.path) }
                staged.append((entry, candidate))
            }
            progress(index + 1, files.count)
        }

        // Verify every download before modifying the installed files. Do not cancel mid-commit.
        try Task.checkCancellation()
        let marker = gameRoot.appendingPathComponent(Self.incompleteMarker)
        if !staged.isEmpty { try Data().write(to: marker, options: .atomic) }
        for item in staged {
            let (target, exists) = try destination(item.entry.path, gameRoot: gameRoot, createParents: true)
            if exists {
                _ = try fm.replaceItemAt(target, withItemAt: item.url, options: .usingNewMetadataOnly)
            } else {
                try fm.moveItem(at: item.url, to: target)
            }
        }
        if fm.fileExists(atPath: marker.path) { try fm.removeItem(at: marker) }
        return Result(downloaded: staged.count, unchanged: unchanged,
                      executable: gameRoot.appendingPathComponent(executable))
    }

    private static func parsePairing(_ address: String, _ code: String) throws -> (URL, String, String) {
        let codeParts = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "http", let host = parts.host, isLAN(host),
              let port = parts.port, (1...65535).contains(port),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let origin = parts.url, codeParts.count == 2,
              codeParts[0].utf8.count == 32,
              codeParts[0].utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
              isHash(String(codeParts[1])) else { throw Failure.invalidPairing }
        return (origin, String(codeParts[0]), String(codeParts[1]))
    }

    private static func isLAN(_ host: String) -> Bool {
        let fields = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = fields.compactMap { UInt8($0) }
        guard fields.count == 4, octets.count == 4,
              octets.map({ String($0) }).joined(separator: ".") == host else { return false }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
    }

    private static func check(_ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.badResponse(status) }
    }

    private static func parts(_ path: String) throws -> [String] {
        let components = path.components(separatedBy: "/")
        guard components.allSatisfy({ component in
            !component.isEmpty && !component.hasPrefix(".") && !component.hasSuffix(".")
                && !component.hasSuffix(" ") && component.unicodeScalars.allSatisfy {
                    $0.value >= 32 && $0.value != 127 && !"\\:*?\"<>|".unicodeScalars.contains($0)
                }
        }) else { throw Failure.unsafePath(path) }
        return components
    }

    private static func validate(_ manifest: Manifest) throws {
        var ids = Set<String>()
        var names: [String: (path: String, isFile: Bool)] = [:]
        guard manifest.version == 1,
              manifest.files.contains(where: { $0.path.lowercased() == "eqgame.exe" })
        else { throw Failure.invalidManifest }
        for file in manifest.files {
            guard !file.id.isEmpty && file.id.utf8.allSatisfy({ (48...57).contains($0) }),
                  ids.insert(file.id).inserted, file.size >= 0, isHash(file.sha256)
            else { throw Failure.invalidManifest }
            let components = try parts(file.path)
            for end in 1...components.count {
                let path = components.prefix(end).joined(separator: "/")
                let key = path.precomposedStringWithCanonicalMapping.folding(
                    options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                let isFile = end == components.count
                if let existing = names[key], isFile || existing.isFile || existing.path != path {
                    throw Failure.invalidManifest
                }
                names[key] = (path, isFile)
            }
        }
    }

    private static func isLocalFile(_ path: String) -> Bool {
        let name = path.split(separator: "/").last?.lowercased() ?? ""
        return name == "eqclient.ini" || name == "eqlsplayerdata.ini"
            || (name.hasPrefix("ui_") && name.hasSuffix(".ini"))
    }

    private func itemType(_ url: URL) throws -> FileAttributeType? {
        do {
            return try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return nil
        }
    }

    private func directory(under root: URL, parts: [String], create: Bool) throws -> URL {
        var result = root
        for part in parts {
            result.appendPathComponent(part, isDirectory: true)
            if let type = try itemType(result) {
                guard type == .typeDirectory else { throw Failure.unsafePath(result.lastPathComponent) }
            } else if create {
                try fm.createDirectory(at: result, withIntermediateDirectories: false)
            }
        }
        return result
    }

    private func destination(_ path: String, gameRoot: URL, createParents: Bool) throws -> (URL, Bool) {
        let components = try Self.parts(path)
        let folder = try directory(under: gameRoot, parts: Array(components.dropLast()), create: createParents)
        let target = folder.appendingPathComponent(components[components.count - 1], isDirectory: false)
        if let type = try itemType(target) {
            guard type == .typeRegular else { throw Failure.unsafePath(path) }
            return (target, true)
        }
        return (target, false)
    }

    private func matches(_ url: URL, _ entry: Entry) throws -> Bool {
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard (attrs[.size] as? NSNumber)?.int64Value == entry.size else { return false }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            digest.update(data: block)
        }
        return Self.hex(digest.finalize()) == entry.sha256
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// iQuest: Play's precondition (ContentView.startLibraryEntry), kept as one short guard so the
/// launch flow's shape checks stay satisfied (Epic's preLaunch must sit close to the function
/// start). Refuses a start while the LAN update sheet is open, and after an interrupted install.
enum IQuest {
    static var importing = false

    @MainActor static func canStart(_ entry: LibraryEntry) -> Bool {
        guard !importing else { return false }
        let game = IQuestLANView.gamePath.lowercased() + "/eqgame.exe"
        guard entry.relativePath.lowercased() == game else { return true }
        let marker = LibraryEntry.hostDrive.appendingPathComponent(IQuestLANView.gamePath)
            .appendingPathComponent(LANGameSync.incompleteMarker)
        guard !FileManager.default.fileExists(atPath: marker.path) else {
            LibraryModel.shared.error = "An iQuest installation was interrupted. Run Download update again before playing."
            return false
        }
        return true
    }
}
