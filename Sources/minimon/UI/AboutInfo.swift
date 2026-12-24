import Foundation

/// Build metadata shown in the menu and About. A missing or malformed key hides its part.
enum AboutInfo {
  // Stamped by scripts/build-release.sh, never committed with values.
  static let prereleaseKey = "AppPrerelease"
  static let commitKey = "AppCommit"
  static let buildDateKey = "AppBuildDate"

  static func version(info: [String: Any]) -> String? {
    let number = text(info["CFBundleShortVersionString"]).drop(while: { $0 == "v" || $0 == "V" })
    guard !number.isEmpty else { return nil }
    let prerelease = text(info[prereleaseKey])
    return prerelease.isEmpty ? String(number) : "\(number)-\(prerelease)"
  }

  /// The menu's short form, such as v0.0.11-rc1.
  static func displayVersion(info: [String: Any]) -> String {
    version(info: info).map { "v" + $0 } ?? ""
  }

  static func versionLine(info: [String: Any], locale: Locale) -> String? {
    guard let version = version(info: info) else { return nil }
    let commit = text(info[commitKey])
    let suffix = commit.isEmpty ? "" : " (\(commit))"
    return (isUkrainian(locale) ? "Версія " : "Version ") + version + suffix
  }

  static func releasedLine(info: [String: Any], locale: Locale) -> String? {
    guard let value = info[buildDateKey] as? String, let date = parser.date(from: value),
          parser.string(from: date) == value else { return nil }
    return (isUkrainian(locale) ? "Випущено " : "Released ") + display.string(from: date)
  }

  // Match the two supported languages independently of the app's English development region.
  static func menuLocale(preferences: [String] = Locale.preferredLanguages) -> Locale {
    let language = Bundle.preferredLocalizations(from: ["en", "uk"], forPreferences: preferences).first
    return Locale(identifier: language == "uk" ? "uk_UA" : "en_US")
  }

  static func isUkrainian(_ locale: Locale) -> Bool {
    locale.language.languageCode?.identifier == "uk"
  }

  static func title(locale: Locale) -> String {
    isUkrainian(locale) ? "Про MiniMon" : "About MiniMon"
  }

  private static func text(_ value: Any?) -> String {
    (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func formatter(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = format
    formatter.isLenient = false
    return formatter
  }

  private static let parser = formatter("yyyy-MM-dd")
  private static let display = formatter("dd MMM yyyy")
}
