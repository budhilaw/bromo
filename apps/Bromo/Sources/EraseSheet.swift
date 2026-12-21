import SwiftUI

/// Erasing a drive, and the gate in front of it.
///
/// The gate is the feature. Everything a person needs to recognise the drive they are about to
/// destroy is on screen, and the button stays dead until they type its name. That is slower than a
/// confirmation button on purpose: the cost of the extra seconds is a few seconds, and the cost of
/// the missing ones is somebody's photographs.
///
/// Red is used here and almost nowhere else in the app, so it still means something when it appears.
struct EraseSheet: View {
    let store: VolumeStore
    let drive: Drive
    let onFinished: (Report) -> Void
    /// Drawn mid erase without erasing anything, so that state can be looked at.
    var previewsProgress = false
    @Environment(\.dismiss) private var dismiss

    @State private var filesystem: Erase.Filesystem = .ntfs
    @State private var label: String = ""
    @State private var typed: String = ""
    @State private var running = false
    @State private var started = Date()

    var body: some View {
        VStack(spacing: 0) {
            banner
            VStack(alignment: .leading, spacing: 18) {
                target
                if running {
                    progress
                } else {
                    choices
                    if let refusal = Erase.refusal(for: drive) {
                        Refusal(text: refusal.reason)
                    } else if store.needsHelperApproval {
                        approval
                    } else {
                        confirmation
                    }
                    buttons
                }
            }
            .padding(24)
        }
        .frame(width: 460)
        .background(Backdrop().opacity(0.5))
        // An erase cannot be taken back half way, so the sheet stays until it has an answer.
        .interactiveDismissDisabled(running)
                // The name of what is on the drive now, which is nearly always what somebody wants the new
        // volume called. The drive's own name is a model number and would be a strange thing to call
        // a volume.
        .onAppear {
            label = drive.volumes.first?.name ?? "NTFS"
            if previewsProgress { running = true }
        }
    }

    /// The warning, said before anything else and impossible to walk past.
    private var banner: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(.red.opacity(0.15))
                    .frame(width: 56, height: 56)
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.red)
            }
            Text(running ? "Erasing “\(drive.name)”" : "Erase “\(drive.name)”?")
                .font(.system(size: 20, weight: .semibold, design: .rounded))
            Text(
                running
                    ? "Keep the drive plugged in until this finishes."
                    : "Everything on this drive is deleted permanently. This cannot be undone.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, 26)
        .padding(.bottom, 4)
    }

    /// Which drive this is, so it is recognised rather than assumed.
    private var target: some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(drive.name)
                    .fontWeight(.medium)
                Text("\(humanBytes(drive.sizeBytes)) · \(drive.device)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel(cornerRadius: 12)
    }

    /// What the drive becomes.
    private var choices: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Format")
                Spacer()
                ChoiceMenu(
                    options: Array(Erase.Filesystem.allCases), selection: $filesystem,
                    title: \.name)
            }
            Divider()
            HStack {
                Text("Name")
                Spacer()
                InputField("Untitled", text: $label, height: 30)
                    .frame(width: 220)
            }
        }
        .padding(14)
        .glassPanel(cornerRadius: 12)
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text("To confirm, type")
                Text(drive.name)
                    .fontWeight(.semibold)
                    .textSelection(.enabled)
            }
            .font(.callout)
            InputField(placeholder: drive.name, text: $typed) {
                if Erase.confirms(typed, drive: drive) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .disabled(running)
            .animation(.smooth(duration: 0.2), value: typed)
        }
    }

    /// What is happening while the drive is written, in place of everything that could be changed.
    ///
    /// No bar that fills: the helper answers once, at the end, so a fraction would be invented. What
    /// is true is said instead, with the time it has taken so a stall can be told from work.
    private var progress: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Writing a new \(filesystem.name) volume")
                    .fontWeight(.medium)
                Spacer(minLength: 8)
                TimelineView(.periodic(from: started, by: 1)) { moment in
                    Text(Self.elapsed(from: started, to: moment.date))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text(
                "The volumes on it are ejected, a new partition table is laid down, and the "
                    + "volume is named “\(label)”.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel(cornerRadius: 12)
    }

    /// Minutes and seconds since the erase began.
    private static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// The helper is not approved, said before the name is typed rather than after.
    private var approval: some View {
        VStack(alignment: .leading, spacing: 10) {
            Refusal(
                text: "Bromo's helper is switched off, and it is what erases a drive. Turn Bromo "
                    + "on under Login Items, then come back.")
            Button("Open Login Items") { store.showHelperApproval() }
                .secondaryAction()
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .secondaryAction()
                .controlSize(.large)
            Button(running ? "Erasing…" : "Erase", action: erase)
                .disabled(!canErase)
                .tint(.red)
                .primaryAction()
                .controlSize(.large)
        }
    }

    private var canErase: Bool {
        !running && Erase.refusal(for: drive) == nil && Erase.confirms(typed, drive: drive)
    }

    private func erase() {
        started = Date()
        running = true
        store.format(drive, as: filesystem, label: label) { result in
            running = false
            dismiss()
            onFinished(result)
        }
    }

    /// Why this drive cannot be erased right now, and what to do about it.
    private struct Refusal: View {
        let text: String

        var body: some View {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                Text(text)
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
    }
}
