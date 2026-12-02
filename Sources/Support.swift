import AppKit
import Carbon

// MARK: - Log

enum Role: String { case watch, agent, ui }
var role = Role.ui

/// One line on stderr: ~/Library/Logs/GlobeTap.log for `watch` and its agent.
func log(_ message: String) {
    // write(contentsOf:) throws instead of raising an uncatchable exception (disk full): a lost line is fine.
    try? FileHandle.standardError.write(contentsOf: Data("\(Date()) [\(role.rawValue) \(getpid())] \(message)\n".utf8))
}

enum Paths {
    static let support = URL.applicationSupportDirectory.appending(path: "GlobeTap", directoryHint: .isDirectory)
    static let allowedBuilds = support.appending(path: "allowed-builds")
    static let confirmation = support.appending(path: "confirmed-fingerprint")
    static let log = URL.libraryDirectory.appending(path: "Logs/GlobeTap.log")
    static let oldLog = log.appendingPathExtension("old")
}

// MARK: - What GlobeTap decides on

enum System {
    /// The macOS build, e.g. "26B131"; "" when unreadable, which keeps Globe native.
    static var build: String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// AppleFnUsageType as stored: 1 = change input source, nil = absent, -1 = not an integer (unsupported).
    static var globeUsage: Int? {
        let domain = "com.apple.HIToolbox" as CFString
        CFPreferencesAppSynchronize(domain)
        guard let value = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, domain) else { return nil }
        return value as? Int ?? -1
    }
}

/// What the user verified in the settings window.
enum Verified {
    static var builds: [String] {
        let text = (try? String(contentsOf: Paths.allowedBuilds, encoding: .utf8)) ?? ""
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }

    static func allow(build: String) throws {
        guard !builds.contains(build) else { return }
        try FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        try ((builds + [build]).joined(separator: "\n") + "\n").write(to: Paths.allowedBuilds, atomically: true, encoding: .utf8)
    }

    /// The public inputs that decide what an absent AppleFnUsageType means: the input sources and the keyboard type.
    static var fingerprint: String {
        let ids = TISInputSource.selectableKeyboards.map(\.id).sorted().joined(separator: ",")
        let jis = KBGetLayoutType(Int16(LMGetKbdType())) == OSType(kKeyboardJIS)
        return "sources=\(ids)|jis=\(jis)|fn=absent"
    }

    /// The user saw Globe switch layouts natively in exactly this configuration.
    static var isGlobeConfirmed: Bool {
        let saved = try? String(contentsOf: Paths.confirmation, encoding: .utf8)
        return saved?.trimmingCharacters(in: .whitespacesAndNewlines) == fingerprint
    }

    static func confirmGlobe(_ fingerprint: String) throws {
        try FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        try (fingerprint + "\n").write(to: Paths.confirmation, atomically: true, encoding: .utf8)
    }

    /// Throws only when a confirmation exists and stays.
    static func revokeGlobe() throws {
        do { try FileManager.default.removeItem(at: Paths.confirmation) } catch CocoaError.fileNoSuchFile {}
    }
}

extension TISInputSource {
    static var current: TISInputSource? { TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() }

    static var selectableKeyboards: [TISInputSource] {
        let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                      kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        return TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    }

    var id: String { property(kTISPropertyInputSourceID) ?? "" }

    /// "EN", "RU": the first language of the source.
    var shortName: String {
        guard let language = (property(kTISPropertyInputSourceLanguages) as [String]?)?.first else { return "?" }
        return language.prefix(2).uppercased()
    }

    private func property<T>(_ key: CFString) -> T? {
        TISGetInputSourceProperty(self, key).flatMap { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() as? T }
    }
}

// MARK: - Notifications

extension Notification.Name {
    // Ours, between the processes.
    static let showSettings = Notification.Name("local.globe-tap.show-settings")
    static let settingsShown = Notification.Name("local.globe-tap.settings-shown")
    static let agentStarted = Notification.Name("local.globe-tap.agent-started")
    // The system's.
    static let selectedInputSourceChanged = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
    static let enabledInputSourcesChanged = Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String)
    static let globeKeySettingChanged = Notification.Name("AppleKeyboardPreferencesFnKeySettingChangedNotification")
    static let capsLockSwitchingChanged = Notification.Name("AppleRomanSwitchSettingChangedNotification")
}

extension DistributedNotificationCenter {
    /// System senders may post without "deliver immediately": an inactive accessory app would get them only on activation.
    func observe(_ name: Notification.Name, _ handler: @escaping (Notification) -> Void) {
        let target = Target { ($0 as? Notification).map(handler) }
        addObserver(target, selector: #selector(Target.fire), name: name, object: nil, suspensionBehavior: .deliverImmediately)
    }

    func post(_ name: Notification.Name, _ userInfo: [AnyHashable: Any]? = nil) {
        postNotificationName(name, object: nil, userInfo: userInfo, deliverImmediately: true)
    }
}

// MARK: - AppKit glue

/// AppKit holds targets and selector observers weakly: closure targets live as long as the process.
final class Target: NSObject {
    private static var all: [Target] = []
    private let action: (Any?) -> Void

    init(_ action: @escaping (Any?) -> Void) {
        self.action = action
        super.init()
        Self.all.append(self)
    }

    @objc func fire(_ sender: Any?) { action(sender) }
}

extension NSMenuItem {
    convenience init(_ title: String, action: @escaping () -> Void) {
        self.init(title: title, action: #selector(Target.fire), keyEquivalent: "")
        let handler = Target { _ in action() } // kept alive by Target itself
        target = handler
    }
}

extension NSButton {
    convenience init(_ title: String, action: @escaping () -> Void) {
        self.init(title: title, target: Target { _ in action() }, action: #selector(Target.fire))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let shared = AppDelegate() // NSApp.delegate is weak
    var onReopen: () -> Void = {}
    var quitsWithLastWindow = false

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        onReopen()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { quitsWithLastWindow }
}

/// A main-queue handler for `signal`; the caller decides the process-level disposition.
func onSignal(_ signal: Int32, _ handler: @escaping () -> Void) -> DispatchSourceSignal {
    let source = DispatchSource.makeSignalSource(signal: signal, queue: .main)
    source.setEventHandler(handler: handler)
    source.resume()
    return source
}
