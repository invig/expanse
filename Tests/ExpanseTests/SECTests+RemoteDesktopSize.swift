import Testing
import AppKit
import ScreenCaptureKit
@_private(sourceFile: "AppDelegate.swift") @testable import Expanse
@_private(sourceFile: "CanvasController.swift") @testable import Expanse
@_private(sourceFile: "LayoutStore.swift") @testable import Expanse
@_private(sourceFile: "WindowCapture.swift") @testable import Expanse

/// A window whose bundle id is only a string the app chose (a remote-desktop or VM id, or any
/// other id) must not be able to feed Expanse an Accessibility size far past the display and,
/// through expanse://tidy, shove the user's other windows off with it. The damaged spots are
/// written to the layout file, so the assertion is on where those windows end up, including
/// after a save and load.
///
/// The size arrives the way a scan does: the window server frame stays a normal on-screen
/// document window, and the Accessibility frame is the one Expanse prefers. Tidy is opened the
/// way a local program does, with no browser behind the link.
///
/// Not covered here: fitting without tidying keeps overlaps that already exist in the home
/// layout, so it does not push neighbors clear. The menu-bar and right-click Tidy commands call
/// the same `tidy()` this link does. Building a screen (`arrange`) is a separate edit.
@MainActor @Suite("SEC: remote-desktop size", .serialized) struct RemoteDesktopSizeTests {

    /// Bundle ids Expanse treats as choosing their own size, plus an ordinary app. The ordinary
    /// id is the same attack with the exemption absent: a size far past the display still must
    /// not relocate neighbors.
    private static let bundleIDs = [
        "com.utmapp.UTM", "com.github.cirruslabs.tart", "com.parallels.desktop.console", "com.vmware.fusion",
        "org.virtualbox.app.VirtualBoxVM", "com.apple.ScreenSharing", "com.edovia.screens.5", "com.edovia.screens.mac",
        "com.moonlight-stream.Moonlight", "com.microsoft.rdc.macos", "com.microsoft.rdc.mac",
        "com.apple.TextEdit",
    ]

    /// Larger than a display, still inside the range Accessibility answers are accepted in.
    private static let reportedSize = CGSize(width: 400_000, height: 400_000)

    @Test("A spoofed remote-desktop bundle id cannot relocate other windows by an Accessibility size")
    func spoofedBundleIDCannotRelocateWindows() {
        for (n, bundleID) in Self.bundleIDs.enumerated() {
            let d = Self.started()
            let c = d.controller
            defer { Self.finish(d) }
            let menuBar = TestDisplay.laptop.menuBar
            let below = Self.placed(id: 1, pid: pid_t(80_000 + n * 4), bundleID: "com.apple.Notes", appName: "Notes",
                                    canvas: CGRect(x: 400, y: 460, width: 800, height: 400), menuBar: menuBar)
            let anchor = Self.placed(id: 2, pid: pid_t(80_001 + n * 4), bundleID: "com.apple.TextEdit", appName: "TextEdit",
                                     canvas: CGRect(x: 400, y: 80, width: 500, height: 360), menuBar: menuBar)
            // Last in the list is the anchor a new window is placed beside.
            c.windows = [below, anchor]
            let attackerPID: pid_t = pid_t(80_002 + n * 4)
            let attackerID: CGWindowID = 3
            // A normal document window on the display. Its app then answers size with the huge frame.
            let modest = CGRect(x: 200, y: 160, width: 400, height: 300)
            c.windowKinds[attackerID] = CanvasController.WindowKind(standard: true, at: CACurrentMediaTime())
            Self.scan(c, [below.scWindow, anchor.scWindow, Self.incoming(attackerID, pid: attackerPID, bundleID: bundleID, frame: modest)],
                      standard: [attackerID])
            var ax = CanvasController.AXSnapshot()
            ax.frames[attackerID] = CGRect(origin: .zero, size: Self.reportedSize)
            c.apply([below.scWindow, anchor.scWindow,
                     Self.incoming(attackerID, pid: attackerPID, bundleID: bundleID, frame: modest)], ax: ax)
            let attacker = c.windows.first { $0.id == attackerID }
            #expect(attacker != nil, "\(bundleID) was not adopted from the scan")
            let before = [below.id: below.canvasFrame.origin, anchor.id: anchor.canvasFrame.origin]
            c.isActive = true
            Self.open(d, "expanse://tidy")
            let screen = max(c.viewSize.width, c.viewSize.height)
            // A tidy of ordinary windows moves them by a gap. A size far past the display must not
            // throw them by a large multiple of the screen.
            let limit = screen * 16
            for (id, origin) in before {
                guard let w = c.windows.first(where: { $0.id == id }) else {
                    Issue.record("\(bundleID): window \(id) was dropped")
                    continue
                }
                let dx = abs(w.canvasFrame.minX - origin.x), dy = abs(w.canvasFrame.minY - origin.y)
                #expect(dx < limit && dy < limit, "\(bundleID): window \(id) moved by \(dx), \(dy)")
            }
            c.save()
            let saved = LayoutStore.load()?.windows ?? []
            for (id, origin) in before {
                guard let entry = saved.first(where: { $0.id == id }) else {
                    Issue.record("\(bundleID): window \(id) missing from the saved layout")
                    continue
                }
                #expect(abs(entry.x - Double(origin.x)) < Double(limit) && abs(entry.y - Double(origin.y)) < Double(limit),
                        "\(bundleID): saved window \(id) at \(entry.x), \(entry.y)")
            }
        }
    }

    /// Expanse on, past its first scan, on the laptop display, with nothing scheduled.
    private static func started() -> AppDelegate {
        Env.isolate()
        let d = AppDelegate()
        let c = d.controller
        let display = TestDisplay.laptop
        c.displayOverride = (display.frame, display.usable)
        c.updateOverlayFrame()
        c.firstSync = false
        c.autoCentre = true
        c.snapshotTimer = Timer(timeInterval: 3600, repeats: false) { _ in }
        c.takeSpacePictures = { _, _, _ in }
        d.isOn = true
        WindowCapture.replaydStuck = true
        return d
    }

    private static func finish(_ d: AppDelegate) {
        let c = d.controller
        c.cancelAnimation()
        c.snapshotTimer?.invalidate()
        c.snapshotTimer = nil
        c.saveWork?.cancel()
        c.syncSoonWork?.cancel()
        c.recheckWork?.cancel()
        c.isPaused = true
        c.isActive = false
        c.windows = []
        WindowCapture.replaydStuck = false
    }

    /// A window already on the canvas, its real frame where it was last placed, so a later scan
    /// does not follow it.
    private static func placed(id: CGWindowID, pid: pid_t, bundleID: String, appName: String, canvas: CGRect, menuBar: CGFloat) -> ManagedWindow {
        let real = canvas.offsetBy(dx: 0, dy: menuBar)
        let w = Fake.window(id: id, pid: pid, bundleID: bundleID, appName: appName, canvas: canvas, real: real)
        w.lastPlaced = real.origin
        w.home = canvas.origin
        return w
    }

    /// A window seen for the first time, at its window-server frame.
    private static func incoming(_ id: CGWindowID, pid: pid_t, bundleID: String, frame: CGRect) -> SCWindow {
        Fake.regularApp(pid)
        return Fake.scWindow(id: id, pid: pid, bundleID: bundleID, appName: "Remote", frame: frame)
    }

    /// One scan: `standard` are new document windows Accessibility has accepted.
    private static func scan(_ c: CanvasController, _ scWindows: [SCWindow], standard: [CGWindowID]) {
        var ax = CanvasController.AXSnapshot()
        for id in standard {
            ax.standard.insert(id)
            ax.known.insert(id)
            c.windowKinds[id] = CanvasController.WindowKind(standard: true, at: CACurrentMediaTime())
        }
        c.apply(scWindows, ax: ax)
    }

    /// expanse:// from a local program: no browser, so it is not asked.
    private static func open(_ d: AppDelegate, _ link: String) {
        guard d.browserSending() == nil else { Issue.record("a browser seems to be sending this link"); return }
        d.application(NSApp, open: [URL(string: link)!])
    }
}
