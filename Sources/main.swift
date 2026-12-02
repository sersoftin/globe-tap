// GlobeTap: one clean Globe tap = one input-source switch.
// One binary, three roles: `watch` (the login item, supervises the agent), `agent` (owns Globe)
// and no argument (the settings window, opened from Finder).
import AppKit

_ = Update.launchedInode // first: an update replaces the file under running processes

switch CommandLine.arguments.dropFirst().first {
case "watch": Supervisor.run(arguments: Array(CommandLine.arguments.dropFirst(2)))
case "agent": Agent.run(arguments: Array(CommandLine.arguments.dropFirst(2)))
default: SettingsWindow.runApp()
}
