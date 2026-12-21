import AppKit
import SwiftUI

/// The mark the app is named for: Bromo at sunrise, on a folder.
///
/// Loaded from the bundle rather than drawn. The app icon is rendered from this same view at build
/// time, so the mark on the screen and the mark in the Dock cannot drift apart.
struct Mark: View {
    /// The width and height of the mark.
    var size: CGFloat = 64

    var body: some View {
        Group {
            if let image = Self.artwork {
                Image(nsImage: image)
                    .resizable()
                    // The mark is drawn at sixteen points and at a thousand from one file, so how it
                    // is resampled is the difference between a sharp icon and a soft one.
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                // The file is part of the bundle, so this is only reached by a build that is
                // incomplete. A shape holds the layout rather than letting the row collapse.
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(.quaternary)
            }
        }
        .frame(width: size, height: size)
    }

    /// The image, read once. `NSImage` is cheap to share and this is drawn in several places.
    static let artwork: NSImage? = {
        guard let path = Bundle.main.path(forResource: "bromo-logo", ofType: "png") else {
            return nil
        }
        return NSImage(contentsOfFile: path)
    }()
}
