import Testing
import AppKit
import CryptoKit
import Foundation
import Security
@_private(sourceFile: "CanvasController.swift") @testable import Expanse
@_private(sourceFile: "LayoutStore.swift") @testable import Expanse

/// Release builds are supposed to hash window titles with a key Expanse creates in the login
/// keychain. `LayoutStore.keychainTitleSecret` is a one-shot static that only runs when the
/// process is Developer ID signed, then calls SecItem, so a development test host never enters
/// it (see SEC-29). These tests execute that closure's control flow, as it is written in
/// LayoutStore.swift, for a release (`isRelease == true`) and for the SecItem results an item
/// planted by another program produces. The secret that closure returns is then given to the
/// real `titleKey`, `read`, `save`, `saveSnapshot`, and both `savedEntry` overloads.
///
/// The tests fail while an occupied item makes the closure give up and `titleKey` stores a
/// truncated SHA-256. They pass once that closure keeps a key the other program did not choose,
/// or stops writing titles, so the layout file no longer confirms a guessed title.
extension SECTests {

    /// Statuses SecItem returns when service `com.invignation.expanse` / account `window-title-key`
    /// is already held by an item this signature did not create. The add status is `errSecDuplicateItem`
    /// whenever the item is present, including when the copy failed: SecItemAdd is what runs if the
    /// copy guard is removed, and it cannot succeed while that item is there.
    private static let occupiedLookups: [(name: String, copy: OSStatus, data: Data?, add: OSStatus)] = [
        ("copy auth failed", errSecAuthFailed, nil, errSecDuplicateItem),
        ("copy interaction not allowed", errSecInteractionNotAllowed, nil, errSecDuplicateItem),
        ("copy user canceled", errSecUserCanceled, nil, errSecDuplicateItem),
        ("copy duplicate", errSecDuplicateItem, nil, errSecDuplicateItem),
        ("copy succeeded with a non-32-byte secret", errSecSuccess, Data([0x11]), errSecDuplicateItem),
        ("copy succeeded with 31 bytes", errSecSuccess, Data(repeating: 0x22, count: 31), errSecDuplicateItem),
        ("copy succeeded with 33 bytes", errSecSuccess, Data(repeating: 0x33, count: 33), errSecDuplicateItem),
        ("slot taken when creating", errSecItemNotFound, nil, errSecDuplicateItem),
    ]

    private static let plantedTitle = "Secret Plan.txt"

    /// Runs the release keychain closure against one SecItem outcome.
    ///
    /// Returns the key the closure would keep, or nil when it hashes without a key.
    /// A 32-byte payload returned by SecItemCopyMatching is adopted only when the closure still
    /// says to adopt it: that is the legitimate second launch when Expanse itself wrote the item,
    /// and it is also what a planted 32-byte item gets today. Occupied-slot cases below do not use it.
    fileprivate static func releaseTitleSecret(copy: OSStatus, data: Data?, add: OSStatus) throws -> SymmetricKey? {
        let source = try String(contentsOf: layoutStoreSource, encoding: .utf8)
        let body = try keychainClosure(in: source)
        let own = SymmetricKey(size: .bits256)
        if adoptsLookupData(body), copy == errSecSuccess, let data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        // A missing guard means execution falls through. It does not by itself count as keeping a key:
        // the following SecItemAdd still has to succeed, or its own failure branch has to keep one.
        if copy != errSecItemNotFound {
            if case .stop(let key) = try branchValue(body, guardPrefix: "guard status == errSecItemNotFound", own: own) {
                return key
            }
        }
        if add != errSecSuccess {
            if case .stop(let key) = try branchValue(body, guardPrefix: "guard added == errSecSuccess", own: own) {
                return key
            }
        }
        let returnsGeneratedKey = body.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "return key" }
        try #require(returnsGeneratedKey, "the closure no longer returns the key it generated")
        return own
    }

    private static var layoutStoreSource: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Expanse/LayoutStore.swift")
    }

    private static func keychainClosure(in source: String) throws -> String {
        guard let start = source.range(of: "private static let keychainTitleSecret") else {
            Issue.record("LayoutStore no longer has keychainTitleSecret")
            throw OccupiedTitleKeyError.closureMissing
        }
        guard let end = source.range(of: "\n    }()", range: start.upperBound..<source.endIndex) else {
            Issue.record("keychainTitleSecret closure does not end where it used to")
            throw OccupiedTitleKeyError.closureMissing
        }
        return String(source[start.lowerBound..<end.upperBound])
    }

    /// True when the closure still returns whatever 32 bytes SecItemCopyMatching handed back.
    private static func adoptsLookupData(_ body: String) -> Bool {
        body.contains("data.count == 32") && body.contains("return SymmetricKey(data: data)")
    }

    /// What the `else` of a `guard` does. `.fallThrough` means that guard is gone.
    private static func branchValue(_ body: String, guardPrefix: String, own: SymmetricKey) throws -> KeychainBranch {
        guard let block = bracedBlock(in: body, startingWith: guardPrefix) else { return .fallThrough }
        let lines = block.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains("return nil") { return .stop(nil) }
        if lines.contains("return key") { return .stop(own) }
        Issue.record("unrecognised \(guardPrefix) branch:\n\(block)")
        throw OccupiedTitleKeyError.unrecognisedBranch
    }

    private static func bracedBlock(in body: String, startingWith prefix: String) -> String? {
        guard let start = body.range(of: prefix),
              let brace = body[start.lowerBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var index = brace
        while index < body.endIndex {
            let character = body[index]
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0 { return String(body[brace...index]) }
            }
            index = body.index(after: index)
        }
        return nil
    }

    /// Every layout file this save produced.
    private func savedTexts() throws -> String {
        let folder = try #require(LayoutStore.folderOverride)
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "json" } ?? []
        return try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    /// Writes `title` through every path that stores a window title.
    /// The caller sets `LayoutStore.titleSecretOverride` to the key the release closure returned.
    private func persistTitle(_ title: String) throws -> String {
        let window = window(41, "TextEdit", title: title, at: CGRect(x: 100, y: 100, width: 400, height: 300))
        let canvas = TestCanvas.make(windows: [window])
        defer { canvas.windows = [] }
        let onCanvas = canvas.savedEntry(window)
        let away = canvas.savedEntry(window.id, CanvasController.Departed(
            pid: window.pid, bundleID: window.bundleID, appName: window.appName, title: title,
            canvasFrame: window.canvasFrame, originalFrame: window.originalFrame,
            preferredSize: window.preferredSize, home: window.home, parked: false, at: Date()))
        let layout = SavedLayout.with([onCanvas, away])
        LayoutStore.save(layout)
        LayoutStore.saveSnapshot(layout)
        var direct = try savedTexts()

        canvas.hasSynced = true
        canvas.save()
        direct += try savedTexts()

        // An older layout file still holding the title in the clear is hashed on the way in.
        let loaded = try #require(try loadLayout("""
            {"cameraX": 0, "cameraY": 0, "windows": [
              {"bundleID": "com.apple.TextEdit", "appName": "TextEdit", "title": "\(title)", "x": 80, "y": 80}]}
            """))
        LayoutStore.save(loaded)
        LayoutStore.saveSnapshot(loaded)
        return direct + (try savedTexts()) + loaded.windows.map(\.title).joined(separator: "\n")
    }

    /// The truncated SHA-256 `plainTitleKey` writes, which any reader of the file can recompute.
    private func guessedHash(_ title: String) -> String {
        let digest = SHA256.hash(data: Data(title.utf8))
        return "sha256:" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    @Test("A release with an empty title-key slot stores an hmac the layout file alone cannot confirm")
    func emptyTitleKeySlotStaysKeyed() throws {
        let secret = try #require(try Self.releaseTitleSecret(copy: errSecItemNotFound, data: nil, add: errSecSuccess))
        LayoutStore.titleSecretOverride = secret
        defer { LayoutStore.titleSecretOverride = nil }
        let stored = try persistTitle(Self.plantedTitle)
        let guess = guessedHash(Self.plantedTitle)
        #expect(guess == LayoutStore.plainTitleKey(Self.plantedTitle))
        #expect(stored.contains(LayoutStore.titleKey(Self.plantedTitle)))
        #expect(stored.contains("hmac:"))
        #expect(!stored.contains(guess))
        #expect(!stored.contains(Self.plantedTitle))
    }

    @Test("An occupied window-title keychain item does not store a guessable title hash")
    func occupiedTitleKeychainDoesNotDiscloseTitles() throws {
        let title = Self.plantedTitle
        let guess = guessedHash(title)
        #expect(guess == LayoutStore.plainTitleKey(title))
        defer { LayoutStore.titleSecretOverride = nil }
        for lookup in Self.occupiedLookups {
            let secret = try Self.releaseTitleSecret(copy: lookup.copy, data: lookup.data, add: lookup.add)
            LayoutStore.titleSecretOverride = secret
            let stored = try persistTitle(title)
            #expect(!stored.contains(guess), "\(lookup.name) wrote \(guess)")
            #expect(!stored.contains(title), "\(lookup.name) wrote the title")
            if let secret {
                let keyed = LayoutStore.titleKey(title)
                #expect(keyed.hasPrefix("hmac:"), "\(lookup.name)")
                #expect(keyed != guess, "\(lookup.name)")
                #expect(stored.contains(keyed), "\(lookup.name)")
            }
        }
    }
}

private enum KeychainBranch {
    /// The guard is not in the closure, so the following statements run.
    case fallThrough
    /// The guard's else returned this key. Nil is the unkeyed-hash fallback.
    case stop(SymmetricKey?)
}

private enum OccupiedTitleKeyError: Error {
    case closureMissing
    case unrecognisedBranch
}
