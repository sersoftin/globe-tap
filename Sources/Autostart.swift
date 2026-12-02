import AppKit
import ServiceManagement

/// Autostart is the bundle's login item, Contents/Library/LaunchAgents/local.globe-tap.plist, run by SMAppService.
enum Autostart {
    case on, needsApproval, off

    static let label = "local.globe-tap"
    private static let service = SMAppService.agent(plistName: "\(label).plist")

    static var state: Autostart {
        switch service.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        default: .off
        }
    }

    /// nil = enabled, or waiting for the user's approval in Login Items (the settings window shows how).
    static func enable() -> String? {
        do { try service.register() } catch {
            if service.status != .requiresApproval { return error.localizedDescription }
        }
        return nil
    }

    /// nil = off. Called from the running agent, success also ends this process: launchd stops the job.
    static func disable() -> String? {
        do { try service.unregister() } catch {
            if service.status != .notRegistered { return error.localizedDescription } // "job not found" = already off
        }
        return nil
    }

    /// Binds the job to this binary again. After an update the job keeps the launch constraint of the old binary
    /// (self-signed, no Team ID) and launchd refuses to start it; this also restarts a job that was turned off
    /// until the next login or gave up after failures.
    static func reregister() {
        log("autostart enabled but no agent answered: re-registering")
        Task {
            try? await service.unregister() // SMAppService.h: re-registering is safe once unregistering has finished
            do { try service.register() } catch { log("SMAppService.register failed: \(error)") }
            SettingsWindow.shared.refresh()
        }
    }
}

/// An update replaces the executable under running processes; they keep the old file.
enum Update {
    static let outdatedKey = "outdated"
    /// Read once at launch (main.swift): the file this process runs.
    static let launchedInode = executableInode()

    static var isPending: Bool { executableInode() != launchedInode }

    /// LaunchServices routes "open the app again" to a running process of ours (watch or agent), not to the new binary.
    /// After an update only a process of the new binary can re-register the job, and unregistering ends us.
    static func reopened(otherwise show: () -> Void) {
        guard isPending else {
            show()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
    }

    private static func executableInode() -> UInt64 {
        var info = stat()
        return stat(Bundle.main.executablePath ?? "", &info) == 0 ? info.st_ino : 0
    }
}
