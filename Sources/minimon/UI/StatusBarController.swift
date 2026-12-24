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
  let swapReading = SwapReadingView(frame: .zero)
  private let uptimeItem = NSMenuItem()
  let uptimeReading = UptimeReadingView(frame: .zero)
  private let intervals = [0.5, 1, 2, 5]
  let intervalPicker = NSPopUpButton()
  let periodPicker = NSPopUpButton()
  let dockPicker = NSPopUpButton()
  let showInDock = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  let loginButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  let loginLabel = NSTextField(labelWithString: "")
  let menuBarBoxes = Preferences.Metric.allCases.map {
    NSButton(checkboxWithTitle: $0.rawValue.uppercased(), target: nil, action: nil)
  }
  let stylePicker = NSSegmentedControl()
  private let info: [String: Any]
  private let icon: @MainActor () -> NSImage
  private let open: @MainActor (URL) -> Void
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
       info: [String: Any] = Bundle.main.infoDictionary ?? [:],
       icon: @escaping @MainActor () -> NSImage = { NSApp.applicationIconImage },
       open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
       displayDock: @escaping @MainActor ([DockReading]) -> Void = { DockMetricView.display($0) }) {
    self.updateCheck = updateCheck ?? UpdateCheck(info: info)
    self.info = info
    self.icon = icon
    self.open = open
    self.locale = locale
    self.ukrainian = locale.language.languageCode?.identifier == "uk"
    self.displayDock = displayDock
    self.preferences = preferences
    let initialWidth = StatusBarView.width(for: preferences.metricVisibility, style: preferences.menuBarStyle)
    self.statusItem = isHostingTests ? nil : NSStatusBar.system.statusItem(withLength: initialWidth)
    self.statusView = StatusBarView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: NSStatusBar.system.thickness))
    self.menu = NSMenu(title: "MiniMon")
    super.init()

    statusItem?.button?.addSubview(statusView)
    statusView.frame = statusItem?.button?.bounds ?? statusView.frame
    statusView.autoresizingMask = [.width, .height]
    statusView.update(visibility: preferences.metricVisibility)
    statusView.update(style: preferences.menuBarStyle)
    self.updateCheck.onChange = { [weak self] in
      guard let self, self.aboutShown else { return }
      self.aboutWindow.setAvailableUpdate(self.updateCheck.availableTag)
    }

    buildMenu(locale: locale)
    refreshDock()
    statusItem?.menu = menu
    menu.delegate = self
    refreshIntervalChecks()
    refreshVisibilityChecks()
    refreshLoginItemState()
  }

  func update(with snapshot: Snapshot) {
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
          item.setAccessibilityLabel("RAM: зайнято \(reading.value). \(description)")
        } else {
          description = "Memory pressure: \(level?.label ?? "Unavailable"). Chart: highest pressure every \(seconds) seconds over \(minutes) minutes."
          item.setAccessibilityLabel("RAM: \(reading.value) used. \(description)")
        }
        item.toolTip = description
      } else {
        let history = ukrainian
          ? "Піки за кожні \(seconds) секунд протягом \(minutes) хвилин."
          : "Chart: \(seconds) second peaks over \(minutes) minutes."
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
    statusItem?.button?.setAccessibilityLabel(labels.joined(separator: ", "))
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
    for (box, visible) in zip(menuBarBoxes, [visibility.cpu, visibility.gpu, visibility.ram]) {
      box.state = visible ? .on : .off
    }
    statusView.update(visibility: visibility)
    updateStatusAccessibility()
    resizeStatusItem()
  }

  private func resizeStatusItem() {
    let width = statusView.intrinsicContentSize.width
    guard let statusItem, statusItem.length != width else { return }
    statusItem.length = width
    statusView.frame = statusItem.button?.bounds ?? NSRect(x: 0, y: 0, width: width, height: NSStatusBar.system.thickness)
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
    menu.showsStateColumn = false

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

    for (item, _) in metricRows {
      item.setAccessibilityLabel("\(item.title): Unavailable")
      menu.addItem(item)
    }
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
    // Rows without an action are disabled. Keep their titles as readable as the values.
    for (item, _) in readingRows {
      item.attributedTitle = NSAttributedString(string: item.title, attributes: [
        .font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor,
      ])
      item.indentationLevel = 1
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
    refreshVisibilityChecks()
    periodPicker.selectItem(at: Preferences.allowedChartMinutes.firstIndex(of: preferences.chartMinutes) ?? 0)
    stylePicker.selectedSegment = Preferences.MenuBarStyle.allCases.firstIndex(of: preferences.menuBarStyle) ?? 0
    refreshDockControls()
    refreshLoginItemState()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  private func makeSettingsWindow() -> NSWindow {
    let window = AppWindow(title: ukrainian ? "Налаштування MiniMon" : "MiniMon Settings")
    window.delegate = self

    let interval = ukrainian ? "Інтервал" : "Interval"
    let period = ukrainian ? "Період графіків" : "Chart Period"
    let dock = ukrainian ? "Іконка Dock" : "Dock Icon"
    let style = ukrainian ? "Вигляд у рядку меню" : "Menu Bar Style"
    let shown = ukrainian ? "Показувати в рядку меню" : "Show in Menu Bar"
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
    loginButton.title = ""
    loginButton.target = self
    loginButton.action = #selector(toggleLaunchAtLogin)
    for box in menuBarBoxes {
      box.target = self
      box.action = #selector(toggleMenuBarMetric)
      box.setAccessibilityLabel("\(shown): \(box.title)")
    }
    let styles = ukrainian ? ["Значення", "Графіки"] : ["Values", "Charts"]
    stylePicker.segmentCount = styles.count
    for (index, title) in styles.enumerated() { stylePicker.setLabel(title, forSegment: index) }
    stylePicker.trackingMode = .selectOne
    stylePicker.setAccessibilityLabel(style)
    stylePicker.target = self
    stylePicker.action = #selector(selectStyle)
    for picker in [intervalPicker, periodPicker, dockPicker] {
      picker.widthAnchor.constraint(equalToConstant: 130).isActive = true
    }

    func label(_ text: String) -> NSTextField { NSTextField(labelWithString: text) }
    let boxes = NSStackView(views: menuBarBoxes)
    boxes.spacing = 12
    let content = SettingsSections.view([
      (ukrainian ? "Загальні" : "General", [(loginLabel, loginButton)]),
      ("Dock", [(label(inDock), showInDock), (label(dock), dockPicker)]),
      (ukrainian ? "Рядок меню" : "Menu Bar", [(label(shown), boxes), (label(style), stylePicker)]),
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
    NSApp.activate(ignoringOtherApps: true)
    aboutWindow.window.makeKeyAndOrderFront(nil)
  }

  @objc private func toggleMenuBarMetric(_ sender: NSButton) {
    guard let index = menuBarBoxes.firstIndex(of: sender) else { return }
    // The last visible metric cannot be hidden.
    if !preferences.setMetricVisible(Preferences.Metric.allCases[index], sender.state == .on) {
      NSSound.beep()
    }
    refreshVisibilityChecks()
  }

  @objc private func selectStyle() {
    let styles = Preferences.MenuBarStyle.allCases
    guard styles.indices.contains(stylePicker.selectedSegment) else { return }
    preferences.menuBarStyle = styles[stylePicker.selectedSegment]
    statusView.update(style: preferences.menuBarStyle)
    resizeStatusItem()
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

// The native About item owns the entire hit area and announces the version.
final class AboutVersionLabel: NSTextField {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
