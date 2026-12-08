import AppKit
import SwiftUI

enum SwitcherMode {
    case allApps    // Cmd-Tab
    case currentApp // Option-Tab
}

final class SwitcherController {
    private var eventTap: CFMachPort?
    private let state = SwitcherState()
    private var panel: NSPanel?
    private var mode: SwitcherMode = .allApps
    private(set) var isActive = false

    private enum KeyCode {
        static let tab: Int64 = 48
        static let backtick: Int64 = 50
        static let escape: Int64 = 53
        static let returnKey: Int64 = 36
        static let left: Int64 = 123
        static let right: Int64 = 124
        static let down: Int64 = 125
        static let up: Int64 = 126
    }

    private var mouseLocationAtOpen: CGPoint = .zero

    /// Most recently used windows, newest first. Drives the order in the switcher so a
    /// quick Cmd-Tab always flips back to the window you came from.
    ///
    /// Gefüttert von `observeFocus`, nicht nur von Peek selbst: Wechsel per Maus, Dock oder
    /// Klick müssen genauso zählen. Vorher kannte die Liste nur Fenster, die über Peek
    /// angesteuert wurden — nach einer Stunde Maus-Arbeit rangierten die alten Peek-Ziele vor
    /// dem eigentlich letzten Fenster, das dann irgendwo bei Position 10 lag (Nick, 2026-09-18).
    private var mruWindowIDs: [CGWindowID] = []
    private var focusObserver: AXObserver?
    private var sessionID = 0

    private func bumpMRU(_ id: CGWindowID) {
        mruWindowIDs.removeAll { $0 == id }
        mruWindowIDs.insert(id, at: 0)
        if mruWindowIDs.count > 100 { mruWindowIDs.removeLast() }
    }

    private func sortedByMRU(_ windows: [WindowInfo]) -> [WindowInfo] {
        let rank = Dictionary(mruWindowIDs.enumerated().map { ($1, $0) },
                              uniquingKeysWith: { first, _ in first })
        return windows.enumerated().sorted { a, b in
            let ra = rank[a.element.id] ?? Int.max
            let rb = rank[b.element.id] ?? Int.max
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    func start() {
        state.commitHandler = { [weak self] index in self?.commit(index: index) }
        state.cancelHandler = { [weak self] in self?.cancel() }
        state.hoverHandler = { [weak self] index in
            guard let self, self.isActive else { return }
            // Only react once the mouse actually moved, otherwise a resting cursor
            // immediately overrides the keyboard selection when the panel opens
            let location = NSEvent.mouseLocation
            guard abs(location.x - self.mouseLocationAtOpen.x) > 10
                || abs(location.y - self.mouseLocationAtOpen.y) > 10 else { return }
            if self.state.selectedIndex != index {
                self.state.selectedIndex = index
            }
        }
        createEventTap()
        startFocusTracking()
    }

    // MARK: - Focus tracking

    /// Follows the focused window of whichever app is frontmost. An AXObserver only watches
    /// one process, so it is re-created whenever another app comes to the front.
    private func startFocusTracking() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.observeFocus(of: app.processIdentifier)
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            observeFocus(of: front.processIdentifier)
        }
    }

    /// A freshly launched app (seen with Chrome web apps like Gmail) refuses the AX
    /// registration for a few hundred ms with `cannotComplete`. Without a retry its focus
    /// went unobserved until the next app switch (Nick, 2026-12-08).
    private func observeFocus(of pid: pid_t, attempt: Int = 0) {
        if let old = focusObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .commonModes)
            focusObserver = nil
        }
        let callback: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            let controller = Unmanaged<SwitcherController>.fromOpaque(refcon).takeUnretainedValue()
            if let id = SwitcherController.windowID(of: element) { controller.bumpMRU(id) }
        }
        var observer: AXObserver?
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let result = AXObserverAddNotification(observer, AXUIElementCreateApplication(pid),
                                               kAXFocusedWindowChangedNotification as CFString,
                                               Unmanaged.passUnretained(self).toOpaque())
        if result == .cannotComplete && attempt < 15 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self?.observeFocus(of: pid, attempt: attempt + 1)
            }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        focusObserver = observer
        if let id = Self.focusedWindowID(of: pid) { bumpMRU(id) }
    }

    /// The frontmost app's focused window — nil when it has none, e.g. Finder showing
    /// only the desktop.
    private static func focusedWindowID(of pid: pid_t) -> CGWindowID? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                                            kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return Self.windowID(of: value as! AXUIElement)
    }

    private static func windowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    // MARK: - Event tap

    private func createEventTap() {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<SwitcherController>.fromOpaque(refcon).takeUnretainedValue()
            return controller.handle(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            // Happens while the accessibility permission is still missing — retry later
            NSLog("Peek: Event-Tap konnte nicht erstellt werden, neuer Versuch in 2s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.createEventTap()
            }
            return
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags

        if !isActive {
            guard type == .keyDown, keyCode == KeyCode.tab else {
                return Unmanaged.passUnretained(event)
            }
            // Without a window to show, the key goes to the app — otherwise Option-Tab was
            // lost in apps that have no window open (security review 2026-12-08)
            if flags.contains(.maskCommand) && !flags.contains(.maskAlternate) {
                return begin(mode: .allApps, backwards: flags.contains(.maskShift)) ? nil : Unmanaged.passUnretained(event)
            }
            if flags.contains(.maskAlternate) && !flags.contains(.maskCommand) {
                return begin(mode: .currentApp, backwards: flags.contains(.maskShift)) ? nil : Unmanaged.passUnretained(event)
            }
            return Unmanaged.passUnretained(event)
        }

        // Switcher is open
        switch type {
        case .flagsChanged:
            let stillHeld = mode == .allApps
                ? flags.contains(.maskCommand)
                : flags.contains(.maskAlternate)
            if !stillHeld {
                commit(index: state.selectedIndex)
            }
            return Unmanaged.passUnretained(event)

        case .keyDown:
            switch keyCode {
            case KeyCode.tab:
                flags.contains(.maskShift) ? selectPrevious() : selectNext()
            case KeyCode.backtick:
                selectPrevious()
            case KeyCode.right:
                selectNext()
            case KeyCode.left:
                selectPrevious()
            case KeyCode.down:
                moveVertically(1)
            case KeyCode.up:
                moveVertically(-1)
            case KeyCode.returnKey:
                commit(index: state.selectedIndex)
            case KeyCode.escape:
                cancel()
            default:
                break
            }
            return nil // swallow all keys while the switcher is open

        case .keyUp:
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: - Lifecycle

    /// Returns false when there is nothing to switch to and no session was started.
    private func begin(mode: SwitcherMode, backwards: Bool) -> Bool {
        var windows = WindowManager.listWindows()
        if mode == .currentApp {
            let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            windows = windows.filter { $0.pid == frontPid }
        }
        guard !windows.isEmpty else { return false }

        // Move the focused window to the head of the history, then sort by history — this
        // puts the previous window at position 2. Deliberately the AX focus and not
        // `windows[0]`: with the desktop clicked, Finder is frontmost but owns no window, and
        // the z-order head is the window you actually want to go back to.
        let focused = NSWorkspace.shared.frontmostApplication.flatMap { Self.focusedWindowID(of: $0.processIdentifier) }
        if let focused { bumpMRU(focused) }
        windows = sortedByMRU(windows)

        // Letztes bekanntes Bild SOFORT setzen, damit das Raster gefüllt aufgeht statt sich
        // sichtbar Kachel für Kachel zu füllen. Die frische Aufnahme unten ersetzt es, sobald
        // sie da ist (Nick, 2026-09-05: "lädt er bei jedem mal wieder alle fenster durch").
        WindowManager.pruneThumbnailCache(keeping: windows.map(\.id))
        for i in windows.indices {
            windows[i].thumbnail = WindowManager.cachedThumbnail(for: windows[i].id)
        }

        self.mode = mode
        isActive = true
        sessionID += 1
        mouseLocationAtOpen = NSEvent.mouseLocation
        state.windows = windows
        state.columns = columnCount(for: windows.count)
        // Start on the second entry only when the first one is the window we are already in
        if windows.count > 1 {
            state.selectedIndex = backwards ? windows.count - 1 : (windows[0].id == focused ? 1 : 0)
        } else {
            state.selectedIndex = 0
        }

        // Show the panel only after a short delay: a quick tap switches straight
        // to the previous window without the panel ever flashing up
        let session = sessionID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.isActive, self.sessionID == session else { return }
            self.showPanel()
        }

        WindowManager.captureThumbnails(for: windows) { [weak self] id, image in
            guard let self, self.isActive else { return }
            if let index = self.state.windows.firstIndex(where: { $0.id == id }) {
                self.state.windows[index].thumbnail = image
            }
        }
        return true
    }

    private func commit(index: Int) {
        guard isActive else { return }
        isActive = false
        panel?.orderOut(nil)
        if state.windows.indices.contains(index) {
            let window = state.windows[index]
            bumpMRU(window.id)
            WindowManager.raise(window)
        }
        state.windows = []
    }

    private func cancel() {
        guard isActive else { return }
        isActive = false
        panel?.orderOut(nil)
        state.windows = []
    }

    // MARK: - Selection

    private func selectNext() {
        guard !state.windows.isEmpty else { return }
        state.selectedIndex = (state.selectedIndex + 1) % state.windows.count
    }

    private func selectPrevious() {
        guard !state.windows.isEmpty else { return }
        state.selectedIndex = (state.selectedIndex - 1 + state.windows.count) % state.windows.count
    }

    private func moveVertically(_ direction: Int) {
        let target = state.selectedIndex + direction * state.columns
        if state.windows.indices.contains(target) {
            state.selectedIndex = target
        }
    }

    private func columnCount(for count: Int) -> Int {
        let usableWidth = (NSScreen.main?.visibleFrame.width ?? 1440) - 120
        let cellWidth: CGFloat = 288 // cell + spacing
        return max(1, min(count, Int(usableWidth / cellWidth)))
    }

    // MARK: - Panel

    private func showPanel() {
        guard let screen = NSScreen.main else { return }
        if panel == nil {
            let p = NSPanel(contentRect: .zero,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.acceptsMouseMovedEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel = p
        }
        guard let panel else { return }

        // Fresh hosting view so fittingSize measures the current window list
        let hosting = NSHostingView(rootView: SwitcherView(state: state))
        panel.contentView = hosting
        var size = hosting.fittingSize
        size.width = min(size.width, screen.visibleFrame.width - 40)
        size.height = min(size.height, screen.visibleFrame.height - 40)
        let origin = CGPoint(x: screen.frame.midX - size.width / 2,
                             y: screen.frame.midY - size.height / 2)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }
}
