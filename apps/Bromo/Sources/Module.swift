import AppKit
import ExtensionFoundation
import ExtensionKit
import FSKit
import Security
import SwiftUI

/// Bromo's file system extension: whether it can be used here, and how a person switches it on.
enum Module {
    /// The bundle identifier of the extension this app ships.
    static let identifier = "com.budhilaw.bromo.fsmodule"

    /// The extension point a file system module lives at.
    static let point = "com.apple.fskit.fsmodule"

    /// The team the extension belongs to, which is the only team FSKit will discuss it with.
    static let team = "U9972488NN"

    /// Why the extension cannot be used, or that it can.
    enum State: Equatable {
        /// Nothing has been asked yet.
        case checking
        /// FSKit reports the module installed and switched on.
        case ready
        /// This Mac is older than FSKit.
        case systemTooOld(String)
        /// This copy of Bromo carries no extension.
        case missing
        /// This copy is not signed by the extension's team, so the system will not discuss it.
        case notOurBuild
        /// The system knows the extension but FSKit does not, which is what being off looks like.
        case off
        /// Nothing can see the extension at all.
        case unregistered
        /// FSKit refused to answer.
        case refused(String)

        /// Whether the extension can serve a mount.
        var isReady: Bool { self == .ready }

        /// Only where there is a switch behind the button; a Mac too old for FSKit has none.
        var canBeTurnedOn: Bool {
            switch self {
            case .off, .unregistered, .refused: true
            case .checking, .ready, .missing, .notOurBuild, .systemTooOld: false
            }
        }

        /// What to tell somebody who cannot use it, or nothing when there is nothing to say yet.
        var reason: String {
            switch self {
            case .ready, .checking:
                ""
            case .notOurBuild:
                "This copy of Bromo is not signed by the developer the extension belongs to, so "
                    + "macOS will not say anything about it — not even whether it is switched on. "
                    + "A copy built from source can carry the extension; only a signed one can use "
                    + "it."
            case .systemTooOld(let running):
                "The extension needs macOS 15.4 or later. This Mac runs \(running)."
            case .missing:
                "This copy of Bromo carries no extension. A build made without Apple's certificate "
                    + "leaves it out, because the system will not load one that is not signed for it."
            case .off:
                "The extension is switched off. Installing a new copy of Bromo switches it off "
                    + "again, because macOS ties the switch to the exact copy it was pressed for."
            case .unregistered:
                "macOS is not listing the extension. A module that has never been switched on "
                    + "looks exactly like one that is not installed, so try turning it on below. "
                    + "If it is not there either, move Bromo to the Applications folder, open it "
                    + "from there, and restart the Mac."
            case .refused(let why):
                "The system would not say: \(why)"
            }
        }
    }

    /// ExtensionKit enumerates `Contents/Extensions`; an extension in `PlugIns` registers with
    /// PlugInKit and FSKit never sees it.
    static var bundled: URL? {
        let appex = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Extensions/BromoFS.appex", isDirectory: true)
        return FileManager.default.fileExists(atPath: appex.path) ? appex : nil
    }

    /// Read what the system says about the extension, which takes long enough to need its own queue.
    ///
    /// Never call this from a view body. It waits on FSKit, and waiting inside a SwiftUI update
    /// blocks the main thread mid draw.
    static func look() -> State {
        guard #available(macOS 15.4, *) else {
            let running = ProcessInfo.processInfo.operatingSystemVersion
            return .systemTooOld(
                "\(running.majorVersion).\(running.minorVersion).\(running.patchVersion)")
        }
        let asked = enabledInFSKit()
        return state(
            enabled: asked.enabled, refusal: asked.refusal, ourTeam: signingTeam == team,
            knownToTheSystem: asked.enabled ? true : knownToTheSystem(), bundled: bundled != nil)
    }

    /// What the state is, given what each question answered.
    ///
    /// FSKit lists only enabled modules, so its silence means off or absent alike. The team is
    /// settled before any refusal is reported, since a refusal is the expected answer for a copy
    /// FSKit will not discuss and `.refused` offers a button that cannot help it.
    static func state(
        enabled: Bool, refusal: String?, ourTeam: Bool, knownToTheSystem: Bool, bundled: Bool
    ) -> State {
        if enabled { return .ready }
        if !bundled { return .missing }
        if !ourTeam { return .notOurBuild }
        if let refusal { return .refused(refusal) }
        return knownToTheSystem ? .off : .unregistered
    }

    /// FSKit answers only about its own team's modules, so a copy signed by anybody else is told
    /// nothing whether the module is enabled or not.
    static var signingTeam: String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess,
            let code
        else { return nil }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
            let found = information as? [String: Any]
        else { return nil }
        return found[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Whether FSKit reports this app's module as enabled.
    ///
    /// FSKit filters by the calling process's team identifier, so this answer is only truthful from
    /// inside the signed app.
    @available(macOS 15.4, *)
    private static func enabledInFSKit() -> (enabled: Bool, refusal: String?) {
        let done = DispatchSemaphore(value: 0)
        var enabled = false
        var refusal: String?
        FSClient.shared.fetchInstalledExtensions { modules, error in
            if let error { refusal = error.localizedDescription }
            enabled = (modules ?? []).contains {
                $0.bundleIdentifier == identifier && $0.isEnabled
            }
            done.signal()
        }
        if done.wait(timeout: .now() + 5) == .timedOut {
            return (false, "FSKit did not answer within five seconds")
        }
        return (enabled, enabled ? nil : refusal)
    }

    /// Whether the system lists the extension at the file system extension point at all.
    ///
    /// Asked of ExtensionFoundation rather than of FSKit, because this is the list FSKit filters
    /// down to the enabled ones: a module here and not there is one somebody can switch on.
    private static func knownToTheSystem() -> Bool {
        let done = DispatchSemaphore(value: 0)
        var found = false
        Task {
            if let identities = try? AppExtensionIdentity.matching(appExtensionPointIDs: point) {
                for await batch in identities {
                    found = batch.contains { $0.bundleIdentifier == identifier }
                    break
                }
            }
            done.signal()
        }
        return done.wait(timeout: .now() + 5) == .success && found
    }

    /// Open the part of System Settings that lists file system extensions.
    ///
    /// The fallback rather than the answer: a module that is not enabled is absent from that list
    /// rather than shown as off, so there may be no row there to switch on.
    static func openSystemSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        if let url { NSWorkspace.shared.open(url) }
    }
}

/// The system's own switch, presented out of process by ExtensionKit.
///
/// Here because a module that is not enabled is absent from System Settings rather than shown off,
/// so reinstalling takes away the row that would switch it back on.
struct ModuleSwitch: NSViewControllerRepresentable {
    func makeNSViewController(context: Context) -> NSViewController {
        EXAppExtensionBrowserViewController()
    }

    func updateNSViewController(_ controller: NSViewController, context: Context) {}
}

/// The sheet that holds that switch, with the way back in if it shows nothing.
struct ModuleSheet: View {
    /// Why the sheet opened by itself, or nothing when somebody asked for it.
    var why: String?
    let done: () -> Void

    /// What is said when macOS has switched off an extension that was on.
    static let switchedOff =
        "macOS switched Bromo's NTFS extension off when this copy of the app was installed. "
        + "It does that after every update. Turn it on again below and your NTFS drives mount "
        + "for writing as before."

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(why == nil ? "File system extensions" : "Turn the NTFS extension back on")
                .font(.headline)
            if let why {
                Text(why)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Behind the list, since nothing here can ask another process's view what it drew.
            ZStack {
                Text("macOS lists this app's file system extensions here.\nNothing is listed.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(20)
                ModuleSwitch()
            }
            .frame(minHeight: 200)
            .floatingSurface(cornerRadius: 12)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(
                "If NTFS is not listed above, open System Settings, General, Login Items & "
                    + "Extensions, press the info button beside File System Extensions, and turn "
                    + "Bromo on under NTFS.\n\nThe switch under Bromo Extensions, named FSKit "
                    + "Modules, does nothing on this version of macOS. It is a fault in System "
                    + "Settings rather than in this app, and the list behind the info button is "
                    + "the one that works.\n\nA module that has never been switched on may be "
                    + "missing from both, in which case move Bromo to the Applications folder, "
                    + "open it from there, and restart the Mac."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open System Settings") { Module.openSystemSettings() }
                    .secondaryAction()
                Spacer()
                Button("Done", action: done)
                    .primaryAction()
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: why == nil ? 420 : 500)
    }
}
