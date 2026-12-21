import AppKit
import SwiftUI

/// Draws the app icon from the same view the app shows on its own screens.
///
/// The build runs this and hands the result to `iconutil`, which is why there is no image checked in
/// anywhere: an icon file that is generated cannot disagree with the mark in the interface.
enum IconExport {
    /// Every name an iconset must carry, and the pixel size each one is.
    private static let wanted: [(name: String, pixels: Int)] = [
        ("icon_16x16", 16), ("icon_16x16@2x", 32),
        ("icon_32x32", 32), ("icon_32x32@2x", 64),
        ("icon_128x128", 128), ("icon_128x128@2x", 256),
        ("icon_256x256", 256), ("icon_256x256@2x", 512),
        ("icon_512x512", 512), ("icon_512x512@2x", 1024),
    ]

    /// Write a complete iconset into `directory`, which is created if it is not there.
    @MainActor static func write(to directory: String) -> Bool {
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("cannot make \(directory): \(error)\n".utf8))
            return false
        }

        var drawn: [Int: Data] = [:]
        for entry in wanted {
            let png: Data
            if let already = drawn[entry.pixels] {
                png = already
            } else {
                guard let made = render(pixels: entry.pixels) else {
                    FileHandle.standardError.write(Data("cannot draw \(entry.pixels)px\n".utf8))
                    return false
                }
                drawn[entry.pixels] = made
                png = made
            }
            let file = folder.appendingPathComponent(entry.name + ".png")
            guard (try? png.write(to: file)) != nil else {
                FileHandle.standardError.write(Data("cannot write \(file.path)\n".utf8))
                return false
            }
        }
        print("wrote \(wanted.count) sizes to \(directory)")
        return true
    }

    /// One square of the icon, as PNG bytes.
    @MainActor private static func render(pixels: Int) -> Data? {
        let side = CGFloat(pixels)
        // Transparency kept. The mark is a shape rather than a square, so flattening it onto an
        // opaque canvas would put a black tile behind a folder with rounded corners.
        let view = Mark(size: side)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        renderer.isOpaque = false
        guard let image = renderer.cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = NSSize(width: side, height: side)
        return rep.representation(using: .png, properties: [:])
    }
}
