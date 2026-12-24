import AppKit
import CryptoKit
import Foundation

// MARK: - In-app updates
//
// Settings → About → "Update now" downloads the new Stashbar.dmg from the latest GitHub release, checks it,
// swaps the app in place and restarts it. No browser, no manual drag to Applications, and because the app
// downloads the file itself (no quarantine flag), macOS does not ask for "Open Anyway" again.
//
// Safety checks before anything is replaced:
//  1. The file is fetched over HTTPS from this repository's latest release only.
//  2. Its SHA-256 must match the digest GitHub publishes for the asset (or the Stashbar.dmg.sha256 file CI
//     attaches to every release).
//  3. The app inside must have Stashbar's bundle id, the expected version, and a valid code signature.

/// What the app needs to know about a GitHub release.
struct ReleaseInfo: Equatable {
    var version: String
    var notes: [String]
    var dmgURL: URL
    var size: Int
    /// Lower-case hex SHA-256 from GitHub's asset digest, when GitHub provides one.
    var sha256: String?
    /// `Stashbar.dmg.sha256` attached by CI, used when there is no digest.
    var checksumURL: URL?
    var pageURL: URL

    static func parse(_ data: Data) -> ReleaseInfo? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]],
              let dmg = assets.first(where: { ($0["name"] as? String) == "Stashbar.dmg" }),
              let dmgURL = (dmg["browser_download_url"] as? String).flatMap(URL.init(string:)),
              isGitHub(dmgURL) else { return nil }
        let page = (json["html_url"] as? String).flatMap(URL.init(string:)) ?? Config.repo
        var hex: String?
        if let digest = dmg["digest"] as? String, digest.hasPrefix("sha256:") {
            hex = String(digest.dropFirst("sha256:".count)).lowercased()
        }
        let sumURL = assets.first(where: { ($0["name"] as? String) == "Stashbar.dmg.sha256" })
            .flatMap { ($0["browser_download_url"] as? String).flatMap(URL.init(string:)) }
            .flatMap { isGitHub($0) ? $0 : nil }
        return ReleaseInfo(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")),
                           notes: whatsNew(json["body"] as? String ?? ""),
                           dmgURL: dmgURL, size: dmg["size"] as? Int ?? 0,
                           sha256: hex, checksumURL: sumURL, pageURL: page)
    }

    /// Release files must be served from github.com over HTTPS (GitHub then redirects to its own CDN).
    static func isGitHub(_ url: URL) -> Bool { url.scheme == "https" && url.host?.lowercased() == "github.com" }

    /// Bullet lines under a "What's new" heading in the release notes (at most 6).
    static func whatsNew(_ body: String) -> [String] {
        var inSection = false, out: [String] = []
        for raw in body.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { inSection = line.lowercased().contains("what") && line.lowercased().contains("new"); continue }
            guard inSection, line.hasPrefix("- ") || line.hasPrefix("* ") else { continue }
            out.append(String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces))
            if out.count == 6 { break }
        }
        return out
    }
}

enum UpdateError: LocalizedError {
    case network, noChecksum, checksumMismatch, notAnUpdate, cantReplace, step(String)
    var errorDescription: String? {
        switch self {
        case .network: return "Couldn’t reach the update server. Check your connection."
        case .noChecksum: return "This update has no checksum, so it wasn’t installed."
        case .checksumMismatch: return "The download didn’t match its checksum, so it wasn’t installed."
        case .notAnUpdate: return "The download wasn’t a valid Stashbar update."
        case .cantReplace: return "Stashbar can’t replace itself in this folder. Move it to Applications and try again."
        case .step(let s): return s
        }
    }
}

@MainActor
final class Updater: ObservableObject {
    enum Phase: Equatable {
        case idle, checking, upToDate
        case available(ReleaseInfo)
        case downloading(Double)
        case installing
        case failed(String)
    }

    static let shared = Updater()
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var latest: ReleaseInfo?
    private var work: Task<Void, Never>?
    private var lastCheck: Date?

    private static let updatedFromKey = "updater.updatedFrom"

    /// Set right after a successful self-update so About can say "Updated to …" once.
    let justUpdatedFrom: String? = {
        let d = UserDefaults.standard
        defer { d.removeObject(forKey: Updater.updatedFromKey) }
        guard let from = d.string(forKey: Updater.updatedFromKey), from != Config.appVersion else { return nil }
        return from
    }()

    var updateAvailable: ReleaseInfo? { if case .available(let r) = phase { return r }; return nil }

    // MARK: Check

    /// `quiet`: background checks never show an error.
    func check(quiet: Bool = false) async {
        switch phase { case .checking, .downloading, .installing: return; default: break }
        if quiet, let lastCheck, Date().timeIntervalSince(lastCheck) < 3600 { return }
        if !quiet { phase = .checking }
        lastCheck = Date()
        var req = URLRequest(url: Config.latestReleaseAPI, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let rel = ReleaseInfo.parse(data) else {
            phase = quiet ? .idle : .failed(UpdateError.network.localizedDescription)
            return
        }
        latest = rel
        phase = Updates.isNewer(rel.version, than: Config.appVersion) ? .available(rel) : .upToDate
    }

    // MARK: Install

    func install() {
        guard let rel = updateAvailable ?? latest, work == nil else { return }
        phase = .downloading(0)
        work = Task { [weak self] in
            do {
                let dmg = try await Self.download(rel) { p in _ = Task { @MainActor in
                    if case .downloading = self?.phase { self?.phase = .downloading(p) }
                } }
                try Task.checkCancellation()
                self?.phase = .installing
                let staged = try await Task.detached(priority: .userInitiated) { try Self.stage(dmg: dmg, expecting: rel.version) }.value
                try Self.swapAndRelaunch(staged: staged)
            } catch is CancellationError {
                self?.phase = .available(rel)
            } catch {
                self?.phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            self?.work = nil
        }
    }

    func cancel() { work?.cancel() }

    /// Streams the DMG to a temp file, reporting progress, and checks its SHA-256.
    nonisolated private static func download(_ rel: ReleaseInfo, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stashbar-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("Stashbar.dmg")

        var expected = rel.sha256
        if expected == nil, let sumURL = rel.checksumURL,
           let (d, r) = try? await URLSession.shared.data(from: sumURL), (r as? HTTPURLResponse)?.statusCode == 200 {
            expected = String(decoding: d, as: UTF8.self).split(whereSeparator: { $0 == " " || $0 == "\n" }).first.map { String($0).lowercased() }
        }
        guard let expected, expected.count == 64 else { throw UpdateError.noChecksum }

        let (bytes, resp) = try await URLSession.shared.bytes(from: rel.dmgURL)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.network }
        let total = max(Int(resp.expectedContentLength), rel.size, 1)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let out = try FileHandle(forWritingTo: file)
        defer { try? out.close() }
        var hasher = SHA256()
        var buffer = Data(); buffer.reserveCapacity(1 << 16)
        var received = 0
        func flush() throws {
            guard !buffer.isEmpty else { return }
            try out.write(contentsOf: buffer); hasher.update(data: buffer)
            received += buffer.count; buffer.removeAll(keepingCapacity: true)
            progress(min(Double(received) / Double(total), 1))
        }
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 1 << 16 { try Task.checkCancellation(); try flush() }
        }
        try flush()
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == expected else { throw UpdateError.checksumMismatch }
        return file
    }

    /// Mounts the DMG, copies Stashbar.app out next to it and verifies it. Returns the staged app.
    nonisolated private static func stage(dmg: URL, expecting version: String) throws -> URL {
        let dir = dmg.deletingLastPathComponent()
        let mount = dir.appendingPathComponent("mnt", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        guard let appName = try FileManager.default.contentsOfDirectory(atPath: mount.path).first(where: { $0.hasSuffix(".app") }) else {
            throw UpdateError.notAnUpdate
        }
        let staged = dir.appendingPathComponent("staged", isDirectory: true).appendingPathComponent(appName)
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try run("/usr/bin/ditto", [mount.appendingPathComponent(appName).path, staged.path])

        guard let info = Bundle(url: staged)?.infoDictionary,
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info["CFBundleShortVersionString"] as? String == version else { throw UpdateError.notAnUpdate }
        do { try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path]) } catch { throw UpdateError.notAnUpdate }
        return staged
    }

    /// Hands the swap to a tiny helper script that waits for Stashbar to quit, replaces it and opens the new one.
    private static func swapAndRelaunch(staged: URL) throws {
        let current = Bundle.main.bundleURL
        // Run from the DMG or a translocated copy? Install into Applications instead.
        let path = current.path
        let target = (path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/"))
            ? URL(fileURLWithPath: "/Applications/Stashbar.app") : current
        guard FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else { throw UpdateError.cantReplace }

        let script = staged.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("swap.sh")
        try """
        #!/bin/bash
        PID="$1"; NEW="$2"; TARGET="$3"; WORK="$4"
        for _ in $(seq 1 150); do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done
        rm -rf "$TARGET.previous"
        if [ -e "$TARGET" ]; then mv "$TARGET" "$TARGET.previous" || { /usr/bin/open "$TARGET"; exit 1; }; fi
        if /usr/bin/ditto "$NEW" "$TARGET"; then
          rm -rf "$TARGET.previous"
        else
          rm -rf "$TARGET"; mv "$TARGET.previous" "$TARGET"
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null
        /usr/bin/open "$TARGET"
        rm -rf "$WORK"
        """.write(to: script, atomically: true, encoding: .utf8)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier), staged.path, target.path,
                       script.deletingLastPathComponent().path]
        try p.run()

        UserDefaults.standard.set(Config.appVersion, forKey: updatedFromKey)
        UserDefaults.standard.synchronize()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
    }

    @discardableResult
    nonisolated private static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else {
            throw UpdateError.step("Couldn’t install the update (\(URL(fileURLWithPath: tool).lastPathComponent)): \(text.prefix(160))")
        }
        return text
    }
}
