import SwiftUI

/// The detail pane: what one drive is, how full it is, and what came back from the last check.
///
/// The capacity ring carries the screen. A drive is mostly one number somebody wants at a glance,
/// and a number worth glancing at should be worth looking at.
///
/// Glass stays on the layer somebody operates. The ring, the figures and the properties are content
/// somebody reads, so they are drawn plainly; the action bar and the progress pill float above them
/// and are the two things here made of glass.
struct DriveDetail: View {
    let store: VolumeStore
    let volume: Volume
    @Binding var renaming: Bool
    let report: Report?
    let onDismissReport: () -> Void
    let onReport: (Report) -> Void

    var body: some View {
        ScrollView {
            // Two columns once there is room for them, rather than one narrow column with the rest
            // of a large screen left empty. The hero stays full width because it is the heading.
            ViewThatFits(in: .horizontal) {
                layout(columns: 2)
                layout(columns: 1)
            }
            .inGlassGroup()
            .padding(20)
            .frame(maxWidth: 1280)
            .frame(maxWidth: .infinity)
            // Switching drives moves rather than cutting, so it reads as the same screen showing
            // something else instead of a new screen appearing.
            .animation(.smooth(duration: 0.35), value: volume.device)
            .animation(.smooth(duration: 0.3), value: report)
            .darkScrollers()
        }
        .scrollBounceBehavior(.basedOnSize)
        .overlay(alignment: .bottom) {
            if let working = store.working {
                Working(what: working)
            }
        }
        .animation(.smooth(duration: 0.4), value: store.working)
    }

    /// The cards, in one column or two.
    ///
    /// Two columns need a width that fits them; `ViewThatFits` picks the two column version only
    /// when it does, so a narrow window keeps the single column without anything being measured by
    /// hand.
    @ViewBuilder
    private func layout(columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let report {
                card { ReportBanner(report: report, dismiss: onDismissReport) }
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            card { Hero(volume: volume, store: store, onReport: onReport) }
            // The panel is offered only where something can be done on it. A heading with nothing
            // under it reads as an interface that has lost its buttons rather than as a volume
            // this app has nothing to offer for.
            if columns == 2 {
                HStack(alignment: .top, spacing: 14) {
                    card { Properties(volume: volume) }
                        .frame(minWidth: 380)
                    if Manage.hasAnything(for: volume) {
                        card {
                            Manage(
                                store: store, volume: volume, renaming: $renaming,
                                onReport: onReport)
                        }
                        .frame(minWidth: 420)
                    }
                }
            } else {
                card { Properties(volume: volume) }
                if Manage.hasAnything(for: volume) {
                    card {
                        Manage(
                            store: store, volume: volume, renaming: $renaming, onReport: onReport)
                    }
                }
            }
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

    /// The drive, said once and said well.
    private struct Hero: View {
        let volume: Volume
        let store: VolumeStore
        let onReport: (Report) -> Void

        var body: some View {
            identity
        }

        /// The drive: how much room is left, what it is called, and the one verb it is waiting for.
        ///
        /// The free figure leads and the ring supports it. Space left is the question somebody
        /// opens a disk utility to answer, and a ring answers it in a shape that has to be
        /// interpreted; the number answers it in the words they would have used.
        private var identity: some View {
            HStack(alignment: .center, spacing: 28) {
                Ring(volume: volume)
                VStack(alignment: .leading, spacing: 10) {
                    headline
                    Badges(volume: volume)
                    // The verb this drive is waiting for, and the standing answer to the same
                    // question, side by side because they are the same decision made twice: once
                    // now, and once for every time the drive is plugged in.
                    //
                    // The switch drops under the button when the two no longer fit. No spacer in
                    // either arrangement: a spacer is happy at no width at all, so a row holding
                    // one always claims to fit and the wide arrangement would be chosen however
                    // narrow the window became.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 12) {
                            primary
                            onSight
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            primary
                            onSight
                        }
                    }
                    // Said here, beside the button that settles it. As an alert it arrived in front
                    // of whatever else was on screen and called a drive that reads fine a failure.
                    if volume.servedBy == .moduleReadOnly {
                        Text(
                            "This drive was unplugged without being ejected, so it is mounted "
                                + "read only. Its files can be copied off as it is.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        /// The drive's name, with how much room is left under it.
        ///
        /// The name takes the line because it answers the question asked when more than one drive
        /// is plugged in, which is "which of these am I looking at". The free figure is what the
        /// drive is for; it sits directly beneath, in the same breath.
        @ViewBuilder
        private var headline: some View {
            VStack(alignment: .leading, spacing: 1) {
                Text(volume.name)
                    .font(.system(size: 44, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                if let free = volume.freeBytes, volume.sizeBytes > 0 {
                    Text("\(humanBytes(free)) free")
                        .font(.system(size: 17, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }

        /// Set here rather than in the app's settings, because it is a fact about this drive and
        /// this is where the drive is.
        private var onSight: some View {
            OnSight(store: store, volume: volume)
        }

        @ViewBuilder
        private var primary: some View {
            if volume.servedBy == .moduleReadOnly {
                Button {
                    store.repair(volume) { onReport($0) }
                } label: {
                    Label("Repair and Mount for Writing", systemImage: "wrench.and.screwdriver")
                }
                .tint(.accentColor)
                .primaryAction()
                .controlSize(.large)
            } else if volume.isMountedByUs {
                Button {
                    store.reveal(volume)
                } label: {
                    Label("Open in Finder", systemImage: "folder")
                }
                .tint(.accentColor)
                .primaryAction()
                .controlSize(.large)
            } else if volume.isNTFS {
                Button {
                    store.mount(volume)
                } label: {
                    Label("Mount for Writing", systemImage: "externaldrive.badge.plus")
                }
                .tint(.accentColor)
                .primaryAction()
                .controlSize(.large)
            } else if volume.isMounted {
                // macOS already writes this one. Opening it is the only thing left to offer, and
                // offering to mount it would promise something this app would not be doing.
                Button {
                    store.reveal(volume)
                } label: {
                    Label("Open in Finder", systemImage: "folder")
                }
                .tint(.accentColor)
                .primaryAction()
                .controlSize(.large)
            }
        }
    }

    /// Whether this drive is mounted for writing the moment it is plugged in.
    ///
    /// Only offered for the drives this app can mount. On anything else the switch would be a
    /// promise about a drive nothing here will ever touch.
    private struct OnSight: View {
        let store: VolumeStore
        let volume: Volume

        var body: some View {
            if volume.isNTFS {
                Toggle(
                    isOn: Binding(
                        get: { store.mountsOnSight(volume) },
                        set: { store.setMountsOnSight($0, for: volume) })
                ) {
                    Text("Mount automatically")
                        .fontWeight(.medium)
                        .lineLimit(1)
                }
                .toggleStyle(.switch)
                // What it means, kept where it does not cost a second line.
                .help("Mounts this drive for writing every time it is plugged in")
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .fixedSize()
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.quaternary.opacity(0.5)))

                Toggle(
                    isOn: Binding(
                        get: { store.defersWrites(volume) },
                        set: { store.setDefersWrites($0, for: volume) })
                ) {
                    Text("Fast copying")
                        .fontWeight(.medium)
                        .lineLimit(1)
                }
                .toggleStyle(.switch)
                // The whole trade, in the place somebody turning it on will read it.
                .help(
                    "Copies thousands of small files in minutes rather than hours, by not waiting "
                        + "for each one to reach the drive. Always eject before unplugging: pulling "
                        + "the drive mid-copy loses more than it otherwise would. Takes effect the "
                        + "next time the drive is mounted.")
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .fixedSize()
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.quaternary.opacity(0.5)))
            }
        }
    }

    /// What the drive is and what may be done with it, as chips rather than a sentence.
    private struct Badges: View {
        let volume: Volume

        var body: some View {
            HStack(spacing: 6) {
                Chip(text: volume.filesystem.isEmpty ? "Unknown" : volume.filesystem, tone: .plain)
                if volume.isReadOnly {
                    Chip(text: "Read only", tone: .plain)
                } else if volume.isMounted {
                    Chip(text: "Writable", tone: .good)
                } else {
                    Chip(text: "Not mounted", tone: .plain)
                }
                if volume.removable {
                    Chip(text: "Removable", tone: .plain)
                }
            }
            // A chip says one word. Offered less room than the word needs it would wrap inside the
            // capsule and set the word down one letter per line, which is how a narrow window turned
            // "Removable" into a column of letters.
            .fixedSize()
        }

        /// One small label. Tinted only where the tint means something.
        struct Chip: View {
            enum Tone { case plain, good }
            let text: String
            let tone: Tone

            var body: some View {
                Text(text)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(tone == .good ? AnyShapeStyle(.tint.opacity(0.16))
                            : AnyShapeStyle(.quaternary)))
                    .foregroundStyle(tone == .good ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
        }
    }

    /// How full the drive is, drawn as a ring that fills when it appears.
    ///
    /// The ring is a measurement, so it animates to its value once rather than continuously: motion
    /// that never settles is motion that says nothing.
    private struct Ring: View {
        let volume: Volume
        @State private var shown: Double = 0

        private var fraction: Double {
            guard let free = volume.freeBytes, volume.sizeBytes > 0 else { return 0 }
            let used = max(0, volume.sizeBytes - free)
            return min(1, Double(used) / Double(volume.sizeBytes))
        }

        private var measured: Bool { volume.freeBytes != nil && volume.sizeBytes > 0 }

        var body: some View {
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.10), lineWidth: 11)
                Circle()
                    .trim(from: 0, to: shown)
                    .stroke(
                        AngularGradient(
                            colors: [.accentColor.opacity(0.65), .accentColor],
                            center: .center, startAngle: .degrees(0), endAngle: .degrees(360)),
                        style: StrokeStyle(lineWidth: 11, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 1) {
                    if measured {
                        Text("\(Int(shown * 100))%")
                            .font(.system(size: 24, weight: .semibold, design: .rounded))
                            .contentTransition(.numericText(value: shown))
                            .monospacedDigit()
                        Text("used")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        // Free space needs a mount to measure. A ring drawn at nothing would be a
                        // picture of an empty drive, which is a different claim from not knowing.
                        Image(systemName: "externaldrive")
                            .font(.system(size: 18))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 104, height: 104)
            .onAppear { fill() }
            .onChange(of: volume.device) { _, _ in
                shown = 0
                fill()
            }
            .onChange(of: fraction) { _, _ in fill() }
            .accessibilityElement()
            .accessibilityLabel("Capacity used")
            .accessibilityValue(measured ? "\(Int(fraction * 100)) percent" : "Not measured")
        }

        private func fill() {
            withAnimation(.smooth(duration: 0.7)) { shown = fraction }
        }
    }

    /// The figures behind the ring, and everything else worth knowing.
    private struct Properties: View {
        let volume: Volume

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                if let free = volume.freeBytes, volume.sizeBytes > 0 {
                    HStack(spacing: 20) {
                        Figure(
                            label: "Used", value: humanBytes(max(0, volume.sizeBytes - free)),
                            tone: .tint)
                        Figure(label: "Free", value: humanBytes(free), tone: .secondary)
                        Figure(
                            label: "Capacity", value: humanBytes(volume.sizeBytes), tone: .secondary)
                    }
                    Bar(
                        fraction: Double(max(0, volume.sizeBytes - free))
                            / Double(volume.sizeBytes), device: volume.device)
                }
                Divider()
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 9)
                {
                    ForEach(rows, id: \.0) { row in
                        GridRow {
                            Text(row.0)
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.leading)
                            Text(row.1)
                                .textSelection(.enabled)
                        }
                    }
                }
                .font(.callout)
            }
        }

        /// How full the drive is, as a length beside the figures that say it in bytes.
        ///
        /// A drive with a little on it still shows a little rather than nothing: a bar drawn to
        /// scale for 21 MB of 61 GB is a fraction of a pixel, which is a picture of an empty drive
        /// and not of one with something on it.
        struct Bar: View {
            let fraction: Double
            /// Redrawn from empty when the drive changes, so the fill belongs to what is shown.
            let device: String

            private static let height: CGFloat = 9
            private static let leastVisible: CGFloat = 6

            @State private var shown: Double = 0

            var body: some View {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.quaternary)
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [.accentColor.opacity(0.65), .accentColor],
                                    startPoint: .leading, endPoint: .trailing)
                            )
                            .frame(width: width(across: geometry.size.width))
                    }
                }
                .frame(height: Self.height)
                .onAppear { fill() }
                .onChange(of: device) { _, _ in
                    shown = 0
                    fill()
                }
                .onChange(of: fraction) { _, _ in fill() }
                .accessibilityElement()
                .accessibilityLabel("Capacity used")
                .accessibilityValue("\(Int(fraction * 100)) percent")
            }

            private func width(across total: CGFloat) -> CGFloat {
                let drawn = total * CGFloat(min(1, max(0, shown)))
                if shown <= 0 { return 0 }
                return min(total, max(Self.leastVisible, drawn))
            }

            private func fill() {
                withAnimation(.smooth(duration: 0.7)) { shown = fraction }
            }
        }

        /// One number, said larger than its label.
        struct Figure: View {
            enum Tone { case tint, secondary }
            let label: String
            let value: String
            let tone: Tone

            var body: some View {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(value)
                        .font(.system(.title3, design: .rounded).weight(.medium))
                        .foregroundStyle(tone == .tint ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                }
            }
        }

        private var rows: [(String, String)] {
            var rows = [
                ("Device", volume.device),
                ("File system", volume.filesystem.isEmpty ? "Unknown" : volume.filesystem),
                ("Connection", volume.busProtocol.isEmpty ? "Unknown" : volume.busProtocol),
            ]
            if !volume.mediaName.isEmpty { rows.append(("Media", volume.mediaName)) }
            if !volume.smartStatus.isEmpty { rows.append(("S.M.A.R.T.", volume.smartStatus)) }
            rows.append(("Mounted at", volume.mountPoint ?? "Not mounted"))
            return rows
        }
    }

    /// The things somebody can do to a drive, each said in words.
    ///
    /// A row of unlabelled glyphs in a toolbar asks the person to already know what a wrench does to
    /// their photographs. These have names and a line saying what happens, and the one that destroys
    /// everything says so and is coloured accordingly.
    private struct Manage: View {
        let store: VolumeStore
        let volume: Volume
        @Binding var renaming: Bool
        let onReport: (Report) -> Void

        /// Whether this volume has anything under the heading, which decides whether it is drawn.
        ///
        /// Kept beside the actions rather than in the caller, because the answer has to change in
        /// the same edit that adds or removes one of them.
        static func hasAnything(for volume: Volume) -> Bool {
            volume.isMountedByUs || volume.isNTFS
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text("Manage")
                    .font(.headline)
                    .padding(.bottom, 6)

                if volume.isMountedByUs {
                    Action(
                        title: "Eject", detail: "Finish writing and release the drive safely.",
                        icon: "eject", tone: .normal
                    ) { store.unmount(volume) }
                    Divider()
                }
                // Renaming, checking and repairing all go through this project's own reader, which
                // only reads NTFS. Offering them on a FAT32 stick would be offering to do something
                // nothing here can do.
                if volume.isNTFS {
                    Action(
                        title: "Rename", detail: "Change the name the Finder shows for this drive.",
                        icon: "pencil", tone: .normal
                    ) { renaming = true }
                    Divider()
                    Action(
                        title: "First Aid",
                        detail: "Look over the drive's structure. Nothing is changed.",
                        icon: "magnifyingglass", tone: .normal
                    ) { store.check(volume) { onReport($0) } }
                    Divider()
                    Action(
                        title: "Repair",
                        detail: "Put right the damage that has one right answer.",
                        icon: "wrench.and.screwdriver", tone: .normal
                    ) { store.repair(volume) { onReport($0) } }
                    Divider()
                }
                // Erasing and making installation media are not here. Both lay a new partition
                // table over the whole drive, so both live on the drive, and offering them under the
                // name of one volume was the interface promising to touch only that volume.
            }
        }

        /// One named thing somebody can do, with the sentence that says what it does.
        struct Action: View {
            enum Tone { case normal, destructive }
            let title: String
            let detail: String
            let icon: String
            let tone: Tone
            let run: () -> Void

            @State private var hovering = false

            var body: some View {
                Button(action: run) {
                    HStack(spacing: 12) {
                        Image(systemName: icon)
                            .font(.system(size: 15))
                            .frame(width: 22)
                            .foregroundStyle(
                                tone == .destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.tint))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title)
                                .fontWeight(.medium)
                                .foregroundStyle(
                                    tone == .destructive ? AnyShapeStyle(.red)
                                        : AnyShapeStyle(.primary))
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .opacity(hovering ? 1 : 0.35)
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityHint(detail)
                .onHover { hovering = $0 }
                .animation(.smooth(duration: 0.15), value: hovering)
            }
        }
    }

    /// The progress pill, which floats over the content while something runs.
    ///
    /// Operated layer rather than content, which is why this one is glass.
    private struct Working: View {
        let what: String

        var body: some View {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(what).font(.callout)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .floatingSurface(cornerRadius: 22)
            .inGlassGroup()
            .padding(.bottom, 22)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// What fills the detail pane when no drive is chosen.
struct NoDriveSelected: View {
    let hasDrives: Bool

    var body: some View {
        VStack(spacing: 16) {
            Mark(size: 88)
                .shadow(color: .black.opacity(0.22), radius: 10, y: 5)
                .opacity(0.9)
            VStack(spacing: 6) {
                Text(hasDrives ? "No Drive Selected" : "Bromo")
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                Text(
                    hasDrives
                        ? "Choose a drive on the left to see what it is."
                        : "Plug in a drive and it appears here, whatever it is formatted as."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
