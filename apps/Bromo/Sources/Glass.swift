import AppKit
import SwiftUI

/// The Liquid Glass material, and the one place that knows it might not be there.
///
/// macOS 26 draws its navigation surfaces in a refractive material. Most of it arrives for nothing:
/// a split view's sidebar, a toolbar and a sheet already draw themselves that way, so the standard
/// components give the right result without being asked. What is left is the handful of surfaces
/// this app floats over its own content, and those are here.
///
/// Two rules hold this to a material rather than a decoration. Glass belongs to the layer somebody
/// operates, never to the content they read, so nothing behind text uses it. And the material
/// carries its own depth, so nothing here casts a shadow; a shadow laid over glass reads as grime.
///
/// The deployment target is older than the material, so every call is guarded. Keeping the guards in
/// one file means the views elsewhere are only views.
enum Glass {
    /// True when this system draws the material at all.
    static var isAvailable: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }
}

/// The blur that makes a window see through what is behind it.
///
/// This is the part the material cannot do on its own. A glass surface drawn inside an opaque window
/// has nothing behind it to refract, so it comes out as a flat grey panel.
///
/// The view only supplies the blur. Everything about the window itself is set in `WindowChrome`,
/// because two views each configuring the same window race: changing the style mask makes AppKit
/// rebuild the window's frame, which throws away the transparency the other one had just set, and
/// the title bar turns black a moment after it appeared correctly.
struct BehindWindowGlass: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        // Behind the window rather than within it, which is what pulls the desktop through.
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}

/// The one thing SwiftUI cannot say for itself: that the window may be seen through.
///
/// Behind-window blur needs a window that does not paint its own background, and there is no view
/// modifier for that. Nothing else here touches the window. An earlier version also changed the
/// style mask, which makes AppKit rebuild the window frame and throw this away again, so the title
/// bar was glass for a moment and then black. The style mask is now left to `windowStyle`.
struct SeeThroughWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
        }
    }
}

/// Draw a scroll view's knob for a dark surface.
///
/// A scroller belongs to AppKit, not to the view it sits beside, so it takes its colour from the
/// system rather than from the glass behind it. With a mouse attached macOS draws the older style
/// permanently, and its light knob on this app's dark panels reads as a white stripe down the edge.
///
/// Only the knob's style is set. Whether the scroller appears at all stays with the system, because
/// someone who asked for scrollbars to be visible, or who is using a mouse, meant it.
struct DarkScrollers: NSViewRepresentable {
    func makeNSView(context: Context) -> Style { Style() }

    func updateNSView(_ view: Style, context: Context) {
        view.apply()
    }

    final class Style: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        /// Find the scroll view around this one and set its knob, waiting if it is not built yet.
        func apply(attempt: Int = 0) {
            guard let scroll = Self.scrollView(above: self) else {
                guard attempt < 30 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.apply(attempt: attempt + 1)
                }
                return
            }
            scroll.scrollerKnobStyle = .light
            // The scroller draws its own backing in the older style, and it takes that from the
            // appearance rather than from the knob, so the appearance has to say dark as well.
            scroll.appearance = NSAppearance(named: .darkAqua)
        }

        /// The scroll view this one sits inside.
        static func scrollView(above view: NSView) -> NSScrollView? {
            var above = view.superview
            while let current = above {
                if let scroll = current as? NSScrollView { return scroll }
                above = current.superview
            }
            return nil
        }
    }
}

/// The light the window makes for itself.
///
/// Glass needs something to refract. A window over a black terminal has nothing, so the panels come
/// out as darkness whatever material is under them, which is the honest reason a translucent app can
/// look worse than an opaque one. This is a slow wash of colour laid behind the glass and inside the
/// window, so the surfaces have something of their own to catch.
///
/// Kept faint on purpose. It should be noticed as depth rather than as a picture.
struct Backdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        wash
            .blur(radius: 70)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }

    /// Bromo at dawn: indigo overhead, violet across the middle, and the sun coming up low.
    ///
    /// The colours are the app's own icon rather than a palette chosen for the effect. A glass
    /// interface needs something underneath it worth refracting, and taking that from the mark the
    /// app already carries is what stops it looking like a weather app with a drive list in it.
    ///
    /// Light appearance gets the same dawn an hour later: the hues hold so the app is recognisably
    /// itself, at a fraction of the weight so that dark text still reads over it.
    private var dusk: [Color] {
        scheme == .dark
            ? [Self.indigo, Self.violet, Self.dawn]
            : [Self.indigo.opacity(0.42), Self.violet.opacity(0.34), Self.dawn.opacity(0.46)]
    }

    /// How strongly the wash is laid down, before the blur.
    private var weight: Double { scheme == .dark ? 1.0 : 0.55 }

    private static let indigo = Color(red: 0.11, green: 0.20, blue: 0.47)
    private static let violet = Color(red: 0.36, green: 0.20, blue: 0.62)
    private static let dawn = Color(red: 0.91, green: 0.64, blue: 0.24)

    @ViewBuilder
    private var wash: some View {
        if #available(macOS 15.0, *) {
            // The sun sits low and to one side rather than centred, so the light has a direction
            // and the panels above it catch their rim unevenly, the way real ones would.
            MeshGradient(
                width: 3, height: 3,
                points: [
                    .init(0, 0), .init(0.5, 0), .init(1, 0),
                    .init(0, 0.5), .init(0.5, 0.5), .init(1, 0.5),
                    .init(0, 1), .init(0.5, 1), .init(1, 1),
                ],
                colors: [
                    dusk[0].opacity(0.55 * weight), dusk[0].opacity(0.34 * weight), dusk[1].opacity(0.30 * weight),
                    dusk[0].opacity(0.30 * weight), dusk[1].opacity(0.26 * weight), dusk[1].opacity(0.34 * weight),
                    dusk[1].opacity(0.24 * weight), dusk[2].opacity(0.30 * weight), dusk[2].opacity(0.48 * weight),
                ]
            )
        } else {
            // Three pools rather than a mesh, which is the same dawn with the tools of the day.
            ZStack {
                EllipticalGradient(
                    colors: [dusk[0].opacity(0.50 * weight), .clear], center: .topLeading)
                EllipticalGradient(
                    colors: [dusk[1].opacity(0.30 * weight), .clear], center: .center)
                EllipticalGradient(
                    colors: [dusk[2].opacity(0.44 * weight), .clear], center: .bottomTrailing)
            }
        }
    }
}

extension View {
    /// Draw this as a floating control surface.
    ///
    /// For things that hover over content and are operated rather than read. Below macOS 26 it
    /// falls back to the material that has always meant the same thing, which looks like a tidy Mac
    /// app rather than an imitation of glass.
    @ViewBuilder
    func floatingSurface(cornerRadius: CGFloat = 12) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
        }
    }

    /// Group neighbouring glass surfaces so they merge instead of stacking.
    ///
    /// Two glass surfaces drawn over each other compound into something muddy. A container is what
    /// tells the system they belong together.
    @ViewBuilder
    func inGlassGroup() -> some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer { self }
        } else {
            self
        }
    }

    /// A panel of glass holding content.
    ///
    /// Regular rather than clear: what is behind a window is somebody else's work, and text laid
    /// over an unblurred picture of it cannot be read. Regular glass refracts enough to be glass and
    /// still holds a page of figures.
    @ViewBuilder
    func glassPanel(cornerRadius: CGFloat = 18) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let content =
            Group {
                if #available(macOS 26.0, *) {
                    self.glassEffect(.regular, in: shape)
                } else {
                    self.background(.thinMaterial, in: shape)
                }
            }
        // The rim is what makes glass read as glass. A pane catches light along its edge, and
        // without that a translucent panel on a dark desktop is only darkness. This is a hairline,
        // not a shadow: it sits on the surface rather than being cast underneath it.
        content.overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [.white.opacity(0.22), .white.opacity(0.05)],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: 1))
    }

    /// Lay the blur and the wash behind the whole window, chrome included.
    ///
    /// The window's own background rather than the view's. A plain background is laid inside the
    /// safe area, which stops below the title bar and leaves the bar with nothing behind it to be
    /// transparent against, so the bar reads as a black strip above glass.
    @ViewBuilder
    func windowBackground() -> some View {
        if #available(macOS 15.0, *) {
            self.containerBackground(for: .window) {
                ZStack {
                    BehindWindowGlass()
                    Backdrop()
                }
            }
        } else {
            self.background {
                ZStack {
                    BehindWindowGlass()
                    Backdrop()
                }
                .ignoresSafeArea()
            }
        }
    }

    /// Draw this scroll view's knob for a dark surface.
    ///
    /// Put on the content inside a `ScrollView`, which is where it can find the scroll view.
    func darkScrollers() -> some View {
        background(DarkScrollers())
    }

    /// Let the toolbar show the window's own background, until something scrolls under it.
    ///
    /// Hiding the strip outright is what the glass wants at rest, and it is wrong the moment a pane
    /// is scrolled: content slides up behind buttons that have nothing behind them, so a report's
    /// heading is read through a toolbar button. `automatic` is the one that draws the strip only
    /// while it is needed, which is both of those answers at the time each is right.
    @ViewBuilder
    func hideToolbarBackground() -> some View {
        if #available(macOS 15.0, *) {
            self.toolbarBackgroundVisibility(.automatic, for: .windowToolbar)
        } else {
            self
        }
    }

    /// The single primary action on a screen.
    ///
    /// Used once per screen and no more. A screen where everything is prominent has no primary
    /// action, only noise.
    @ViewBuilder
    func primaryAction() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }

    /// An ordinary action beside the primary one.
    @ViewBuilder
    func secondaryAction() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}
