import SwiftUI

/// What Bromo is, who made it, and what it is running on.
///
/// The stock About panel shows a name, a version and a copyright line, which is what every
/// application that never thought about it shows. This says the things somebody actually opens it
/// for: whether their licence is in force, what is serving their drives, and where to write.
struct AboutSheet: View {
    @Environment(\.dismiss) private var dismiss

    /// So the licence line changes the moment a key is entered, without reopening this.
    private var pro = Pro.shared

    /// Where the keyboard starts.
    ///
    /// Without this, SwiftUI focuses the first thing that can take focus, which is the website link,
    /// and the window opens with a focus ring drawn around a link nobody was looking at. Done is
    /// both the last control and the default button, so the ring there reads as the button being
    /// ready rather than as something having gone wrong.
    @FocusState private var focus: Control?

    /// The things that can hold focus in this window.
    private enum Control: Hashable { case done }

    var body: some View {
        VStack(spacing: 0) {
            banner
            VStack(spacing: 12) {
                facts
                links
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 22)
        }
        .frame(width: 400)
        .background(Backdrop().opacity(0.5))
        .defaultFocus($focus, .done)
        .task { pro.refresh() }
    }

    private var banner: some View {
        VStack(spacing: 12) {
            Mark(size: 88)
                .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            VStack(spacing: 3) {
                Text("Bromo")
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                Text("NTFS for the Mac, written from scratch.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if pro.isActive {
                Label("Pro", systemImage: "checkmark.seal.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(Color.accentColor.opacity(0.14)))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 28)
        .padding(.bottom, 20)
    }

    /// Version, author, and what is mounting drives. The last one is the part people come here for
    /// when something is not working.
    private var facts: some View {
        VStack(spacing: 0) {
            row("Version", Self.version)
            Divider().padding(.leading, 14)
            row("Made by", "Ericsson Budhilaw")
            Divider().padding(.leading, 14)
            row("Licence", pro.isActive ? "Pro" : "Free")
        }
        .floatingSurface()
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.callout)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var links: some View {
        HStack(spacing: 10) {
            // Not focusable, and not for cosmetic reasons alone. A SwiftUI link takes first
            // responder below the level `defaultFocus` reaches, so the window opened with a focus
            // ring drawn around Website and no amount of directing focus elsewhere moved it. Apple's
            // own About panels do not make their links tab stops either; the mouse and VoiceOver
            // both still reach these.
            Link(destination: URL(string: "https://bromo.budhilaw.com")!) {
                Label("Website", systemImage: "safari")
            }
            .focusable(false)
            Link(destination: URL(string: "mailto:ericsson@budhilaw.com")!) {
                Label("Write in", systemImage: "envelope")
            }
            .focusable(false)
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .focused($focus, equals: .done)
        }
        .font(.callout)
    }

    /// The version and build, which differ once there is more than one build of a version.
    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        switch (short, build) {
        case let (version?, build?) where version != build: return "\(version) (\(build))"
        case let (version?, _): return version
        default: return "unknown"
        }
    }
}

/// Replaces the stock About item so it opens Bromo's own window.
///
/// A `Commands` structure rather than a closure in `.commands`, because opening a window needs the
/// environment and only a view or a commands type has one.
struct AboutCommand: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Bromo") { openWindow(id: NtfsApp.aboutWindow) }
        }
    }
}
