import SwiftUI

/// What stands in front of the drive list while the file system extension is switched off.
///
/// Without the extension every NTFS drive is read only, and macOS switches it off again each time
/// the app is replaced, so this is met after every update and not once. It shows the rows a person
/// has to find in System Settings, because the switch is three levels down behind an info button and
/// a second switch with a likelier name does nothing. It watches for the switch and leaves by itself.
struct ExtensionGate: View {
    let store: VolumeStore
    /// True when the extension was on before, which is what an update leaves behind.
    let afterUpdate: Bool
    let onDone: () -> Void
    let onSkip: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var opened = false
    @State private var leaving = false

    /// Asked on a timer while this screen is up, so returning from System Settings is enough.
    private let tick = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    private var isOn: Bool { store.module == .ready }

    var body: some View {
        HStack(alignment: .center, spacing: 36) {
            words
                .frame(width: 330, alignment: .leading)
            path
                .frame(width: 380)
        }
        .padding(36)
        .glassPanel(cornerRadius: 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(tick) { _ in store.readModule() }
        .onChange(of: isOn, initial: true) { _, on in
            guard on, !leaving else { return }
            leaving = true
            // Long enough to see the switch land, which is the only confirmation there is.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { onDone() }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: isOn)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 18) {
            Mark(size: 64)
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
            VStack(alignment: .leading, spacing: 8) {
                Text(afterUpdate ? "Turn NTFS writing back on" : "Turn on NTFS writing")
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .fixedSize(horizontal: false, vertical: true)
                Text(
                    afterUpdate
                        ? "macOS switches Bromo's file system extension off every time the app is "
                            + "updated. Your NTFS drives are read only until it is on again."
                        : "Bromo writes to NTFS drives through a file system extension, and macOS "
                            + "keeps it off until you switch it on. Until then your drives are "
                            + "read only."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                opened = true
                Module.openSystemSettings()
            } label: {
                Label("Open Login Items & Extensions", systemImage: "arrow.up.forward.app")
                    .frame(maxWidth: .infinity)
            }
            .tint(.accentColor)
            .primaryAction()
            .controlSize(.large)
            .disabled(isOn)
            status
            Button("Keep my drives read only for now", action: onSkip)
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(.secondary)
                .opacity(isOn ? 0 : 1)
        }
    }

    /// What the app can see of the switch at this moment.
    private var status: some View {
        HStack(spacing: 9) {
            if isOn {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("NTFS writing is on")
            } else {
                ProgressView().controlSize(.small)
                Text(opened ? "Watching for the switch" : "This screen closes when the switch is on")
            }
        }
        .font(.callout)
        .foregroundStyle(isOn ? .primary : .secondary)
        .frame(height: 20)
        .accessibilityElement(children: .combine)
    }

    /// The rows to follow in System Settings, drawn in the order they are met.
    private var path: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("In System Settings")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 0) {
                Row(number: 1, title: "General", detail: "then Login Items & Extensions") {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                Divider().padding(.leading, 46)
                Row(number: 2, title: "File System Extensions", detail: "press the info button") {
                    Image(systemName: "info.circle")
                        .font(.system(size: 17))
                        .foregroundStyle(.tint)
                }
                Divider().padding(.leading, 46)
                Row(number: 3, title: "NTFS", detail: "the one from Bromo") {
                    Switch(on: isOn)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.quaternary.opacity(0.5)))
            Text(
                "Bromo also has a switch named FSKit Modules under Extensions. It does nothing on "
                    + "this version of macOS, so use the one behind the info button."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One row of the settings list, with where it comes in the order.
    private struct Row<Trailing: View>: View {
        let number: Int
        let title: String
        let detail: String
        @ViewBuilder let trailing: Trailing

        var body: some View {
            HStack(spacing: 12) {
                Text("\(number)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tint)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(.tint.opacity(0.15)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium))
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, 12)
            .frame(height: 56)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Step \(number): \(title), \(detail)")
        }
    }

    /// The system's switch as it stands, so the drawing changes when the real one does.
    private struct Switch: View {
        let on: Bool

        var body: some View {
            Capsule()
                .fill(on ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
                .frame(width: 40, height: 24)
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle()
                        .fill(.white)
                        .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                        .padding(2)
                }
                .overlay(Capsule().strokeBorder(.tint.opacity(on ? 0 : 0.9), lineWidth: 1.5).padding(-3))
                .accessibilityLabel(on ? "Switched on" : "Switched off")
        }
    }
}
