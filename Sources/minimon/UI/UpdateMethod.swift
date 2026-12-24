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
    if caskrooms.contains(where: { exists($0 + "minimon") }) { return .homebrew }
    // install.sh refuses receipts under the earlier names, so suggest nothing there.
    let legacy = caskrooms.flatMap { [$0 + "sysbar", $0 + "chipbar"] }
    return legacy.contains(where: exists) ? .unknown : .installer
  }

  /// Built from constants only, on one line and without a trailing newline.
  var command: String? { command(reinstalling: nil) }

  /// `reinstalling` is this copy's own number when the stable release of a candidate is
  /// due: `update` in install.sh compares numbers only and would keep the candidate.
  func command(reinstalling version: String?) -> String? {
    switch self {
    case .homebrew: return "brew update && brew upgrade --cask minimon"
    case .installer:
      let action = version.map { "install \($0)" } ?? "update"
      return "curl -fsSL https://raw.githubusercontent.com/ihororlovskyi/minimon/main/install.sh | sh -s -- \(action)"
    case .unknown: return nil
    }
  }
}
