import SwiftUI

/// The detail pane for a whole drive, as opposed to one volume on it.
///
/// Everything here rewrites the entire drive. That is why it is a screen of its own: a person about
/// to lay a new partition table over sixty gigabytes should be looking at the sixty gigabytes, with
/// every volume that is about to stop existing named in front of them.
struct DiskDetail: View {
    let store: VolumeStore
    let drive: Drive
    @Binding var erasing: Bool
    @Binding var makingMedia: Bool
    let report: Report?
    let onDismissReport: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let report {
                    ReportBanner(report: report, dismiss: onDismissReport)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glassPanel(cornerRadius: 12)
                }
                card { hero }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        card { contents }.frame(minWidth: 380)
                        card { manage }.frame(minWidth: 380)
                    }
                    VStack(spacing: 14) {
                        card { contents }
                        card { manage }
                    }
                }
            }
            .inGlassGroup()
            .padding(20)
            .frame(maxWidth: 1280)
            .frame(maxWidth: .infinity)
            .darkScrollers()
        }
    }

    /// What this drive is.
    private var hero: some View {
        HStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(.quaternary)
                    .frame(width: 84, height: 84)
                Image(systemName: drive.isExternal ? "externaldrive.fill" : "internaldrive.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(drive.name)
                    .font(.system(size: 32, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                HStack(spacing: 6) {
                    Chip(
                        text: drive.isExternal ? "External" : "Internal",
                        tint: drive.isExternal ? .mint : .orange)
                    Chip(text: humanBytes(drive.sizeBytes))
                    if !drive.partitionMap.isEmpty {
                        Chip(text: drive.partitionMap)
                    }
                    if !drive.busProtocol.isEmpty {
                        Chip(text: drive.busProtocol)
                    }
                    if drive.removable {
                        Chip(text: "Removable")
                    }
                }
                .fixedSize()
            }
            Spacer(minLength: 0)
        }
    }

    /// What the drive holds, which is the list of things an erase would take away.
    private var contents: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Contents")
                .font(.headline)
                .padding(.bottom, 6)
            if drive.volumes.isEmpty {
                Text("Nothing this app can read.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(drive.volumes.enumerated()), id: \.element.device) { index, volume in
                if index > 0 { Divider() }
                HStack(spacing: 10) {
                    Image(systemName: "square.stack")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(volume.name)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Text(volume.filesystem.isEmpty ? "Unknown" : volume.filesystem)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(humanBytes(volume.sizeBytes))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 5)
            }
            Divider()
            HStack(spacing: 10) {
                Text("Device")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(drive.device)
                    .textSelection(.enabled)
            }
            .font(.callout)
            .padding(.vertical, 5)
            HStack(spacing: 10) {
                Text("S.M.A.R.T.")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(drive.smartStatus.isEmpty ? "Not Supported" : drive.smartStatus)
            }
            .font(.callout)
            .padding(.vertical, 5)
        }
    }

    /// The things that rewrite the whole drive, and nothing else.
    private var manage: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Manage")
                .font(.headline)
                .padding(.bottom, 6)
            if drive.isExternal {
                Action(
                    title: "Create Windows Installer",
                    detail: "Write a Windows ISO to this drive so a PC can boot from it. "
                        + "Everything on the drive is deleted.",
                    icon: "arrow.down.circle"
                ) { makingMedia = true }
                Divider()
            }
            Action(
                title: "Erase",
                detail: "Lay a new partition table over the whole drive and one fresh filesystem "
                    + "on it. Everything on the drive is deleted.",
                icon: "eraser"
            ) { erasing = true }
        }
    }

    /// One panel of glass with something on it.
    @ViewBuilder
    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassPanel()
    }

    /// One small label, said once.
    private struct Chip: View {
        let text: String
        /// Set only for the one chip that must not be skimmed past: where the drive sits.
        var tint: Color?

        var body: some View {
            Text(text)
                .font(.caption.weight(tint == nil ? .medium : .semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(
                        tint.map { AnyShapeStyle($0.opacity(0.22)) } ?? AnyShapeStyle(.quaternary)))
                .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
        }
    }

    /// One named thing somebody can do, with the sentence that says what it does.
    ///
    /// Everything here destroys the drive, so everything here is coloured that way. A tone that
    /// meant something when one row carried it means nothing when every row does, which is why
    /// there is no second tone on this screen.
    private struct Action: View {
        let title: String
        let detail: String
        let icon: String
        let run: () -> Void

        @State private var hovering = false

        var body: some View {
            Button(action: run) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: icon)
                        .font(.system(size: 15))
                        .foregroundStyle(.red)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .fontWeight(.medium)
                            .foregroundStyle(.red)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 9)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
        }
    }
}
