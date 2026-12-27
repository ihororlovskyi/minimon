import AppKit

enum UpdateFailure: Error, Equatable {
  case offline, limited, response, version
}

struct StableRelease: Decodable {
  let tag_name: String
  let draft: Bool
  let prerelease: Bool

  static let endpoint = URL(string: "https://api.github.com/repos/ihororlovskyi/minimon/releases/latest")!

  enum Comparison: Equatable {
    case current, ahead, available(String)
  }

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
    request.setValue("MiniMon", forHTTPHeaderField: "User-Agent")
    let data: Data, response: URLResponse
    do { (data, response) = try await session.data(for: request) } catch { throw UpdateFailure.offline }
    try check(response)
    return data
  }

  static func check(_ response: URLResponse) throws {
    guard let http = response as? HTTPURLResponse, http.url == endpoint else { throw UpdateFailure.response }
    // GitHub answers 403 or 429 when this network address has used up its requests.
    if [403, 429].contains(http.statusCode) { throw UpdateFailure.limited }
    guard http.statusCode == 200 else { throw UpdateFailure.response }
  }

  private static func numbers(_ version: String) -> [Int]? {
    let raw = version.hasPrefix("v") ? version.dropFirst() : version[...]
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    let values = parts.compactMap { part in
      part.utf8.allSatisfy({ (48...57).contains($0) }) ? Int(part) : nil
    }
    return parts.count == 3 && values.count == 3 ? values : nil
  }

  /// A release candidate of 0.0.N is older than the stable 0.0.N.
  static func compare(data: Data, current: String, isPrerelease: Bool = false) throws -> Comparison {
    guard let installed = numbers(current) else { throw UpdateFailure.version }
    guard let release = try? JSONDecoder().decode(Self.self, from: data),
          !release.draft, !release.prerelease,
          let latest = numbers(release.tag_name) else { throw UpdateFailure.response }
    if installed.lexicographicallyPrecedes(latest) || (installed == latest && isPrerelease) {
      return .available("v" + latest.map(String.init).joined(separator: "."))
    }
    return installed == latest ? .current : .ahead
  }
}

/// A manual check in one modeless window. Nothing is requested until the user asks.
@MainActor
final class UpdateCheck: NSObject {
  enum State: Equatable {
    case idle, checking, current, ahead, available(String), failed(UpdateFailure)
  }

  private let info: [String: Any]
  private let fetch: () async throws -> Data
  private let open: @MainActor (URL) -> Void
  private let present: @MainActor (NSWindow) -> Void
  private let prepare: @MainActor (String) async -> Bool
  private let copy: @MainActor (String) -> Void
  private let openTerminalApp: @MainActor () async -> String?
  private let focusTerminal: @MainActor (String) -> Void
  private let icon: @MainActor () -> NSImage
  let method: UpdateMethod
  private(set) var state: State = .idle
  private(set) var task: Task<Void, Never>?
  private(set) var prepareTask: Task<Void, Never>?
  private(set) var openTask: Task<Void, Never>?
  // One terminal per command: cleared only by a new check.
  private var attemptedCommand: String?
  /// The terminal that already holds the command, or was opened to paste it into.
  private var usedTerminal: String?
  private var openRequested = false
  private var generation = 0
  private var ukrainian = false
  var onChange: (@MainActor () -> Void)?

  /// Known only from the last manual check of this run.
  var availableTag: String? {
    if case .available(let tag) = state { return tag }
    return nil
  }

  init(info: [String: Any] = Bundle.main.infoDictionary ?? [:],
       fetch: @escaping () async throws -> Data = StableRelease.fetch,
       open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
       present: @escaping @MainActor (NSWindow) -> Void = {
         NSApp.activate(ignoringOtherApps: true)
         $0.makeKeyAndOrderFront(nil)
       },
       method: UpdateMethod = .detect(bundlePath: Bundle.main.bundlePath),
       prepare: @escaping @MainActor (String) async -> Bool = { await TerminalLauncher.prepare($0) },
       copy: @escaping @MainActor (String) -> Void = {
         NSPasteboard.general.clearContents()
         NSPasteboard.general.setString($0, forType: .string)
       },
       openTerminalApp: @escaping @MainActor () async -> String? = { await TerminalLauncher.open() },
       focusTerminal: @escaping @MainActor (String) -> Void = { TerminalLauncher.focus($0) },
       icon: @escaping @MainActor () -> NSImage = { NSApp.applicationIconImage }) {
    self.info = info
    self.fetch = fetch
    self.open = open
    self.present = present
    self.method = method
    self.prepare = prepare
    self.copy = copy
    self.openTerminalApp = openTerminalApp
    self.focusTerminal = focusTerminal
    self.icon = icon
  }

  func item(ukrainian: Bool) -> NSMenuItem {
    self.ukrainian = ukrainian
    let title = ukrainian ? "Перевірити наявність оновлень…" : "Check for Updates…"
    let item = NSMenuItem(title: title, action: #selector(checkFromMenu), keyEquivalent: "")
    item.target = self
    return item
  }

  /// Show what is already known, such as from the About window.
  func show() {
    render()
    present(window)
  }

  @objc private func checkFromMenu() {
    check()
    present(window)
  }

  @objc func check() {
    guard state != .checking else { return }
    state = .checking
    generation += 1
    attemptedCommand = nil
    usedTerminal = nil
    openRequested = false
    hint.stringValue = ""
    copyRow.isHidden = true
    render()
    task = Task {
      do {
        let current = info["CFBundleShortVersionString"] as? String ?? ""
        let prerelease = !(info[AboutInfo.prereleaseKey] as? String ?? "").isEmpty
        let data = try await fetch()
        switch try StableRelease.compare(data: data, current: current, isPrerelease: prerelease) {
        case .current: state = .current
        case .ahead: state = .ahead
        case .available(let tag): state = .available(tag)
        }
      } catch {
        state = .failed(error as? UpdateFailure ?? .offline)
      }
      task = nil
      render()
    }
  }

  @objc private func viewRelease() {
    guard let tag = availableTag else { return }
    // Never open a URL supplied by the response.
    open(StatusBarController.repositoryURL.appendingPathComponent("releases/tag/\(tag)"))
  }

  /// Only places the command at the prompt. The user starts it with Return.
  /// A repeated click brings that terminal forward, or changes nothing after a fallback.
  @objc private func runInTerminal() {
    guard prepareTask == nil, availableTag != nil, let command = method.command else { return }
    if command == attemptedCommand {
      if let usedTerminal { focusTerminal(usedTerminal) }
      return
    }
    attemptedCommand = command
    runButton.isEnabled = false
    let started = generation
    prepareTask = Task {
      let prepared = await prepare(command)
      prepareTask = nil
      guard availableTag != nil else { return }
      runButton.isEnabled = true
      // A newer check owns the window now: show nothing from the older preparation.
      guard started == generation else { return }
      // Only iTerm can be prefilled, whatever the default terminal is by the next click.
      if prepared { usedTerminal = TerminalLauncher.iTerm }
      copyRow.isHidden = prepared
      var text = prepared
        ? tr("The command is ready in the terminal. Press Return there to run it.",
             "Команда вже в терміналі. Щоб запустити її, натисніть там Return.")
        : tr("Copy the command, paste it in the terminal and press Return.",
             "Скопіюйте команду, вставте її в термінал і натисніть Return.")
      if method == .installer {
        text += " " + tr("Quit MiniMon before you press Return.", "Перед Return закрийте MiniMon.")
      }
      hint.stringValue = text
      hint.isHidden = false
      window.fitContent()
    }
  }

  @objc private func copyCommand() {
    if let command = method.command { copy(command) }
  }

  @objc private func openTerminal() {
    if let usedTerminal {
      focusTerminal(usedTerminal)
    } else if !openRequested {
      // One request at a time and one success per check. A failure can be retried.
      openRequested = true
      let started = generation
      openTask = Task {
        let opened = await openTerminalApp()
        guard started == generation else { return }
        if let opened {
          usedTerminal = opened
        } else {
          openRequested = false
          hint.stringValue = tr("Could not open a terminal. Open it yourself and paste the command.",
                                "Не вдалося відкрити термінал. Відкрийте його самі й вставте команду.")
          window.fitContent()
        }
      }
    }
  }

  private func tr(_ english: String, _ uk: String) -> String { ukrainian ? uk : english }

  private(set) lazy var releaseButton = button(tr("View Release on GitHub", "Відкрити реліз на GitHub"), #selector(viewRelease))
  private(set) lazy var checkButton = button(tr("Check for Updates", "Перевірити оновлення"), #selector(check))
  private(set) lazy var runButton = button(tr("Run in Terminal", "Запустити в Терміналі"), #selector(runInTerminal))
  private(set) lazy var copyButton = button(tr("Copy Command", "Копіювати команду"), #selector(copyCommand))
  private(set) lazy var terminalButton = button(tr("Open Terminal", "Відкрити Термінал"), #selector(openTerminal))
  private(set) lazy var copyRow = NSStackView(views: [copyButton, terminalButton])
  private(set) lazy var version = Self.text()
  private(set) lazy var command = Self.text()
  private(set) lazy var commandBox = makeCommandBox()
  private(set) lazy var hint = Self.text()
  private(set) lazy var status = Self.text()
  private(set) lazy var details = Self.text()
  private(set) lazy var window = makeWindow()

  // Wide enough for the command with the full path of brew.
  private static let width: CGFloat = 560

  // No key equivalent: a default button would turn blue.
  private func button(_ title: String, _ action: Selector) -> NSButton {
    NSButton(title: title, target: self, action: action)
  }

  private static func text() -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: "")
    field.alignment = .center
    field.textColor = .secondaryLabelColor
    field.isSelectable = false
    field.widthAnchor.constraint(equalToConstant: width - 24).isActive = true
    field.preferredMaxLayoutWidth = width - 24
    return field
  }

  private func makeCommandBox() -> NSBox {
    command.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
    command.textColor = .labelColor
    command.isSelectable = true
    let box = NSBox()
    box.boxType = .custom
    box.titlePosition = .noTitle
    box.cornerRadius = 6
    box.borderWidth = 0
    box.fillColor = AppWindow.tint(0.06)
    box.contentViewMargins = .zero
    command.translatesAutoresizingMaskIntoConstraints = false
    let content = NSView()
    content.addSubview(command)
    NSLayoutConstraint.activate([
      command.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
      command.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
      command.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
      command.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
    ])
    box.contentView = content
    return box
  }

  private func makeWindow() -> AppWindow {
    let window = AppWindow(title: tr("Check for Updates", "Перевірка оновлень"))
    let name = NSTextField(labelWithString: "MiniMon")
    name.font = .boldSystemFont(ofSize: 18)
    status.font = .boldSystemFont(ofSize: 14)
    let line = NSBox()
    line.boxType = .separator
    let stack = NSStackView(views: [
      AppWindow.iconView(icon(), size: 80), name, version, commandBox,
      NSStackView(views: [releaseButton, checkButton, runButton]),
      hint, copyRow, line, status, details,
    ])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 12
    stack.setCustomSpacing(4, after: name)
    stack.setCustomSpacing(16, after: version)
    stack.setCustomSpacing(4, after: status)
    stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 22, right: 24)
    NSLayoutConstraint.activate([
      line.widthAnchor.constraint(equalToConstant: Self.width),
      commandBox.widthAnchor.constraint(equalToConstant: Self.width),
      stack.widthAnchor.constraint(equalToConstant: Self.width + 48),
    ])
    window.contentView = stack
    window.setContentSize(stack.fittingSize)
    window.center()
    return window
  }

  private func render() {
    _ = window
    let release = availableTag
    version.stringValue = AboutInfo.version(info: info).map {
      tr("Installed version: v", "Встановлена версія: v") + $0
    } ?? tr("The installed version is unavailable.", "Встановлена версія невідома.")
    checkButton.isEnabled = state != .checking
    releaseButton.isEnabled = release != nil
    // Reopening the window must not allow a second terminal while one is being prepared.
    runButton.isEnabled = release != nil && method.command != nil && prepareTask == nil
    command.stringValue = method.command ?? ""
    commandBox.isHidden = release == nil || method.command == nil
    if release == nil {
      copyRow.isHidden = true
      hint.stringValue = ""
    } else if method.command == nil {
      hint.stringValue = tr("MiniMon cannot tell how this copy was installed, so it suggests no command.",
                            "MiniMon не знає, як встановлено цю копію, тому не пропонує команду.")
    }
    hint.isHidden = hint.stringValue.isEmpty
    status.textColor = .labelColor
    switch state {
    case .idle:
      status.stringValue = ""
      details.stringValue = ""
    case .checking:
      status.stringValue = tr("Checking", "Перевірка")
      details.stringValue = tr("Checking GitHub for updates…", "Перевіряємо оновлення на GitHub…")
    case .current:
      status.stringValue = tr("Up to date", "Версія актуальна")
      details.stringValue = tr("MiniMon is up to date.", "У вас найновіша версія MiniMon.")
    case .ahead:
      status.stringValue = tr("Up to date", "Версія актуальна")
      details.stringValue = tr("This version is newer than the latest stable release.",
                               "Ця версія новіша за останній стабільний реліз.")
    case .available(let tag):
      status.stringValue = tr("Available", "Доступне оновлення")
      details.stringValue = tr("MiniMon \(tag) is ready to install.", "MiniMon \(tag) можна встановити.")
      if case .homebrew = method {
        details.stringValue += " " + tr("Homebrew may get it a little later.", "У Homebrew вона може з’явитися трохи пізніше.")
      }
    case .failed(let failure):
      status.stringValue = tr("Update Failed", "Не вдалося перевірити")
      status.textColor = .systemRed
      switch failure {
      case .offline:
        details.stringValue = tr("Couldn’t reach GitHub. Check your internet connection.",
                                 "Немає зв’язку з GitHub. Перевірте з’єднання з інтернетом.")
      case .limited:
        details.stringValue = tr("GitHub is limiting requests from this network. Try again later.",
                                 "GitHub обмежує запити з цієї мережі. Спробуйте пізніше.")
      case .response:
        details.stringValue = tr("GitHub sent an unexpected answer. Try again later.",
                                 "GitHub надіслав несподівану відповідь. Спробуйте пізніше.")
      case .version:
        details.stringValue = tr("MiniMon could not read its own version. Reinstall the app.",
                                 "MiniMon не може прочитати свою версію. Перевстановіть застосунок.")
      }
    }
    window.fitContent()
    onChange?()
    guard !status.stringValue.isEmpty else { return }
    NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
      .announcement: status.stringValue + ". " + details.stringValue,
      .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
  }
}
