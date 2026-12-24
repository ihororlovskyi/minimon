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
                     exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                     list: (String) -> [String] = {
                       (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? []
                     }) -> Self {
    guard bundlePath == application else { return .unknown }
    // A GUI app cannot find a Homebrew with a custom prefix. install.sh can, and refuses
    // to touch such a copy with the brew command to use instead.
    if caskrooms.contains(where: { hasCaskfile($0 + "minimon/.metadata", exists: exists, list: list) }) {
      return .homebrew
    }
    // install.sh refuses any of these folders, also a leftover one, so suggest nothing there.
    let folders = caskrooms.flatMap { [$0 + "minimon", $0 + "sysbar", $0 + "chipbar"] }
    return folders.contains(where: exists) ? .unknown : .installer
  }

  /// Homebrew's own test: a caskfile under the newest `<version>/<timestamp>` of the metadata.
  private static func hasCaskfile(_ metadata: String, exists: (String) -> Bool,
                                  list: (String) -> [String]) -> Bool {
    let installs = list(metadata).flatMap { version in
      list("\(metadata)/\(version)").map { (time: $0, path: "\(metadata)/\(version)/\($0)") }
    }
    guard let newest = installs.max(by: { $0.time < $1.time }) else { return false }
    return ["rb", "json", "internal.json"].contains { exists("\(newest.path)/Casks/minimon.\($0)") }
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
