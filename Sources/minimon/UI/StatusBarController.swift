import AppKit
import Combine

@MainActor
final class StatusBarController: NSObject {
  static let repositoryURL = URL(string: "https://github.com/ihororlovskyi/minimon")!

  private let statusItem: NSStatusItem
  private let view: StatusBarView
  let menu: NSMenu
  private let cpuItem = NSMenuItem(title: "CPU", action: nil, keyEquivalent: "")
  private let gpuItem = NSMenuItem(title: "GPU", action: nil, keyEquivalent: "")
  private let ramItem = NSMenuItem(title: "RAM", action: nil, keyEquivalent: "")
  private let intervals = [0.5, 1, 2, 5]
  let intervalPicker = NSPopUpButton()
  let dockPicker = NSPopUpButton()
  let showInDock = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  let loginButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  private(set) var settingsWindow: NSWindow?
  private let ukrainian: Bool
  private let loginItem = LoginItem()
  let cpuReading = MetricReadingView(.cpu)
  let gpuReading = MetricReadingView(.gpu)
  let ramReading = MetricReadingView(.ram)
  private var metricRows: [(NSMenuItem, MetricReadingView)] {
    [(cpuItem, cpuReading), (gpuItem, gpuReading), (ramItem, ramReading)]
  }
  private let historyView = LoadHistoryView()
  private let preferences: Preferences

  private let displayDock: @MainActor (DockReading?) -> Void
  private var latestSnapshot: Snapshot?
  private var selectedDockMetric: Preferences.Metric?

  init(preferences: Preferences, locale: Locale = AboutInfo.menuLocale(),
       displayDock: @escaping @MainActor (DockReading?) -> Void = { DockMetricView.display($0) }) {
    self.ukrainian = locale.language.languageCode?.identifier == "uk"
    self.displayDock = displayDock
    self.preferences = preferences
    let initialWidth = StatusBarView.width(for: preferences.metricVisibility)
    self.statusItem = NSStatusBar.system.statusItem(withLength: initialWidth)
    self.view = StatusBarView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: NSStatusBar.system.thickness))
    self.menu = NSMenu(title: "Minimon")
    super.init()

    statusItem.button?.addSubview(view)
    view.frame = statusItem.button?.bounds ?? view.frame
    view.autoresizingMask = [.width, .height]
    view.update(visibility: preferences.metricVisibility)

    buildMenu(locale: locale)
    refreshDock()
    statusItem.menu = menu
    menu.delegate = self
    refreshIntervalChecks()
    refreshVisibilityChecks()
    refreshLoginItemState()
  }

  func update(with snapshot: Snapshot) {
    historyView.update(snapshot)
    latestSnapshot = snapshot
    if let metric = selectedDockMetric {
      displayDock(DockReading(metric: metric, snapshot: snapshot, slots: historyView.history.slots))
    }
    view.update(with: snapshot)
    updateStatusAccessibility()
    let slots = historyView.history.slots
    cpuReading.update(value: snapshot.cpu.map(percent) ?? "Unavailable", slots: slots)
    gpuReading.update(value: snapshot.gpu.map(percent) ?? "Unavailable", slots: slots)
    ramReading.update(value: snapshot.ram.map(percent) ?? "Unavailable", slots: slots, pressure: snapshot.memory.pressure)
    for (item, reading) in metricRows {
      let split = reading === cpuReading ? snapshot.cpuUsage.map { " (\($0.breakdown))" } ?? "" : ""
      let pressure = reading === ramReading ? " used, memory pressure \(snapshot.memory.pressure?.label ?? "Unavailable")" : ""
      item.setAccessibilityLabel("\(item.title): \(reading.value)\(split)\(pressure), show in menu bar")
    }
  }

  private func updateStatusAccessibility() {
    guard let snapshot = latestSnapshot else { return }
    let visible = preferences.metricVisibility
    var labels = ["Minimon"]
    if visible.cpu { labels.append("CPU \(snapshot.cpu.map(percent) ?? "Unavailable")") }
    if visible.gpu { labels.append("GPU \(snapshot.gpu.map(percent) ?? "Unavailable")") }
    if visible.ram {
      labels.append("RAM \(snapshot.ram.map(percent) ?? "Unavailable") used, memory pressure \(snapshot.memory.pressure?.label ?? "Unavailable")")
    }
    statusItem.button?.setAccessibilityLabel(labels.joined(separator: ", "))
  }

  func refreshIntervalChecks() {
    if let index = intervals.firstIndex(of: preferences.refreshIntervalSeconds) {
      intervalPicker.selectItem(at: index)
    }
  }

  func refreshVisibilityChecks() {
    let visibility = preferences.metricVisibility
    cpuItem.state = visibility.cpu ? .on : .off
    gpuItem.state = visibility.gpu ? .on : .off
    ramItem.state = visibility.ram ? .on : .off
    view.update(visibility: visibility)
    updateStatusAccessibility()
    let width = StatusBarView.width(for: visibility)
    statusItem.length = width
    view.frame = statusItem.button?.bounds ?? NSRect(x: 0, y: 0, width: width, height: NSStatusBar.system.thickness)
  }

  func refreshLoginItemState() {
    loginButton.title = ukrainian ? "Запускати при вході" : "Launch at Login"
    let state = loginItem.state
    loginButton.allowsMixedState = state == .requiresApproval
    switch state {
    case .enabled:
      loginButton.state = .on
      loginButton.isEnabled = true
    case .disabled:
      loginButton.state = .off
      loginButton.isEnabled = true
    case .requiresApproval:
      loginButton.title += ukrainian ? " — Потрібне схвалення" : " — Approval Required"
      loginButton.state = .mixed
      loginButton.isEnabled = true
    case .unavailable:
      loginButton.state = .off
      loginButton.isEnabled = false
    }
  }

  private func buildMenu(locale: Locale) {
    cpuItem.target = self
    cpuItem.action = #selector(toggleCPU)
    gpuItem.target = self
    gpuItem.action = #selector(toggleGPU)
    ramItem.target = self
    ramItem.action = #selector(toggleRAM)

    for (item, _) in metricRows {
      item.toolTip = "Show \(item.title) in the menu bar"
      item.setAccessibilityLabel("\(item.title): Unavailable, show in menu bar")
      menu.addItem(item)
    }
    let history = NSMenuItem()
    history.view = historyView
    menu.addItem(history)
    menu.addItem(.separator())

    let settings = menu.addItem(withTitle: ukrainian ? "Налаштування…" : "Settings…",
                                action: #selector(openSettings), keyEquivalent: ",")
    settings.target = self
    menu.addItem(makeAboutItem(locale: locale))

    menu.addItem(.separator())
    let quit = NSMenuItem(title: "Quit Minimon", action: #selector(quitApp), keyEquivalent: "q")
    quit.target = self
    menu.addItem(quit)
  }

  @objc private func openSettings() {
    let window = settingsWindow ?? makeSettingsWindow()
    settingsWindow = window
    refreshIntervalChecks()
    refreshDockControls()
    refreshLoginItemState()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  private func makeSettingsWindow() -> NSWindow {
    let window = SettingsWindow(contentRect: .zero, styleMask: [.titled, .closable],
                                backing: .buffered, defer: false)
    window.title = ukrainian ? "Налаштування Minimon" : "Minimon Settings"
    window.isReleasedWhenClosed = false
    window.collectionBehavior = .moveToActiveSpace
    window.delegate = self

    let interval = ukrainian ? "Інтервал" : "Interval"
    let dock = ukrainian ? "Іконка Dock" : "Dock Icon"
    intervalPicker.addItems(withTitles: ukrainian ? ["0,5 с", "1 с", "2 с", "5 с"]
                                                 : ["0.5 sec", "1 sec", "2 sec", "5 sec"])
    intervalPicker.setAccessibilityLabel(interval)
    intervalPicker.target = self
    intervalPicker.action = #selector(selectInterval)
    dockPicker.addItems(withTitles: Preferences.Metric.allCases.map { $0.rawValue.uppercased() })
    dockPicker.setAccessibilityLabel(dock)
    dockPicker.target = self
    dockPicker.action = #selector(selectDockMetric)
    showInDock.title = ukrainian ? "Показувати в Dock" : "Show in Dock"
    showInDock.target = self
    showInDock.action = #selector(toggleDock)
    loginButton.target = self
    loginButton.action = #selector(toggleLaunchAtLogin)

    let grid = NSGridView(views: [
      [NSTextField(labelWithString: interval), intervalPicker],
      [NSGridCell.emptyContentView, showInDock],
      [NSTextField(labelWithString: dock), dockPicker],
      [NSGridCell.emptyContentView, loginButton]
    ])
    grid.rowSpacing = 12
    grid.columnSpacing = 14
    grid.column(at: 0).xPlacement = .trailing
    grid.column(at: 1).xPlacement = .leading
    grid.yPlacement = .center
    let content = NSView()
    window.contentView = content
    grid.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(grid)
    NSLayoutConstraint.activate([
      grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
      grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
      grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
      grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
      grid.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
      intervalPicker.widthAnchor.constraint(equalToConstant: 120),
      dockPicker.widthAnchor.constraint(equalTo: intervalPicker.widthAnchor)
    ])
    window.setContentSize(content.fittingSize)
    window.center()
    return window
  }

  func makeAboutItem(info: [String: Any] = Bundle.main.infoDictionary ?? [:],
                     locale: Locale = AboutInfo.menuLocale()) -> NSMenuItem {
    let title = AboutInfo.title(locale: locale)
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    let submenu = NSMenu(title: title)
    submenu.autoenablesItems = false
    // Arrow keys skip disabled rows. Announce their contents on the parent.
    let details = AboutInfo.lines(info: info, locale: locale, name: title)
    item.setAccessibilityLabel(details.joined(separator: ", "))
    for line in AboutInfo.lines(info: info, locale: locale) {
      submenu.addItem(withTitle: line, action: nil, keyEquivalent: "").isEnabled = false
    }
    let github = submenu.addItem(withTitle: "GitHub", action: #selector(openRepository), keyEquivalent: "")
    github.target = self
    item.submenu = submenu
    return item
  }

  @objc private func openRepository() {
    NSWorkspace.shared.open(Self.repositoryURL)
  }

  @objc private func toggleCPU() { toggle(.cpu, item: cpuItem) }
  @objc private func toggleGPU() { toggle(.gpu, item: gpuItem) }
  @objc private func toggleRAM() { toggle(.ram, item: ramItem) }

  private func toggle(_ metric: Preferences.Metric, item: NSMenuItem) {
    let nextVisible = item.state != .on
    if preferences.setMetricVisible(metric, nextVisible) {
      refreshVisibilityChecks()
    } else {
      NSSound.beep()
    }
  }

  @objc private func selectInterval() {
    let index = intervalPicker.indexOfSelectedItem
    guard intervals.indices.contains(index) else { return }
    preferences.refreshIntervalSeconds = intervals[index]
    refreshIntervalChecks()
  }

  private func refreshDockControls() {
    showInDock.state = preferences.showInDock ? .on : .off
    dockPicker.selectItem(withTitle: preferences.dockMetric.rawValue.uppercased())
  }

  private func refreshDock() {
    let metric = preferences.dockMetric
    selectedDockMetric = preferences.showInDock ? metric : nil
    refreshDockControls()
    displayDock(selectedDockMetric.map { DockReading(metric: $0, snapshot: latestSnapshot, slots: historyView.history.slots) })
  }

  @objc private func toggleDock() {
    preferences.showInDock.toggle()
    refreshDock()
  }

  @objc private func selectDockMetric() {
    let index = dockPicker.indexOfSelectedItem
    guard Preferences.Metric.allCases.indices.contains(index) else { return }
    let metric = Preferences.Metric.allCases[index]
    preferences.dockMetric = metric
    refreshDock()
  }

  @objc private func toggleLaunchAtLogin() {
    // Already registered but unapproved: re-registering does nothing useful,
    // the user has to approve it in System Settings.
    if loginItem.state == .requiresApproval {
      refreshLoginItemState()
      loginItem.openSystemSettings()
      return
    }

    do {
      try loginItem.setEnabled(loginItem.state != .enabled)
    } catch {
      presentLoginItemError(error)
    }
    refreshLoginItemState()
  }

  private func presentLoginItemError(_ error: Error) {
    let alert = NSAlert()
    alert.messageText = ukrainian ? "Не вдалося змінити автозапуск" : "Could not change the login item"
    alert.informativeText = ukrainian ? error.localizedDescription + "\n\nПеремістіть minimon.app у /Applications і повторіть спробу." : """
      \(error.localizedDescription)

      Registration usually fails when the app runs from outside /Applications. \
      Move minimon.app to /Applications and try again.
      """
    alert.alertStyle = .warning
    alert.runModal()
  }

  @objc private func quitApp() {
    NSApp.terminate(nil)
  }

  private func percent(_ value: Double) -> String {
    "\(Int((value * 100).rounded()))%"
  }
}

extension StatusBarController: NSMenuDelegate {
  func menuWillOpen(_ menu: NSMenu) {
    refreshLoginItemState()
    // AppKit lays out the popup after menuWillOpen. Use the native item's
    // public screen frame once tracking starts, leaving its event handling intact.
    RunLoop.main.perform(inModes: [.eventTracking]) { [weak self] in
      MainActor.assumeIsolated { self?.positionMenuReadings() }
    }
  }

  private func positionMenuReadings() {
    guard let window = historyView.window,
          let content = window.contentView else { return }
    // Use the footer's horizontal bounds so all three time axes share the
    // same origin even when AppKit insets custom views between native rows.
    let footer = historyView.convert(historyView.bounds, to: content)
    for (item, reading) in metricRows {
      let frame = content.convert(window.convertFromScreen(item.accessibilityFrame()), from: nil)
      guard frame.intersects(content.bounds) else { continue }
      reading.frame = NSRect(x: footer.minX, y: frame.minY, width: footer.width, height: frame.height)
      reading.highlighted = item.isHighlighted
      content.addSubview(reading)
    }
  }

  func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
    for (row, reading) in metricRows { reading.highlighted = row === item }
  }

  func menuDidClose(_ menu: NSMenu) {
    for (_, reading) in metricRows { reading.removeFromSuperview() }
  }
}

extension StatusBarController: NSWindowDelegate {
  func windowDidBecomeKey(_ notification: Notification) {
    refreshLoginItemState()
  }
}

private final class SettingsWindow: NSWindow {
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
       event.charactersIgnoringModifiers == "w" {
      performClose(nil)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}
