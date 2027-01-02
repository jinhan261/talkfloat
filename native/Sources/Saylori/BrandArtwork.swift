import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

/// Optical-size drawing of the subtitle airship for the menu bar and panel headers.
enum TalkFloatArtwork {
    static let size = CGSize(width: 20, height: 16)
    static let path: CGPath = {
        let hull = CGMutablePath()
        hull.move(to: CGPoint(x: 0.3, y: 5.5))
        hull.addCurve(to: CGPoint(x: 8.4, y: 0.9), control1: CGPoint(x: 0.3, y: 2.9), control2: CGPoint(x: 4.2, y: 0.9))
        hull.addQuadCurve(to: CGPoint(x: 16, y: 3.1), control: CGPoint(x: 12.7, y: 0.9))
        hull.addQuadCurve(to: CGPoint(x: 19.1, y: 1.4), control: CGPoint(x: 18.1, y: 1.2))
        hull.addQuadCurve(to: CGPoint(x: 19.8, y: 2.4), control: CGPoint(x: 19.9, y: 1.4))
        hull.addQuadCurve(to: CGPoint(x: 18.4, y: 6.7), control: CGPoint(x: 19.7, y: 4.7))
        hull.addCurve(to: CGPoint(x: 8.4, y: 9.6), control1: CGPoint(x: 16.5, y: 8.7), control2: CGPoint(x: 12.2, y: 9.6))
        hull.addCurve(to: CGPoint(x: 0.3, y: 5.5), control1: CGPoint(x: 4, y: 9.6), control2: CGPoint(x: 0.3, y: 8))
        hull.closeSubpath()
        hull.addRoundedRect(in: CGRect(x: 3.7, y: 10.3, width: 12.6, height: 5.4), cornerWidth: 1.6, cornerHeight: 1.6)

        // Openings pick up the actual menu background in either appearance.
        let openings = CGMutablePath()
        openings.addEllipse(in: CGRect(x: 2.5, y: 4, width: 1.35, height: 2.1))
        openings.addEllipse(in: CGRect(x: 4.9, y: 4, width: 1.35, height: 2.1))
        openings.addRoundedRect(in: CGRect(x: 5.5, y: 11.3, width: 9, height: 1.2), cornerWidth: 0.6, cornerHeight: 0.6)
        openings.addRoundedRect(in: CGRect(x: 5.5, y: 13.6, width: 6.5, height: 1.2), cornerWidth: 0.6, cornerHeight: 0.6)
        return hull.subtracting(openings)
    }()
    static func menuImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.translateBy(x: 1, y: 1)
            context.addPath(path)
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "TalkFloat 实时翻译"
        return image
    }
    /// Export the full-color artwork that Finder actually receives in the bundle.
    static func writeAppIcon(to url: URL) throws {
        guard let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
              let source = CGImageSourceCreateWithURL(iconURL as CFURL, nil) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let fullSize = (0..<CGImageSourceGetCount(source)).first { index in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            return properties?[kCGImagePropertyPixelWidth] as? Int == 1024
                && properties?[kCGImagePropertyPixelHeight] as? Int == 1024
        }
        guard let fullSize else { throw CocoaError(.fileReadCorruptFile) }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImageFromSource(destination, source, fullSize, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        try (output as Data).write(to: url, options: .atomic)
    }
}

struct TalkFloatMark: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / TalkFloatArtwork.size.width, rect.height / TalkFloatArtwork.size.height)
        var transform = CGAffineTransform(translationX: rect.midX - TalkFloatArtwork.size.width * scale / 2,
                                         y: rect.midY - TalkFloatArtwork.size.height * scale / 2)
        transform = transform.scaledBy(x: scale, y: scale)
        return Path(TalkFloatArtwork.path.copy(using: &transform)!)
    }
}
