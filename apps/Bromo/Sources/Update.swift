import AppKit
import CryptoKit
import Foundation
import Security

/// Finding a newer Bromo, proving it is Bromo, and putting it where this copy is.
///
/// Nothing in the feed is trusted to say what the download is. The feed names a file and its
/// digest; what makes the file installable is that the app inside it is signed with this
/// developer's Developer ID certificate, was notarised by Apple, and carries a higher version than
/// the copy that is running. A feed somebody else controls can therefore offer nothing but a
/// genuine, newer Bromo.
enum Update {
    /// One release, as the feed describes it.
    struct Release: Equatable {
        let version: String
        let url: URL
        /// The SHA-256 of the disk image, in lowercase hexadecimal.
        let sha256: String
        /// What changed, in a sentence or two, or empty.
        let notes: String
        /// The oldest macOS it runs on, or empty where the feed does not say.
        let minimumSystem: String
    }

    /// Why an update stopped. Each one is a sentence somebody can act on.
    struct Trouble: Error, Equatable {
        let text: String
        init(_ text: String) { self.text = text }
    }

    /// Where the feed is, which the bundle says so a build for another channel needs no new code.
    static var feed: URL? {
        let said = Bundle.main.object(forInfoDictionaryKey: "BromoUpdateFeed") as? String
        return said.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
    }

    /// The version of the copy that is running.
    static var running: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// What the designated requirement of a genuine release is: this app, this team, Developer ID.
    static let requirement =
        "anchor apple generic and identifier \"com.budhilaw.bromo\" "
        + "and certificate leaf[subject.OU] = \"\(Module.team)\" "
        + "and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
        + "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    /// Read a feed. Anything but HTTPS for the download is refused here, before a byte is fetched.
    static func parse(_ data: Data) -> Release? {
        guard let said = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let version = said["version"] as? String, !version.isEmpty,
            let address = said["url"] as? String, let url = URL(string: address),
            url.scheme == "https",
            let digest = said["sha256"] as? String, digest.count == 64,
            digest.allSatisfy(\.isHexDigit)
        else { return nil }
        return Release(
            version: version, url: url, sha256: digest.lowercased(),
            notes: said["notes"] as? String ?? "",
            minimumSystem: said["minimumSystem"] as? String ?? "")
    }

    /// Whether one dotted version is later than another, compared number by number.
    ///
    /// Not a string comparison, under which 0.10.0 is older than 0.9.0.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let left = numbers(candidate)
        let right = numbers(current)
        for place in 0..<max(left.count, right.count) {
            let a = place < left.count ? left[place] : 0
            let b = place < right.count ? right[place] : 0
            if a != b { return a > b }
        }
        return false
    }

    private static func numbers(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
    }

    /// Whether this Mac's system is at least the one a release asks for.
    static func runsHere(_ release: Release) -> Bool {
        if release.minimumSystem.isEmpty { return true }
        let now = ProcessInfo.processInfo.operatingSystemVersion
        let here = "\(now.majorVersion).\(now.minorVersion).\(now.patchVersion)"
        return !isNewer(release.minimumSystem, than: here)
    }

    /// Ask the feed what the newest release is. Nothing when this copy is already it.
    static func check() -> Result<Release?, Trouble> {
        guard let feed else { return .failure(Trouble("This copy of Bromo names no update feed.")) }
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 20
        let done = DispatchSemaphore(value: 0)
        var body: Data?
        var why = "The update server did not answer."
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { why = error.localizedDescription }
            if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                why = "The update server answered \(status)."
            } else {
                body = data
            }
            done.signal()
        }.resume()
        done.wait()
        guard let body else { return .failure(Trouble(why)) }
        guard let release = parse(body) else {
            return .failure(Trouble("The update feed could not be read."))
        }
        guard isNewer(release.version, than: running), runsHere(release) else {
            return .success(nil)
        }
        return .success(release)
    }

    /// The SHA-256 of a file, read in pieces so a large image is never held in memory whole.
    static func digest(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while let piece = try? handle.read(upToCount: 1 << 20), !piece.isEmpty {
            hash.update(data: piece)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Fetch a release's disk image and hold it to the digest the feed gave.
    static func download(_ release: Release, progress: @escaping (Double) -> Void)
        -> Result<URL, Trouble>
    {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.budhilaw.bromo/updates", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(Trouble("No room could be made for the download: \(error.localizedDescription)"))
        }
        let kept = folder.appendingPathComponent("Bromo-\(release.version).dmg")
        let done = DispatchSemaphore(value: 0)
        var why: String?
        let task = URLSession.shared.downloadTask(with: release.url) { file, response, error in
            defer { done.signal() }
            if let error {
                why = error.localizedDescription
                return
            }
            if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                why = "The download answered \(status)."
                return
            }
            guard let file else {
                why = "The download came back empty."
                return
            }
            do { try FileManager.default.moveItem(at: file, to: kept) } catch {
                why = error.localizedDescription
            }
        }
        let watching = task.progress.observe(\.fractionCompleted) { said, _ in
            progress(said.fractionCompleted)
        }
        task.resume()
        done.wait()
        watching.invalidate()
        if let why { return .failure(Trouble("The update could not be downloaded: \(why)")) }
        guard digest(of: kept) == release.sha256 else {
            try? FileManager.default.removeItem(at: kept)
            return .failure(
                Trouble("The download is not the file the update feed described, so it was thrown away."))
        }
        return .success(kept)
    }

    /// Why a copy of the app is not a genuine release, or nothing when it is.
    ///
    /// Checked on the whole bundle, nested code and every architecture, against a requirement
    /// rather than the bundle's own word for who signed it.
    static func refusal(for app: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            return "It is not a signed app."
        }
        var wanted: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &wanted) == errSecSuccess,
            let wanted
        else { return "The signing requirement could not be read." }
        let flags = SecCSFlags(
            rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        var failure: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, wanted, &failure)
        if status == errSecSuccess { return nil }
        let said = failure?.takeRetainedValue().localizedDescription
        return "It is not signed as a Bromo release (\(said ?? "status \(status)"))."
    }

    /// Whether Gatekeeper accepts a copy as notarised, which is Apple's word and not this app's.
    static func isNotarised(_ app: URL) -> Bool {
        let said = run("/usr/sbin/spctl", ["--assess", "--type", "execute", "-vv", app.path])
        return said.status == 0 && said.output.contains("Notarized Developer ID")
    }

    /// The version a bundle says it is, read only after its signature has been checked.
    static func version(of app: URL) -> String? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
            let said = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any]
        else { return nil }
        return said["CFBundleShortVersionString"] as? String
    }

    /// Replace the running copy with the app inside a downloaded disk image.
    ///
    /// The new copy is placed beside the old one and checked again there before the two are
    /// swapped, so the app is whole at every moment and a copy damaged on the way is never the
    /// one that gets opened.
    static func install(_ image: URL) -> Result<URL, Trouble> {
        let point = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bromo-update-\(UUID().uuidString)", isDirectory: true)
        let attached = run(
            "/usr/bin/hdiutil",
            ["attach", image.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", point.path])
        guard attached.status == 0 else {
            return .failure(Trouble("The downloaded disk image would not open."))
        }
        defer { _ = run("/usr/bin/hdiutil", ["detach", point.path, "-force"]) }
        let fresh = point.appendingPathComponent("Bromo.app", isDirectory: true)
        if let why = refusal(for: fresh) {
            return .failure(Trouble("The update was not installed. \(why)"))
        }
        guard isNotarised(fresh) else {
            return .failure(Trouble("The update was not installed. Apple has not notarised it."))
        }
        guard let version = version(of: fresh), isNewer(version, than: running) else {
            return .failure(Trouble("The update was not installed. It is not newer than this copy."))
        }
        let home = Bundle.main.bundleURL
        let staged = home.deletingLastPathComponent()
            .appendingPathComponent(".Bromo-\(version).app", isDirectory: true)
        try? FileManager.default.removeItem(at: staged)
        guard run("/usr/bin/ditto", [fresh.path, staged.path]).status == 0 else {
            try? FileManager.default.removeItem(at: staged)
            return .failure(
                Trouble(
                    "Bromo could not write to \(home.deletingLastPathComponent().path). "
                        + "Open the downloaded disk image and drag Bromo to Applications instead."))
        }
        if let why = refusal(for: staged) {
            try? FileManager.default.removeItem(at: staged)
            return .failure(Trouble("The update was not installed. The copy did not survive: \(why)"))
        }
        do {
            _ = try FileManager.default.replaceItemAt(home, withItemAt: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            return .failure(Trouble("The old copy could not be replaced: \(error.localizedDescription)"))
        }
        return .success(home)
    }

    /// Open the copy now in place once this process has gone, then leave.
    ///
    /// The extension is off in the new copy; the app says so itself when it opens.
    static func relaunch(_ app: URL) {
        // The login agent is still the old copy's code, so it is started again from the new one.
        let script =
            "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; "
            + "/bin/launchctl kickstart -k gui/\(getuid())/com.budhilaw.bromo.watch; /usr/bin/open \"$0\""
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script, app.path]
        try? task.run()
        NSApp.terminate(nil)
    }

    private static func run(_ program: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: program)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// What the app shows about updates, and the one place they are started from.
@Observable
final class Updater {
    static let shared = Updater()

    enum State: Equatable {
        case idle
        case checking
        case current
        case available(Update.Release)
        case downloading(Update.Release, Double)
        case installing(Update.Release)
        case failed(String)
    }

    private(set) var state: State = .idle

    /// Whether the feed is asked without anybody pressing a button. On unless switched off.
    var automatic: Bool {
        get { UserDefaults.standard.object(forKey: Self.automaticKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.automaticKey) }
    }

    private static let automaticKey = "checksForUpdates"
    private static let lastAskedKey = "lastUpdateCheck"

    /// How long an unprompted answer stays good.
    private static let interval: TimeInterval = 24 * 60 * 60

    /// True while a check or an install is under way, when a second one must not start.
    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing: true
        case .idle, .current, .available, .failed: false
        }
    }

    /// Ask the feed, once a day at most, and say nothing unless there is something newer.
    func checkQuietly() {
        guard automatic, Update.feed != nil, !isBusy else { return }
        let asked = UserDefaults.standard.object(forKey: Self.lastAskedKey) as? Date
        if let asked, Date().timeIntervalSince(asked) < Self.interval { return }
        ask(quietly: true)
    }

    /// Ask the feed because somebody pressed the button, and say whatever comes back.
    func checkNow() {
        guard !isBusy else { return }
        ask(quietly: false)
    }

    private func ask(quietly: Bool) {
        let before = state
        state = .checking
        DispatchQueue.global(qos: .utility).async {
            let answer = Update.check()
            DispatchQueue.main.async {
                UserDefaults.standard.set(Date(), forKey: Self.lastAskedKey)
                switch answer {
                case .success(let release?): self.state = .available(release)
                case .success(nil): self.state = quietly ? before : .current
                case .failure(let trouble): self.state = quietly ? before : .failed(trouble.text)
                }
            }
        }
    }

    /// Download, prove and install a release, then open the new copy.
    ///
    /// Refused while a volume is mounted for writing: replacing the app stops its extension, and a
    /// drive whose extension stops mid-copy loses what was not yet written.
    func install(_ release: Update.Release, mounted: [String]) {
        guard !isBusy else { return }
        guard mounted.isEmpty else {
            let names = mounted.joined(separator: ", ")
            state = .failed("Eject \(names) first. Updating stops the extension that drive is using.")
            return
        }
        state = .downloading(release, 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let fetched = Update.download(release) { done in
                DispatchQueue.main.async {
                    if case .downloading = self.state { self.state = .downloading(release, done) }
                }
            }
            guard case .success(let image) = fetched else {
                if case .failure(let trouble) = fetched {
                    DispatchQueue.main.async { self.state = .failed(trouble.text) }
                }
                return
            }
            DispatchQueue.main.async { self.state = .installing(release) }
            switch Update.install(image) {
            case .success(let app):
                DispatchQueue.main.async { Update.relaunch(app) }
            case .failure(let trouble):
                DispatchQueue.main.async { self.state = .failed(trouble.text) }
            }
        }
    }
}
