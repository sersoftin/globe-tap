import AppKit
import Carbon

/// `agent`: owns Globe. Holds the exclusive Carbon hot key 0xB3, which WindowServer sends only for a clean Globe tap,
/// while nothing says Globe must stay native, and makes exactly one TISSelectInputSource per press: no retries, no timers.
final class Agent {
    /// nil in the other roles.
    private(set) static var shared: Agent?

    nonisolated private static let signature: OSType = 0x4754_6170 // 'GTap'

    /// A macOS build the settings window allowed for this run only; nothing is persisted.
    var trialBuild: String?
    /// Why Globe is native right now; nil = armed.
    private(set) var pauseReason: String? = "запуск"
    var status: String { pauseReason.map { "Пауза: \($0)" } ?? "Работает: тап Globe переключает раскладку" }

    private let dryRun: Bool
    private let channel = Channel(fd: 3)
    private let indicator = Indicator()
    private lazy var menuBar = MenuBarItem { [unowned self] in quit("user: off until next login") }
    private var armed = false
    private var hotKey: EventHotKeyRef?
    private var hotKeyGeneration: UInt32 = 0 // bumped on every (un)registration: late presses of an old one are ignored
    private var sources: [TISInputSource] = []
    private var switchError: OSStatus? // a failed switch keeps Globe native until the set of sources changes
    private var lastTarget = "", lastSwitchAt = 0.0
    private var retained: [AnyObject] = []

    static func run(arguments: [String]) -> Never {
        role = .agent
        guard fcntl(3, F_GETFD) != -1 else { log("agent needs fd 3 from `globe-tap watch`"); exit(2) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory) // menu bar item, plate and settings window; no Dock icon
        let agent = Agent(dryRun: arguments.contains("--dry-run"))
        shared = agent
        agent.start()
        app.run()
        exit(0)
    }

    private init(dryRun: Bool) { self.dryRun = dryRun }

    private func start() {
        AppDelegate.shared.onReopen = { Update.reopened { SettingsWindow.shared.show() } }
        NSApp.delegate = AppDelegate.shared
        installHotKeyHandler()

        channel.onReadable { [unowned self] in
            guard let frames = channel.receive() else { quit("supervisor gone (EOF)") }
            for (kind, seq) in frames where kind == .ping {
                if !channel.send(.pong, seq) { log("pong \(seq) not sent") }
            }
        }
        signal(SIGINT, SIG_IGN) // Ctrl-C hits the whole foreground group: the supervisor decides
        signal(SIGTERM, SIG_IGN)
        retained.append(onSignal(SIGTERM) { [unowned self] in quit("SIGTERM") })
        if dryRun { // test hook: SIGUSR1 simulates a silent main-thread hang
            signal(SIGUSR1, SIG_IGN)
            retained.append(onSignal(SIGUSR1) { log("dry-run: hanging main thread"); while true { sleep(1000) } })
        }

        observeSystem()
        let distributed = DistributedNotificationCenter.default()
        distributed.observe(.showSettings) { _ in
            // Replaced under us (an update): the new binary re-registers the job instead, see Autostart.reregister().
            guard !Update.isPending else {
                distributed.post(.settingsShown, [Update.outdatedKey: true])
                return
            }
            SettingsWindow.shared.show()
            distributed.post(.settingsShown)
        }
        reevaluate()
        distributed.post(.agentStarted) // the settings window of the plain app hands itself over
    }

    private func observeSystem() {
        let distributed = DistributedNotificationCenter.default()
        distributed.observe(.selectedInputSourceChanged) { [unowned self] _ in sourceChanged() }
        distributed.observe(.enabledInputSourcesChanged) { [unowned self] _ in switchError = nil; reevaluate() }
        distributed.observe(.globeKeySettingChanged) { [unowned self] _ in reevaluate() }
        // Caps Lock switching changes what an absent AppleFnUsageType means but is not publicly readable:
        // drop the confirmation, so Globe goes native until the user confirms again.
        distributed.observe(.capsLockSwitchingChanged) { [unowned self] _ in
            do { try Verified.revokeGlobe() } catch { quit("cannot revoke confirmation: \(error)") } // never keep Globe then
            reevaluate()
        }

        let workspace = NSWorkspace.shared
        // A documented backstop for the private notifications above, and when an Accessibility grant takes effect.
        _ = workspace.notificationCenter.addObserver(of: workspace, for: .didDeactivateApplication) { [unowned self] message in
            if message.application.bundleIdentifier == "com.apple.systempreferences" { reevaluate() }
        }
        // Another program may have held 0xB3 exclusively: one more attempt whenever a program quits. Never a loop or a fight.
        _ = workspace.notificationCenter.addObserver(of: workspace, for: .didTerminateApplication) { [unowned self] _ in
            if !armed { reevaluate() }
        }
    }

    // MARK: Owning Globe

    /// Re-reads everything that decides whether the agent may own Globe and (un)registers the hot key to match.
    func reevaluate() {
        sources = TISInputSource.selectableKeyboards
        var reason = reasonToStayNative()
        if reason == nil && !armed { reason = register() }
        if let reason {
            if armed { unregister() }
            if pauseReason != reason { log("paused: \(reason)") }
        }
        pauseReason = reason
        channel.send(armed ? .ready : .paused)
        menuBar.update(status: status, paused: pauseReason != nil)
        SettingsWindow.shared.refresh()
    }

    /// Why Globe must stay native right now, or nil when the agent may own it.
    private func reasonToStayNative() -> String? {
        if let switchError { return "ошибка переключения раскладки (\(switchError))" }
        let build = System.build
        if build.isEmpty { return "версия macOS не определена" } // "" must never match a trial or an allowed build
        if build != trialBuild && !Verified.builds.contains(build) { return "macOS \(build) не проверена" }
        if sources.count < 2 { return "меньше двух раскладок" }
        switch System.globeUsage {
        case 1?: break
        case nil: if !Verified.isGlobeConfirmed { return "Globe не подтверждён" }
        case let usage?: return "Globe настроен на другое действие (\(usage))"
        }
        // Key events reach the supervisor's Fn-up monitor only with Accessibility (NSEvent.h): no liveness check without it.
        return AXIsProcessTrusted() ? nil : "нет «Универсального доступа»"
    }

    /// nil when registered, otherwise why not.
    private func register() -> String? {
        hotKeyGeneration &+= 1
        if dryRun {
            log("dry-run: would register exclusive 0xB3")
        } else {
            let id = EventHotKeyID(signature: Self.signature, id: hotKeyGeneration)
            let status = RegisterEventHotKey(0xB3, 0, id, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey)
            // eventHotKeyExistsErr: someone else holds it exclusively. Never fight: stay native.
            guard status == noErr else { hotKey = nil; return "Globe занят другой программой (\(status))" }
        }
        armed = true
        log("armed (\(sources.count) sources)")
        return nil
    }

    private func unregister() {
        // A failed unregister would leave Globe captured by a paused agent: release it by dying instead.
        if let hotKey, UnregisterEventHotKey(hotKey) != noErr { self.hotKey = nil; quit("UnregisterEventHotKey failed") }
        hotKey = nil
        hotKeyGeneration &+= 1 // presses already queued for the old registration are ignored
        armed = false
    }

    /// Releases Globe and exits 0, which the supervisor takes as "don't restart".
    func quit(_ why: String) -> Never {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        log("exit 0: \(why)")
        exit(0)
    }

    private func installHotKeyHandler() {
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                  key.signature == Agent.signature else { return OSStatus(eventNotHandledErr) }
            let generation = key.id
            MainActor.assumeIsolated { Agent.shared?.globePressed(generation: generation) } // Carbon calls on the main thread
            return noErr
        }, 1, &pressed, nil, nil)
        if status != noErr { quit("InstallEventHandler = \(status)") }
    }

    private func globePressed(generation: UInt32) {
        if armed && generation == hotKeyGeneration { switchToNextSource() }
    }

    // MARK: Switching

    private func switchToNextSource() {
        guard let current = TISInputSource.current else { return }
        var index = sources.firstIndex { $0.id == current.id }
        if index == nil { // the set of sources changed: re-check eligibility (the fingerprint) before acting on it
            reevaluate()
            guard armed else { return }
            index = sources.firstIndex { $0.id == current.id }
        }
        let target = sources[((index ?? -1) + 1) % sources.count] // armed means at least two
        let status = TISSelectInputSource(target)
        guard status == noErr else {
            log("TISSelectInputSource = \(status)")
            switchError = status
            reevaluate()
            return
        }
        lastTarget = target.id
        lastSwitchAt = GetCurrentEventTime()
        indicator.show(target)
    }

    /// Observation only, never acts: a different source right after our switch means someone switched it back.
    private func sourceChanged() {
        menuBar.update(status: status, paused: pauseReason != nil) // the menu bar shows the current layout
        let currentID = TISInputSource.current?.id
        indicator.sourceChanged(to: currentID)
        let elapsed = GetCurrentEventTime() - lastSwitchAt
        guard elapsed < 0.25, let currentID, currentID != lastTarget else { return }
        let front = NSWorkspace.shared.frontmostApplication
        log(String(format: "revert: selected %@, %.0f ms later %@ (front=%@ pid=%d)", lastTarget, elapsed * 1000, currentID,
                   front?.bundleIdentifier ?? "?", front?.processIdentifier ?? 0))
    }
}

/// The current layout in the menu bar, with ⏸ while Globe is native.
final class MenuBarItem {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let state = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    init(turnOff: @escaping () -> Void) {
        let menu = NSMenu()
        menu.addItem(state)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem("Настройки…") { SettingsWindow.shared.show() })
        menu.addItem(NSMenuItem("Выключить до следующего входа", action: turnOff))
        item.menu = menu
        item.button?.toolTip = "GlobeTap"
    }

    func update(status: String, paused: Bool) {
        let layout = TISInputSource.current?.shortName ?? "?"
        item.button?.title = paused ? "\(layout) ⏸" : layout
        item.button?.setAccessibilityLabel("GlobeTap, \(layout)" + (paused ? ", пауза" : ""))
        state.title = status
    }
}
