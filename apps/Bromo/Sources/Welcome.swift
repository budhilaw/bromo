import SwiftUI

/// What the app shows before it can do anything.
///
/// Reading a raw disk needs Full Disk Access, and macOS grants it only in System Settings: there is
/// no prompt an app can raise. An app that discovers this when somebody presses Mount fails with a
/// permission error naming nothing they can act on, which is what happened here for a long time.
///
/// So the app says it first. This screen stands in front of the drive list until the permission is
/// there, explains what it is for, opens the right settings pane, and notices by itself when it has
/// been granted.
struct Welcome: View {
    let onGranted: () -> Void

    @State private var checking = false
    @State private var opened = false

    /// Checked on a timer while this screen is up, so returning from System Settings is enough.
    private let tick = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 22) {
                mark
                words
                steps
                buttons
            }
            .padding(34)
            .frame(maxWidth: 520)
            .glassPanel(cornerRadius: 22)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(tick) { _ in
            // Granting the permission does not restart the app, so the app watches for it instead
            // of asking somebody to quit and come back.
            if Privileged.hasFullDiskAccess { onGranted() }
        }
    }

    /// The app's own mark, with the one thing this screen is about badged onto it.
    private var mark: some View {
        Mark(size: 78)
            .shadow(color: .black.opacity(0.25), radius: 9, y: 4)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.orange))
                    .background(Circle().fill(.background).padding(-3))
                    .offset(x: 8, y: 6)
            }
    }

    private var words: some View {
        VStack(spacing: 8) {
            Text("One permission to set up")
                .font(.system(size: 24, weight: .semibold, design: .rounded))
            Text(
                "Bromo reads and writes drives directly, which macOS only allows apps you have "
                    + "given Full Disk Access. It cannot ask for this in a prompt, so it has to be "
                    + "switched on once in System Settings."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 12) {
            Step(number: 1, text: "Open Privacy & Security, then Full Disk Access.")
            Step(number: 2, text: "Switch Bromo on. Add it with + if it is not listed.")
            Step(
                number: 3,
                text: "If macOS offers to quit Bromo, choose Later. This screen goes away by "
                    + "itself once the switch is on.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.5)))
    }

    private var buttons: some View {
        VStack(spacing: 10) {
            Button {
                opened = true
                open()
            } label: {
                Label("Open System Settings", systemImage: "arrow.up.forward.app")
                    .frame(maxWidth: .infinity)
            }
            .tint(.accentColor)
            .primaryAction()
            .controlSize(.large)

            Button {
                checking = true
                // Read straight away, then let the timer carry on watching.
                if Privileged.hasFullDiskAccess { onGranted() }
                checking = false
            } label: {
                if checking {
                    ProgressView().controlSize(.small)
                } else {
                    Text(opened ? "I have switched it on" : "Check again")
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .font(.callout)
        }
    }

    private func open() {
        // The exact pane, rather than the top of System Settings with a note about where to go.
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
        if let url = URL(string: pane) {
            NSWorkspace.shared.open(url)
        }
    }

    /// One numbered instruction.
    private struct Step: View {
        let number: Int
        let text: String

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 11) {
                Text("\(number)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tint)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(.tint.opacity(0.15)))
                Text(text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }
}
