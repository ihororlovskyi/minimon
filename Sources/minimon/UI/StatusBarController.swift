import AppKit
import Combine

@MainActor
final class StatusBarController: NSObject {
  static let repositoryURL = URL(string: "https://github.com/ihororlovskyi/minimon")!

  let statusItem: NSStatusItem?
  let statusView: StatusBarView
  let menu: NSMenu
  private let cpuItem = NSMenuItem(title: "CPU", action: nil, keyEquivalent: "")
  private let gpuItem = NSMenuItem(title: "GPU", action: nil, keyEquivalent: "")
  private let ramItem = NSMenuItem(title: "RAM", action: nil, keyEquivalent: "")
  private let updateCheck: UpdateCheck
  private let about = NSMenuItem()
  let versionLabel = AboutVersionLabel(labelWithString: "")
  private let swapItem = NSMenuItem(title: "Swap", action: nil, keyEquivalent: "")
  let swapReading = SwapReadingView()
  private let uptimeItem = NSMenuItem()
  let uptimeReading = UptimeReadingView()
  private let intervals = [0.5, 1, 2, 5]
  let intervalPicker = NSPopUpButton()
  let periodPicker = NSPopUpButton()
  let dockPicker = NSPopUpButton()
  let showInDock = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  let enabledItem = NSMenuItem()
  let enabledButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  /// Runs after the app was switched on or off.
  var onEnabledChange: () -> Void = {}
  private let readingsSeparator = NSMenuItem.separator()
  let loginButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  let loginLabel = NSTextField(labelWithString: "")
  let menuBarPickers = Preferences.Metric.allCases.map { _ in NSPopUpButton() }
  private let info: [String: Any]
  private let icon: @MainActor () -> NSImage
  private let open: @MainActor (URL) -> Void
  private let present: @MainActor (NSWindow) -> Void
  private(set) lazy var aboutWindow = AboutWindow(
    info: info, locale: locale, icon: icon(), open: open,
    showUpdate: { [weak self] in self?.updateCheck.show() })
  private var aboutShown = false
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
  // Swap and Uptime only inform. They have no menu bar indicator and no submenu.
  private var readingRows: [(NSMenuItem, MenuReadingView)] {
    metricRows.map { ($0.0, $0.1) } + [(swapItem, swapReading), (uptimeItem, uptimeReading)]
  }
  private let historyView = LoadHistoryView()
  private let preferences: Preferences

  private let displayDock: @MainActor ([DockReading]) -> Void
  private var latestSnapshot: Snapshot?

  init(preferences: Preferences, locale: Locale = AboutInfo.menuLocale(),
       updateCheck: UpdateCheck? = nil,
       info: [String: Any] = Bundle.main.infoDictionary ?? [:],
       icon: @escaping @MainActor () -> NSImage = { NSApp.applicationIconImage },
       open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
       present: @escaping @MainActor (NSWindow) -> Void = {
         NSApp.activate(ignoringOtherApps: true)
         $0.makeKeyAndOrderFront(nil)
       },
       displayDock: @escaping @MainActor ([DockReading]) -> Void = { DockMetricView.display($0) }) {
    self.updateCheck = updateCheck ?? UpdateCheck(info: info)
    self.info = info
    self.icon = icon
    self.open = open
    self.present = present
    self.locale = locale
    self.ukrainian = locale.language.languageCode?.identifier == "uk"
    self.displayDock = displayDock
    self.preferences = preferences
    let initialWidth = StatusBarView.length(for: preferences.menuBarCells)
    self.statusItem = isHostingTests ? nil : NSStatusBar.system.statusItem(withLength: initialWidth)
    self.statusView = StatusBarView(frame: .zero)
    self.menu = NSMenu(title: "MiniMon")
    super.init()

    if let button = statusItem?.button { statusView.pin(to: button, across: button.window?.contentView ?? button) }
    self.updateCheck.onChange = { [weak self] in
      guard let self, self.aboutShown else { return }
      self.aboutWindow.setAvailableUpdate(self.updateCheck.availableTag)
    }

    buildMenu(locale: locale)
    refreshDock()
    statusItem?.menu = menu
    menu.delegate = self
    refreshIntervalChecks()
    refreshEnabled()
    refreshLoginItemState()
  }

  func update(with snapshot: Snapshot) {
    // A sample taken just before the app was switched off may arrive after it.
    guard preferences.isEnabled else { return }
    historyView.update(snapshot)
    latestSnapshot = snapshot
    if preferences.showInDock { displayDock(dockReadings) }
    statusView.update(with: snapshot)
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
    statusView.update(slots: slots)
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
          describe(item, reading, "RAM: зайнято \(reading.value). \(description)")
        } else {
          description = "Memory pressure: \(level?.label ?? "Unavailable"). Chart: highest pressure every \(seconds) seconds over \(minutes) minutes."
          describe(item, reading, "RAM: \(reading.value) used. \(description)")
        }
        reading.toolTip = description
      } else {
        let history = ukrainian
          ? "Піки за кожні \(seconds) секунд протягом \(minutes) хвилин."
          : "Chart: \(seconds) second peaks over \(minutes) minutes."
        describe(item, reading, "\(item.title): \(reading.value)\(split). \(history)")
      }
    }
  }

  /// The VoiceOver label last given to the status item.
  private(set) var statusLabel = ""

  private func updateStatusAccessibility() {
    statusLabel = statusDescription()
    statusItem?.button?.setAccessibilityLabel(statusLabel)
  }

  private func statusDescription() -> String {
    guard preferences.isEnabled else { return ukrainian ? "MiniMon, вимкнено" : "MiniMon, off" }
    guard let snapshot = latestSnapshot else { return "MiniMon" }
    let cells = preferences.menuBarCells
    var labels = ["MiniMon"]
    if cells.cpu != .off { labels.append("CPU \(snapshot.cpu.map(percent) ?? "Unavailable")") }
    if cells.gpu != .off { labels.append("GPU \(snapshot.gpu.map(percent) ?? "Unavailable")") }
    if cells.ram != .off {
      labels.append("RAM \(snapshot.ram.map(percent) ?? "Unavailable") used, memory pressure \(snapshot.memory.pressure?.label ?? "Unavailable")")
    }
    return labels.joined(separator: ", ")
  }

  private func refreshSwapReading() {
    swapReading.update(bytes: latestSnapshot?.memory.swapBytes, unavailable: ukrainian ? "Недоступно" : "Unavailable")
    describe(swapItem, swapReading, ukrainian
      ? "Використано Swap: \(swapReading.value)"
      : "Swap used: \(swapReading.value)")
  }

  private func refreshUptime() {
    // This clock keeps running during sleep and ignores changes of the system time.
    let seconds = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    uptimeReading.update(UptimeReadingView.format(seconds, locale: locale))
    describe(uptimeItem, uptimeReading, "\(uptimeItem.title): \(uptimeReading.value)")
  }

  // VoiceOver reads the row's view. The item keeps the same name.
  private func describe(_ item: NSMenuItem, _ reading: MenuReadingView, _ label: String) {
    item.setAccessibilityLabel(label)
    reading.setAccessibilityLabel(label)
  }

  func refreshIntervalChecks() {
    if let index = intervals.firstIndex(of: preferences.refreshIntervalSeconds) {
      intervalPicker.selectItem(at: index)
    }
  }

  private func refreshMenuBar() {
    let cells = preferences.menuBarCells
    for (picker, metric) in zip(menuBarPickers, Preferences.Metric.allCases) {
      picker.selectItem(at: MenuBarMode.allCases.firstIndex(of: cells[metric]) ?? 0)
    }
    for (item, reading) in metricRows {
      for (choice, mode) in zip(item.submenu?.items ?? [], MenuBarMode.allCases) {
        choice.state = cells[reading.metric] == mode ? .on : .off
      }
    }
    let shown = preferences.isEnabled ? cells : .hidden
    statusView.update(cells: shown)
    statusImage = !preferences.isEnabled ? StatusBarView.disabledIcon
      : shown.visible.isEmpty ? StatusBarView.offIcon : nil
    statusItem?.button?.image = statusImage
    updateStatusAccessibility()
    resizeStatusItem()
  }

  /// The icon last given to the status item. Without one the metrics are visible.
  private(set) var statusImage: NSImage?

  /// The width last given to the status item.
  private(set) var statusWidth: CGFloat = 0

  private func resizeStatusItem() {
    // Assign always: a highlighted button or an open menu must not keep an old width.
    statusWidth = StatusBarView.length(for: statusView.cells)
    statusItem?.length = statusWidth
    statusItem?.button?.layoutSubtreeIfNeeded()
    statusView.needsDisplay = true
  }

  private func refreshEnabled() {
    let isEnabled = preferences.isEnabled
    enabledItem.state = isEnabled ? .on : .off
    enabledButton.state = isEnabled ? .on : .off
    // The history row stays: it leads to the menu's window.
    for (item, _) in readingRows { item.isHidden = !isEnabled }
    readingsSeparator.isHidden = !isEnabled
    refreshMenuBar()
  }

  @objc private func toggleEnabled() {
    preferences.isEnabled.toggle()
    // Old readings must not pass for current ones, now or after switching on again.
    let empty = Snapshot(cpuUsage: nil, gpu: nil, ram: nil)
    latestSnapshot = nil
    statusView.update(with: empty)
    refreshCharts(empty)
    refreshEnabled()
    refreshDock()
    onEnabledChange()
  }

  func refreshLoginItemState() {
    var title = ukrainian ? "Запускати при вході" : "Launch at Login"
    defer {
      loginLabel.stringValue = title
      loginButton.setAccessibilityLabel(title)
    }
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
      title += ukrainian ? " — Потрібне схвалення" : " — Approval Required"
      loginButton.state = .mixed
      loginButton.isEnabled = true
    case .unavailable:
      loginButton.state = .off
      loginButton.isEnabled = false
    }
  }

  private func buildMenu(locale: Locale) {
    about.title = AboutInfo.title(locale: locale)
    about.action = #selector(showAbout)
    about.target = self
    menu.addItem(about)
    versionLabel.stringValue = AboutInfo.displayVersion(info: info)
    versionLabel.font = menu.font ?? .menuFont(ofSize: 0)
    versionLabel.textColor = .tertiaryLabelColor
    versionLabel.setAccessibilityElement(false)
    versionLabel.sizeToFit()
    let heading = [about.title, versionLabel.stringValue].filter { !$0.isEmpty }.joined(separator: " ")
    about.setAccessibilityLabel([heading, AboutInfo.releasedLine(info: info, locale: locale)].compactMap { $0 }.joined(separator: ", "))
    menu.addItem(.separator())
    enabledItem.title = enabledTitle
    enabledItem.action = #selector(toggleEnabled)
    enabledItem.target = self
    menu.addItem(enabledItem)
    menu.addItem(readingsSeparator)

    for (item, reading) in metricRows {
      describe(item, reading, "\(item.title): Unavailable")
      menu.addItem(item)
    }
    refreshSwapReading()
    menu.addItem(swapItem)
    let history = NSMenuItem()
    history.isEnabled = false
    history.setAccessibilityElement(false)
    history.view = historyView
    menu.addItem(history)
    uptimeItem.title = ukrainian ? "Час роботи" : "Uptime"
    uptimeReading.toolTip = ukrainian ? "Час від останнього перезавантаження, разом зі сном"
                                      : "Time since the last restart, including sleep"
    refreshUptime()
    menu.addItem(uptimeItem)
    for (item, reading) in readingRows {
      reading.title = item.title
      item.view = reading
      item.isEnabled = false
    }
    for (item, _) in metricRows {
      let modes = NSMenu(title: item.title)
      for title in modeTitles {
        modes.addItem(withTitle: title, action: #selector(chooseMenuBarMode), keyEquivalent: "").target = self
      }
      item.submenu = modes
      item.isEnabled = true
    }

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
    refreshMenuBar()
    periodPicker.selectItem(at: Preferences.allowedChartMinutes.firstIndex(of: preferences.chartMinutes) ?? 0)
    refreshDockControls()
    refreshLoginItemState()
    present(window)
  }

  private func makeSettingsWindow() -> NSWindow {
    let window = AppWindow(title: ukrainian ? "Налаштування MiniMon" : "MiniMon Settings")
    window.delegate = self

    let interval = ukrainian ? "Інтервал" : "Interval"
    let period = ukrainian ? "Період графіків" : "Chart Period"
    let dock = ukrainian ? "Іконка Dock" : "Dock Icon"
    let menuBar = ukrainian ? "Рядок меню" : "Menu Bar"
    let inDock = ukrainian ? "Показувати в Dock" : "Show in Dock"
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
    showInDock.title = ""
    showInDock.setAccessibilityLabel(inDock)
    showInDock.target = self
    showInDock.action = #selector(toggleDock)
    enabledButton.setAccessibilityLabel(enabledTitle)
    enabledButton.target = self
    enabledButton.action = #selector(toggleEnabled)
    loginButton.title = ""
    loginButton.target = self
    loginButton.action = #selector(toggleLaunchAtLogin)
    // The same three titles give every picker the same width.
    let menuBarRow = NSStackView(views: zip(menuBarPickers, Preferences.Metric.allCases).map { picker, metric in
      let name = metric.rawValue.uppercased()
      picker.addItems(withTitles: modeTitles)
      picker.setAccessibilityLabel("\(menuBar): \(name)")
      picker.target = self
      picker.action = #selector(selectMenuBarMode)
      let group = NSStackView(views: [NSTextField(labelWithString: name), picker])
      group.spacing = 6
      return group
    })
    menuBarRow.distribution = .equalSpacing
    for picker in [intervalPicker, periodPicker, dockPicker] {
      picker.widthAnchor.constraint(equalToConstant: 130).isActive = true
    }

    func label(_ text: String) -> NSTextField { NSTextField(labelWithString: text) }
    let content = SettingsSections.view([
      (ukrainian ? "Загальні" : "General", [(label(enabledTitle), enabledButton), (loginLabel, loginButton)]),
      ("Dock", [(label(inDock), showInDock), (label(dock), dockPicker)]),
      (menuBar, [(nil, menuBarRow)]),
      (ukrainian ? "Історія" : "History", [(label(interval), intervalPicker), (label(period), periodPicker)]),
    ])
    window.contentView = content
    window.setContentSize(content.fittingSize)
    window.center()
    return window
  }

  @objc private func showAbout() {
    aboutShown = true
    aboutWindow.setAvailableUpdate(updateCheck.availableTag)
    present(aboutWindow.window)
  }

  private var enabledTitle: String { ukrainian ? "Увімкнено" : "Enabled" }

  /// In the order of `MenuBarMode.allCases`, for Settings and the submenus.
  private var modeTitles: [String] { ukrainian ? ["Вимк.", "Значення", "Графік"] : ["Off", "Value", "Chart"] }

  @objc private func chooseMenuBarMode(_ sender: NSMenuItem) {
    guard let modes = sender.menu, let row = metricRows.first(where: { $0.0.submenu === modes }) else { return }
    preferences.setMenuBarMode(MenuBarMode.allCases[modes.index(of: sender)], for: row.1.metric)
    refreshMenuBar()
  }

  @objc private func selectMenuBarMode(_ sender: NSPopUpButton) {
    guard let index = menuBarPickers.firstIndex(of: sender),
          MenuBarMode.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
    preferences.setMenuBarMode(MenuBarMode.allCases[sender.indexOfSelectedItem],
                               for: Preferences.Metric.allCases[index])
    refreshMenuBar()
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
    // While the app is off the Dock shows the mark for no data.
    let slots = preferences.isEnabled ? historyView.history.columns(minutes: minutes) : []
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
    let width = MenuValueColumn.width(for: values) - MenuValueColumn.checkmarkColumn
    if historyView.frame.width != width { historyView.setFrameSize(NSSize(width: width, height: 1)) }
    // Also narrower: a row stretched by the last open menu would widen the next one.
    for (_, reading) in readingRows where reading.frame.width != width {
      reading.setFrameSize(NSSize(width: width, height: MenuReadingView.rowHeight))
    }
  }

  func menuWillOpen(_ menu: NSMenu) {
    refreshLoginItemState()
    // Native items can make the menu wider than the readings need.
    fillRows(to: menu.size.width - MenuValueColumn.checkmarkColumn)
    // AppKit lays out the popup after menuWillOpen. Use the native item's
    // public screen frame once tracking starts, leaving its event handling intact.
    RunLoop.main.perform(inModes: [.eventTracking]) { [weak self] in
      MainActor.assumeIsolated { self?.positionMenuReadings() }
    }
  }

  private func fillRows(to width: CGFloat) {
    for (_, reading) in readingRows where width > 0 && reading.frame.width != width {
      reading.setFrameSize(NSSize(width: width, height: MenuReadingView.rowHeight))
      reading.needsDisplay = true
    }
  }

  private func positionMenuReadings() {
    guard let window = historyView.window,
          let content = window.contentView else { return }
    let row = content.convert(window.convertFromScreen(about.accessibilityFrame()), from: nil)
    guard row.intersects(content.bounds) else { return }
    // The laid out native row is the measure the version and the values share.
    fillRows(to: row.width)
    guard !versionLabel.stringValue.isEmpty else { return }
    // Match the trailing shortcut inset, including the label's text padding.
    versionLabel.setFrameOrigin(NSPoint(x: row.maxX - 11 - versionLabel.frame.width,
                                        y: floor(row.midY - versionLabel.frame.height / 2)))
    versionLabel.textColor = about.isHighlighted ? .selectedMenuItemTextColor : .tertiaryLabelColor
    content.addSubview(versionLabel)
  }

  func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
    versionLabel.textColor = item === about ? .selectedMenuItemTextColor : .tertiaryLabelColor
    for (row, reading) in metricRows { reading.isHighlighted = item === row }
  }

  func menuDidClose(_ menu: NSMenu) {
    versionLabel.removeFromSuperview()
    for (_, reading) in metricRows { reading.isHighlighted = false }
  }
}

extension StatusBarController: NSWindowDelegate {
  func windowDidBecomeKey(_ notification: Notification) {
    refreshLoginItemState()
  }
}

// The native About item owns the entire hit area and announces the version.
final class AboutVersionLabel: NSTextField {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
