import AppKit
import ApplicationServices
import ScreenCaptureKit

struct WindowInfo: Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let title: String
    let frame: CGRect
    let appIcon: NSImage?
    var thumbnail: CGImage?
}

// Private API: maps an AXUIElement window to its CGWindowID (same approach as AltTab/Rectangle)
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ identifier: UnsafeMutablePointer<CGWindowID>) -> AXError

// Private Space-APIs (ebenfalls der AltTab-Weg). Nötig, weil die Accessibility-API Fenster
// auf anderen Spaces gar nicht auflistet — siehe `raise`.
private typealias CGSConnectionID = UInt32
@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> CGSConnectionID
@_silgen_name("CGSGetActiveSpace")
private func CGSGetActiveSpace(_ connection: CGSConnectionID) -> UInt64
@_silgen_name("CGSCopySpacesForWindows")
private func CGSCopySpacesForWindows(_ connection: CGSConnectionID, _ mask: Int, _ windows: CFArray) -> CFArray?
@_silgen_name("CGSCopyManagedDisplayForSpace")
private func CGSCopyManagedDisplayForSpace(_ connection: CGSConnectionID, _ space: UInt64) -> CFString
@_silgen_name("CGSManagedDisplaySetCurrentSpace")
private func CGSManagedDisplaySetCurrentSpace(_ connection: CGSConnectionID, _ display: CFString, _ space: UInt64) -> CGError

enum WindowManager {

    /// Normal windows across all Spaces: visible ones first (frontmost first), then other desktops.
    static func listWindows() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        // Only .optionOnScreenOnly guarantees z-order (frontmost first); with .optionAll
        // the order is undefined, so query it separately here
        let zOrderedIDs: [CGWindowID] = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]])?
            .compactMap { $0[kCGWindowNumber as String] as? UInt32 } ?? []
        let zRank = Dictionary(zOrderedIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let myPid = getpid()
        var onscreen: [WindowInfo] = []
        var offscreen: [WindowInfo] = []
        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let windowID = entry[kCGWindowNumber as String] as? UInt32,
                  let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  pid != myPid,
                  let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat],
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular
            else { continue }

            if let alpha = entry[kCGWindowAlpha as String] as? Double, alpha == 0 { continue }

            let frame = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0,
                               width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0)
            // Skip tiny helper windows (popups, status bar leftovers)
            if frame.width < 80 || frame.height < 50 { continue }

            let title = entry[kCGWindowName as String] as? String ?? ""
            let isOnscreen = entry[kCGWindowIsOnscreen as String] as? Bool ?? false
            // Offscreen windows without a title are almost always app-internal helpers
            if !isOnscreen && title.isEmpty { continue }

            let info = WindowInfo(id: windowID, pid: pid,
                                  appName: app.localizedName ?? (entry[kCGWindowOwnerName as String] as? String ?? ""),
                                  title: title, frame: frame,
                                  appIcon: app.icon, thumbnail: nil)
            if isOnscreen {
                onscreen.append(info)
            } else {
                offscreen.append(info)
            }
        }
        let sortedOnscreen = onscreen.enumerated().sorted { a, b in
            let ra = zRank[a.element.id] ?? Int.max
            let rb = zRank[b.element.id] ?? Int.max
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
        return sortedOnscreen + offscreen
    }

    /// Raises the window and activates its app. The accessibility API only lists windows that
    /// live on the CURRENT Space, so a window on another Space has to be reached by switching
    /// there first — danach findet `raiseViaAccessibility` es ganz normal.
    ///
    /// Für die meisten Apps erledigt das `activate()` nebenbei mit. Beim Finder nicht: der ist
    /// über den Schreibtisch immer schon „aktiv", `activate()` wechselt also keinen Space, und
    /// die AX-Liste enthielt dauerhaft nur die Schreibtisch-`AXScrollArea` ohne Fenster-ID. Der
    /// Retry-Loop lief acht Mal gegen eine Liste, die sich nie ändern konnte — Fokus ging zum
    /// Finder, aber kein Fenster kam nach vorn (Nick, 2026-09-08).
    static func raise(_ info: WindowInfo) {
        switchToSpace(of: info.id)
        NSRunningApplication(processIdentifier: info.pid)?.activate()
        attemptRaise(info, remainingAttempts: 8)
    }

    /// Macht den Space des Fensters zum aktiven, falls es auf einem anderen liegt.
    /// Ohne Space-Zuordnung (etwa bei „auf allen Schreibtischen") bleibt alles wie es ist.
    private static func switchToSpace(of windowID: CGWindowID) {
        let connection = CGSMainConnectionID()
        guard let spaces = CGSCopySpacesForWindows(connection, 7, [windowID] as CFArray) as? [UInt64],
              let space = spaces.first,
              space != CGSGetActiveSpace(connection) else { return }
        let display = CGSCopyManagedDisplayForSpace(connection, space)
        _ = CGSManagedDisplaySetCurrentSpace(connection, display, space)
    }

    private static func attemptRaise(_ info: WindowInfo, remainingAttempts: Int) {
        if raiseViaAccessibility(info) || remainingAttempts <= 1 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            attemptRaise(info, remainingAttempts: remainingAttempts - 1)
        }
    }

    private static func raiseViaAccessibility(_ info: WindowInfo) -> Bool {
        let appElement = AXUIElementCreateApplication(info.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let cfValue = value, CFGetTypeID(cfValue) == CFArrayGetTypeID() else { return false }
        let axWindows = cfValue as! [AXUIElement]
        for axWindow in axWindows {
            var windowID: CGWindowID = 0
            if _AXUIElementGetWindow(axWindow, &windowID) == .success, windowID == info.id {
                AXUIElementSetAttributeValue(axWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(axWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
                return true
            }
        }
        return false
    }

    /// Last known thumbnail per window, kept ACROSS switcher sessions. Without it every
    /// Cmd-Tab started from nothing and the grid visibly filled in one window at a time —
    /// a fresh SCShareableContent query plus one screenshot per window, sequentially.
    ///
    /// Entries live until the window disappears; a stale picture for a moment is the whole
    /// point (it is replaced as soon as the fresh capture lands), while an empty tile is the
    /// thing that reads as "loading".
    /// Hinter einem Lock statt `@MainActor`: geschrieben wird aus dem Capture-`Task`,
    /// gelesen synchron in `begin()` — und `SwitcherController` ist nicht MainActor-isoliert,
    /// eine Isolation hier hätte also den Aufrufer mitgerissen. Der Lock hält die Zugriffe
    /// zusammen, ohne den Rest des Projekts umzubauen.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var thumbnailCache: [CGWindowID: CGImage] = [:]

    /// Cached thumbnail for a window, if one was ever captured.
    static func cachedThumbnail(for id: CGWindowID) -> CGImage? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return thumbnailCache[id]
    }

    private static func storeThumbnail(_ image: CGImage, for id: CGWindowID) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        thumbnailCache[id] = image
    }

    /// Drops cache entries for windows that no longer exist, so the dictionary cannot grow
    /// without bound over a long uptime. Called with the current window list on each open.
    static func pruneThumbnailCache(keeping ids: [CGWindowID]) {
        let alive = Set(ids)
        cacheLock.lock(); defer { cacheLock.unlock() }
        thumbnailCache = thumbnailCache.filter { alive.contains($0.key) }
    }

    /// Captures thumbnails asynchronously via ScreenCaptureKit, reporting each one on the main thread.
    ///
    /// Captures run CONCURRENTLY (bounded), not one after another: the sequential loop made the
    /// last window of a fifteen-window list wait for the fourteen before it. The bound keeps a
    /// large window count from firing fifteen simultaneous captures at the compositor.
    static func captureThumbnails(for windows: [WindowInfo], update: @escaping (CGWindowID, CGImage) -> Void) {
        let ids = windows.map(\.id)
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else {
                return
            }
            let targets = ids.compactMap { id in content.windows.first(where: { $0.windowID == id }) }
            await withTaskGroup(of: (CGWindowID, CGImage)?.self) { group in
                var running = 0
                var iterator = targets.makeIterator()
                let maxConcurrent = 4

                func addNext() -> Bool {
                    guard let scWindow = iterator.next() else { return false }
                    group.addTask { await capture(scWindow) }
                    return true
                }
                while running < maxConcurrent, addNext() { running += 1 }

                for await result in group {
                    if let (id, image) = result {
                        storeThumbnail(image, for: id)
                        await MainActor.run { update(id, image) }
                    }
                    _ = addNext()
                }
            }
        }
    }

    /// One window's screenshot, scaled down to thumbnail size. nil when the capture fails
    /// (window closed mid-flight, permission revoked) — the caller then keeps whatever the
    /// cache already holds.
    private static func capture(_ scWindow: SCWindow) async -> (CGWindowID, CGImage)? {
        let scale = min(1.0, 720.0 / max(scWindow.frame.width, 1))
        let config = SCStreamConfiguration()
        config.width = max(1, Int(scWindow.frame.width * scale))
        config.height = max(1, Int(scWindow.frame.height * scale))
        config.showsCursor = false
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
            return nil
        }
        return (scWindow.windowID, image)
    }
}
