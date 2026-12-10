import AppKit
import CoreImage
import Foundation
import SwiftUI
import Testing

@testable import Syllivra

/// Offscreen rendering for the visual snapshot suite (`SnapshotRenderTests`).
///
/// This exists so the UI can be looked at without Screen Recording: it draws
/// the real views into bitmaps with `cacheDisplay`, never reading the screen.
/// Nothing here runs unless `SYLLIVRA_SNAPSHOT_DIR` names an output folder.
///
/// What offscreen rendering cannot do: materials that sample what is *behind
/// a window* (`NSVisualEffectView` with `.behindWindow`, `NSGlassEffectView`)
/// are composed by the window server, so `cacheDisplay` leaves them empty.
/// `Stage.glassUnderlay` paints a blurred, tinted stand-in under such a
/// surface; it is an approximation of the material, not the material.
@MainActor
enum Snapshot {
    /// Where PNGs go; nil disables the whole suite.
    nonisolated static let directory: URL? = {
        guard let raw = ProcessInfo.processInfo.environment["SYLLIVRA_SNAPSHOT_DIR"],
              !raw.isEmpty else { return nil }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }()

    static let scale: CGFloat = 2

    enum Mode: String, CaseIterable {
        case light, dark
        var appearance: NSAppearance { NSAppearance(named: self == .light ? .aqua : .darkAqua)! }
    }

    /// AppKit needs an application object before any window or hosting view.
    static func prepare() {
        _ = NSApplication.shared
        // A test host has no bundle icon, so AppKit hands out a generic one.
        // The real icon is in Resources; set it once so the setup header and
        // the menu-bar item render as they do in the app.
        if !iconInstalled {
            iconInstalled = true
            let icon = repoRoot.appendingPathComponent("Resources/AppIcon.icns")
            if let image = NSImage(contentsOf: icon) { NSApp.applicationIconImage = image }
        }
    }
    private static var iconInstalled = false

    nonisolated static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: Bitmaps

    static func makeRep(size: NSSize) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded(.up)),
            pixelsHigh: Int((size.height * scale).rounded(.up)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        return rep
    }

    /// The view as AppKit draws it, at 2x. Layout is forced first.
    static func bitmap(of view: NSView) -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let rep = makeRep(size: view.bounds.size)
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    static func draw(into rep: NSBitmapImageRep, _ body: (CGRect) -> Void) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.current = context
        body(CGRect(origin: .zero, size: rep.size))
    }

    static func write(_ rep: NSBitmapImageRep, name: String) throws {
        guard let directory else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
    }

    /// Fraction of pixels that are not fully transparent, so a blank render
    /// fails loudly instead of producing an empty PNG.
    static func opaqueFraction(of rep: NSBitmapImageRep) -> Double {
        guard let data = rep.bitmapData else { return 0 }
        let total = rep.pixelsWide * rep.pixelsHigh
        var count = 0
        for i in 0..<total where data[i * (rep.bitsPerPixel / 8) + 3] > 8 { count += 1 }
        return Double(count) / Double(max(total, 1))
    }

    /// Share of pixels that differ from the most common colour; ~0 means the
    /// render is a flat fill.
    static func contentFraction(of rep: NSBitmapImageRep) -> Double {
        guard let data = rep.bitmapData else { return 0 }
        let bytes = rep.bitsPerPixel / 8
        let total = rep.pixelsWide * rep.pixelsHigh
        var counts: [UInt32: Int] = [:]
        for i in stride(from: 0, to: total, by: 7) {
            let o = i * bytes
            counts[UInt32(data[o]) << 16 | UInt32(data[o + 1]) << 8 | UInt32(data[o + 2]), default: 0] += 1
        }
        let sampled = (total + 6) / 7
        return 1 - Double(counts.values.max() ?? 0) / Double(max(sampled, 1))
    }

    // MARK: Windows

    /// Renders `view` inside a real titled window (so the titlebar, toolbar
    /// and appearance are the system's), without ever ordering it on screen.
    static func windowShot(of view: NSView, title: String, mode: Mode,
                           toolbar: NSToolbar? = nil,
                           styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable],
                           includeChrome: Bool = true) -> NSBitmapImageRep {
        prepare()
        let size = view.frame.size
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: styleMask, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = mode.appearance
        window.title = title
        window.makeOpaqueSettingsSurface()
        window.contentView = view
        if let toolbar {
            window.toolbar = toolbar
            window.toolbarStyle = .unified
        }
        window.setContentSize(size)
        // Invisible but ordered in, so the chrome and controls draw in their
        // active state (an unordered window renders as inactive).
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        window.layoutIfNeeded()
        flattenSelectionMaterials(in: window.contentView?.superview ?? view)
        let target: NSView = includeChrome ? (window.contentView?.superview ?? view) : view
        let rep = bitmap(of: target)
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        return rep
    }

    /// A selected sidebar row is an `NSVisualEffectView` with the
    /// `.selection` material, which `cacheDisplay` draws as solid black. Swap
    /// it for the flat colour the system uses for the same row, so the shot
    /// shows a selection rather than a hole.
    static func flattenSelectionMaterials(in root: NSView) {
        for sub in root.subviews {
            if let effect = sub as? NSVisualEffectView, effect.material == .selection {
                effect.isHidden = true
                let flat = NSView(frame: effect.frame)
                flat.autoresizingMask = effect.autoresizingMask
                flat.wantsLayer = true
                flat.layer?.cornerRadius = max(effect.layer?.cornerRadius ?? 0, 6)
                var color = NSColor.black
                (root.window?.effectiveAppearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    color = NSColor.unemphasizedSelectedContentBackgroundColor.usingColorSpace(.sRGB) ?? .gray
                }
                flat.layer?.backgroundColor = color.cgColor
                root.addSubview(flat, positioned: .below, relativeTo: effect)
            } else {
                flattenSelectionMaterials(in: sub)
            }
        }
    }

    static func host<V: View>(_ root: V, size: CGSize) -> NSHostingView<V> {
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        return host
    }

    // MARK: Stage (photo-like backdrop)

    /// A neutral, photo-like backdrop (sky, haze, a dark horizon, soft blobs,
    /// fine grain) so translucent surfaces have something to sit over.
    static func backdrop(size: NSSize, mode: Mode) -> NSBitmapImageRep {
        let rep = makeRep(size: size)
        let dark = mode == .dark
        draw(into: rep) { r in
            let sky = NSGradient(colors: dark
                ? [NSColor(srgbRed: 0.05, green: 0.09, blue: 0.17, alpha: 1),
                   NSColor(srgbRed: 0.16, green: 0.24, blue: 0.34, alpha: 1),
                   NSColor(srgbRed: 0.40, green: 0.33, blue: 0.33, alpha: 1)]
                : [NSColor(srgbRed: 0.43, green: 0.60, blue: 0.80, alpha: 1),
                   NSColor(srgbRed: 0.78, green: 0.85, blue: 0.90, alpha: 1),
                   NSColor(srgbRed: 0.95, green: 0.82, blue: 0.66, alpha: 1)])!
            sky.draw(in: r, angle: -90)
            // Soft light and shadow blobs.
            let blobs: [(CGFloat, CGFloat, CGFloat, NSColor)] = [
                (0.22, 0.70, 0.30, dark ? NSColor(white: 1, alpha: 0.10) : NSColor(white: 1, alpha: 0.55)),
                (0.74, 0.62, 0.26, dark ? NSColor(srgbRed: 1, green: 0.7, blue: 0.4, alpha: 0.14)
                                        : NSColor(srgbRed: 1, green: 0.85, blue: 0.6, alpha: 0.45)),
                (0.50, 0.15, 0.40, NSColor(white: 0, alpha: dark ? 0.35 : 0.22)),
            ]
            for (x, y, radius, color) in blobs {
                let center = CGPoint(x: r.width * x, y: r.height * y)
                let blob = NSGradient(colors: [color, color.withAlphaComponent(0)])!
                blob.draw(fromCenter: center, radius: 0,
                          toCenter: center, radius: r.width * radius, options: [])
            }
            // A dark horizon band with a ragged top, like a skyline or hills.
            let band = NSBezierPath()
            band.move(to: CGPoint(x: 0, y: 0))
            let base = r.height * 0.26
            var x: CGFloat = 0
            var seed: UInt64 = 12345
            while x <= r.width + 20 {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let jitter = CGFloat(seed >> 40 & 0xFF) / 255
                band.line(to: CGPoint(x: x, y: base + (jitter - 0.5) * r.height * 0.10
                                      + 28 * sin(x / 140)))
                x += 22
            }
            band.line(to: CGPoint(x: r.width, y: 0))
            band.close()
            (dark ? NSColor(srgbRed: 0.03, green: 0.05, blue: 0.07, alpha: 1)
                  : NSColor(srgbRed: 0.16, green: 0.22, blue: 0.20, alpha: 1)).setFill()
            band.fill()
            // Grain.
            var grain: UInt64 = 99
            for _ in 0..<Int(r.width * r.height / 60) {
                grain = grain &* 6364136223846793005 &+ 1442695040888963407
                let px = CGFloat(grain >> 33 & 0xFFFF) / 65535 * r.width
                let py = CGFloat(grain >> 17 & 0xFFFF) / 65535 * r.height
                NSColor(white: grain & 1 == 0 ? 1 : 0, alpha: 0.05).setFill()
                CGRect(x: px, y: py, width: 1, height: 1).fill()
            }
        }
        return rep
    }

    /// Draws a blurred, tinted copy of the backdrop under `frame`, standing in
    /// for the window-server material that offscreen rendering cannot capture.
    /// `alpha` is the app's own material alpha (`BubbleBackdrop.materialAlpha`):
    /// the stand-in fades exactly as much as the real material is told to,
    /// and at 0 nothing is drawn, so a render cannot show a container the app
    /// did not draw.
    static func glassUnderlay(on stage: NSBitmapImageRep, frame: CGRect, cornerRadius: CGFloat,
                              tint: NSColor, alpha: CGFloat = 1) {
        guard alpha > 0, let cg = stage.cgImage else { return }
        let context = CIContext()
        let input = CIImage(cgImage: cg)
        let blurred = input.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 22 * scale])
            .cropped(to: input.extent)
        guard let blurredCG = context.createCGImage(blurred, from: input.extent) else { return }
        let blurredRep = NSBitmapImageRep(cgImage: blurredCG)
        blurredRep.size = stage.size
        draw(into: stage) { _ in
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: frame, xRadius: cornerRadius, yRadius: cornerRadius).addClip()
            if alpha >= 1 {
                blurredRep.draw(in: CGRect(origin: .zero, size: stage.size))
                tint.setFill()
                frame.fill()
            } else {
                blurredRep.draw(in: CGRect(origin: .zero, size: stage.size),
                                from: .zero, operation: .sourceOver, fraction: alpha,
                                respectFlipped: false, hints: nil)
                tint.withAlphaComponent(tint.alphaComponent * alpha).setFill()
                frame.fill(using: .sourceOver)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// A flat stage, for the worst cases: a white frame and a black one.
    static func flatStage(size: NSSize, color: NSColor) -> NSBitmapImageRep {
        let rep = makeRep(size: size)
        draw(into: rep) { r in
            color.setFill()
            r.fill()
        }
        return rep
    }

    static func composite(_ foreground: NSBitmapImageRep, onto stage: NSBitmapImageRep, at origin: CGPoint) {
        draw(into: stage) { _ in
            foreground.draw(in: CGRect(origin: origin, size: foreground.size),
                            from: .zero, operation: .sourceOver, fraction: 1,
                            respectFlipped: false, hints: nil)
        }
    }
}
