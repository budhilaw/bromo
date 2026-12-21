import SwiftUI

/// Entering a licence, seeing what it grants, and giving the seat back.
///
/// Written to be read by somebody who has not bought anything yet, so the first thing it says is
/// what they already have rather than what they are missing. Everything Bromo does with NTFS is
/// free and stays free; Pro is separate capability. A window that implies the driver is crippled
/// would be describing a different product.
struct LicenceSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var typed = ""
    @State private var working = false
    @State private var problem: String?
    @State private var note: String?

    /// What is licensed, read from the one place that holds it rather than copied here.
    ///
    /// A sheet with its own copy is a sheet that can say Pro while the window behind it says Free,
    /// which is exactly what it did: activating wrote the licence and told nobody.
    private var pro = Pro.shared

    /// Shorthand, so the body reads the same as it did when this was local state.
    private var state: LicenceStore.State { pro.state }

    /// Where the keyboard starts: the field when there is a key to type, Done when there is not.
    ///
    /// Left to itself SwiftUI takes the first thing that can hold focus, which once a licence is in
    /// force is the button that copies the key, and the sheet opens with a ring drawn around it.
    @FocusState private var focus: Control?

    /// The things that can hold focus in this sheet.
    private enum Control: Hashable { case key, done }

    var body: some View {
        VStack(spacing: 0) {
            banner
            VStack(alignment: .leading, spacing: 16) {
                if state.isPro {
                    held
                } else {
                    offer
                    entry
                }
                if let problem {
                    notice(problem, icon: "exclamationmark.circle.fill", tint: .orange)
                }
                if let note {
                    notice(note, icon: "checkmark.circle.fill", tint: .green)
                }
                buttons
            }
            .padding(24)
        }
        .frame(width: 480)
        .background(Backdrop().opacity(0.5))
        .defaultFocus($focus, state.isPro ? .done : .key)
        .task { pro.refresh() }
    }

    /// The badge and the sentence under it, which is the first thing anybody reads.
    private var banner: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: state.isPro
                                ? [Color.accentColor.opacity(0.30), Color.purple.opacity(0.22)]
                                : [Color.secondary.opacity(0.18), Color.secondary.opacity(0.08)],
                            startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .frame(width: 62, height: 62)
                Image(systemName: state.isPro ? "checkmark.seal.fill" : "sparkles")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(state.isPro ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            Text("Bromo Pro")
                .font(.system(size: 21, weight: .semibold, design: .rounded))
            Text(summary)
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

    /// What the person has, said plainly.
    private var summary: String {
        switch state {
        case .free:
            "Everything Bromo does with NTFS is free and stays free. Pro adds the rest."
        case .pro(let entitlement):
            "Active on this Mac until \(Self.day.string(from: entitlement.expires)). It renews itself."
        case .proOffline(_, let until):
            "Active, but Bromo has not reached the licence server lately. It keeps working until "
                + "\(Self.day.string(from: until))."
        case .refused(let refusal):
            Self.say(refusal)
        }
    }

    /// What Pro is, listed rather than described, so a price has something to sit against.
    private var offer: some View {
        VStack(spacing: 0) {
            ForEach(Array(Self.extras.enumerated()), id: \.offset) { index, extra in
                HStack(spacing: 12) {
                    Image(systemName: extra.symbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.tint)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(extra.name).font(.callout.weight(.medium))
                        Text(extra.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 9)
                .padding(.horizontal, 12)
                if index < Self.extras.count - 1 {
                    Divider().padding(.leading, 48)
                }
            }
        }
        .floatingSurface()
    }

    /// Where a key is typed.
    private var entry: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Already bought it?")
                .font(.callout.weight(.medium))
            HStack(spacing: 10) {
                TextField("BROMO-XXXXX-XXXXX-XXXXX-XXXXX", text: $typed)
                    .textFieldStyle(.plain)
                    .font(.system(.body, design: .monospaced))
                    .disabled(working)
                    .focused($focus, equals: .key)
                    .inputSurface(focused: focus == .key)
                    .onSubmit { if LicenceKey(typed) != nil { activate() } }
                Button(working ? "Activating…" : "Activate") { activate() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(working || LicenceKey(typed) == nil)
            }
            // Said while they type rather than after they press. A key is twenty five characters,
            // and finding out at the end that one of them is wrong helps nobody.
            if !typed.isEmpty && LicenceKey(typed) == nil {
                Label("That is not a complete key yet.", systemImage: "keyboard")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// What is shown once a licence is in force.
    private var held: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let key = LicenceStore.heldKey() {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.tint)
                        .frame(width: 20)
                    Text(key.formatted)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(key.formatted, forType: .string)
                        note = "Copied."
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy the licence key")
                }
                .padding(.vertical, 11)
                .padding(.horizontal, 12)
                .floatingSurface()
            }

            HStack(spacing: 12) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.pink)
                    .frame(width: 20)
                Text(Self.gratitude)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 11)
            .padding(.horizontal, 12)
            .background(
                Color.pink.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Button("Deactivate This Mac") { deactivate() }
                    .disabled(working)
                Text(
                    "Frees the seat so you can use it on another Mac. Pro stops here. Nothing else "
                        + "changes and no files are touched."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 12) {
            if working { ProgressView().controlSize(.small) }
            if !state.isPro {
                Link("See what Pro costs", destination: URL(string: "https://bromo.budhilaw.com/pro")!)
                    .font(.callout)
                    // As in the about window: a link takes focus below where it can be directed
                    // away, and the sheet would open with a ring around it rather than on the field
                    // somebody is about to type into.
                    .focusable(false)
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .focused($focus, equals: .done)
        }
    }

    private func notice(_ text: String, icon: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func activate() {
        guard let key = LicenceKey(typed) else { return }
        working = true
        problem = nil
        note = nil
        Task {
            let outcome = await Activation.claim(key)
            await MainActor.run {
                working = false
                switch outcome {
                case .success:
                    pro.refresh()
                    note = Self.welcome
                    typed = ""
                case .failure(let failure):
                    problem = Self.say(failure)
                }
            }
        }
    }

    private func deactivate() {
        guard let key = LicenceStore.heldKey() else { return }
        working = true
        problem = nil
        note = nil
        Task {
            // The seat is released first and the local copy cleared afterwards, but the local copy
            // is cleared either way: somebody whose network refuses to reach the server must still
            // be able to take Pro off a Mac they are selling.
            let outcome = await Activation.deactivate(key)
            await MainActor.run {
                LicenceStore.clear()
                working = false
                pro.refresh()
                switch outcome {
                case .success:
                    note = "This Mac no longer uses a seat."
                case .failure:
                    problem =
                        "Pro is off on this Mac, but the server could not be told, so the seat may "
                        + "still count as used. It is released automatically, or write in and it "
                        + "will be freed."
                }
            }
        }
    }

    /// What Pro adds. None of it is built yet; the names are here so the list is honest about what
    /// is being sold rather than vague about it.
    private static let extras: [(symbol: String, name: String, detail: String)] = [
        ("lock.shield.fill", "BitLocker volumes", "Open drives Windows has encrypted."),
        ("externaldrive.fill.badge.timemachine", "Backup and clone", "Copy a whole drive, or put one back."),
        ("clock.arrow.circlepath", "Scheduled checks", "Bromo verifies your drives on its own."),
        ("envelope.fill", "Support", "Write in and reach the person who wrote it."),
    ]

    /// Said once, the moment a licence is accepted.
    static let welcome = "Pro is active on this Mac. Thank you for buying Bromo."

    /// Said every time this window is opened, not only on the day it was bought.
    static let gratitude =
        "Thank you for buying Bromo. It is made by one person, and your licence pays for the work."

    /// What a refusal means, in words somebody can act on.
    static func say(_ refusal: Entitlement.Refusal) -> String {
        switch refusal {
        case .malformed, .badSignature:
            "The stored licence is damaged. Enter the key again to put it right."
        case .wrongVersion:
            "This licence was issued for a newer version of Bromo. Updating should settle it."
        case .forAnotherMachine:
            "This licence was activated on a different Mac. Enter the key again to claim a seat here."
        case .forAnotherKey:
            "The stored licence does not match the key. Enter the key again."
        case .expired(let on):
            "The licence stopped renewing on \(day.string(from: on)). Enter the key again, or "
                + "check whether the subscription is still running."
        }
    }

    /// What a failed activation means.
    static func say(_ failure: Activation.Failure) -> String {
        switch failure {
        case .unidentifiableMachine:
            "Bromo could not read this Mac's hardware identifier, so it cannot claim a seat."
        case .unreachable(let why):
            "Could not reach the licence server: \(why)"
        case .refused(let message):
            message
        case .noSeatsLeft(let used, let total):
            "This licence is already active on \(used) of \(total) Macs. Deactivate one of them, "
                + "or ask for more seats."
        case .unreadable:
            "The licence server sent something this version of Bromo could not read."
        case .notTrusted(let refusal):
            "The licence that came back did not check out: \(say(refusal))"
        }
    }

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()
}
