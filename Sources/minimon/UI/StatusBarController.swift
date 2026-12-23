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
  private let updateCheck: UpdateCheck
  private let about = NSMenuItem()
  let versionLabel = AboutVersionLabel(labelWithString: "")
  private let swapItem = NSMenuItem(title: "Swap", action: nil, keyEquivalent: "")
  let swapReading = SwapReadingView(frame: .zero)
  private let uptimeItem = NSMenuItem()
  let uptimeReading = UptimeReadingView(frame: .zero)
  private let intervals = [0.5, 1, 2, 5]
  let intervalPicker = NSPopUpButton()
  let periodPicker = NSPopUpButton()
  let dockPicker = NSPopUpButton()
  let showInDock = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  let loginButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  private(set) var settingsWindow: NSWindow?
  private let locale: Locale
  private let ukrainian: Bool
  private let loginItem = LoginItem()
  let cpuReading = MetricReadingView(.cpu)
  let gpuReading = MetricReadingView(.gpu)
  let ramReading = MetricReadingView(.ram)
  private var metricRows: [(NSMenuItem, MetricReadingView)] {
    [(cpuItem, cpuReading), (gpuItem, gpuReading), (ramItem, ramReading)]
  }
  // Swap and Uptime only inform. They have no menu bar indicator and no checkmark.
  private var readingRows: [(NSMenuItem, MenuReadingView)] {
    metricRows.map { ($0.0, $0.1) } + [(swapItem, swapReading), (uptimeItem, uptimeReading)]
  }
  private let historyView = LoadHistoryView()
  private let preferences: Preferences

  private let displayDock: @MainActor ([DockReading]) -> Void
  private var latestSnapshot: Snapshot?

  init(preferences: Preferences, locale: Locale = AboutInfo.menuLocale(),
       updateCheck: UpdateCheck? = nil,
       displayDock: @escaping @MainActor ([DockReading]) -> Void = { DockMetricView.display($0) }) {
    self.updateCheck = updateCheck ?? UpdateCheck()
    self.locale = locale
    self.ukrainian = locale.language.languageCode?.identifier == "uk"
    self.displayDock = displayDock
    self.preferences = preferences
    let initialWidth = StatusBarView.width(for: preferences.metricVisibility)
    self.statusItem = NSStatusBar.system.statusItem(withLength: initialWidth)
    self.view = StatusBarView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: NSStatusBar.system.thickness))
    self.menu = NSMenu(title: "MiniMon")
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
    if preferences.showInDock { displayDock(dockReadings) }
    view.update(with: snapshot)
    refreshSwapReading()
    refreshUptime()
    updateStatusAccessibility()
    refreshCharts(snapshot)
  }

  private func refreshCharts(_ snapshot: Snapshot) {
    let minutes = preferences.chartMinutes
    let slots = historyView.history.columns(minutes: minutes)
    // Every chart has 60 columns, so a column lasts as many seconds as the period has minutes.
    let seconds = minutes
    cpuReading.update(value: snapshot.cpu.map(percent) ?? "Unavailable", slots: slots)
    gpuReading.update(value: snapshot.gpu.map(percent) ?? "Unavailable", slots: slots)
    ramReading.update(value: snapshot.ram.map(percent) ?? "Unavailable", slots: slots, pressure: snapshot.memory.pressure)
    if historyView.window == nil { sizeMenuForReadings() }
    for (item, reading) in metricRows {
      let split = reading === cpuReading ? snapshot.cpuUsage.map { " (\($0.breakdown))" } ?? "" : ""
      if reading === ramReading {
        let level = snapshot.memory.pressure
        let description: String
        if ukrainian {
          let state: String
          switch level {
          case .normal: state = "нормальний"
          case .warning: state = "попередження"
          case .critical: state = "критичний"
          case nil: state = "недоступно"
          }
          description = "Тиск на пам’ять: \(state). Графік показує найвищий рівень за кожні \(seconds) секунд протягом \(minutes) хвилин."
          item.setAccessibilityLabel("RAM: зайнято \(reading.value). \(description) Показувати в меню.")
        } else {
          description = "Memory pressure: \(level?.label ?? "Unavailable"). Chart: highest pressure every \(seconds) seconds over \(minutes) minutes."
          item.setAccessibilityLabel("RAM: \(reading.value) used. \(description) Show in menu bar.")
        }
        item.toolTip = description
      } else {
        let history = ukrainian
          ? "Піки за кожні \(seconds) секунд протягом \(minutes) хвилин. Показувати в меню."
          : "Chart: \(seconds) second peaks over \(minutes) minutes. Show in menu bar."
        item.setAccessibilityLabel("\(item.title): \(reading.value)\(split). \(history)")
      }
    }
  }

  private func updateStatusAccessibility() {
    guard let snapshot = latestSnapshot else { return }
    let visible = preferences.metricVisibility
    var labels = ["MiniMon"]
    if visible.cpu { labels.append("CPU \(snapshot.cpu.map(percent) ?? "Unavailable")") }
    if visible.gpu { labels.append("GPU \(snapshot.gpu.map(percent) ?? "Unavailable")") }
    if visible.ram {
      labels.append("RAM \(snapshot.ram.map(percent) ?? "Unavailable") used, memory pressure \(snapshot.memory.pressure?.label ?? "Unavailable")")
    }
    statusItem.button?.setAccessibilityLabel(labels.joined(separator: ", "))
  }

  private func refreshSwapReading() {
    swapReading.update(bytes: latestSnapshot?.memory.swapBytes, unavailable: ukrainian ? "Недоступно" : "Unavailable")
    swapItem.setAccessibilityLabel(ukrainian
      ? "Використано Swap: \(swapReading.value)"
      : "Swap used: \(swapReading.value)")
  }

  private func refreshUptime() {
    // This clock keeps running during sleep and ignores changes of the system time.
    let seconds = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    uptimeReading.update(UptimeReadingView.format(seconds, locale: locale))
    uptimeItem.setAccessibilityLabel("\(uptimeItem.title): \(uptimeReading.value)")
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
    for (item, reading) in metricRows {
      reading.checked = item.state == .on
      let on = ukrainian ? "Увімкнено" : "Checked"
      let off = ukrainian ? "Вимкнено" : "Unchecked"
      item.setAccessibilityValueDescription(reading.checked ? on : off)
    }
    view.update(visibility: visibility)
    updateStatusAccessibility()
    resizeStatusItem()
  }

  private func resizeStatusItem() {
    let width = view.intrinsicContentSize.width
    guard statusItem.length != width else { return }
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
    // Avoid reserving a state column beside every command. Indent just
    // the metric titles and draw their checks with the data overlays.
    menu.showsStateColumn = false
    for (item, _) in readingRows {
      item.indentationLevel = 1
      item.onStateImage = nil
      item.offStateImage = nil
    }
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
    // Without an action AppKit disables the row and dims its title.
    swapReading.setAccessibilityElement(false)
    refreshSwapReading()
    menu.addItem(swapItem)
    let history = NSMenuItem()
    history.isEnabled = false
    history.setAccessibilityElement(false)
    history.view = historyView
    menu.addItem(history)
    uptimeItem.title = ukrainian ? "Час роботи" : "Uptime"
    uptimeItem.toolTip = ukrainian ? "Час від останнього перезавантаження, разом зі сном"
                                   : "Time since the last restart, including sleep"
    uptimeReading.setAccessibilityElement(false)
    refreshUptime()
    menu.addItem(uptimeItem)
    menu.addItem(.separator())

    about.title = AboutInfo.title(locale: locale)
    about.action = #selector(showAbout)
    menu.addItem(about)
    about.target = self
    let info = Bundle.main.infoDictionary ?? [:]
    versionLabel.stringValue = AboutInfo.displayVersion(info: info)
    versionLabel.font = menu.font ?? .menuFont(ofSize: 0)
    versionLabel.textColor = .tertiaryLabelColor
    versionLabel.setAccessibilityElement(false)
    versionLabel.sizeToFit()
    let heading = [about.title, versionLabel.stringValue].filter { !$0.isEmpty }.joined(separator: " ")
    about.setAccessibilityLabel([heading, AboutInfo.dateLine(info: info, locale: locale)].compactMap { $0 }.joined(separator: ", "))

    menu.addItem(.separator())
    let settings = menu.addItem(withTitle: ukrainian ? "Налаштування…" : "Settings…",
                                action: #selector(openSettings), keyEquivalent: ",")
    settings.target = self
    menu.addItem(updateCheck.item(ukrainian: ukrainian))

    menu.addItem(.separator())
    let quit = NSMenuItem(title: "Quit MiniMon", action: #selector(quitApp), keyEquivalent: "q")
    quit.target = self
    menu.addItem(quit)
  }

  @objc private func openSettings() {
    let window = settingsWindow ?? makeSettingsWindow()
    settingsWindow = window
    refreshIntervalChecks()
    periodPicker.selectItem(at: Preferences.allowedChartMinutes.firstIndex(of: preferences.chartMinutes) ?? 0)
    refreshDockControls()
    refreshLoginItemState()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  private func makeSettingsWindow() -> NSWindow {
    let window = SettingsWindow(contentRect: .zero, styleMask: [.titled, .closable],
                                backing: .buffered, defer: false)
    window.title = ukrainian ? "Налаштування MiniMon" : "MiniMon Settings"
    window.isReleasedWhenClosed = false
    window.collectionBehavior = .moveToActiveSpace
    window.delegate = self

    let interval = ukrainian ? "Інтервал" : "Interval"
    let period = ukrainian ? "Період графіків" : "Chart Period"
    let dock = ukrainian ? "Іконка Dock" : "Dock Icon"
    intervalPicker.addItems(withTitles: ukrainian ? ["0,5 с", "1 с", "2 с", "5 с"]
                                                 : ["0.5 sec", "1 sec", "2 sec", "5 sec"])
    intervalPicker.setAccessibilityLabel(interval)
    intervalPicker.target = self
    intervalPicker.action = #selector(selectInterval)
    periodPicker.addItems(withTitles: Preferences.allowedChartMinutes.map { minutes in
      if minutes == 60 { return ukrainian ? "1 год" : "1 hour" }
      return "\(minutes) " + (ukrainian ? "хв" : "min")
    })
    periodPicker.setAccessibilityLabel(period)
    periodPicker.target = self
    periodPicker.action = #selector(selectPeriod)
    dockPicker.addItems(withTitles: Preferences.DockMetric.allCases.map {
      $0 == .all ? (ukrainian ? "Усі" : "All") : $0.rawValue.uppercased()
    })
    dockPicker.setAccessibilityLabel(dock)
    dockPicker.target = self
    dockPicker.action = #selector(selectDockMetric)
    showInDock.title = ukrainian ? "Показувати в Dock" : "Show in Dock"
    showInDock.target = self
    showInDock.action = #selector(toggleDock)
    loginButton.target = self
    loginButton.action = #selector(toggleLaunchAtLogin)

    let grid = NSGridView(views: [
      [NSGridCell.emptyContentView, loginButton],
      [NSGridCell.emptyContentView, showInDock],
      [NSTextField(labelWithString: dock), dockPicker],
      [NSTextField(labelWithString: interval), intervalPicker],
      [NSTextField(labelWithString: period), periodPicker]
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
      periodPicker.widthAnchor.constraint(equalTo: intervalPicker.widthAnchor),
      dockPicker.widthAnchor.constraint(equalTo: intervalPicker.widthAnchor)
    ])
    window.setContentSize(content.fittingSize)
    window.center()
    return window
  }

  private var aboutPanel: NSWindow?

  @objc private func showAbout() {
    NSApp.activate(ignoringOtherApps: true)
    if let aboutPanel {
      aboutPanel.makeKeyAndOrderFront(nil)
      return
    }
    let visible = NSApp.windows.filter(\.isVisible)
    NSApp.orderFrontStandardAboutPanel(options: Self.aboutOptions(locale: locale))
    // AppKit owns the initial presentation. Reuse this same panel on subsequent
    // menu actions so reopening never races the panel's deferred release.
    if let panel = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeKey && !visible.contains($0) }) {
      panel.isReleasedWhenClosed = false
      aboutPanel = panel
    }
  }

  static func aboutOptions(info: [String: Any] = Bundle.main.infoDictionary ?? [:],
                           locale: Locale) -> [NSApplication.AboutPanelOptionKey: Any] {
    return [
      .applicationName: "MiniMon",
      .applicationVersion: AboutInfo.versionBlock(info: info, locale: locale),
      // Omitting this key lets AppKit append CFBundleVersion in parentheses.
      .version: "",
      .credits: AboutInfo.credits(repositoryURL: repositoryURL, locale: locale),
    ]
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

  @objc private func selectPeriod() {
    let index = periodPicker.indexOfSelectedItem
    guard Preferences.allowedChartMinutes.indices.contains(index) else { return }
    preferences.chartMinutes = Preferences.allowedChartMinutes[index]
    if let latestSnapshot { refreshCharts(latestSnapshot) }
    refreshDock()
  }

  private var dockReadings: [DockReading] {
    let minutes = preferences.chartMinutes
    let slots = historyView.history.columns(minutes: minutes)
    return preferences.dockMetric.metrics.map {
      DockReading(metric: $0, snapshot: latestSnapshot, slots: slots, minutes: minutes)
    }
  }

  private func refreshDockControls() {
    showInDock.state = preferences.showInDock ? .on : .off
    dockPicker.selectItem(at: Preferences.DockMetric.allCases.firstIndex(of: preferences.dockMetric) ?? 0)
  }

  private func refreshDock() {
    refreshDockControls()
    displayDock(preferences.showInDock ? dockReadings : [])
  }

  @objc private func toggleDock() {
    preferences.showInDock.toggle()
    refreshDock()
  }

  @objc private func selectDockMetric() {
    let index = dockPicker.indexOfSelectedItem
    guard Preferences.DockMetric.allCases.indices.contains(index) else { return }
    preferences.dockMetric = Preferences.DockMetric.allCases[index]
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
    alert.informativeText = ukrainian ? error.localizedDescription + "\n\nПеремістіть MiniMon.app у /Applications і повторіть спробу." : """
      \(error.localizedDescription)

      Registration usually fails when the app runs from outside /Applications. \
      Move MiniMon.app to /Applications and try again.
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
  func menuNeedsUpdate(_ menu: NSMenu) { sizeMenuForReadings() }

  private func sizeMenuForReadings() {
    let values = metricRows.map { $0.1.value }
    let width = MenuValueColumn.width(for: values)
    if historyView.frame.width != width { historyView.setFrameSize(NSSize(width: width, height: 1)) }
  }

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
    // Localized commands can make native rows wider than the sizing anchor.
    // Align readings to the actual row edges, just like the About version.
    for (item, reading) in readingRows {
      let frame = content.convert(window.convertFromScreen(item.accessibilityFrame()), from: nil)
      guard frame.intersects(content.bounds) else { continue }
      reading.frame = frame
      reading.highlighted = item.isHighlighted
      content.addSubview(reading)
    }
    guard !versionLabel.stringValue.isEmpty else { return }
    let row = content.convert(window.convertFromScreen(about.accessibilityFrame()), from: nil)
    guard row.intersects(content.bounds) else { return }
    // Match the trailing shortcut inset, including the label's text padding.
    versionLabel.setFrameOrigin(NSPoint(x: row.maxX - 11 - versionLabel.frame.width,
                                        y: floor(row.midY - versionLabel.frame.height / 2)))
    versionLabel.textColor = about.isHighlighted ? .selectedMenuItemTextColor : .tertiaryLabelColor
    content.addSubview(versionLabel)
  }

  func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
    versionLabel.textColor = item === about ? .selectedMenuItemTextColor : .tertiaryLabelColor
    for (row, reading) in readingRows { reading.highlighted = row === item }
  }

  func menuDidClose(_ menu: NSMenu) {
    versionLabel.removeFromSuperview()
    for (_, reading) in readingRows { reading.removeFromSuperview() }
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

// The native About item owns the entire hit area and announces the version.
final class AboutVersionLabel: NSTextField {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
