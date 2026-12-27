import AppKit
import XCTest
@testable import minimon

/// Renders the interface offscreen with mock data, for review by eye. Skipped unless
/// TEST_RUNNER_MINIMON_SCREENSHOTS names an output folder.
@MainActor
final class ScreenshotTests: XCTestCase {
  private var folder: URL!
  private let info: [String: Any] = [
    "CFBundleShortVersionString": "0.0.11", AboutInfo.prereleaseKey: "rc1", AboutInfo.commitKey: "abc1234",
    AboutInfo.buildDateKey: "2026-12-24", "NSHumanReadableCopyright": "© 2026 Ihor Orlovskyi",
  ]
  private let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]

  func testRenderScreenshots() async throws {
    guard let path = ProcessInfo.processInfo.environment["MINIMON_SCREENSHOTS"] else {
      throw XCTSkip("set TEST_RUNNER_MINIMON_SCREENSHOTS to render")
    }
    folder = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = try XCTUnwrap(Bundle.main.url(forResource: "AppIcon", withExtension: "icns"))
    let icon = try XCTUnwrap(NSImage(contentsOf: url))
    let history = mockHistory()
    let sample = mockSample(59)

    try renderMenuBar(history: history, sample: sample)
    try renderDock(history: history, sample: sample)
    for size in [32, 64] {
      try save(NSSize(width: size, height: size), scale: 1, name: "icon-\(size)px") { rect in icon.draw(in: rect) }
    }
    for (suffix, appearance) in appearances {
      try renderMenu(history: history, sample: sample, appearance: appearance, name: "menu-\(suffix)")
      try renderMenu(history: history, sample: sample, appearance: appearance, isEnabled: false, name: "menu-disabled-\(suffix)")
      for (language, locale) in [("en", "en_US"), ("uk", "uk_UA")] {
        try await renderWindows(icon: icon, locale: Locale(identifier: locale), appearance: appearance,
                                suffix: "\(language)-\(suffix)")
      }
    }
  }

  private func mockSample(_ i: Int) -> Snapshot {
    let wave = 0.5 + 0.5 * sin(Double(i) / 3)
    let pressure: MemoryPressure = (30...32).contains(i) ? .critical : ((27...36).contains(i) ? .warning : .normal)
    let amount = pressure == .critical ? 0.85 : (pressure == .warning ? 0.6 : 0.1 + 0.04 * wave)
    return Snapshot(cpuUsage: CPUUsage(total: 0.15 + 0.5 * wave * wave, system: 0.06 + 0.12 * wave),
                    gpu: i > 35 && i < 45 ? 0.3 : 0.75 + 0.2 * wave, ram: 0.59,
                    memory: MemorySample(pressure: pressure, pressureAmount: amount, swapBytes: 0))
  }

  private func mockHistory() -> [LoadHistory.Slot] {
    var history = LoadHistory()
    for i in 0..<60 { history.record(mockSample(i), at: Double(i * 5)) }
    return history.columns(minutes: 5)
  }

  private func renderMenuBar(history: [LoadHistory.Slot], sample: Snapshot) throws {
    for (suffix, appearance) in appearances {
      for (name, cells) in [
        ("values", MenuBarCells.allValues), ("charts", .allCharts), ("off", .allOff), ("disabled", .allOff),
        ("value-chart-value", MenuBarCells(cpu: .value, gpu: .chart, ram: .value)),
        ("chart-chart-off", MenuBarCells(cpu: .chart, gpu: .chart, ram: .off)),
        ("off-value-chart", MenuBarCells(cpu: .off, gpu: .value, ram: .chart)),
        ("chart", MenuBarCells(cpu: .chart, gpu: .off, ram: .off)),
        ("value-chart", MenuBarCells(cpu: .value, gpu: .chart, ram: .off)),
        ("chart-value", MenuBarCells(cpu: .chart, gpu: .value, ram: .off)),
        ("value-chart-chart", MenuBarCells(cpu: .value, gpu: .chart, ram: .chart)),
        ("chart-value-value", MenuBarCells(cpu: .chart, gpu: .value, ram: .value)),
        ("chart-value-chart", MenuBarCells(cpu: .chart, gpu: .value, ram: .chart)),
      ] {
        for scale in [1, 2] {
          let view = StatusBarView(frame: .zero)
          view.appearance = NSAppearance(named: appearance)
          view.update(cells: cells)
          view.update(with: sample)
          view.update(slots: history)
          let size = NSSize(width: cells == .allOff ? 22 : StatusBarView.span(for: cells), height: 22)
          view.frame = NSRect(origin: .zero, size: size)
          try save(size, scale: scale, appearance: appearance, name: "menubar-\(name)-\(suffix)@\(scale)x") { rect in
            (appearance == .darkAqua ? NSColor(white: 0.15, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
            rect.fill()
            if cells == .allOff {
              // The menu bar tints the template.
              NSImage(size: size, flipped: false) { rect in
                (name == "disabled" ? StatusBarView.disabledIcon : StatusBarView.offIcon).draw(in: rect)
                (appearance == .darkAqua ? NSColor.white : .black).setFill()
                rect.fill(using: .sourceIn)
                return true
              }.draw(in: rect)
            } else {
              view.draw(view.bounds)
            }
          }
        }
      }
    }
  }

  private func renderDock(history: [LoadHistory.Slot], sample: Snapshot) throws {
    for metric in Preferences.DockMetric.allCases {
      let view = DockMetricView(readings: metric.metrics.map { DockReading(metric: $0, snapshot: sample, slots: history) })
      try save(view.bounds.size, scale: 2, name: "dock-\(metric.rawValue)") { _ in view.draw(view.bounds) }
    }
  }

  /// NSMenu cannot be drawn offscreen. This composes the real reading views over
  /// the real item titles, in the menu's order.
  private func renderMenu(history: [LoadHistory.Slot], sample: Snapshot, appearance: NSAppearance.Name,
                          isEnabled: Bool = true, name: String) throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = Preferences(defaults: defaults)
    preferences.isEnabled = isEnabled
    let controller = StatusBarController(preferences: preferences,
                                         locale: Locale(identifier: "en_US"), info: info) { _ in }
    controller.update(with: sample)
    controller.cpuReading.update(value: controller.cpuReading.value, slots: history)
    controller.gpuReading.update(value: controller.gpuReading.value, slots: history)
    controller.ramReading.update(value: controller.ramReading.value, slots: history)
    controller.uptimeReading.update("3h 5m")
    // Leave out only the invisible rows.
    let items = controller.menu.items.filter { !($0.view is LoadHistoryView) && !$0.isHidden }
    let width: CGFloat = 272
    let height = items.reduce(CGFloat(12)) { $0 + ($1.isSeparatorItem ? 11 : 22) }
    try save(NSSize(width: width, height: height), scale: 2, appearance: appearance, name: name) { rect in
      NSColor.windowBackgroundColor.setFill()
      rect.fill()
      var y = height - 6
      let text: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor]
      for item in items {
        if item.isSeparatorItem {
          y -= 11
          NSColor.separatorColor.setFill()
          NSRect(x: 12, y: y + 5, width: width - 24, height: 1).fill()
          continue
        }
        y -= 22
        if let reading = item.view as? MenuReadingView {
          reading.frame = NSRect(x: 0, y: 0, width: width, height: 22)
          NSGraphicsContext.saveGraphicsState()
          let shift = NSAffineTransform()
          shift.translateX(by: 0, yBy: y)
          shift.concat()
          reading.draw(reading.bounds)
          NSGraphicsContext.restoreGraphicsState()
          continue
        }
        if item.state == .on { ("✓" as NSString).draw(at: NSPoint(x: 9, y: y + 3), withAttributes: text) }
        (item.title as NSString).draw(at: NSPoint(x: MenuReadingView.titleInset, y: y + 3), withAttributes: text)
        var trailing = item.keyEquivalent.isEmpty ? "" : "⌘" + item.keyEquivalent.uppercased()
        if item.title == "About MiniMon" { trailing = controller.versionLabel.stringValue }
        let dim: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.tertiaryLabelColor]
        let size = (trailing as NSString).size(withAttributes: dim)
        (trailing as NSString).draw(at: NSPoint(x: width - 13 - size.width, y: y + 3), withAttributes: dim)
      }
    }
  }

  private func renderWindows(icon: NSImage, locale: Locale, appearance: NSAppearance.Name,
                             suffix: String) async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = Preferences(defaults: defaults)
    preferences.showInDock = true
    preferences.setMenuBarMode(.chart, for: .gpu)
    var answers: [Result<Data, UpdateFailure>] = []
    var canPrepare = true
    let check = UpdateCheck(info: info, fetch: { try answers.removeFirst().get() }, present: { _ in },
      method: .homebrew("/opt/homebrew"), prepare: { _ in canPrepare }, copy: { _ in }, openTerminalApp: { nil },
      focusTerminal: { _ in }, icon: { icon })
    let controller = StatusBarController(preferences: preferences, locale: locale, updateCheck: check,
      info: info, icon: { icon }, present: { _ in }) { _ in }
    // Build the windows without showing them.
    _ = check.item(ukrainian: AboutInfo.isUkrainian(locale))
    controller.menu.performActionForItem(at: 0)
    let about = controller.aboutWindow
    try capture(about.window, appearance, "about-\(suffix)")

    let settings = controller.menu.items.first { $0.keyEquivalent == "," }!
    controller.menu.performActionForItem(at: controller.menu.index(of: settings))
    let window = try XCTUnwrap(controller.settingsWindow)
    try capture(window, appearance, "settings-\(suffix)")

    func run(_ answer: Result<Data, UpdateFailure>, _ name: String) async throws {
      answers = [answer]
      check.check()
      await check.task?.value
      try capture(check.window, appearance, "updates-\(name)-\(suffix)")
    }
    func release(_ tag: String) -> Data { Data(#"{"tag_name":"\#(tag)","draft":false,"prerelease":false}"#.utf8) }
    answers = [.success(release("v0.0.10"))]
    check.check()
    try capture(check.window, appearance, "updates-checking-\(suffix)")
    await check.task?.value
    try capture(check.window, appearance, "updates-ahead-\(suffix)")
    try await run(.failure(.offline), "failed")
    // The stable build of the latest release: the plain "up to date".
    let stable = UpdateCheck(info: ["CFBundleShortVersionString": "0.0.11"], fetch: { release("v0.0.11") },
      present: { _ in }, method: .homebrew("/opt/homebrew"), icon: { icon })
    _ = stable.item(ukrainian: AboutInfo.isUkrainian(locale))
    // Set the appearance before the first layout, or the title keeps the system's.
    stable.window.appearance = NSAppearance(named: appearance)
    stable.check()
    await stable.task?.value
    try capture(stable.window, appearance, "updates-current-\(suffix)")
    try await run(.success(release("v0.0.12")), "available")
    about.setAvailableUpdate(check.availableTag)
    try capture(about.window, appearance, "about-update-\(suffix)")
    check.runButton.performClick(nil)
    await check.prepareTask?.value
    XCTAssertFalse(check.hint.isHidden)
    XCTAssertTrue(check.copyRow.isHidden)
    try capture(check.window, appearance, "updates-prefilled-\(suffix)")
    canPrepare = false
    try await run(.success(release("v0.0.12")), "available")
    check.runButton.performClick(nil)
    await check.prepareTask?.value
    XCTAssertFalse(check.copyRow.isHidden)
    try capture(check.window, appearance, "updates-copy-\(suffix)")
    about.window.close()
    window.close()
    check.window.close()
  }

  private func capture(_ window: NSWindow, _ appearance: NSAppearance.Name, _ name: String) throws {
    window.appearance = NSAppearance(named: appearance)
    let view = try XCTUnwrap(window.contentView?.superview)
    view.layoutSubtreeIfNeeded()
    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
      .write(to: folder.appendingPathComponent(name + ".png"))
  }

  private func save(_ size: NSSize, scale: Int, appearance: NSAppearance.Name = .darkAqua, name: String,
                    draw: (NSRect) -> Void) throws {
    let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
      pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    bitmap.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
      draw(NSRect(origin: .zero, size: size))
    }
    NSGraphicsContext.restoreGraphicsState()
    try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
      .write(to: folder.appendingPathComponent(name + ".png"))
  }
}
