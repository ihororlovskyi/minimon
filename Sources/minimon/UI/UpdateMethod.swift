import Foundation

/// How the running copy was installed, which decides the update command.
enum UpdateMethod: Equatable {
  /// The prefix of the Homebrew that holds the receipt, one of the standard two.
  case homebrew(String)
  /// A copy in /Applications that Homebrew does not manage: install.sh handles it.
  case installer
  /// A development build or a copy elsewhere: no command is suggested.
  case unknown

  static let application = "/Applications/MiniMon.app"
  static let prefixes = ["/opt/homebrew", "/usr/local"]

  static func detect(bundlePath: String,
                     exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                     list: (String) -> [String] = {
                       (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? []
                     },
                     isLink: (String) -> Bool = {
                       (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) != nil
                     }) -> Self {
    guard bundlePath == application else { return .unknown }
    // A GUI app cannot find a Homebrew with a custom prefix. install.sh can, and refuses
    // to touch such a copy with the brew command to use instead.
    // Homebrew counts a cask as installed by its caskfile, and skips a linked cask folder.
    if let prefix = prefixes.first(where: { prefix in
      let room = prefix + "/Caskroom/minimon"
      return !isLink(room) && hasCaskfile(room + "/.metadata", exists: exists, list: list)
    }) { return .homebrew(prefix) }
    // install.sh refuses any of these, also a leftover or a dangling link, so suggest nothing there.
    let folders = prefixes.flatMap { prefix in ["minimon", "sysbar", "chipbar"].map { "\(prefix)/Caskroom/\($0)" } }
    return folders.contains(where: { exists($0) || isLink($0) }) ? .unknown : .installer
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
    case .homebrew(let prefix):
      // The shell's own `brew` may be the other installation.
      return "\(prefix)/bin/brew update && \(prefix)/bin/brew upgrade --cask minimon"
    case .installer:
      return "curl -fsSL https://raw.githubusercontent.com/ihororlovskyi/minimon/main/install.sh | sh -s -- update"
    case .unknown: return nil
    }
  }
}
