import AppKit

/// `watch`, the login item. Spawns the agent with the channel on fd 3 and kills it when it stops, ignores SIGTERM or
/// misses a deadline; restarts it with backoff and leaves Globe native after three quick failures in a row.
/// Liveness is checked only when it matters: on the physical Fn release, and on an app switch, because Secure Input
/// (password fields, Secure Keyboard Entry) hides key events, Fn-up included, from the monitor.
final class Supervisor {
    private enum State { case starting, supervising, pinging, terminating, killing, backoff }
    private enum Deadline { case start, ping, term, backoff }

    private static let startTimeout = 5.0, pingTimeout = 1.0, termTimeout = 2.0
    private static let stableRun = 600.0, quickFailureLimit = 3

    private let agentArguments: [String]
    private var state = State.backoff
    private var child: pid_t = 0
    private var channel: Channel?
    private var spawnedAt = DispatchTime.now()
    private var failures = 0
    private var seq: UInt32 = 0
    private var deadlineToken: UInt64 = 0 // each arm/disarm supersedes the deadlines already scheduled
    private var pending: Deadline?
    private var asleep = false, sessionActive = true, shuttingDown = false
    private var retained: [AnyObject] = [] // signal sources and the Fn monitor

    static func run(arguments: [String]) -> Never {
        role = .watch
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        redirectStderrToLog()
        let supervisor = Supervisor(agentArguments: arguments)
        supervisor.start()
        withExtendedLifetime(supervisor) { app.run() }
        exit(0)
    }

    private init(agentArguments: [String]) { self.agentArguments = agentArguments }

    private func start() {
        // A reopen may be routed to this process: forward it to the agent's settings window.
        AppDelegate.shared.onReopen = { Update.reopened { DistributedNotificationCenter.default().post(.showSettings) } }
        NSApp.delegate = AppDelegate.shared

        // SIGCHLD keeps its default disposition: SIG_IGN would auto-reap and hide stops.
        retained.append(onSignal(SIGCHLD) { [unowned self] in reapChild() })
        for terminating in [SIGTERM, SIGINT] {
            signal(terminating, SIG_IGN)
            retained.append(onSignal(terminating) { [unowned self] in shutDown() })
        }
        // Without the Fn-up monitor a hung agent would never be detected: don't capture Globe at all.
        guard let monitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [unowned self] event in
            if event.keyCode == 63 && !event.modifierFlags.contains(.function) { checkLiveness() }
        }) else { giveUp("cannot install the Fn-up monitor") }
        retained.append(monitor as AnyObject)
        if agentArguments.contains("--dry-run") { // test hook: SIGUSR1 stands in for a physical Fn release
            signal(SIGUSR1, SIG_IGN)
            retained.append(onSignal(SIGUSR1) { [unowned self] in checkLiveness() })
        }
        Channel.onBrokenWrite = { [unowned self] in // never orphan Globe's owner
            if child > 0 { kill(child, SIGKILL); waitpid(child, nil, 0) }
        }

        let workspace = NSWorkspace.shared, center = workspace.notificationCenter
        _ = center.addObserver(of: workspace, for: .willSleep) { [unowned self] _ in asleep = true; livenessConditionsChanged() }
        _ = center.addObserver(of: workspace, for: .didWake) { [unowned self] _ in asleep = false; livenessConditionsChanged() }
        _ = center.addObserver(of: workspace, for: .sessionDidResignActive) { [unowned self] _ in
            sessionActive = false
            livenessConditionsChanged()
        }
        _ = center.addObserver(of: workspace, for: .sessionDidBecomeActive) { [unowned self] _ in
            sessionActive = true
            livenessConditionsChanged()
        }
        _ = center.addObserver(of: workspace, for: .didActivateApplication) { [unowned self] _ in checkLiveness() }

        log("start \(System.build) args=\(agentArguments)")
        spawn()
    }

    // MARK: Agent process

    private func spawn() {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { giveUp("socketpair failed: \(errno)") }
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        for fd: Int32 in 0...2 { posix_spawn_file_actions_addinherit_np(&fileActions, fd) }
        posix_spawn_file_actions_adddup2(&fileActions, fds[1], 3)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) // stdio and fd 3 only
        let executable = Bundle.main.executablePath!
        let argv = ([executable, "agent"] + agentArguments).map { strdup($0) } + [nil]
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &fileActions, &attributes, argv, environ)
        argv.forEach { free($0) }
        posix_spawn_file_actions_destroy(&fileActions)
        posix_spawnattr_destroy(&attributes)
        close(fds[1])
        guard status == 0 else {
            close(fds[0])
            giveUp("posix_spawn failed: \(status)")
        }
        child = pid
        spawnedAt = .now()
        state = .starting
        let channel = Channel(fd: fds[0])
        channel.onReadable { [unowned self] in drainChannel() }
        self.channel = channel
        log("spawned agent \(pid)")
        if !asleep && sessionActive { arm(.start, after: Self.startTimeout) }
    }

    private func killChild() {
        if child > 0 { kill(child, SIGKILL) }
        state = .killing
    }

    private func reapChild() {
        while child > 0 {
            var status: Int32 = 0
            let result = waitpid(child, &status, WNOHANG | WUNTRACED)
            if result == 0 { return }
            if result < 0 {
                if errno == EINTR { continue }
                log("waitpid: \(errno): agent lost")
                reaped(exitCode: nil)
                return
            }
            switch ChildStatus(status) {
            case .stopped: // a stopped owner of the exclusive hot key kills Globe
                log("agent stopped: SIGKILL")
                killChild()
            case .exited(let code):
                log("agent exited \(code)")
                reaped(exitCode: code)
                return
            case .signaled(let signal):
                log("agent killed by signal \(signal)")
                reaped(exitCode: nil)
                return
            }
        }
    }

    private func reaped(exitCode: Int32?) {
        closeChannel()
        child = 0
        disarm()
        if shuttingDown { log("stopped"); exit(0) }
        if exitCode == 0 { giveUp("agent exited 0 (turned off, uninstalled or released Globe on error)") }
        let ranFor = Double(DispatchTime.now().uptimeNanoseconds - spawnedAt.uptimeNanoseconds) / 1e9
        failures = ranFor >= Self.stableRun ? 1 : failures + 1
        if failures >= Self.quickFailureLimit { giveUp("\(failures) quick failures") }
        state = .backoff
        arm(.backoff, after: pow(2, Double(failures)))
    }

    /// exit(0) is launchd's "don't restart" (KeepAlive SuccessfulExit = false): Globe stays native until the next login.
    private func giveUp(_ reason: String) -> Never {
        log("\(reason): Globe stays native")
        exit(0)
    }

    private func shutDown() {
        shuttingDown = true
        switch state {
        case .starting, .supervising, .pinging:
            kill(child, SIGTERM)
            state = .terminating
            arm(.term, after: Self.termTimeout)
        case .backoff:
            log("stopped")
            exit(0)
        case .terminating, .killing:
            break
        }
    }

    // MARK: Channel and liveness

    private func drainChannel() {
        guard let channel else { return }
        guard let frames = channel.receive() else {
            closeChannel()
            if [.starting, .supervising, .pinging].contains(state) { log("agent channel closed: SIGKILL"); killChild() }
            return
        }
        for (kind, seq) in frames {
            switch (state, kind) {
            case (.starting, .ready), (.starting, .paused): state = .supervising; disarm()
            case (.pinging, .pong) where seq == self.seq: state = .supervising; disarm()
            default: break // a stale pong, a repeated ready or paused
            }
        }
    }

    private func closeChannel() {
        channel?.close()
        channel = nil
    }

    private func checkLiveness() {
        guard state == .supervising, !asleep, sessionActive, let channel else { return }
        let next = seq &+ 1
        guard channel.send(.ping, next) else { return }
        seq = next
        state = .pinging
        arm(.ping, after: Self.pingTimeout)
    }

    /// Asleep or switched out, a frozen agent is not a hung one: drop the start and ping deadlines, restart the start one later.
    private func livenessConditionsChanged() {
        if asleep || !sessionActive {
            if pending == .start || pending == .ping { disarm() }
            if state == .pinging { state = .supervising }
        } else if state == .starting {
            arm(.start, after: Self.startTimeout)
        }
    }

    // MARK: Deadlines

    private func arm(_ deadline: Deadline, after seconds: Double) {
        deadlineToken &+= 1
        pending = deadline
        let token = deadlineToken
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [unowned self] in
            guard token == deadlineToken else { return } // superseded
            pending = nil
            fire(deadline)
        }
    }

    private func disarm() {
        deadlineToken &+= 1
        pending = nil
    }

    private func fire(_ deadline: Deadline) {
        switch deadline {
        case .start, .ping:
            drainChannel() // an answer that already arrived cancels the kill
            if state == .starting || state == .pinging {
                log("no \(deadline == .start ? "ready" : "pong \(seq)") in time: SIGKILL agent")
                killChild()
            }
        case .term:
            if state == .terminating { log("agent ignored SIGTERM: SIGKILL"); killChild() }
        case .backoff:
            spawn()
        }
    }

    // MARK: Log file

    /// launchd gives the job no stderr: keep a small log (rotated at 1 MB) of state changes, errors and reverts.
    private static func redirectStderrToLog() {
        guard isatty(2) == 0 else { return }
        let files = FileManager.default
        try? files.createDirectory(at: Paths.log.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = try? Paths.log.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1 << 20 {
            _ = try? files.replaceItemAt(Paths.oldLog, withItemAt: Paths.log)
        }
        // freopen closes stderr when it fails, freeing fd 2 for the next socketpair: keep the old stderr instead.
        let fd = Paths.log.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644) } ?? -1
        }
        if fd > 2 { dup2(fd, 2); close(fd) }
    }
}

/// A waitpid status: the sys/wait.h macros are not imported into Swift.
enum ChildStatus: Equatable {
    case stopped, exited(Int32), signaled(Int32)

    init(_ status: Int32) {
        if status & 0xff == 0x7f {
            self = .stopped
        } else if status & 0x7f == 0 {
            self = .exited((status >> 8) & 0xff)
        } else {
            self = .signaled(status & 0x7f)
        }
    }
}
