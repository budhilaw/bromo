import SwiftUI

/// Giving a drive a different name.
///
/// The name lives in the filesystem rather than in the partition table, so this rewrites one
/// attribute on the volume's own record. Nothing else on the drive is touched, which is why it needs
/// no gate: a name typed by mistake is a name typed again.
struct RenameSheet: View {
    let store: VolumeStore
    let volume: Volume
    let onFinished: (Report) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Rename Drive")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                Text("This is the name the Finder and Windows show for the drive.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            InputField("Name", text: $name)
                .disabled(running)
                .onSubmit { if canRename { rename() } }

            if volume.isMountedByUs, refusal == nil {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.secondary)
                    Text(
                        "The drive is ejected while the name is written, then mounted again. "
                            + "Nothing on it is touched."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
            if let refusal = refusal {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text(refusal)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.orange.opacity(0.12)))
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .secondaryAction()
                    .controlSize(.large)
                Button(running ? "Renaming…" : "Rename", action: rename)
                    .disabled(!canRename)
                    .tint(.accentColor)
                    .primaryAction()
                    .controlSize(.large)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(Backdrop().opacity(0.5))
        .onAppear { name = volume.name }
    }

    /// Why the drive cannot be renamed right now, or nothing when it can.
    ///
    /// A mount this app owns is no longer a refusal. The label is written to the raw device, so the
    /// volume does have to be released first — but Bromo put the mount there and can take it away
    /// and put it back, and telling somebody to eject their own drive was handing them mechanics
    /// while leaving them nowhere to go: ejecting it made the app stop recognising it as NTFS, and
    /// the Rename it had just sent them to fetch disappeared.
    private var refusal: String? {
        // NTFS allows a hundred and twenty eight characters; Windows shows the first thirty two.
        if name.count > 128 {
            return "A drive name can be at most 128 characters."
        }
        return nil
    }

    private var canRename: Bool {
        !running && refusal == nil && name != volume.name
    }

    private func rename() {
        running = true
        store.rename(volume, to: name) { result in
            running = false
            dismiss()
            onFinished(result)
        }
    }
}
