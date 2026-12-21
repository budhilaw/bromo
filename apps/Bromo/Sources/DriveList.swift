import SwiftUI

/// The sidebar: the drives attached, with the volumes on each nested under them.
///
/// Two levels rather than one, because the two things are not the same and the commands that act on
/// them are not the same either. Erasing a drive or making installation media lays a new partition
/// table over the whole of it; mounting, renaming and repairing touch one volume and leave the rest
/// alone. A flat list of volumes offered the first pair against a row that stood for the second,
/// which is an interface saying one thing and doing another.
///
/// Built from flat rows rather than from `DisclosureGroup`, which reserves a gutter for its own
/// chevron and knocks every row out of line with the one above it. The chevron here is part of the
/// drive's row, sized and coloured like the rest of it, and the volumes below are indented to sit
/// under the drive's name rather than under its glyph.
struct DriveList: View {
    let store: VolumeStore
    @Binding var selection: String?
    let onGetInfo: (String) -> Void
    let onErase: (Drive) -> Void
    let onCreateMedia: (Drive) -> Void

    /// Which drives are closed. Everything starts open, because a drive with its volumes hidden is
    /// a row that says nothing a person opened this app to find out.
    @State private var closed: Set<String> = []

    var body: some View {
        List(selection: $selection) {
            ForEach(rows) { row in
                switch row {
                case .drive(let drive):
                    DriveRow(
                        drive: drive, selected: selection == drive.device,
                        open: !closed.contains(drive.id), onToggle: { toggle(drive) }
                    )
                    .tag(drive.device)
                    .contextMenu { driveMenu(drive) }
                case .volume(let volume, let drive):
                    VolumeRow(volume: volume, selected: selection == volume.sidebarKey)
                        .tag(volume.sidebarKey)
                        .contextMenu { volumeMenu(volume, on: drive) }
                }
            }
        }
        .listStyle(.sidebar)
        // Rebuilt when a drive comes or goes, so a scroll position kept from the old list cannot
        // leave the new one sitting under the title bar.
        .id(store.drives.map(\.device))
        // A list of one drive has nothing to scroll to, and a list that slides away from under the
        // pointer and springs back says it does.
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("Drives")
        .overlay {
            if store.drives.isEmpty {
                Empty(isReading: store.isReading)
            }
        }
    }

    /// One row of the sidebar: a drive, or a volume on the drive above it.
    private enum Row: Identifiable {
        case drive(Drive)
        case volume(Volume, on: Drive)

        // Never the bare device for both: two rows under one identity are drawn as the first twice.
        var id: String {
            switch self {
            case .drive(let drive): drive.device
            case .volume(let volume, _): volume.sidebarKey
            }
        }
    }

    /// Every row, in the order they are drawn.
    private var rows: [Row] {
        store.drives.flatMap { drive -> [Row] in
            let head = Row.drive(drive)
            guard !closed.contains(drive.id) else { return [head] }
            return [head] + drive.volumes.map { Row.volume($0, on: drive) }
        }
    }

    private func toggle(_ drive: Drive) {
        if closed.contains(drive.id) {
            closed.remove(drive.id)
        } else {
            closed.insert(drive.id)
        }
    }

    /// What can be done to a drive without leaving the sidebar.
    @ViewBuilder
    private func driveMenu(_ drive: Drive) -> some View {
        Button("Get Info") { onGetInfo(drive.device) }
        Button("Eject") { store.eject(drive) }
        Divider()
        if drive.isExternal {
            Button("Create Windows Installer…") { onCreateMedia(drive) }
        }
        Button("Erase…") { onErase(drive) }
    }

    /// What can be done to a volume without leaving the sidebar.
    ///
    /// Erasing is named for the drive and not for the volume, because that is what it destroys. A
    /// plain "Erase" under the name of one volume is the menu promising to take away that volume
    /// and quietly taking away every other one beside it.
    @ViewBuilder
    private func volumeMenu(_ volume: Volume, on drive: Drive) -> some View {
        Button("Get Info") { onGetInfo(volume.sidebarKey) }
        Button("Eject") { store.eject(volume) }
        Divider()
        Button("Erase “\(drive.name)”…") { onErase(drive) }
    }

    /// One drive: what it is, how large, and the chevron that folds its volumes away.
    private struct DriveRow: View {
        let drive: Drive
        let selected: Bool
        let open: Bool
        let onToggle: () -> Void

        @State private var hovering = false

        var body: some View {
            HStack(spacing: 6) {
                // Small, quiet, and part of the row rather than sitting in a gutter of its own. It
                // is a fold, not a verb, so it is drawn about as loudly as one.
                Button(action: onToggle) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                .opacity(drive.volumes.isEmpty ? 0 : 1)
                .disabled(drive.volumes.isEmpty)
                .animation(.smooth(duration: 0.18), value: open)
                .help(open ? "Hide the volumes on this drive" : "Show the volumes on this drive")
                // The chevron's own name is "Forward", which is where it points and not what it does.
                .accessibilityLabel(open ? "Hide volumes" : "Show volumes")

                ZStack {
                    Circle()
                        .fill(.quaternary)
                        .frame(width: 28, height: 28)
                    Image(systemName: drive.isExternal ? "externaldrive" : "internaldrive")
                        .font(.system(size: 13))
                        .foregroundStyle(
                            selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(drive.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            .padding(.vertical, 3)
            .onHover { hovering = $0 }
        }

        /// Where it sits first, because that decides whether erasing it is survivable.
        private var detail: String {
            let facts = [
                drive.isExternal ? "External" : "Internal", humanBytes(drive.sizeBytes),
                drive.busProtocol,
            ]
            return facts.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    /// One volume on a drive, indented to sit under the drive's name.
    private struct VolumeRow: View {
        let volume: Volume
        let selected: Bool

        var body: some View {
            HStack(spacing: 9) {
                Image(systemName: "square.stack")
                    .font(.system(size: 12))
                    .foregroundStyle(glyph)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(volume.name)
                        .lineLimit(1)
                    Text(state)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            // Lined up with the drive's name above, so the nesting is read from the text rather than
            // from a rule drawn beside it.
            .padding(.leading, 24)
            .padding(.vertical, 2)
        }

        /// A volume this app is holding open is worth picking out of the list.
        private var glyph: AnyShapeStyle {
            if selected { return AnyShapeStyle(.primary) }
            return volume.isMountedByUs ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)
        }

        /// What the row says under the name: how the volume stands, then how large it is.
        private var state: String {
            let size = humanBytes(volume.sizeBytes)
            if volume.isReadOnly { return "Read only · \(size)" }
            if volume.isMounted { return "Writable · \(size)" }
            return size
        }
    }

    /// What fills the sidebar when there is nothing to list.
    private struct Empty: View {
        let isReading: Bool

        var body: some View {
            if isReading {
                ProgressView().controlSize(.small)
            } else {
                VStack(spacing: 10) {
                    Mark(size: 46).opacity(0.85)
                    Text("No Drives")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Plug in a drive and it appears here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 18)
            }
        }
    }
}
