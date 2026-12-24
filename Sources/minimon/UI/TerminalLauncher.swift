import AppKit
import UniformTypeIdentifiers

/// Puts a command at the prompt of the user's terminal and never runs it.
@MainActor
enum TerminalLauncher {
  static let iTerm = "com.googlecode.iterm2"

  /// The app macOS opens shell scripts with, which is what terminals set as "default terminal".
  static var preferred: URL? {
    UTType("com.apple.terminal.shell-script").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
      ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
  }

  // Only iTerm can type text without sending Return. Terminal's `do script` always runs it.
  static let script = """
  on run argv
    tell application id "\(iTerm)"
      activate
      set target to (create window with default profile)
      tell current session of target to write text (item 1 of argv) newline NO
    end tell
  end run
  """

  /// Returns false when the command could not be prepared, so the caller offers to copy it.
  static func prepare(_ command: String) async -> Bool {
    // Tests must never drive the real terminal.
    guard !isHostingTests, !command.contains(where: \.isNewline),
          let app = preferred, Bundle(url: app)?.bundleIdentifier == iTerm else { return false }
    return await withCheckedContinuation { continuation in
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
      process.arguments = ["-e", script, command]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
      do { try process.run() } catch {
        process.terminationHandler = nil
        continuation.resume(returning: false)
      }
    }
  }

  /// Returns the bundle id of the terminal it asked macOS to open.
  static func open() -> String? {
    guard !isHostingTests, let app = preferred else { return nil }
    NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    return Bundle(url: app)?.bundleIdentifier
  }

  /// Brings a running terminal forward. Never launches one or opens a window.
  static func focus(_ identifier: String) {
    guard !isHostingTests else { return }
    NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first?.activate()
  }
}
