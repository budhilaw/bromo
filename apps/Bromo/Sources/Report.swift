import SwiftUI

/// What an operation had to say, and whether it went well.
///
/// The verdict is carried from the place that knows it. It used to be worked out in the view by
/// searching the words for "clean", so a rename that succeeded said "The drive is now called
/// Flashdrive.", matched nothing, and was drawn under a warning; and the two other banners in the
/// app guessed differently again, one of them putting a green seal on every failure. A verdict read
/// back out of prose is a verdict that moves the first time somebody rewords a sentence.
struct Report: Identifiable, Equatable {
    /// How an operation ended.
    enum Verdict {
        /// It did what was asked.
        case good
        /// It ran and found something worth showing, such as a check that came back with problems.
        case attention
        /// It could not be done.
        case failed
        /// Neither: something the person asked to see that turned out not to exist yet.
        case plain
    }

    let id = UUID()
    /// When it was made, which is what its time on screen is counted from.
    let born = Date()
    let verdict: Verdict
    /// The headline, in the words of the operation that ran rather than one phrase for everything.
    let title: String
    /// One sentence for somebody who has never heard of a cluster.
    let text: String
    /// What the tool itself said, kept for whoever asks to see it.
    let detail: String

    init(_ verdict: Verdict, _ title: String, _ text: String, detail: String = "") {
        self.verdict = verdict
        self.title = title
        self.text = text
        self.detail = detail
    }

    /// Built from what a privileged command returned, which is where most of these come from.
    ///
    /// A success is said in `silence`, the app's own sentence, and what the tool printed goes behind
    /// the details: a format prints the cluster of every system file, which is a log and not news.
    /// A failure keeps the tool's words in front, because the reason is the whole message.
    init(
        _ outcome: Privileged.Outcome, good: String, bad: String, silence: String,
        badly: Verdict = .failed
    ) {
        let said = outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
        verdict = outcome.succeeded ? .good : badly
        title = outcome.succeeded ? good : bad
        let lines = said.split(separator: "\n").map(String.init)
        if outcome.succeeded {
            text = silence
            detail = said == silence ? "" : said
        } else if lines.count > Self.readable {
            text = lines.last ?? Self.noReason
            detail = said
        } else {
            text = said.isEmpty ? Self.noReason : said
            detail = ""
        }
    }

    /// How many lines of a tool's own words still read as a message rather than as a log.
    private static let readable = 3

    /// Said when something failed without printing a reason, so the banner is never blank.
    static let noReason = "The tool gave no reason."

    var tint: Color {
        switch verdict {
        case .good: .green
        case .attention: .orange
        case .failed: .red
        case .plain: .secondary
        }
    }

    /// The glyph, bare. The filled circle version of each of these exists, which is what `symbol`
    /// leans on, so the two banner sizes stay the same four shapes.
    var glyph: String {
        switch verdict {
        case .good: "checkmark"
        case .attention: "exclamationmark"
        case .failed: "xmark"
        case .plain: "info"
        }
    }

    var symbol: String { "\(glyph).circle.fill" }
}

/// The banner that shows a report.
///
/// One of these, used everywhere a report is shown. There were three, which is how they came to
/// disagree with each other about what a successful rename looks like.
struct ReportBanner: View {
    let report: Report
    /// The menu bar panel's version, which is a strip rather than a card.
    var compact = false
    let dismiss: () -> Void

    @State private var showingDetail = false
    @State private var hovering = false

    /// How long good news stays before it clears itself.
    private static let lifetime: TimeInterval = 6

    var body: some View {
        content
            .onHover { hovering = $0 }
            // Only good news leaves by itself, and not from under somebody who is reading it.
            // Counted from the report's own clock and asked again, so a view rebuilt under it or a
            // pointer resting on it delays the leaving rather than cancelling it.
            .task(id: report.id) {
                guard report.verdict == .good else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(400))
                    if Task.isCancelled { return }
                    if showingDetail || hovering { continue }
                    if Date().timeIntervalSince(report.born) >= Self.lifetime {
                        dismiss()
                        return
                    }
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if compact {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: report.symbol)
                    .foregroundStyle(report.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.title)
                        .font(.system(size: 10.5, weight: .medium))
                    Text(report.text)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                close(size: 9)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(report.tint.opacity(0.08))
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle()
                        .fill(report.tint.opacity(0.15))
                        .frame(width: 34, height: 34)
                    Image(systemName: report.glyph)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(report.tint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.title)
                        .fontWeight(.semibold)
                    Text(report.text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !report.detail.isEmpty {
                        detailToggle
                        if showingDetail { detail }
                    }
                }
                close(size: 11)
            }
            .animation(.smooth(duration: 0.2), value: showingDetail)
        }
    }

    private var detailToggle: some View {
        Button {
            showingDetail.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(showingDetail ? "Hide details" : "Show details")
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(showingDetail ? 90 : 0))
            }
            .font(.caption.weight(.medium))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .padding(.top, 2)
    }

    /// The tool's own output, set as the log it is and kept from growing past a few lines.
    private var detail: some View {
        ScrollView {
            Text(report.detail)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(maxHeight: 150)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06)))
        .padding(.top, 4)
    }

    private func close(size: CGFloat) -> some View {
        Button(action: dismiss) {
            Image(systemName: "xmark")
                .font(.system(size: size, weight: .semibold))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Dismiss")
    }
}
