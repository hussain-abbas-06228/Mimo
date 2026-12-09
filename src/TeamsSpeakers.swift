import AppKit
import ApplicationServices

/// Reads who is talking from the Microsoft Teams desktop app through the macOS
/// Accessibility API (the same view screen readers get). Needs the
/// Accessibility permission (System Settings → Privacy & Security → Accessibility).
enum TeamsSpeakers {
    static let bundleID = "com.microsoft.teams2"

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that adds Mimo to the Accessibility list.
    static func requestAccess() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static var teamsApp: AXUIElement? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        else { return nil }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        // Chromium-based apps only build their web accessibility tree when asked.
        AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return el
    }

    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? {
        guard let v = attr(el, name) else { return nil }
        if let s = v as? String { return s.isEmpty ? nil : s }
        if let a = v as? [String] { return a.isEmpty ? nil : a.joined(separator: " ") }
        return nil
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    /// Names of the participants Teams currently outlines as speaking, or nil
    /// when Teams isn't running or Mimo lacks the Accessibility permission.
    /// Your own tile is skipped: Mimo only hears other people (system audio).
    // ponytail: keyed to Teams' current markup (participant tiles are menu items
    // whose label starts with the name; the speaking outline is the element with
    // class "vdi-frame-occlusion"). A Teams redesign can break it: re-run
    // `--ax-dump` during a call and update these two checks.
    static func speaking() -> [String]? {
        guard isTrusted, let app = teamsApp else { return nil }
        let keys = ["AXRole", "AXTitle", "AXDOMClassList", "AXChildren"] as CFArray
        var names: [String] = []
        func walk(_ el: AXUIElement, _ depth: Int, tile: String?) {
            guard depth < 60 else { return }
            // One round trip per element instead of four: Teams is another process.
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, keys, [], &raw) == .success,
                  let v = raw as? [Any], v.count == 4 else { return }
            var tile = tile
            if v[0] as? String == "AXMenuItem", let title = v[1] as? String {
                if title.hasPrefix("Myself video") { return }
                if title.contains("Context menu is available") {
                    tile = title.components(separatedBy: ",")[0]
                        .trimmingCharacters(in: .whitespaces)
                }
            }
            if let tile, !names.contains(tile),
               (v[2] as? [String])?.contains("vdi-frame-occlusion") == true {
                names.append(tile)
            }
            for c in v[3] as? [AXUIElement] ?? [] { walk(c, depth + 1, tile: tile) }
        }
        // Windows only: the menu bar is large and never holds call tiles.
        for w in attr(app, "AXWindows") as? [AXUIElement] ?? [] { walk(w, 0, tile: nil) }
        return names
    }

    /// Text dump of the Teams accessibility tree, for working out where the
    /// speaking indicator lives. Written by `open Mimo.app --args --ax-dump`.
    static func dump() -> String {
        guard let app = teamsApp else { return "Teams is not running" }
        var out = "trusted=\(isTrusted)\n", count = 0
        func walk(_ el: AXUIElement, _ depth: Int) {
            guard depth < 80, count < 40000 else { return }
            count += 1
            let fields = ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue",
                          "AXHelp", "AXDOMIdentifier", "AXDOMClassList", "AXRoleDescription"]
                .compactMap { k in string(el, k).map { "\(k.dropFirst(2))=\($0.prefix(160))" } }
            out += String(repeating: " ", count: depth) + fields.joined(separator: " | ") + "\n"
            for c in children(el) { walk(c, depth + 1) }
        }
        walk(app, 0)
        return out
    }
}
