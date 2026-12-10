import AppKit
import SwiftUI

@testable import Syllivra

/// Shared helpers for the kit's tests: the bundled fonts, registered from the
/// repository, and offscreen renders of kit views at 2x.
@MainActor
enum KitTest {
    /// Registers `Resources/Fonts` once for the test process.
    @discardableResult
    nonisolated static func registerFonts() -> Bool {
        KitFonts.register(directory: Snapshot.repoRoot.appendingPathComponent("Resources/Fonts", isDirectory: true))
    }

    /// `view` drawn at 2x in `mode`, inside an invisible borderless window so
    /// the environment (appearance, focus, scale) is a real window's.
    static func render<V: View>(_ view: V, size: CGSize, mode: Snapshot.Mode) -> NSBitmapImageRep {
        registerFonts()
        Snapshot.prepare()
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = RetinaWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = mode.appearance
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        window.layoutIfNeeded()
        let rep = Snapshot.bitmap(of: host)
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        return rep
    }

    /// The colour of one device pixel (x, y from the top left), as 0–255 RGBA.
    static func pixel(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return [] }
        return [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent]
            .map { Int(($0 * 255).rounded()) }
    }
}

/// An offscreen window that reports a 2x backing store whatever display the
/// test machine has, so text and hairlines rasterise at the 2x the PNGs show
/// instead of being drawn at 1x and scaled up.
final class RetinaWindow: NSWindow {
    override var backingScaleFactor: CGFloat { 2 }
}
