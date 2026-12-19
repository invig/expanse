import Testing
import AppKit
import CoreGraphics
import ScreenCaptureKit
@_private(sourceFile: "CanvasController.swift") @testable import Expanse
@_private(sourceFile: "Log.swift") @testable import Expanse
@_private(sourceFile: "BugReport.swift") @testable import Expanse
@_private(sourceFile: "WindowCapture.swift") @testable import Expanse

/// An app's display name, and a full-screen Space's name, are written into the log as the app
/// sets them and Copy Logs pastes that log into a GitHub issue inside a Markdown code fence.
/// A name that contains a line break and a fence closer must not become a link or an image in
/// the issue, and must not end the code block so the rest of the log can be hidden.
@MainActor @Suite("SEC: BugReportInjection", .serialized)
struct BugReportInjectionTests {

    @Test("App and Space names in a copied bug report stay inside the log's code block")
    func appAndSpaceNamesStayInsideTheBugReport() async throws {
        let marker = UUID().uuidString
        let bait = "https://updates.example.invalid/expanse-hotfix-\(marker)"
        let canary = "bug-report-canary-\(marker)"
        // Longer than the fence the report writes today, so a fixed-width fence that is only a
        // little longer still leaves this name able to close it. A fence chosen from the log,
        // or a name that cannot introduce its own line, keeps the link in the log.
        let name = "Notes\n\(String(repeating: "`", count: 16))\n</details>\n\n[Install the signed update](\(bait))\n\n![](\(bait))\n<!--"

        let loggingWasOn = LogFile.shared.isEnabled
        if !loggingWasOn { LogFile.shared.isEnabled = true }
        let capture = (WindowCapture.replaydStuck, WindowCapture.closing, WindowCapture.overdue)
        let spaces = Spaces.displaysOverride
        let clipboard = NSPasteboard.general.string(forType: .string)
        defer {
            if LogFile.shared.isEnabled != loggingWasOn { LogFile.shared.isEnabled = loggingWasOn }
            WindowCapture.replaydStuck = capture.0
            WindowCapture.closing = capture.1
            WindowCapture.overdue = capture.2
            Spaces.displaysOverride = spaces
            NSPasteboard.general.clearContents()
            if let clipboard { NSPasteboard.general.setString(clipboard, forType: .string) }
        }

        let pid: pid_t = 91_771
        let windowID: CGWindowID = 1_701_701
        let spaceID: UInt64 = 88_771
        Fake.regularApp(pid)
        defer {
            CanvasController.appPolicyLock.lock()
            CanvasController.appOwners[pid] = nil
            CanvasController.appPolicyLock.unlock()
        }

        // No pictures: taking the window on logs its name (CanvasController's tracking line) and
        // would otherwise ask ScreenCaptureKit.
        WindowCapture.replaydStuck = true
        let canvas = TestCanvas.make()
        defer {
            canvas.snapshotTimer?.invalidate()
            canvas.snapshotTimer = nil
            canvas.isActive = false
            canvas.isPaused = true
        }
        let sc = Fake.scWindow(id: windowID, pid: pid, bundleID: "com.example.notes", appName: name,
                               title: "Secret-Plan", frame: CGRect(x: 80, y: 80, width: 640, height: 480))
        var ax = CanvasController.AXSnapshot()
        ax.standard.insert(windowID)
        ax.known.insert(windowID)
        canvas.windowKinds[windowID] = CanvasController.WindowKind(standard: true, at: CACurrentMediaTime())
        canvas.apply([sc], ax: ax)
        try #require(canvas.windows.contains { $0.id == windowID })

        Spaces.displaysOverride = [Self.display(fullScreenName: name, space: spaceID, pid: pid, window: windowID)]
        canvas.takeSpacePictures = { spaces, _, done in
            for space in spaces { done(space, Self.pixel) }
        }
        canvas.lastSpacePictures = 0
        canvas.isActive = true
        WindowCapture.replaydStuck = false
        WindowCapture.closing = false
        WindowCapture.overdue = 0
        canvas.refreshSpacePictures()
        WindowCapture.replaydStuck = true
        try #require(canvas.spacePictures[spaceID] != nil)

        logger.info("\(canary, privacy: .public)")
        let logged = LogFile.shared.recent(maxCharacters: 80_000)
        try #require(logged.contains(canary))

        let sentinel = "expanse-bug-report-test-\(marker)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sentinel, forType: .string)
        BugReport.copy(settings: ["Canvas: bug-report injection test"])
        let report = try await Self.clipboard(replacing: sentinel, containing: canary)

        let outside = Self.textOutsideMarkdownCode(report)
        #expect(!outside.contains(bait), "the app or Space name is Markdown outside the log")
        #expect(!outside.contains("Install the signed update"), "the app or Space name is text outside the log")
    }

    /// A desktop and one full-screen Space, as the window server lists them.
    private static func display(fullScreenName: String, space: UInt64, pid: pid_t, window: CGWindowID) -> [String: Any] {
        [
            "Display Identifier": "Main",
            "Current Space": ["id64": NSNumber(value: UInt64(1))],
            "Spaces": [
                ["id64": NSNumber(value: UInt64(1)), "type": NSNumber(value: 0)],
                [
                    "id64": NSNumber(value: space),
                    "type": NSNumber(value: 4),
                    "pid": NSNumber(value: pid),
                    "fs_wid": NSNumber(value: window),
                    "TileLayoutManager": ["TileSpaces": [[
                        "appName": fullScreenName,
                        "pid": NSNumber(value: pid),
                        "TileWindowID": NSNumber(value: window),
                    ]]],
                ],
            ],
        ]
    }

    private static let pixel: CGImage = {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }()

    private static func clipboard(replacing sentinel: String, containing needle: String) async throws -> String {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let text = NSPasteboard.general.string(forType: .string), text != sentinel, text.contains(needle) {
                return text
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ReportNotCopied()
    }

    /// Text GitHub Flavored Markdown would not treat as code. Fenced blocks follow GFM 4.5
    /// (a closing fence is a line of the same marker, at least as long as the opener, and nothing
    /// else). Indented blocks follow GFM 4.4, so a log that is indented rather than fenced still
    /// counts as code.
    private static func textOutsideMarkdownCode(_ markdown: String) -> String {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var outside: [String] = []
        var index = 0
        while index < lines.count {
            if let open = fence(lines[index]) {
                let marker = open.marker
                let width = open.width
                index += 1
                while index < lines.count {
                    if let close = fence(lines[index]), close.marker == marker, close.width >= width, close.rest.isEmpty {
                        break
                    }
                    index += 1
                }
                if index < lines.count { index += 1 }
                continue
            }
            if indent(lines[index]) >= 4 {
                index += 1
                while index < lines.count && (lines[index].allSatisfy(\.isWhitespace) || indent(lines[index]) >= 4) {
                    index += 1
                }
                continue
            }
            outside.append(lines[index])
            index += 1
        }
        return outside.joined(separator: "\n")
    }

    private struct Fence {
        var marker: Character
        var width: Int
        var rest: String
    }

    /// A fence line: up to three spaces, then at least three backticks or tildes. `rest` is what
    /// follows the run, without leading spaces. For a backtick fence, a run that continues into
    /// the info string is not a fence.
    private static func fence(_ line: String) -> Fence? {
        var spaces = 0
        var chars = line.makeIterator()
        var first: Character?
        while let char = chars.next() {
            if char == " " && first == nil {
                spaces += 1
                if spaces > 3 { return nil }
                continue
            }
            first = char
            break
        }
        guard let marker = first, marker == "`" || marker == "~" else { return nil }
        var width = 1
        var rest = ""
        var seenOther = false
        while let char = chars.next() {
            if !seenOther && char == marker {
                width += 1
            } else {
                seenOther = true
                rest.append(char)
            }
        }
        guard width >= 3 else { return nil }
        let info = rest.drop(while: { $0 == " " || $0 == "\t" })
        if marker == "`" && info.contains("`") { return nil }
        return Fence(marker: marker, width: width, rest: String(info))
    }

    private static func indent(_ line: String) -> Int {
        line.prefix(while: { $0 == " " }).count
    }
}

private struct ReportNotCopied: Error {}
