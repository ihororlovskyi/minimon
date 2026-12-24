import Foundation

/// How the running copy was installed, which decides the update command.
enum UpdateMethod: Equatable {
  case homebrew
  /// A copy in /Applications that Homebrew does not manage: install.sh handles it.
  case installer
  /// A development build or a copy elsewhere: no command is suggested.
  case unknown

  static let application = "/Applications/MiniMon.app"
  static let caskrooms = ["/opt/homebrew/Caskroom/", "/usr/local/Caskroom/"]

  static func detect(bundlePath: String,
                     exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Self {
    guard bundlePath == application else { return .unknown }
    // A GUI app cannot find a Homebrew with a custom prefix. install.sh can, and refuses
    // to touch such a copy with the brew command to use instead.
    // Homebrew counts a cask as installed by its metadata, not by the folder alone.
    if caskrooms.contains(where: { exists($0 + "minimon/.metadata") }) { return .homebrew }
    // install.sh refuses any of these folders, also a leftover one, so suggest nothing there.
    let folders = caskrooms.flatMap { [$0 + "minimon", $0 + "sysbar", $0 + "chipbar"] }
    return folders.contains(where: exists) ? .unknown : .installer
  }

  /// Built from constants only, on one line and without a trailing newline.
  var command: String? {
    switch self {
    case .homebrew: return "brew update && brew upgrade --cask minimon"
    case .installer:
      return "curl -fsSL https://raw.githubusercontent.com/ihororlovskyi/minimon/main/install.sh | sh -s -- update"
    case .unknown: return nil
    }
  }
}
