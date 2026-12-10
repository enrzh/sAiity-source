import AppKit
import Foundation

// Two verbs, for the release scripts and CI:
//   Syllivra --version
//   Syllivra --selftest [seconds]
//
// The dispatch table is `CommandLinePlan`, which is pure and tested. Only
// --selftest needs the app itself: --version answers from the bundle and exits
// here.
let plan = CommandLinePlan.parse(CommandLine.arguments)
var smokeTimeout: TimeInterval?
if let plan {
    switch plan {
    case .version:
        // The git-stamped version from the bundle, or "unbundled" from a bare
        // swift-build binary — a bug report has to be able to name its build.
        // Nothing else on this path touches AppKit or the transcript store: a
        // build that prints its version has proved it can start.
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        print("Syllivra \(v ?? "unbundled") (\(b ?? "0"))")
    case .launchSmokeTest(let timeout):
        // The one verb that needs the app itself, so the one verb this block
        // does not exit on. Armed further down, before app.run(), because
        // NSApplication posts didFinishLaunching from inside run().
        smokeTimeout = timeout
    case .unknown:
        FileHandle.standardError.write(Data(CommandLinePlan.usage.utf8))
        exit(2)
    }
    if smokeTimeout == nil { exit(0) }
}

/// Strong reference to the app delegate; `NSApplication.delegate` is weak.
nonisolated(unsafe) var delegateRef: AnyObject?

// Menu-bar only: no dock icon, no default window.
//
// `AppDelegate` is @MainActor-isolated, and top-level code is not, so the
// construction is hopped explicitly. We are on the main thread here — this is
// the process entry point — so assumeIsolated states that rather than
// scheduling work that would not run until after `app.run()` takes over.
let app = NSApplication.shared
if smokeTimeout != nil { LaunchSmokeTest.pinLaunchPreferences() }
MainActor.assumeIsolated {
    // Even a menu-bar app needs a functioning Edit menu: without one, the
    // standard editing shortcuts do nothing in any text field the app shows —
    // most painfully the language search box. The menu is never visible (there
    // is no menu bar to show it in) but the key equivalents route through it.
    let main = NSMenu()
    let editItem = NSMenuItem()
    let edit = NSMenu(title: String(localized: "Edit"))
    edit.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)),
                 keyEquivalent: "a")
    editItem.submenu = edit
    main.addItem(editItem)

    let windowItem = NSMenuItem()
    let window = NSMenu(title: String(localized: "Window"))
    window.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)),
                   keyEquivalent: "w")
    windowItem.submenu = window
    main.addItem(windowItem)
    app.mainMenu = main

    KitFonts.registerBundled()
    let delegate = AppDelegate()
    app.delegate = delegate
    // Held for the process lifetime: NSApplication.delegate is a weak reference,
    // so without this the delegate would deallocate immediately.
    delegateRef = delegate
}
app.setActivationPolicy(.accessory)

// Before run(): didFinishLaunching is posted from inside it, so the observer
// has to exist first. The window-server check runs before any AppKit exists, so
// a session that cannot host a GUI at all skips instead of failing.
if let smokeTimeout { LaunchSmokeTest.armOrSkip(timeout: smokeTimeout) }
app.run()
