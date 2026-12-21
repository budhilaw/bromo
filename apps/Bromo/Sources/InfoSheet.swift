import SwiftUI

/// Everything the system will say about one drive or one volume, in one place.
///
/// The detail pane shows what somebody needs to recognise a drive and act on it. This shows the
/// rest: the facts that matter when something has gone wrong and a person is trying to work out
/// what they are actually holding.
struct InfoSheet: View {
    /// What is being described.
    enum Subject {
        case drive(Drive)
        case volume(Volume)
    }

    let subject: Subject
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                        if index > 0 { Divider() }
                        Fact(label: fact.0, value: fact.1)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .darkScrollers()
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
            .padding(16)
        }
        .frame(width: 420, height: 420)
        .background(Backdrop().opacity(0.5))
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(.quaternary)
                    .frame(width: 52, height: 52)
                Image(systemName: glyph)
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
    }

    private var glyph: String {
        switch subject {
        case .drive(let drive): drive.isExternal ? "externaldrive.fill" : "internaldrive.fill"
        case .volume: "square.stack.fill"
        }
    }

    private var title: String {
        switch subject {
        case .drive(let drive): drive.name
        case .volume(let volume): volume.name
        }
    }

    private var subtitle: String {
        switch subject {
        case .drive(let drive): "Drive · \(humanBytes(drive.sizeBytes))"
        case .volume(let volume):
            "Volume · \(volume.filesystem.isEmpty ? "Unknown" : volume.filesystem)"
        }
    }

    /// Every fact worth printing, in the order somebody would look for them.
    private var facts: [(String, String)] {
        switch subject {
        case .drive(let drive):
            return [
                ("Device", drive.device),
                ("Capacity", humanBytes(drive.sizeBytes)),
                ("Partition map", drive.partitionMap.isEmpty ? "None" : drive.partitionMap),
                ("Volumes", String(drive.volumes.count)),
                ("Connection", drive.busProtocol.isEmpty ? "Unknown" : drive.busProtocol),
                ("Location", drive.internalBus ? "Internal" : "External"),
                ("Removable", drive.removable ? "Yes" : "No"),
                ("S.M.A.R.T.", drive.smartStatus.isEmpty ? "Not Supported" : drive.smartStatus),
            ]
        case .volume(let volume):
            var rows: [(String, String)] = [
                ("Device", volume.device),
                ("Drive", volume.wholeDisk),
                ("File system", volume.filesystem.isEmpty ? "Unknown" : volume.filesystem),
                ("Capacity", humanBytes(volume.sizeBytes)),
            ]
            if let free = volume.freeBytes {
                rows.append(("Free", humanBytes(free)))
                rows.append(("Used", humanBytes(max(0, volume.sizeBytes - free))))
            }
            rows.append(("Mounted at", volume.mountPoint ?? "Not mounted"))
            // Which implementation mounted it decides whether it can be written, and the system's
            // own read only NTFS driver serves a mount that looks exactly like a working one.
            rows.append(("Mounted by", Self.mounter(of: volume)))
            rows.append(("Connection", volume.busProtocol.isEmpty ? "Unknown" : volume.busProtocol))
            return rows
        }
    }

    /// What mounted a volume, in the words a person can act on.
    static func mounter(of volume: Volume) -> String {
        switch volume.servedBy {
        case .nothing: "Nothing: it is not mounted"
        case .module: "Bromo's file system extension, for writing"
        case .moduleReadOnly: "Bromo's file system extension, read only until the drive is repaired"
        case .unattributableNTFS:
            "Bromo's extension or macOS, read only: the two cannot be told apart"
        case .system: volume.isNTFS ? "macOS, read only" : "macOS"
        }
    }

    /// One label and its value, with the value selectable because a device path is for copying.
    private struct Fact: View {
        let label: String
        let value: String

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 16)
                Text(value)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            }
            .font(.callout)
            .padding(.vertical, 9)
        }
    }
}
