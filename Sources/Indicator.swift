import AppKit
import Carbon
import Synchronization

/// The small EN/RU plate under the caret for 0.7 s. Never on the switching path: the Accessibility lookup runs on its
/// own queue and every stale request is dropped.
final class Indicator {
    /// The newest tap; the AX queue reads it to skip requests that are already stale.
    nonisolated private static let latestTap = Atomic(0)
    /// AX is a synchronous IPC to the focused app: keep it off the main thread.
    nonisolated private static let axQueue = DispatchQueue(label: "ax")

    private lazy var panel = makePanel()
    private let label = NSTextField(labelWithString: "")
    private var shownSource = ""
    private var hideToken = 0

    func show(_ source: TISInputSource) {
        let tap = Self.latestTap.wrappingAdd(1, ordering: .relaxed).newValue
        let layout = source.shortName, sourceID = source.id
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier // the app at tap time, not later
        Self.axQueue.async {
            guard Self.latestTap.load(ordering: .relaxed) == tap else { return } // a newer tap queued its own request
            // Re-checked here: an Accessibility grant works without a restart.
            let anchor = AXIsProcessTrusted() ? caretAnchor() : nil
            DispatchQueue.main.async {
                guard Self.latestTap.load(ordering: .relaxed) == tap else { return } // never show an outdated layout
                // Switched back or another app took focus meanwhile: the plate would lie.
                guard TISInputSource.current?.id == sourceID,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self.present(layout, of: sourceID, at: anchor)
            }
        }
    }

    /// A visible plate must not keep showing a layout that was switched away meanwhile.
    func sourceChanged(to id: String?) {
        guard panel.isVisible, id != shownSource else { return }
        hideToken += 1
        panel.orderOut(nil)
    }

    private func present(_ layout: String, of sourceID: String, at anchor: CGRect?) {
        label.stringValue = layout
        panel.setFrameOrigin(Self.origin(anchor: anchor, mouse: NSEvent.mouseLocation, size: panel.frame.size,
                                         primaryHeight: NSScreen.screens.first?.frame.height ?? 0,
                                         screens: NSScreen.screens.map { ($0.frame, $0.visibleFrame) }))
        panel.alphaValue = 1 // also overrides a fade still in flight (checked: the WindowServer alpha stays 1)
        panel.orderFrontRegardless()
        shownSource = sourceID
        hideToken += 1
        let token = hideToken, panel = panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard token == self.hideToken else { return }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 0 } completionHandler: {
                MainActor.assumeIsolated { if token == self.hideToken { panel.orderOut(nil) } }
            }
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 44, height: 26), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let box = panel.contentView!
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.85).cgColor
        box.layer?.cornerRadius = 6
        label.alignment = .center
        label.font = .boldSystemFont(ofSize: 13)
        label.textColor = .white
        label.sizeToFit() // a label draws from its top: give it its natural height and center that in the box
        let height = label.frame.height
        label.frame = NSRect(x: 0, y: ((box.bounds.height - height) / 2).rounded(), width: box.bounds.width, height: height)
        label.autoresizingMask = [.width, .minYMargin, .maxYMargin]
        box.addSubview(label)
        return panel
    }

    /// The plate's Cocoa origin: below the anchor (an AX rect, top-left origin) or the mouse, above it when there is no
    /// room below, clamped to the visible frame of its screen. An anchor on no screen (bogus geometry) means the mouse.
    static func origin(anchor: CGRect?, mouse: NSPoint, size: NSSize, primaryHeight: CGFloat,
                       screens: [(frame: NSRect, visible: NSRect)]) -> NSPoint {
        func visibleFrame(at point: NSPoint) -> NSRect? { screens.first { $0.frame.contains(point) }?.visible }
        var target = NSRect(origin: mouse, size: .zero), dx: CGFloat = 12, gap: CGFloat = 12
        var visible = visibleFrame(at: mouse) ?? screens.first?.visible
        if let anchor {
            let rect = NSRect(x: anchor.minX, y: primaryHeight - anchor.maxY, width: anchor.width, height: anchor.height)
            if let frame = visibleFrame(at: NSPoint(x: rect.minX, y: rect.midY)) {
                (target, dx, gap, visible) = (rect, -4, 4, frame)
            }
        }
        var origin = NSPoint(x: target.minX + dx, y: target.minY - size.height - gap)
        guard let visible else { return origin }
        if origin.y < visible.minY { origin.y = target.maxY + gap }
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        return origin
    }
}

// MARK: - Accessibility (off the main thread)

/// Where the plate goes, in AX (top-left origin) screen coordinates: caret bounds, else the focused element's
/// bottom-left corner, else nil (the mouse). Reads only geometry the app already exposes.
/// The system-wide focus, not the frontmost app's: non-activating panels (Spotlight) have the keyboard but not the front.
nonisolated private func caretAnchor() -> CGRect? {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.1) // on the system-wide element: the timeout of every AX call we make
    guard let focused = attribute(system, kAXFocusedUIElementAttribute),
          CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
    let element = focused as! AXUIElement // type checked above: data from another process is checked, never trusted
    var range = CFRange()
    if value(attribute(element, kAXSelectedTextRangeAttribute), .cfRange, &range) {
        // An empty range often has no bounds: fall back to the character before the caret.
        for probe in [range, CFRange(location: max(range.location, 1) - 1, length: 1)] {
            var probeValue = probe
            guard let argument = AXValueCreate(.cfRange, &probeValue) else { continue }
            var bounds: CFTypeRef?
            var rect = CGRect.zero
            if AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                          argument, &bounds) == .success,
               value(bounds, .cgRect, &rect), rect.height > 0 {
                return probe.location == range.location ? rect : CGRect(x: rect.maxX, y: rect.minY, width: 0, height: rect.height)
            }
        }
    }
    var position = CGPoint.zero, size = CGSize.zero
    if value(attribute(element, kAXPositionAttribute), .cgPoint, &position),
       value(attribute(element, kAXSizeAttribute), .cgSize, &size), size.height > 0 {
        return CGRect(x: position.x + 6, y: position.y + size.height - 22, width: 0, height: 18)
    }
    return nil
}

nonisolated private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

nonisolated private func value<T: BitwiseCopyable>(_ object: CFTypeRef?, _ type: AXValueType, _ out: inout T) -> Bool {
    guard let object, CFGetTypeID(object) == AXValueGetTypeID() else { return false }
    return AXValueGetValue(object as! AXValue, type, &out)
}
