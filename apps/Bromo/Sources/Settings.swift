import SwiftUI

/// The app's preferences: the extension that mounts a volume, and the drives it mounts without being asked.
///
/// The switch for one drive is in the window, because that is where the drive is. What can only be
/// done here is taking a drive off the list once it has been unplugged: it is no longer anywhere in
/// the window, and a setting that cannot be undone without finding the drive again is a setting
/// somebody is stuck with.
struct SettingsView: View {
    let store: VolumeStore

    // Written out: the private state below makes the synthesised one private on older compilers.
    init(store: VolumeStore) {
        self.store = store
    }

    /// True while the system's own switch for this app's extensions is on screen.
    @State private var switching = false

    /// True while a diagnostic report is being gathered, which takes the system log a few seconds.
    @State private var exporting = false

    /// What the last export came to, said under the button.
    @State private var exported: String?

    /// True while the licence window is on screen.
    @State private var licensing = false

    /// The updater, watched so its row follows a check or a download as it goes.
    private var updater = Updater.shared

    /// What is licensed, watched so the row above changes the moment a key is entered.
    private var pro = Pro.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                identity
                extensionPanel
                drivesPanel
                HStack(alignment: .top, spacing: 14) {
                    licenceTile
                    supportTile
                }
            }
            .padding(20)
            .darkScrollers()
        }
        .frame(width: 540, height: 680)
        .windowBackground()
        .background(SeeThroughWindow())
        .sheet(isPresented: $licensing) {
            LicenceSheet()
        }
        .sheet(isPresented: $switching) {
            ModuleSheet {
                switching = false
                // Asked again on the way out, because the whole point of that sheet is that the
                // answer changes while it is open.
                store.readModule()
            }
        }
    }

    /// Which copy this is and whether there is a newer one, which is what the window opens on.
    private var identity: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Mark(size: 52)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bromo")
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                    Text("Version \(Update.running)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                updateButton
            }
            if case .downloading(_, let done) = updater.state {
                ProgressView(value: done)
            }
            Text(updateLine)
                .font(.callout)
                .foregroundStyle(updateFailed ? AnyShapeStyle(Self.amber) : AnyShapeStyle(.secondary))
                .fixedSize(horizontal: false, vertical: true)
            Divider().opacity(0.5)
            HStack {
                Text("Check for updates automatically")
                Spacer(minLength: 12)
                Toggle(
                    "Check for updates automatically",
                    isOn: Binding(get: { updater.automatic }, set: { updater.automatic = $0 })
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel()
    }

    /// Whether the extension is on, said as a state and not as a word at the end of a row.
    private var extensionPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Glyph(symbol: "puzzlepiece.extension.fill", colour: Self.lilac)
                VStack(alignment: .leading, spacing: 2) {
                    Text("NTFS extension")
                        .font(.headline)
                    Text("Mounts NTFS drives for writing, with no password. Needs macOS 15.4 or later.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                StatusPill(text: extensionWord, colour: extensionColour)
            }
            // Only once there is something to say: advice about a state nobody has looked up may
            // not apply.
            if !store.module.reason.isEmpty {
                Text(store.module.reason)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if store.module.canBeTurnedOn {
                    Button("Turn On the Extension…") { switching = true }
                        .primaryAction()
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel()
    }

    /// The drives mounted on sight, each with the way to take it off the list.
    private var drivesPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Glyph(symbol: "bolt.fill", colour: Self.amber)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mounted automatically")
                        .font(.headline)
                    Text("These drives are mounted for writing as soon as they are plugged in.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if remembered.isEmpty {
                Text("No drives yet. Select a drive in the main window and switch this on for it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.5)))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(remembered.enumerated()), id: \.element) { index, key in
                        if index > 0 { Divider().opacity(0.5) }
                        HStack(spacing: 10) {
                            Image(systemName: "externaldrive")
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            Text(Self.describe(key))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 12)
                            Button("Forget") { store.forget(key) }
                                .secondaryAction()
                                .controlSize(.small)
                                .accessibilityLabel("Forget \(Self.describe(key))")
                        }
                        .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.5)))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel()
    }

    private var licenceTile: some View {
        Tile(
            symbol: pro.isActive ? "checkmark.seal.fill" : "seal",
            colour: Self.mint,
            title: pro.isActive ? "Bromo Pro" : "Free",
            text: pro.isActive
                ? "Active on this Mac."
                : "Everything Bromo does with NTFS is free, and stays free."
        ) {
            Button(pro.isActive ? "Manage…" : "Enter Licence…") { licensing = true }
                .secondaryAction()
        }
    }

    private var supportTile: some View {
        Tile(
            symbol: "doc.text.magnifyingglass",
            colour: Self.sky,
            title: "Diagnostic report",
            text: exported
                ?? "One text file for support. It names drives and volumes, and no files or folders."
        ) {
            Button(exporting ? "Writing…" : "Export…") { export() }
                .secondaryAction()
                .disabled(exporting)
        }
    }

    /// The app's own dawn, lightened until it sits on glass as a tint and not as a signal.
    private static let lilac = Color(red: 0.72, green: 0.63, blue: 0.96)
    private static let amber = Color(red: 0.97, green: 0.76, blue: 0.45)
    private static let mint = Color(red: 0.56, green: 0.86, blue: 0.70)
    private static let sky = Color(red: 0.56, green: 0.76, blue: 0.97)

    /// The extension's state in a word.
    private var extensionWord: String {
        switch store.module {
        case .ready: "On"
        case .checking: "Checking"
        case .off, .unregistered: "Off"
        case .missing, .notOurBuild, .systemTooOld, .refused: "Not available"
        }
    }

    private var extensionColour: Color {
        switch store.module {
        case .ready: Self.mint
        case .checking: .secondary
        case .off, .unregistered, .missing, .notOurBuild, .systemTooOld, .refused: Self.amber
        }
    }

    /// Whether the line under the version is a failure, which is drawn so it is not read as praise.
    private var updateFailed: Bool {
        if case .failed = updater.state { return true }
        return false
    }

    /// What the update row says under the version.
    private var updateLine: String {
        switch updater.state {
        case .idle: "Updates are checked against the developer's signature and Apple's before they are installed."
        case .checking: "Checking…"
        case .current: "This is the newest version."
        case .available(let release):
            release.notes.isEmpty
                ? "Version \(release.version) is available."
                : "Version \(release.version) is available. \(release.notes)"
        case .downloading(let release, _): "Downloading version \(release.version)…"
        case .installing(let release): "Checking and installing version \(release.version)…"
        case .failed(let why): "Could not check for updates. \(why)"
        }
    }

    /// The one button the update row has, which is whatever the next step is.
    @ViewBuilder private var updateButton: some View {
        switch updater.state {
        case .available(let release):
            Button("Install and Restart") {
                updater.install(
                    release, mounted: store.volumes.filter(\.isMountedByUs).map(\.name))
            }
            .primaryAction()
        case .checking, .downloading, .installing:
            ProgressView().controlSize(.small)
        case .idle, .current, .failed:
            Button("Check Now") { updater.checkNow() }
                .secondaryAction()
        }
    }

    /// Ask where to put the report, then gather it off the main thread.
    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (Diagnostics.defaultPath() as NSString).lastPathComponent
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true
        exported = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let written = Diagnostics.write(to: url.path)
            DispatchQueue.main.async {
                exporting = false
                exported = written ? "Saved to \(url.path)" : "The report could not be written there."
                if written { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private var remembered: [String] {
        store.mountedOnSight.sorted()
    }

    /// A key read back as the drive it stands for.
    ///
    /// The key is made of the two things the system reports about the hardware, so it can be shown
    /// as those two things rather than as the string they were joined into.
    static func describe(_ key: String) -> String {
        let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let size = Int64(parts[1]) else { return key }
        let media = parts[0].isEmpty ? "Unknown drive" : String(parts[0])
        return "\(media) · \(humanBytes(size))"
    }
}

/// A symbol on a tinted square, which is how a panel says what it is about before it is read.
private struct Glyph: View {
    let symbol: String
    let colour: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(colour)
            .frame(width: 34, height: 34)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(colour.opacity(0.16)))
            .accessibilityHidden(true)
    }
}

/// A state said as a word with its colour beside it, read out as the word alone.
private struct StatusPill: View {
    let text: String
    let colour: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(colour)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.callout.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(colour.opacity(0.14)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// One of the two small panels at the foot: what it is, a sentence, and the one thing to do there.
private struct Tile<Action: View>: View {
    let symbol: String
    let colour: Color
    let title: String
    let text: String
    @ViewBuilder let action: Action

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Glyph(symbol: symbol, colour: colour)
            Text(title)
                .font(.headline)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            action
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 176, alignment: .topLeading)
        .glassPanel()
    }
}
