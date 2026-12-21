import SwiftUI
import UniformTypeIdentifiers

/// Turning a drive into Windows installation media, and the gate in front of it.
///
/// The same gate as erasing, because this is erasing: the drive is repartitioned before a byte of
/// the image is written. What is different is that the image is opened and read first, so the drive
/// is only destroyed once there is something worth destroying it for.
struct MediaSheet: View {
    let store: VolumeStore
    let drive: Drive
    let onFinished: (Report) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var source: Media.Source?
    @State private var typed: String = ""
    @State private var reading = false
    @State private var running = false
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            banner
            VStack(alignment: .leading, spacing: 18) {
                if running {
                    progress
                } else {
                    target
                    image
                    if let refusal = refusal {
                        Refusal(text: refusal)
                    } else if source != nil {
                        confirmation
                    }
                }
                buttons
            }
            .padding(24)
        }
        .frame(width: 480)
        .background(Backdrop().opacity(0.5))
        // The image stays attached for as long as the sheet is open, and is let go the moment it
        // closes. A build detaches it itself, which is why nothing is detached while one is running.
        .onDisappear {
            if !running, let attached = source { Media.detach(attached.mountPoint) }
        }
    }

    /// The warning, said before anything else.
    private var banner: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(.red.opacity(0.15))
                    .frame(width: 56, height: 56)
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.red)
            }
            Text("Make “\(drive.name)” a Windows Installer?")
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .multilineTextAlignment(.center)
            Text(
                "The drive is repartitioned and everything on it is deleted permanently. "
                    + "This cannot be undone."
            )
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
    ///
    /// The whole drive, not the volume showing in the list. The whole drive is what is about to be
    /// repartitioned, and naming the volume instead would show a size and a model that belong to
    /// one partition of what is being erased.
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

    /// The image to write, and what was found inside it.
    private var image: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Windows Image")
                Spacer()
                Button(source == nil ? "Choose ISO…" : "Change…", action: choose)
                    .disabled(reading)
            }
            if reading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Opening the image…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let found = source {
                Divider()
                Row(label: found.name, detail: humanBytes(found.sizeBytes), good: true)
                Row(
                    label: (found.installImage as NSString).lastPathComponent,
                    detail: installDetail(for: found),
                    good: true)
                Row(label: "Drive layout", detail: layoutDetail(for: found), good: true)
            } else if let problem = problem {
                Divider()
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .glassPanel(cornerRadius: 12)
    }

    /// One fact about the chosen image.
    private struct Row: View {
        let label: String
        let detail: String
        let good: Bool

        var body: some View {
            HStack(spacing: 8) {
                Image(systemName: good ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(good ? .green : .red)
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// What is being done now, while it is being done.
    private var progress: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(store.mediaProgress?.step ?? "Working")
                .fontWeight(.medium)
            ProgressView(value: store.mediaProgress?.fraction ?? 0)
                .progressViewStyle(.linear)
            Text(store.mediaProgress?.detail ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(
                stoppable
                    ? "Leave the drive plugged in until this finishes."
                    : "Leave the drive plugged in. This part cannot be stopped once it has started."
            )
            .font(.caption)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassPanel(cornerRadius: 12)
    }

    /// The gate: the drive's own name, typed out.
    ///
    /// Said as copying rather than as typing, and answered when it is got wrong. A field under a
    /// sheet with no other text field in it reads as somewhere to name the drive, and a Create
    /// button that goes dead without saying why leaves nowhere to find out.
    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text("To confirm, copy the drive's current name")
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
            .animation(.smooth(duration: 0.2), value: typed)
            if !typed.isEmpty, !Erase.confirms(typed, drive: drive) {
                Text(
                    "That is not this drive's name. This is not where the installer is named — "
                        + "type \(drive.name) exactly.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button(running ? "Stop" : "Cancel", action: leave)
                .keyboardShortcut(.cancelAction)
                .secondaryAction()
                .controlSize(.large)
                .disabled(running && !stoppable)
            if !running {
                Button("Create", action: create)
                    .disabled(!canCreate)
                    .tint(.red)
                    .primaryAction()
                    .controlSize(.large)
            }
        }
    }

    /// What the install image inside the chosen image amounts to, in one line.
    private func installDetail(for found: Media.Source) -> String {
        switch found.layout {
        case .fat32(let splitting) where splitting:
            "\(humanBytes(found.installBytes)) · split into parts for FAT32"
        default:
            humanBytes(found.installBytes)
        }
    }

    /// Which layout this image forces, and why when it is not the simple one.
    ///
    /// Said before the drive is touched, because the two layouts are not the same thing to be
    /// handed: one partition every firmware reads by itself, or two and a boot loader.
    private func layoutDetail(for found: Media.Source) -> String {
        switch found.layout {
        case .fat32:
            "FAT32, one partition"
        case .ntfs:
            "NTFS, with a boot loader · \(found.splitProblem ?? "too large for FAT32")"
        }
    }

    /// Whether what is happening now can be stopped between one file and the next.
    private var stoppable: Bool {
        store.mediaProgress?.stoppable ?? true
    }

    /// Why this drive cannot be used right now, or nothing when it can.
    private var refusal: String? {
        guard let found = source else { return nil }
        return Media.refusal(for: drive, imageBytes: found.sizeBytes)?.reason
    }

    private var canCreate: Bool {
        !reading && !running && source != nil && refusal == nil
            && Erase.confirms(typed, drive: drive)
    }

    /// Ask for the image, then look inside it before saying anything about it.
    private func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose the Windows installation image to write."
        panel.prompt = "Choose"
        if let iso = UTType(filenameExtension: "iso") {
            panel.allowedContentTypes = [iso]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }

        if let attached = source {
            Media.detach(attached.mountPoint)
            source = nil
        }
        problem = nil
        reading = true
        let path = url.path
        let tool = Driver.executable
        // Attaching an image reads it, which on a slow disk takes long enough to freeze a window.
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Media.inspect(path, tool: tool)
            DispatchQueue.main.async {
                reading = false
                switch outcome {
                case .success(let found):
                    source = found
                case .failure(let failure):
                    problem = failure.reason
                }
            }
        }
    }

    private func create() {
        guard let found = source else { return }
        running = true
        store.createWindowsMedia(drive, from: found) { result in
            // Let go of it here rather than when the sheet closes: the build detaches the image
            // itself, and a second detach on the way out would be asking about something gone.
            source = nil
            running = false
            dismiss()
            onFinished(result)
        }
    }

    /// Cancel, which while a build is running means stopping it rather than closing the sheet.
    private func leave() {
        if running {
            store.cancelWindowsMedia()
            return
        }
        dismiss()
    }

    /// Why this drive cannot be used, and what to do about it.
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
