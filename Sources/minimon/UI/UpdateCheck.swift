import AppKit

struct StableRelease: Decodable {
  let tag_name: String
  let draft: Bool
  let prerelease: Bool

  static let endpoint = URL(string: "https://api.github.com/repos/ihororlovskyi/minimon/releases/latest")!

  static func fetch() async throws -> Data {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = 20
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    let session = URLSession(configuration: config)
    defer { session.finishTasksAndInvalidate() }
    var request = URLRequest(url: endpoint, timeoutInterval: 12)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("Minimon", forHTTPHeaderField: "User-Agent")
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200,
          http.url == endpoint else { throw URLError(.badServerResponse) }
    return data
  }

  private static func numbers(_ version: String) throws -> [Int] {
    let raw = version.hasPrefix("v") ? version.dropFirst() : version[...]
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { throw URLError(.cannotParseResponse) }
    return try parts.map { part in
      guard part.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(part) else {
        throw URLError(.cannotParseResponse)
      }
      return value
    }
  }

  static func newerTag(data: Data, current: String) throws -> String? {
    let release = try JSONDecoder().decode(Self.self, from: data)
    guard !release.draft, !release.prerelease else { throw URLError(.badServerResponse) }
    let installed = try numbers(current)
    let latest = try numbers(release.tag_name)
    return installed.lexicographicallyPrecedes(latest) ? release.tag_name : nil
  }
}

@MainActor
final class UpdateCheck: NSObject, NSMenuItemValidation {
  private let current: String
  private let fetch: () async throws -> Data
  private let present: @MainActor (NSAlert) -> NSApplication.ModalResponse
  private let open: @MainActor (URL) -> Void
  private var ukrainian = false
  private(set) var task: Task<Void, Never>?

  init(current: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
       fetch: @escaping () async throws -> Data = StableRelease.fetch,
       present: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = { alert in
         NSApp.activate(ignoringOtherApps: true)
         return alert.runModal()
       },
       open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
    self.current = current
    self.fetch = fetch
    self.present = present
    self.open = open
  }

  func item(ukrainian: Bool) -> NSMenuItem {
    self.ukrainian = ukrainian
    let title = ukrainian ? "Перевірити наявність оновлень…" : "Check for Updates…"
    let item = NSMenuItem(title: title, action: #selector(check), keyEquivalent: "")
    item.target = self
    return item
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { task == nil }

  @objc private func check(_ sender: NSMenuItem) {
    guard task == nil else { return }
    let title = sender.title
    sender.title = ukrainian ? "Перевіряємо оновлення…" : "Checking for Updates…"
    task = Task {
      defer {
        sender.title = title
        task = nil
      }
      let alert = NSAlert()
      alert.addButton(withTitle: "OK")
      do {
        let data = try await fetch()
        if let tag = try StableRelease.newerTag(data: data, current: current) {
          alert.messageText = ukrainian ? "Доступне оновлення Minimon" : "Minimon Update Available"
          alert.informativeText = ukrainian
            ? "Доступна версія \(tag). Встановлено \(current)."
            : "Version \(tag) is available. You have \(current)."
          alert.addButton(withTitle: ukrainian ? "Відкрити реліз на GitHub" : "View Release on GitHub")
          if present(alert) == .alertSecondButtonReturn {
            // Never follow a URL supplied by the release payload.
            open(StatusBarController.repositoryURL.appendingPathComponent("releases/tag/\(tag)"))
          }
          return
        }
        alert.messageText = ukrainian ? "Версія Minimon актуальна" : "Minimon Is Up to Date"
        alert.informativeText = ukrainian ? "Встановлено \(current)." : "Installed version: \(current)."
      } catch {
        alert.alertStyle = .warning
        alert.messageText = ukrainian ? "Не вдалося перевірити оновлення" : "Unable to Check for Updates"
        alert.informativeText = ukrainian
          ? "Перевірте з’єднання з інтернетом і спробуйте пізніше."
          : "Check your internet connection and try again later."
      }
      _ = present(alert)
    }
  }
}
