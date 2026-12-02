import AppKit
import ServiceManagement

/// The settings window: the same window in the agent and in the plain app opened from Finder (`ui`).
final class SettingsWindow {
    static let shared = SettingsWindow()

    /// A Globe check is running: GlobeTap stays out of the way while the user taps Globe.
    private(set) var isChecking = false
    private var checkFingerprint = "" // the configuration the check started with: a "yes" counts only for it

    private var window: NSWindow?
    private let status = NSTextField(wrappingLabelWithString: "")
    private let globeText = NSTextField(wrappingLabelWithString: "")
    private let accessText = NSTextField(wrappingLabelWithString: "")
    private let autostartText = NSTextField(wrappingLabelWithString: "")
    private let buildText = NSTextField(wrappingLabelWithString: "")
    private lazy var checkButton = NSButton("Проверить Globe") { [unowned self] in startCheck() }
    private lazy var yesButton = NSButton("Раскладка сменилась") { [unowned self] in finishCheck(switched: true) }
    private lazy var noButton = NSButton("Не сменилась") { [unowned self] in finishCheck(switched: false) }
    private lazy var accessButton = NSButton("Открыть «Универсальный доступ»") {
        // The prompt adds GlobeTap to the list; its key is kAXTrustedCheckOptionPrompt, a C global Swift 6 can't share.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    private lazy var autostartCheckbox = NSButton(checkboxWithTitle: "Запускать GlobeTap при входе в систему",
                                                  target: Target { [unowned self] _ in toggleAutostart() },
                                                  action: #selector(Target.fire))
    private lazy var approveButton = NSButton("Открыть «Объекты входа»") { SMAppService.openSystemSettingsLoginItems() }
    private lazy var tryBuildButton = NSButton("Попробовать на этой версии") { [unowned self] in tryBuild() }
    private lazy var allowBuildButton = NSButton("Всё работает — разрешить навсегда") { [unowned self] in allowBuild() }

    private var agent: Agent? { Agent.shared }

    func show() {
        if window == nil { build() }
        reevaluate()
        window?.center()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless() // activation is cooperative: without a yield from the active app we may stay behind
    }

    /// In the agent, re-decides ownership of Globe, which refreshes the window; in the plain app just refreshes.
    private func reevaluate() {
        if let agent { agent.reevaluate() } else { refresh() }
    }

    // MARK: Layout

    private func build() {
        let intro = NSTextField(wrappingLabelWithString:
            "Тап Globe переключает раскладку — без большого окна и без задержки. Fn+клавиши и удержание Globe работают как обычно.")
        status.font = .boldSystemFont(ofSize: 13)
        let stack = NSStackView(views: [
            intro, status,
            section("1. Globe", globeText, row(checkButton, yesButton, noButton)),
            section("2. Универсальный доступ", accessText, accessButton),
            section("3. Автозапуск", autostartCheckbox, autostartText, approveButton),
            section("Версия macOS", buildText, row(tryBuildButton, allowBuildButton)),
            row(NSButton("Удалить GlobeTap…") { [unowned self] in uninstall() }),
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for text in [intro, status, globeText, accessText, autostartText, buildText] { text.preferredMaxLayoutWidth = 480 }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 10), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "GlobeTap"
        window.isReleasedWhenClosed = false
        window.contentView = stack
        self.window = window

        // Back from System Settings: permissions may have changed.
        _ = NotificationCenter.default.addObserver(of: NSApp, for: .didBecomeActive) { [unowned self] _ in reevaluate() }
        // A Caps Lock switching change during a Globe check makes its answer meaningless: the user must tap again.
        DistributedNotificationCenter.default().observe(.capsLockSwitchingChanged) { [unowned self] _ in
            guard isChecking else { return }
            isChecking = false
            reevaluate()
        }
        // An accessory app shows no menu bar, but its key equivalents still work: ⌘W closes this window.
        let windowMenu = NSMenu()
        windowMenu.addItem(withTitle: "Закрыть", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let menuBarItem = NSMenuItem()
        menuBarItem.submenu = windowMenu
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu?.addItem(menuBarItem)
    }

    private func section(_ title: String, _ views: NSView...) -> NSView {
        let head = NSTextField(labelWithString: title)
        head.font = .boldSystemFont(ofSize: 13)
        let stack = NSStackView(views: [head] + views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        return stack
    }

    private func row(_ views: NSView...) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.spacing = 8
        return stack
    }

    // MARK: State

    func refresh() {
        guard let window else { return }
        status.stringValue = agent?.status ?? (Autostart.state == .on
            ? "GlobeTap не отвечает. Если его выключали из меню, он запустится при следующем входе — или выключите и включите автозапуск (шаг 3)."
            : "Не запущен — включите автозапуск (шаг 3)")

        let usage = System.globeUsage, confirmed = Verified.isGlobeConfirmed
        globeText.stringValue = switch (usage, isChecking) {
        case (_, true): "GlobeTap сейчас не вмешивается. Тапните Globe один раз в любом текстовом поле и ответьте: раскладка сменилась?"
        case (1?, _): "✓ Globe настроен на смену раскладки — проверка не нужна."
        case (nil, _): confirmed ? "✓ Проверено: Globe штатно меняет раскладку."
            : "Нужна проверка: штатно ли Globe меняет раскладку (иначе GlobeTap его не трогает)."
        case (let usage?, _): "Globe назначено другое действие (\(usage)) в Настройках → Клавиатура. GlobeTap его не трогает."
        }
        checkButton.isHidden = usage != nil || isChecking
        checkButton.title = confirmed ? "Проверить снова" : "Проверить Globe"
        yesButton.isHidden = !isChecking
        noButton.isHidden = !isChecking

        let trusted = AXIsProcessTrusted()
        accessText.stringValue = trusted ? "✓ Разрешено: GlobeTap страхует Globe от зависания, плашка появляется у текстового курсора."
            : "Обязательно: без «Универсального доступа» GlobeTap не видит отпускание Globe и не может его страховать, поэтому Globe работает штатно. Включите GlobeTap в списке."
        accessButton.isHidden = trusted

        let autostart = Autostart.state
        autostartCheckbox.state = autostart == .off ? .off : .on
        autostartText.stringValue = switch autostart {
        case .on: "✓ GlobeTap запускается при входе и перезапускается при сбое."
        case .needsApproval: "Разрешите GlobeTap в Настройках → Основные → Объекты входа."
        case .off: "Выключено."
        }
        approveButton.isHidden = autostart != .needsApproval

        let build = System.build
        let allowed = Verified.builds.contains(build), trying = agent?.trialBuild == build
        buildText.stringValue = if allowed { "✓ macOS \(build) проверена." }
            else if trying { "Пробный режим до перезапуска. Тапните Globe несколько раз: если появится большое окно или раскладка переключится дважды — выключите GlobeTap в меню, разрешение не сохранится." }
            else if agent != nil { "macOS \(build) ещё не проверена с GlobeTap — Globe работает штатно." }
            else { "macOS \(build) ещё не проверена. Включите автозапуск (шаг 3) — настройки откроются в запущенном GlobeTap, проверьте версию там." }
        tryBuildButton.isHidden = allowed || trying || agent == nil
        allowBuildButton.isHidden = allowed || !trying

        window.contentView?.layoutSubtreeIfNeeded()
        if let size = window.contentView?.fittingSize { window.setContentSize(size) }
    }

    // MARK: Actions

    /// The old "yes" is revoked first, so the agent releases Globe and the user sees the system's own behaviour.
    private func startCheck() {
        do { try Verified.revokeGlobe() } catch { return alert("Не удалось сбросить проверку: \(error.localizedDescription)") }
        isChecking = true
        checkFingerprint = Verified.fingerprint
        reevaluate()
    }

    private func finishCheck(switched: Bool) {
        isChecking = false
        if switched && Verified.fingerprint != checkFingerprint {
            alert("Набор раскладок изменился во время проверки — проверьте ещё раз.")
        } else if switched {
            do { try Verified.confirmGlobe(checkFingerprint) } catch {
                alert("Не удалось сохранить: \(error.localizedDescription)")
            }
        }
        reevaluate()
        if agent == nil { Self.handOverToAgent() } // a running agent re-decides with the new answer and takes the window
    }

    /// Until the user confirms it works, a new macOS build is allowed only for this run.
    private func tryBuild() {
        agent?.trialBuild = System.build
        reevaluate()
    }

    private func allowBuild() {
        do { try Verified.allow(build: System.build) } catch {
            return alert("Не удалось сохранить: \(error.localizedDescription)")
        }
        reevaluate()
    }

    private func toggleAutostart() {
        if autostartCheckbox.state == .on {
            if let error = Autostart.enable() { alert("Не удалось включить автозапуск: \(error)") }
            // A started agent posts `agentStarted` and runApp() hands this window over (kept while a check runs).
        } else if confirm("Выключить автозапуск?", agent != nil
                    ? "GlobeTap сразу завершится и не будет запускаться при входе. Globe будет работать штатно."
                    : "GlobeTap не будет запускаться при входе. Globe будет работать штатно.", button: "Выключить"),
                  let error = Autostart.disable() { // in the agent success also ends this process
            alert("Не удалось выключить автозапуск: \(error)")
        }
        refresh() // after "Отмена" the checkbox returns to the real state
    }

    private func uninstall() {
        guard confirm("Удалить GlobeTap?",
                      "Будут удалены автозапуск, настройки и журнал; GlobeTap закроется. Системные настройки Globe GlobeTap не менял. Затем перенесите GlobeTap из «Программ» в корзину и по желанию удалите его из «Универсального доступа».",
                      button: "Удалить") else { return }
        // Autostart first: if it cannot be turned off, nothing is removed and GlobeTap must not claim it is gone.
        if let error = Autostart.disable() { return alert("Не удалось выключить автозапуск, GlobeTap не удалён: \(error)") }
        // In the agent launchd is now stopping us; its SIGTERM waits on this queue until this synchronous cleanup ends.
        for file in [Paths.allowedBuilds, Paths.confirmation, Paths.log, Paths.oldLog] {
            try? FileManager.default.removeItem(at: file)
        }
        _ = Paths.support.withUnsafeFileSystemRepresentation { $0.map(rmdir) } // only if empty: never delete what isn't ours
        exit(0)
    }

    private func alert(_ text: String) {
        let alert = NSAlert()
        alert.messageText = text
        alert.runModal()
    }

    private func confirm(_ question: String, _ details: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = details
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Отмена")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: The plain app

    /// Opened from Finder or Launchpad: hand over to a running agent, else show the window here.
    static func runApp() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        AppDelegate.shared.quitsWithLastWindow = true
        AppDelegate.shared.onReopen = { shared.show() }
        app.delegate = AppDelegate.shared

        var reregistered = false, agentStarted = false
        func reregisterOnce() {
            guard !reregistered else { return }
            reregistered = true
            Autostart.reregister()
            // A launch refused for the old constraint is forgotten only ~10 s later (BTM invalidateLaunchItem, observed):
            // a registration before that is refused again. One retry after it; a started agent ends us before then.
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                if !agentStarted && Autostart.state == .on { Autostart.reregister() }
            }
        }
        let distributed = DistributedNotificationCenter.default()
        distributed.observe(.settingsShown) { note in
            // An outdated agent (an update) stays put until re-registered; any other answer means it took the window.
            if note.userInfo?[Update.outdatedKey] != nil { reregisterOnce() } else { exit(0) }
        }
        distributed.observe(.agentStarted) { _ in
            agentStarted = true
            if !shared.isChecking { handOverToAgent() }
        }
        handOverToAgent()
        // Give a running agent a moment to answer before showing our own window.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            if Autostart.state == .on { reregisterOnce() } // enabled, yet silent: see Autostart.reregister()
            shared.show()
        }
        app.run()
        exit(0)
    }

    /// Asks a running agent to show its own window; its `settingsShown` answer ends the plain app.
    private static func handOverToAgent() {
        // Activation is cooperative: let the agent's window come to the front.
        if let agent = NSRunningApplication.runningApplications(withBundleIdentifier: Autostart.label)
            .first(where: { $0.processIdentifier != getpid() && $0.activationPolicy == .accessory }) {
            NSApp.yieldActivation(to: agent)
        }
        DistributedNotificationCenter.default().post(.showSettings)
    }
}
