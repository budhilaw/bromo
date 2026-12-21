import SwiftUI

/// The panel behind the menu bar icon.
struct Panel: View {
    /// Opens the window scene registered in the app.
    @Environment(\.openWindow) private var openWindow


    let store: VolumeStore
    @State private var expanded: Set<String> = []
    @State private var report: Report?

    /// Bring the window forward, opening it if the last one was closed.
    ///
    /// Closing the window of an app that also lives in the menu bar does not quit it, so this opens
    /// as well as raises. Activating afterwards is what puts it in front; opening a scene from a
    /// menu bar item does not bring the app forward on its own.
    private func showWindow() {
        // Back into the Dock first: a window opened while the app is a menu bar item opens behind
        // everything, because an accessory app is never the active one.
        Presence.returnToTheDock()
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if store.needsFullDiskAccess && store.problem == nil {
                access
            }

            if store.drives.isEmpty {
                empty
            } else {
                // A scroll view has no height of its own, and a menu bar panel sizes itself to its
                // content, so wrapping a short list in one collapses it to nothing. Only a list long
                // enough to need scrolling gets a scroll view, and that one is given a height.
                // Counted in rows rather than in drives: one drive carrying four partitions is as
                // long as four drives carrying one.
                if store.drives.count + store.volumes.count > 4 {
                    ScrollView {
                        cards.darkScrollers()
                    }
                    .frame(height: 420)
                } else {
                    cards
                }
            }

            if let problem = store.problem {
                notice(problem, icon: "exclamationmark.triangle.fill", tint: .orange) {
                    store.clearProblem()
                }
                if store.needsFullDiskAccess {
                    Button {
                        store.openFullDiskAccessSettings()
                    } label: {
                        Label("Open Full Disk Access settings", systemImage: "gear")
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 9)
                    .background(Color.orange.opacity(0.08))
                }
                if store.needsExtensionApproval {
                    Button {
                        Module.openSystemSettings()
                    } label: {
                        Label("Open File System Extensions", systemImage: "puzzlepiece.extension")
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 9)
                    .background(Color.orange.opacity(0.08))
                }
            }
            if let report {
                ReportBanner(report: report, compact: true) { self.report = nil }
            }

            Divider()
            footer
        }
        .frame(width: 340)
        // Read when the panel appears rather than on a clock: this is the only moment the answer is
        // about to be looked at.
        .task { store.refresh() }
        .animation(.smooth(duration: 0.28), value: store.volumes.count)
        .animation(.smooth(duration: 0.25), value: store.needsFullDiskAccess)
        .animation(.smooth(duration: 0.25), value: store.needsExtensionApproval)
        .animation(.smooth(duration: 0.28), value: store.working)
        .animation(.smooth(duration: 0.2), value: expanded)
    }

    /// One card per drive, with the volumes on it inside it.
    ///
    /// A partition is not a thing somebody plugged in. Listing partitions at the top level showed
    /// one stick as two drives, which is the interface asking a person to know that the megabyte
    /// beside their installer is part of the same stick.
    private var cards: some View {
        VStack(spacing: 8) {
            ForEach(store.drives) { drive in
                card(for: drive)
            }
        }
        .padding(12)
    }

    // MARK: pieces

    private var header: some View {
        HStack(spacing: 8) {
            Mark(size: 20)
            Text("Bromo")
                .font(.headline)
            Spacer()
            if store.isReading {
                ProgressView()
                    .controlSize(.small)
                    .transition(.opacity)
            }
            Button {
                store.forgetOffers()
                store.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .help("Look again")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(.quaternary.opacity(0.4))
    }

    /// Shown until the app has been trusted with the disk, because nothing works before that.
    private var access: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: "lock.shield.fill").foregroundStyle(.orange)
                Text("Full Disk Access needed")
                    .font(.system(size: 12, weight: .semibold))
            }
            Text(
                "macOS will not let this app read a drive until you allow it, and refuses even with "
                    + "your password. Add Bromo to Full Disk Access, then reopen this menu."
            )
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Button {
                store.openFullDiskAccessSettings()
            } label: {
                Label("Open the setting", systemImage: "gear")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .background(Color.accentColor.opacity(0.16), in: .rect(cornerRadius: 6))
            .foregroundStyle(.tint)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.09))
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "externaldrive.badge.questionmark")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
            Text("No drives attached")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("Plug one in and it appears here.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    /// One drive, and under it the volumes it carries.
    private func card(for drive: Drive) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            driveRow(for: drive)
            ForEach(drive.volumes, id: \.device) { volume in
                Divider().padding(.leading, 38)
                volumeRow(for: volume)
            }
        }
        .background(.background.secondary, in: .rect(cornerRadius: 11))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .stroke(drive.isServed ? Color.accentColor.opacity(0.35) : .clear, lineWidth: 1))
    }

    /// The drive itself: the thing somebody plugged in, named the way the maker named it.
    private func driveRow(for drive: Drive) -> some View {
        HStack(spacing: 9) {
            Image(
                systemName: drive.isServed
                    ? "externaldrive.fill.badge.checkmark"
                    : drive.isExternal ? "externaldrive" : "internaldrive"
            )
            .font(.system(size: 17))
            .foregroundStyle(drive.isServed ? Color.accentColor : .secondary)

            VStack(alignment: .leading, spacing: 1) {
                Text(drive.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle(for: drive))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(11)
    }

    /// What a drive is, in one line: how big, how attached, and how many volumes it holds.
    private func subtitle(for drive: Drive) -> String {
        var parts = [humanBytes(drive.sizeBytes)]
        if !drive.busProtocol.isEmpty { parts.append(drive.busProtocol) }
        if drive.volumes.count > 1 { parts.append("\(drive.volumes.count) volumes") }
        return parts.joined(separator: " · ")
    }

    /// One volume on a drive, with what can be done to it.
    private func volumeRow(for volume: Volume) -> some View {
        let writable = volume.isMountedByUs
        let busy = store.working == volume.device

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Image(systemName: "square.stack")
                    .font(.system(size: 13))
                    .foregroundStyle(writable ? Color.accentColor : .secondary)
                    .symbolEffect(.pulse, isActive: busy)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(volume.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Text(volume.filesystem.isEmpty ? volume.device : volume.filesystemName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
                badge(for: volume, busy: busy)
            }

            capacity(for: volume)

            HStack(spacing: 7) {
                if writable {
                    action("Open", icon: "folder") { store.reveal(volume) }
                    action("Eject", icon: "eject") { store.unmount(volume) }
                } else if volume.isNTFS {
                    action("Mount for writing", icon: "pencil", prominent: true) {
                        store.mount(volume)
                    }
                    if volume.isMounted {
                        action("Open", icon: "folder") { store.reveal(volume) }
                    }
                } else if volume.isMounted {
                    // macOS already writes this one. Offering to mount it would promise something
                    // this app would not be doing, and would fail: only NTFS is mounted here.
                    action("Open", icon: "folder") { store.reveal(volume) }
                }
                Spacer()
                Button {
                    if expanded.contains(volume.device) {
                        expanded.remove(volume.device)
                    } else {
                        expanded.insert(volume.device)
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded.contains(volume.device) ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Details")
            }
            .disabled(busy)

            if expanded.contains(volume.device) {
                details(for: volume)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(11)
    }

    /// What state a volume is in, said the way it is true.
    ///
    /// Read only is a thing about NTFS, not about every volume the system mounted: macOS writes
    /// FAT and ExFAT itself, and a card calling those read only tells somebody their drive is
    /// broken when nothing is.
    private func badge(for volume: Volume, busy: Bool) -> some View {
        let text: String
        let tint: Color
        if busy {
            text = "working"
            tint = .orange
        } else if volume.isMountedByUs {
            text = "writable"
            tint = .green
        } else if !volume.isMounted {
            text = "not mounted"
            tint = .secondary
        } else if volume.isNTFS {
            text = "read only"
            tint = .secondary
        } else {
            text = "writable"
            tint = .green
        }

        return Text(text)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.16), in: .capsule)
            .foregroundStyle(tint)
    }

    private func capacity(for volume: Volume) -> some View {
        // A volume that is not mounted reports nothing rather than zero, because zero free space is
        // a thing a full disk says and this is not that.
        let free = (volume.freeBytes ?? 0) > 0 ? volume.freeBytes : nil
        let used = free.map { volume.sizeBytes - $0 }
        let fraction = used.map { Double($0) / Double(max(volume.sizeBytes, 1)) } ?? 0

        return VStack(alignment: .leading, spacing: 4) {
            // A progress view rather than a geometry reader: reading back the width a view was given
            // and using it to size that same view is how a layout cycle starts.
            ProgressView(value: min(max(fraction, 0), 1))
                .progressViewStyle(.linear)
                .frame(height: 5)

            HStack(spacing: 3) {
                if let free {
                    Text("\(humanBytes(free)) free")
                    Text("of \(humanBytes(volume.sizeBytes))")
                        .foregroundStyle(.tertiary)
                } else {
                    Text(humanBytes(volume.sizeBytes))
                }
                Spacer()
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
        }
        .animation(.smooth(duration: 0.4), value: fraction)
    }

    private func details(for volume: Volume) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().padding(.vertical, 5)
            ForEach(detailRows(for: volume), id: \.0) { row in
                HStack(alignment: .top, spacing: 6) {
                    Text(row.0)
                        .foregroundStyle(.secondary)
                        .frame(width: 92, alignment: .leading)
                    Text(row.1)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 10.5))
                .padding(.vertical, 1.5)
            }

            HStack(spacing: 12) {
                Button {
                    store.check(volume) { text in
                        report = text
                    }
                } label: {
                    Label("Check the structure", systemImage: "stethoscope")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)

                Button {
                    store.repair(volume) { text in
                        report = text
                    }
                } label: {
                    Label("Repair", systemImage: "bandage")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .help("Put right what has one right answer, and say what it could not")

            }
            .padding(.top, 5)
        }
    }

    /// The facts worth showing about a volume.
    private func detailRows(for volume: Volume) -> [(String, String)] {
        var rows = [
            ("Device", volume.wholeDisk),
            ("Filesystem", volume.filesystemName),
            ("Capacity", humanBytes(volume.sizeBytes)),
            ("Connection", volume.busProtocol.isEmpty ? "unknown" : volume.busProtocol),
            ("Location", volume.internalBus ? "internal" : "external"),
            ("Removable", volume.removable ? "yes" : "no"),
            // Reported as the system reports it. A USB bridge rarely passes the drive's health data
            // through, so "Not Supported" is the truth rather than something missing here.
            ("S.M.A.R.T.", volume.smartStatus),
            ("Mounted at", volume.mountPoint ?? "not mounted"),
        ]
        if !volume.mediaName.isEmpty {
            rows.insert(("Media", volume.mediaName), at: 1)
        }
        return rows
    }

    private func action(
        _ title: String, icon: String, prominent: Bool = false, run: @escaping () -> Void
    ) -> some View {
        Button(action: run) {
            Label(title, systemImage: icon)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .background(
            (prominent ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12)),
            in: .rect(cornerRadius: 6))
        .foregroundStyle(prominent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
    }

    private func notice(
        _ text: String, icon: String, tint: Color, dismiss: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text)
                .font(.system(size: 10.5))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tint.opacity(0.08))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            // No switch for mounting automatically: it belongs to one drive rather than to the app,
            // so it is set on the drive, in the window, where the drive is.
            HStack(spacing: 12) {
                Button("Open Bromo") { showWindow() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tint)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
    }
}
