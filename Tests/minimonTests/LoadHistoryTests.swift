import AppKit
import XCTest
@testable import minimon

final class LoadHistoryTests: XCTestCase {
  private func sample(_ level: MemoryPressure?, gpu: Double? = nil) -> Snapshot {
    Snapshot(cpu: 0, gpu: gpu, ram: 0.95, memory: MemorySample(pressure: level))
  }

  func testRAMPeaksUseActualUsageAndPreserveGaps() {
    var history = LoadHistory()
    func record(_ value: Double?, at time: Double) {
      history.record(Snapshot(cpuUsage: nil, gpu: nil, ram: value), at: time)
    }
    XCTAssertTrue(history.columns(minutes: 5).allSatisfy { $0.ram == nil })
    record(0.82, at: 0)
    record(0.42, at: 4.9)
    record(nil, at: 5)
    record(.nan, at: 10)
    record(0, at: 20)
    record(1.1, at: 25)
    XCTAssertEqual(history.columns(minutes: 5).suffix(6).map(\.ram), [0.82, nil, nil, nil, 0, 1])
    record(nil, at: 325)
    XCTAssertTrue(history.columns(minutes: 5).allSatisfy { $0.ram == nil })
  }

  func testTransitionsAndMissingSamples() {
    var history = LoadHistory()
    for (index, state) in [MemoryPressure.normal, .warning, .normal, .critical, nil].enumerated() {
      history.record(sample(state), at: Double(index * 5))
    }
    XCTAssertEqual(history.columns(minutes: 5).suffix(5).map(\.pressure), [.normal, .warning, .normal, .critical, nil])
    XCTAssertNil(MemoryPressure(rawValue: 3))
    XCTAssertNil(history.columns(minutes: 5).first?.pressure)
  }

  func testPressureAmountKeepsPeaksAndGaps() {
    XCTAssertEqual([0, 91, 100, 120].map { MemorySample.amount(availablePercent: $0) }, [1, 0.09, 0, 0])
    var history = LoadHistory()
    func record(_ amount: Double?, at time: Double) {
      let memory = MemorySample(pressure: .normal, pressureAmount: amount)
      history.record(Snapshot(cpu: 0, gpu: 0, ram: 0.5, memory: memory), at: time)
    }
    record(0.6, at: 0)
    record(0.1, at: 4)
    record(nil, at: 5)
    record(0, at: 10)
    XCTAssertEqual(history.columns(minutes: 5).suffix(3).map(\.pressureAmount), [0.6, nil, 0])
  }

  func testPeakWithinSlotAndRealZero() {
    var history = LoadHistory()
    history.record(sample(.warning, gpu: 0.9), at: 0)
    history.record(sample(.normal, gpu: 0.1), at: 0.5)
    XCTAssertEqual(history.columns(minutes: 5).last?.gpu, 0.9)
    XCTAssertEqual(history.columns(minutes: 5).last?.pressure, .warning)
    history.record(sample(nil, gpu: 0), at: 10)
    XCTAssertEqual(history.columns(minutes: 5).suffix(3).map(\.gpu), [0.9, nil, 0])
    XCTAssertNil(sample(nil, gpu: .nan).gpu)
  }

  func testStackedPeakKeepsBothPartsOfTheSameMeasurement() {
    var history = LoadHistory()
    let userHeavy = CPUUsage(total: 0.8, system: 0.1)
    let systemHeavy = CPUUsage(total: 0.7, system: 0.6)
    func record(_ usage: CPUUsage?, at time: Double) {
      history.record(Snapshot(cpuUsage: usage, gpu: nil, ram: 0.4), at: time)
    }
    record(systemHeavy, at: 0)
    record(userHeavy, at: 1)
    record(systemHeavy, at: 2)
    record(nil, at: 4)
    record(systemHeavy, at: 10)
    let expected = [userHeavy, nil, systemHeavy]
    XCTAssertEqual(history.columns(minutes: 5).suffix(3).map(\.cpuUsage), expected)
    let latest = Snapshot(cpuUsage: systemHeavy, gpu: nil, ram: 0.4)
    let dock = DockReading(metric: .cpu, snapshot: latest, slots: history.columns(minutes: 5))
    XCTAssertEqual(Array(dock.history.map { $0.cpuUsage }.suffix(3)), expected)
    XCTAssertEqual(dock.value, "70%")
    XCTAssertEqual(dock.breakdown, "User 10%, System 60%")
  }

  func testCPUPeaksGapsIdleAndExpiry() {
    var history = LoadHistory()
    func record(_ cpu: Double?, at time: Double) {
      history.record(Snapshot(cpu: cpu, gpu: 0.7, ram: 0.9), at: time)
    }
    record(0.8, at: 0)
    record(0.2, at: 4)
    record(nil, at: 4.5)
    record(.nan, at: 5)
    record(0, at: 15)
    XCTAssertEqual(history.columns(minutes: 5).suffix(4).map(\.cpu), [0.8, nil, nil, 0])
    record(nil, at: 299)
    XCTAssertEqual(history.columns(minutes: 5).first?.cpu, 0.8)
    record(nil, at: 300)
    XCTAssertNil(history.columns(minutes: 5).first?.cpu)
    XCTAssertEqual(history.columns(minutes: 5).count, 60)
  }

  func testLongerPeriodsKeepPeaksUntilTheyExpire() {
    for minutes in Preferences.allowedChartMinutes {
      var history = LoadHistory()
      let end = Double(minutes * 60)
      history.record(sample(.critical, gpu: 1), at: 0)
      history.record(sample(.normal, gpu: 0.2), at: end - 1)
      let columns = history.columns(minutes: minutes)
      XCTAssertEqual(columns.count, 60)
      XCTAssertEqual(columns.first?.gpu, 1, "\(minutes) min")
      XCTAssertEqual(columns.first?.pressure, .critical)
      XCTAssertEqual(columns.last?.gpu, 0.2)
      XCTAssertEqual(columns.filter { $0.gpu != nil }.count, 2)
      history.record(sample(nil), at: end)
      XCTAssertNil(history.columns(minutes: minutes).first?.gpu, "\(minutes) min")
    }
  }

  func testColumnsFollowClockTimeAndLongPeriodsShowEarlierSamples() {
    var history = LoadHistory()
    history.record(sample(nil, gpu: 0.9), at: 55)
    history.record(sample(nil, gpu: 0.1), at: 60)
    // One minute per column: the peak at 0:55 stays in its own minute.
    for time in stride(from: 60.0, to: 120, by: 5) {
      history.record(sample(nil, gpu: 0.1), at: time)
      XCTAssertEqual(history.columns(minutes: 60).suffix(2).map(\.gpu), [0.9, 0.1])
    }
    history.record(sample(nil), at: 660)
    XCTAssertTrue(history.columns(minutes: 5).allSatisfy { $0.gpu == nil })
    XCTAssertEqual(history.columns(minutes: 10).compactMap(\.gpu).max(), 0.1)
    XCTAssertEqual(history.columns(minutes: 15).compactMap(\.gpu).max(), 0.9)
  }

  func testExpiredSamplesAreNeverBackfilled() {
    var history = LoadHistory()
    history.record(sample(.critical, gpu: 1), at: 0)
    history.record(sample(nil), at: 300)
    XCTAssertEqual(history.columns(minutes: 5).count, 60)
    XCTAssertTrue(history.columns(minutes: 5).allSatisfy { $0.pressure == nil && $0.gpu == nil })
  }
}

@MainActor
final class HistoryMenuTests: XCTestCase {
  func testHistoryShowsCPUEvenWithRAMInDockAndCPUHiddenInBar() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.showInDock = true
    prefs.dockMetric = .ram
    prefs.setMenuBarMode(.off, for: .cpu)
    var dock: DockReading?
    let controller = StatusBarController(preferences: prefs) { dock = $0.first }
    let cpu = controller.menu.items[4]
    controller.update(with: Snapshot(cpu: nil, gpu: 0.5, ram: 0.9))
    XCTAssertTrue(cpu.accessibilityLabel()?.contains("CPU: Unavailable") == true)
    controller.update(with: Snapshot(cpu: 0.42, gpu: 0.5, ram: 0.9))
    XCTAssertTrue(cpu.accessibilityLabel()?.contains("CPU: 42% (User 42%, System 0%)") == true)
    XCTAssertEqual(controller.statusView.cells.cpu, .off)
    XCTAssertEqual(dock?.metric, .ram)
    XCTAssertEqual(dock?.value, "90%")
  }

  func testUptimeRowUnderSwap() throws {
    let en = Locale(identifier: "en_US"), uk = Locale(identifier: "uk_UA")
    XCTAssertEqual(UptimeReadingView.format(59, locale: en), "0m")
    XCTAssertEqual(UptimeReadingView.format(3_600 * 5 + 60 * 7 + 59, locale: en), "5h 7m")
    XCTAssertEqual(UptimeReadingView.format(86_400 * 2 - 1, locale: en), "1d 23h")
    XCTAssertEqual(UptimeReadingView.format(86_400 * 12 + 3_600 * 4, locale: en), "12d 4h")
    for locale in [en, uk] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let controller = StatusBarController(preferences: Preferences(defaults: defaults), locale: locale) { _ in }
      let menu = controller.menu
      menu.update()
      let item = menu.items[9]
      XCTAssertEqual(item.title, locale == uk ? "Час роботи" : "Uptime")
      XCTAssertFalse(item.isEnabled)
      XCTAssertFalse(controller.uptimeReading.value.isEmpty)
      XCTAssertTrue(item.accessibilityLabel()?.hasSuffix(controller.uptimeReading.value) == true)
      // The longest value must not run into the title.
      let font = [NSAttributedString.Key.font: NSFont.menuFont(ofSize: 0)]
      let long = UptimeReadingView.format(86_400 * 365 + 3_600 * 23, locale: locale)
      let used = (long as NSString).size(withAttributes: [.font: MenuValueColumn.font]).width
      let title = (item.title as NSString).size(withAttributes: font).width
      XCTAssertLessThan(30 + title + used + MenuValueColumn.trailingInset, MenuValueColumn.minimumWidth, long)
      print("UPTIME", long, controller.uptimeReading.value)
    }
  }

  func testCompactSwapDisplayPreservesLocalizedDigits() {
    XCTAssertEqual(SwapReadingView.displayValue("12,24 GB"), "12,24GB")
    XCTAssertEqual(SwapReadingView.displayValue("12.24\u{a0}GB"), "12.24GB")
    XCTAssertEqual(SwapReadingView.displayValue("1\u{202f}000,01\u{202f}ГБ"), "1\u{202f}000,01ГБ")
    XCTAssertEqual(SwapReadingView.displayValue("0 bytes"), "0 bytes")
    XCTAssertEqual(SwapReadingView.displayValue("Недоступно"), "Недоступно")
  }

  func testRenderedReadingEdgesAtBothScales() throws {
    for scale in [1, 2] {
      for value in ["24%", "71%", "78%", "100%", "12,24 GB", "999.99 GB", "999,99 ГБ", "Unavailable", "Недоступно"] {
        let swap = value.contains(" ")
        let value = SwapReadingView.displayValue(value)
        let width = Int(MenuValueColumn.width(for: swap ? ["100%"] : [value]))
        let bounds = NSRect(x: 0, y: 0, width: width, height: 22)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale,
          pixelsHigh: 22 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
          isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = bounds.size
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        MenuValueColumn.draw(value, in: bounds, highlighted: false, spansChart: swap)
        NSGraphicsContext.restoreGraphicsState()
        let ink = (0..<bitmap.pixelsWide).filter { x in
          (0..<bitmap.pixelsHigh).contains { y in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 }
        }
        let first = try XCTUnwrap(ink.first)
        let last = try XCTUnwrap(ink.last)
        let measured = (value as NSString).size(withAttributes: [.font: MenuValueColumn.font]).width
        XCTAssertEqual(CGFloat(last + 1) / CGFloat(scale), bounds.maxX - 26, accuracy: 2, value)
        XCTAssertEqual(CGFloat(last - first + 1) / CGFloat(scale), measured, accuracy: 4, value)
        if value == "100%" {
          let gap = CGFloat(first) / CGFloat(scale) - LoadHistoryView.chartEnd
          XCTAssertEqual(gap, LoadHistoryView.gutter, accuracy: 1, value)
        }
        if !swap {
          XCTAssertGreaterThanOrEqual(CGFloat(first) / CGFloat(scale), MenuValueColumn.start - 1, value)
        }
      }
    }
  }

  func testPaintedChartExtentAndBucketCount() throws {
    var slots = Array(repeating: LoadHistory.Slot(pressure: .critical, pressureAmount: 1,
                                                  cpuUsage: CPUUsage(total: 1, system: 0.2), gpu: 1, ram: 1), count: 60)
    slots[21] = LoadHistory.Slot()
    slots[22] = LoadHistory.Slot(pressure: .critical, pressureAmount: 0, cpuUsage: CPUUsage(total: 0, system: 0), gpu: 0, ram: 0)
    slots[23] = slots[22] // A flat zero run before the slope back to full load.
    for metric in Preferences.Metric.allCases {
      let row = MetricReadingView(metric)
      row.frame = NSRect(x: 0, y: 0, width: 258, height: 22)
      row.update(value: "100%", slots: slots)
      for scale in [1, 2] {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 258 * scale,
          pixelsHigh: 22 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
          isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = row.bounds.size
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        row.draw(row.bounds)
        NSGraphicsContext.restoreGraphicsState()
        var columns = Set<Int>()
        var lines = Set<Int>()
        for x in (70 * scale)..<(198 * scale) {
          for y in 0..<bitmap.pixelsHigh where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
            columns.insert(x)
            lines.insert(y)
          }
        }
        let left = Int((LoadHistoryView.chartStart * CGFloat(scale)).rounded())
        XCTAssertEqual(columns, Set(left..<(left + 120 * scale)))
        XCTAssertEqual(lines, Set(scale..<(21 * scale)))
        func ink(_ x: Int, _ y: Int) -> CGFloat {
          let c = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
          return max(c.redComponent, c.greenComponent, c.blueComponent)
        }
        for index in 0..<60 {
          let x = left + index * 2 * scale
          let bottom = 21 * scale - 1
          if index == 21 {
            for dx in 0..<(2 * scale) {
              XCTAssertTrue(lines.allSatisfy { ink(x + dx, $0) == 0 })
            }
          } else {
            XCTAssertGreaterThan(ink(x, bottom), 0)
            if index == 22 || index == 23 {
              // The last zero shares an antialiased slope with the next full sample.
              if index == 22 { XCTAssertEqual(ink(x, bottom - 1), 0) }
              if index == 23 { XCTAssertEqual(ink(x, scale), 0) }
            } else {
              XCTAssertGreaterThan(ink(x + scale, scale), 0)
              XCTAssertGreaterThan(ink(x + 2 * scale - 1, bottom), 0)
            }
          }
        }
        if metric == .cpu {
          let base = try XCTUnwrap(bitmap.colorAt(x: left, y: 20 * scale)?.usingColorSpace(.sRGB))
          let top = try XCTUnwrap(bitmap.colorAt(x: left, y: 3 * scale)?.usingColorSpace(.sRGB))
          XCTAssertGreaterThan(base.redComponent, base.greenComponent)
          XCTAssertGreaterThan(top.greenComponent, top.redComponent)
        } else if metric == .ram {
          XCTAssertGreaterThan(ink(left, scale), ink(left, 10 * scale))
        }
      }
    }
  }

  func testRAMChartHeightFollowsTheAmountAndColorFollowsTheState() throws {
    // Warning at 60 %, then normal at 10 %. The state alone does not set the height: normal starts at 40 %.
    let slots = (0..<60).map { index in
      LoadHistory.Slot(pressure: index < 30 ? .warning : .normal,
                       pressureAmount: index < 30 ? 0.6 : (index < 40 ? 0.4 : 0.1))
    }
    for scale in [1, 2] {
      let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 120 * scale,
        pixelsHigh: 100 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
      bitmap.size = NSSize(width: 120, height: 100)
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
      HistoryChart.draw(.ram, slots: slots, in: NSRect(x: 0, y: 0, width: 120, height: 100), pixel: 1 / CGFloat(scale))
      NSGraphicsContext.restoreGraphicsState()
      func color(_ x: Int, _ y: Int) throws -> NSColor {
        try XCTUnwrap(bitmap.colorAt(x: x * scale, y: y)?.usingColorSpace(.sRGB))
      }
      for (x, height, isWarning) in [(20, 60.0, true), (70, 40.0, false), (100, 10.0, false)] {
        let top = try XCTUnwrap(try (0..<bitmap.pixelsHigh).first { try color(x, $0).greenComponent > 0.2 })
        XCTAssertEqual(100 - Double(top) / Double(scale), height, accuracy: 1, "\(x) @\(scale)x")
        let fill = try color(x, bitmap.pixelsHigh - 3 * scale)
        XCTAssertEqual(fill.redComponent > fill.greenComponent, isWarning, "\(x) @\(scale)x")
      }
      // No dark seam where the state changes.
      for x in 58...61 { XCTAssertGreaterThan(try color(x, bitmap.pixelsHigh - 3 * scale).greenComponent, 0.35) }
    }
  }

  func testMenuValueColumnFitsLocalizedReadings() throws {
    let bounds = NSRect(x: 0, y: 0, width: 372, height: 22)
    let column = MenuValueColumn.rect(in: bounds)
    XCTAssertEqual(LoadHistoryView.chartStart - LoadHistoryView.titleEnd, LoadHistoryView.gutter)
    XCTAssertEqual(LoadHistoryView.chartEnd - LoadHistoryView.chartStart, 120)
    XCTAssertEqual(column.maxX, bounds.maxX - 26)
    XCTAssertGreaterThan(column.minX, LoadHistoryView.chartEnd)
    XCTAssertTrue(bounds.contains(column))
    for value in ["100%", "12.24 GB", "12,24 GB", "999.99 GB", "999,99 ГБ", "Unavailable", "Недоступно"] {
      let size = (value as NSString).size(withAttributes: [.font: MenuValueColumn.font])
      XCTAssertLessThanOrEqual(ceil(size.width), column.width, value)
      XCTAssertLessThanOrEqual(ceil(size.height), column.height, value)
    }
  }

  func testSwapRowOnlyInformsAndIgnoresTheOldIndicatorSetting() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    // Up to 0.0.9 Swap could be the only menu bar indicator. Fall back to the defaults then.
    for key in ["cpu", "gpu", "ram"] { defaults.set(false, forKey: "minimon.show." + key) }
    defaults.set(true, forKey: "minimon.show.swap")
    let prefs = Preferences(defaults: defaults)
    XCTAssertEqual(prefs.menuBarCells, .defaults)
    prefs.showInDock = true
    prefs.dockMetric = .gpu
    var dock: DockReading?
    let controller = StatusBarController(preferences: prefs, locale: Locale(identifier: "en")) { dock = $0.first }
    let menu = controller.menu
    let item = try XCTUnwrap(menu.item(withTitle: "Swap"))
    XCTAssertEqual(menu.index(of: item), 7)
    menu.update()
    XCTAssertTrue(item.view === controller.swapReading)
    XCTAssertNil(item.action)
    XCTAssertFalse(item.isEnabled)
    XCTAssertNil(controller.swapReading.hitTest(.zero))
    let formatter = ByteCountFormatter()
    formatter.countStyle = .memory
    formatter.allowsNonnumericFormatting = false
    for bytes: UInt64? in [0, 13_142_599_926, 998_234_567_890, nil] {
      controller.update(with: Snapshot(cpu: 0.24, gpu: 0.71, ram: 0.78, memory: MemorySample(swapBytes: bytes)))
      let value = bytes.map { formatter.string(fromByteCount: Int64($0)) } ?? "Unavailable"
      XCTAssertEqual(controller.swapReading.value, value)
      let bounds = NSRect(x: 0, y: 0, width: MenuValueColumn.minimumWidth, height: 22)
      let amount = MenuValueColumn.rect(in: bounds, spansChart: true)
      XCTAssertEqual(amount.maxX, MenuValueColumn.rect(in: bounds).maxX)
      XCTAssertLessThanOrEqual((value as NSString).size(withAttributes: [.font: MenuValueColumn.font]).width, amount.width)
      if bytes == 0 { XCTAssertTrue(value.hasPrefix("0")) }
      XCTAssertTrue(item.accessibilityLabel()?.contains(value) == true)
      XCTAssertEqual(dock?.metric, .gpu)
      XCTAssertEqual(dock?.value, "71%")
    }
  }

  func testAllMenuBarCombinationsKeepHistoryAndDockIndependent() throws {
    for metric in [nil, Preferences.Metric.cpu, .gpu, .ram] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let prefs = Preferences(defaults: defaults)
      prefs.showInDock = metric != nil
      prefs.dockMetric = metric.flatMap { Preferences.DockMetric(rawValue: $0.rawValue) } ?? .cpu
      var dock: DockReading?
      let controller = StatusBarController(preferences: prefs) { dock = $0.first }
      let menu = controller.menu
      let history = try XCTUnwrap(menu.items[8].view as? LoadHistoryView)
      controller.menu.performActionForItem(at: menu.index(of: try XCTUnwrap(menu.item(withTitle: "Settings…"))))
      defer { controller.settingsWindow?.close() }
      let sample = Snapshot(cpu: 0.42, gpu: 0.55, ram: 0.9, memory: MemorySample(pressure: .warning))
      controller.update(with: sample)
      for cells in MenuBarCells.combinations {
        for metric in Preferences.Metric.allCases { controller.choose(cells[metric], for: metric) }
        controller.update(with: sample)
        XCTAssertEqual(prefs.menuBarCells, cells)
        XCTAssertTrue(menu.items[8].view === history)
        XCTAssertFalse(history.isHidden)
        XCTAssertEqual(controller.cpuReading.slots.last?.cpu, 0.42)
        XCTAssertEqual(controller.gpuReading.slots.last?.gpu, 0.55)
        XCTAssertEqual(controller.ramReading.value, "90%")
        XCTAssertEqual(controller.ramReading.slots.last?.ram, 0.9)
        XCTAssertEqual(history.history.columns(minutes: 5).last?.cpu, 0.42)
        XCTAssertEqual(history.history.columns(minutes: 5).last?.gpu, 0.55)
        XCTAssertEqual(history.history.columns(minutes: 5).last?.pressure, .warning)
        XCTAssertEqual(dock?.metric, metric)
        XCTAssertEqual(prefs.showInDock, metric != nil)
      }
    }
  }

  func testMetricRowsOpenModesAndKeepReadingsFresh() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = StatusBarController(preferences: Preferences(defaults: defaults), locale: Locale(identifier: "en")) { _ in }
    let menu = controller.menu
    menu.update()
    let readings = [controller.cpuReading, controller.gpuReading, controller.ramReading]
    for (item, reading) in zip(menu.items[4...6], readings) {
      XCTAssertEqual(menu.items.filter { $0.title == item.title }.count, 1)
      XCTAssertTrue(item.view === reading)
      XCTAssertNotNil(item.submenu)
      XCTAssertTrue(item.isEnabled)
      controller.menu(menu, willHighlight: item)
      XCTAssertEqual(readings.map(\.isHighlighted), readings.map { $0 === reading })
      controller.menuDidClose(menu)
      XCTAssertFalse(reading.isHighlighted)
      XCTAssertEqual(item.state, .off)
      XCTAssertEqual(item.indentationLevel, 0)
      XCTAssertEqual(reading.title, item.title)
      XCTAssertEqual(reading.autoresizingMask, .width)
      XCTAssertTrue(reading.isAccessibilityElement())
      reading.frame = NSRect(x: 0, y: 0, width: 372, height: 22)
      XCTAssertNil(reading.hitTest(NSPoint(x: 130, y: 10)))
      controller.update(with: Snapshot(cpu: 0.3, gpu: 0.3, ram: 0.3))
      XCTAssertEqual(reading.value, "30%")
      controller.update(with: Snapshot(cpu: 0.6, gpu: 0.6, ram: 0.6))
      XCTAssertEqual(reading.value, "60%")
      XCTAssertTrue(item.accessibilityLabel()?.contains("60%") == true)
      XCTAssertEqual(reading.accessibilityLabel(), item.accessibilityLabel())
    }
  }

  func testValuesEndAtTheRightInsetOfAWiderMenu() throws {
    for width in [258, 272, 320] {
      for scale in [1, 2] {
        let cpu = MetricReadingView(.cpu), swap = SwapReadingView(), uptime = UptimeReadingView()
        cpu.update(value: "27%", slots: [])
        swap.update(bytes: 0, unavailable: "Unavailable")
        uptime.update("17 год 36 хв")
        for row in [cpu, swap, uptime] as [MenuReadingView] {
          row.setFrameSize(NSSize(width: width, height: 22))
          let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale,
            pixelsHigh: 22 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
          bitmap.size = row.bounds.size
          NSGraphicsContext.saveGraphicsState()
          NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
          row.draw(row.bounds)
          NSGraphicsContext.restoreGraphicsState()
          func lastInk(before end: Int) throws -> CGFloat {
            let last = try XCTUnwrap((0..<end * scale).last { x in
              (0..<bitmap.pixelsHigh).contains { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.1 }
            })
            return CGFloat(last + 1) / CGFloat(scale)
          }
          XCTAssertEqual(try lastInk(before: width - 22), CGFloat(width) - 26, accuracy: 2, "\(width) @\(scale)x")
          // Only a metric has the submenu arrow, under the version and the shortcuts.
          XCTAssertEqual(try lastInk(before: width), CGFloat(width) - (row === cpu ? 13 : 26), accuracy: 2, "\(width) @\(scale)x")
        }
      }
    }
  }

  func testRowsFillTheMenuAndTheLongestVersionFits() throws {
    for language in ["en_US", "uk_UA"] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let controller = StatusBarController(preferences: Preferences(defaults: defaults),
        locale: Locale(identifier: language),
        info: ["CFBundleShortVersionString": "0.0.11", AboutInfo.prereleaseKey: "rc10"]) { _ in }
      let menu = controller.menu
      controller.update(with: Snapshot(cpu: 1, gpu: 1, ram: 1, memory: MemorySample(swapBytes: 13_142_599_926)))
      controller.menuWillOpen(menu)
      let width = menu.size.width
      let rows = menu.items.compactMap { $0.view as? MenuReadingView }
      XCTAssertEqual(rows.count, 5)
      for row in rows { XCTAssertEqual(row.frame.width + MenuValueColumn.checkmarkColumn, width, row.title) }
      // The open menu stretches its rows; the next one is no wider.
      for row in rows { row.setFrameSize(NSSize(width: width, height: 22)) }
      controller.menuNeedsUpdate(menu)
      controller.menuWillOpen(menu)
      XCTAssertEqual(menu.size.width, width)
      // The overlaid version has room beside the About title.
      let title = (menu.items[0].title as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width
      XCTAssertEqual(controller.versionLabel.stringValue, "v0.0.11-rc10")
      XCTAssertLessThan(MenuReadingView.titleInset + title + 16 + controller.versionLabel.frame.width + 11, width)
    }
  }

  /// Metrics read as normal text, Swap and Uptime as gray, at the inset of the native rows.
  func testRowNamesUseTheirColorAtTheNativeInset() throws {
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      for scale in [1, 2] {
        let rows: [MenuReadingView] = [MetricReadingView(.cpu), MetricReadingView(.gpu), MetricReadingView(.ram),
                                       SwapReadingView(), UptimeReadingView()]
        for (row, title) in zip(rows, ["CPU", "GPU", "RAM", "Swap", "Uptime"]) {
          row.title = title
          row.appearance = NSAppearance(named: appearance)
          let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 248 * scale,
            pixelsHigh: 22 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
          bitmap.size = row.bounds.size
          NSGraphicsContext.saveGraphicsState()
          NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
          NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance { row.draw(row.bounds) }
          NSGraphicsContext.restoreGraphicsState()
          var first: Int?
          var strongest: NSColor?
          // Only the name column, left of the chart and the value.
          for x in 0..<(60 * scale) {
            for y in 0..<bitmap.pixelsHigh {
              guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.1 else { continue }
              if first == nil { first = x }
              if color.alphaComponent > (strongest?.alphaComponent ?? 0) { strongest = color }
            }
          }
          XCTAssertEqual(CGFloat(try XCTUnwrap(first, title)) / CGFloat(scale), MenuReadingView.titleInset,
                         accuracy: 1.5, title)
          // labelColor is about 85% opaque, secondaryLabelColor 50% to 55%.
          let ink = try XCTUnwrap(strongest?.usingColorSpace(.sRGB))
          let opacity: ClosedRange<CGFloat> = row is MetricReadingView ? 0.7...1 : 0.4...0.65
          XCTAssertTrue(opacity.contains(ink.alphaComponent), "\(title) \(ink.alphaComponent) \(appearance.rawValue) @\(scale)x")
          if appearance == .darkAqua { XCTAssertGreaterThan(ink.redComponent, 0.8, title) }
          else { XCTAssertLessThan(ink.redComponent, 0.2, title) }
        }
      }
    }
  }

  func testMissingRAMLeavesNoStartupSamplesOrFalseZeros() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.showInDock = true
    prefs.dockMetric = .ram
    var dock: DockReading?
    let controller = StatusBarController(preferences: prefs) { dock = $0.first }
    XCTAssertEqual(controller.ramReading.value, "Unavailable")
    controller.update(with: Snapshot(cpuUsage: nil, gpu: nil, ram: nil))
    XCTAssertTrue(controller.ramReading.slots.allSatisfy { $0.ram == nil })
    XCTAssertEqual(controller.ramReading.value, "Unavailable")
    XCTAssertEqual(dock?.value, "N/A")
  }

  func testPressureHistoryUsesEachBucketAtConstantRAMUsage() throws {
    let levels: [MemoryPressure?] = [.warning, .normal, .warning, .normal, nil, .critical, nil]
    var history = LoadHistory()
    for (index, level) in levels.enumerated() {
      let memory = MemorySample(pressure: level, pressureAmount: level == nil ? nil : 0.5)
      let sample = Snapshot(cpu: 0, gpu: nil, ram: 0.78, memory: memory)
      history.record(sample, at: Double(index * 5))
    }
    let row = MetricReadingView(.ram)
    row.frame = NSRect(x: 0, y: 0, width: 248, height: 22)
    for scale in [1, 2] {
      for current in [MemoryPressure.normal, .warning, .critical] {
        row.update(value: "78%", slots: history.columns(minutes: 5), pressure: current)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 248 * scale,
          pixelsHigh: 22 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
          isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = row.bounds.size
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        row.draw(row.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let left = Int((LoadHistoryView.chartStart * CGFloat(scale)).rounded())
        for (index, level) in levels.enumerated() {
          let x = left + (60 - levels.count + index) * 2 * scale + scale
          let rgb = try XCTUnwrap(bitmap.colorAt(x: x, y: 20 * scale)?.usingColorSpace(.sRGB))
          switch level {
          case .normal:
            XCTAssertGreaterThan(rgb.greenComponent, rgb.redComponent)
          case .warning:
            XCTAssertGreaterThan(rgb.redComponent, rgb.greenComponent)
            XCTAssertGreaterThan(rgb.greenComponent, rgb.blueComponent * 2)
          case .critical:
            XCTAssertGreaterThan(rgb.redComponent, rgb.greenComponent * 3)
          case nil: break
          }
          let painted = (scale..<(21 * scale)).filter {
            bitmap.colorAt(x: x, y: $0)!.usingColorSpace(.sRGB)!.redComponent > 0
          }
          // The state sets only the color.
          XCTAssertEqual(painted.count, level == nil ? 0 : 10 * scale)
        }
      }
    }
  }

  func testRAMTintFollowsCurrentPressureOnly() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.showInDock = true
    prefs.dockMetric = .ram
    var dock: DockReading?
    let controller = StatusBarController(preferences: prefs, locale: Locale(identifier: "en")) { dock = $0.first }
    let ram = try XCTUnwrap(controller.menu.item(withTitle: "RAM"))
    let cases: [(Double, MemoryPressure?, String)] = [
      (0.8, .normal, "80%"), (0.42, .warning, "42%"), (0.3, .critical, "30%"),
      (0.99, nil, "99%"), (0.8, .normal, "80%"),
    ]
    for (usage, level, value) in cases {
      controller.update(with: Snapshot(cpu: 0.5, gpu: 0.75, ram: usage, memory: MemorySample(pressure: level)))
      XCTAssertEqual(controller.ramReading.value, value)
      XCTAssertEqual(controller.ramReading.slots.count, 60)
      XCTAssertEqual(controller.cpuReading.valueColor, .labelColor)
      XCTAssertEqual(controller.gpuReading.valueColor, .labelColor)
      let color = controller.ramReading.valueColor
      switch level {
      case .normal, nil: XCTAssertEqual(color, .labelColor)
      case .warning, .critical:
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
          let rgb = color.usingColorSpace(.sRGB)!
          XCTAssertGreaterThan(rgb.redComponent, 0.9)
          if level == .warning { XCTAssertGreaterThan(rgb.greenComponent, 0.7) }
          else { XCTAssertLessThan(rgb.greenComponent, 0.6) }
        }
      }
      XCTAssertEqual(ram.accessibilityLabel(), "RAM: \(value) used. Memory pressure: \(level?.label ?? "Unavailable"). Chart: highest pressure every 5 seconds over 5 minutes.")
      XCTAssertEqual(dock?.pressure, level)
      XCTAssertEqual(dock?.value, value)
    }
  }

  func testNativeCommandColumnsAndKeyboardDispatch() throws {
    for uk in [false, true] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let controller = StatusBarController(preferences: Preferences(defaults: defaults),
        locale: Locale(identifier: uk ? "uk_UA" : "en_US")) { _ in }
      let menu = controller.menu
      let anchor = try XCTUnwrap(menu.items[8].view)
      controller.update(with: Snapshot(cpu: 1, gpu: 1, ram: 1, memory: MemorySample(swapBytes: 13_142_599_926)))
      menu.update()
      let label = try XCTUnwrap(menu.items[6].accessibilityLabel())
      XCTAssertTrue(label.contains(uk ? "зайнято 100%" : "100% used"))
      XCTAssertTrue(label.contains(uk ? "Тиск на пам’ять: недоступно" : "Memory pressure: Unavailable"))
      XCTAssertTrue(label.contains(uk ? "5 хвилин" : "5 minutes"))
      for item in menu.items[4...5] {
        XCTAssertTrue(item.accessibilityLabel()?.contains(uk ? "5 хвилин" : "5 minutes") == true)
      }
      let swapAX = try XCTUnwrap(menu.items[7].accessibilityLabel())
      XCTAssertTrue(swapAX.hasPrefix(uk ? "Використано Swap" : "Swap used"))
      XCTAssertFalse(swapAX.contains("CPU"))
      XCTAssertEqual(anchor.frame.width, 258 - MenuValueColumn.checkmarkColumn)
      for item in menu.items[4...7] {
        XCTAssertEqual(item.indentationLevel, 0)
        XCTAssertTrue(item.isAccessibilityElement())
      }
      for item in menu.items.dropFirst(11) where !item.isSeparatorItem {
        XCTAssertNil(item.view)
        XCTAssertEqual(item.indentationLevel, 0)
        XCTAssertEqual(item.accessibilityRole(), .menuItem)
        XCTAssertTrue(item.isEnabled)
      }
      XCTAssertFalse(menu.items[7].isEnabled)
      controller.update(with: Snapshot(cpuUsage: nil, gpu: nil, ram: nil))
      menu.update()
      let column = MenuValueColumn.rect(in: NSRect(x: 0, y: 0, width: anchor.frame.width + MenuValueColumn.checkmarkColumn, height: 22))
      for text in [controller.cpuReading.value, controller.gpuReading.value, controller.ramReading.value] {
        XCTAssertLessThanOrEqual((text as NSString).size(withAttributes: [.font: MenuValueColumn.font]).width, column.width)
      }
      let settings = menu.items[11]
      let quit = try XCTUnwrap(menu.items.last)
      XCTAssertEqual(settings.keyEquivalent, ",")
      XCTAssertEqual(quit.keyEquivalent, "q")
      XCTAssertTrue(quit.target === controller)
      XCTAssertEqual(quit.action, NSSelectorFromString("quitApp"))
      for command in [settings, quit] {
        XCTAssertEqual(command.keyEquivalentModifierMask, .command)
      }
      func key(_ character: String, code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
          timestamp: 0, windowNumber: 0, context: nil, characters: character,
          charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
      }
      XCTAssertTrue(menu.performKeyEquivalent(with: try key(",", code: 43)))
      let window = try XCTUnwrap(controller.settingsWindow)
      defer { window.close() }
      XCTAssertTrue(window.isVisible)
      // Intercept only the quit action so the test host stays alive.
      let probe = QuitProbe()
      quit.target = probe
      XCTAssertTrue(menu.performKeyEquivalent(with: try key("q", code: 12)))
      XCTAssertTrue(probe.called)
    }
  }

  func testNativeSettingsMenuAndIntervalActions() throws {
    for uk in [false, true] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let prefs = Preferences(defaults: defaults)
      let locale = Locale(identifier: uk ? "uk_UA" : "en_US")
      let controller = StatusBarController(preferences: prefs, locale: locale) { _ in }
      let root = controller.menu
      let title = uk ? "Налаштування…" : "Settings…"
      let parent = try XCTUnwrap(root.item(withTitle: title))
      XCTAssertNil(parent.view)
      XCTAssertNil(parent.submenu)
      let index = root.index(of: parent)
      root.performActionForItem(at: index)
      let window = try XCTUnwrap(controller.settingsWindow)
      defer { window.close() }
      XCTAssertTrue(window.isVisible)
      XCTAssertTrue(window.canBecomeKey)
      let content = try XCTUnwrap(window.contentView)
      content.layoutSubtreeIfNeeded()
      for control: NSControl in [controller.intervalPicker, controller.periodPicker, controller.dockPicker,
                                controller.showInDock, controller.enabledButton, controller.loginButton] {
        XCTAssertTrue(control.window === window)
        XCTAssertTrue(content.bounds.contains(control.convert(control.bounds, to: content)))
        XCTAssertGreaterThan(control.frame.height, 10)
      }
      XCTAssertGreaterThan(window.frame.height, 140)
      root.performActionForItem(at: index)
      XCTAssertTrue(controller.settingsWindow === window)
      window.performClose(nil)
      XCTAssertFalse(window.isVisible)
      root.performActionForItem(at: index)
      XCTAssertTrue(controller.settingsWindow === window)
      XCTAssertTrue(window.isVisible)
      let commands = root.items.dropFirst(10).map { $0.isSeparatorItem ? "|" : $0.title }
      XCTAssertEqual(root.items.first?.title, AboutInfo.title(locale: locale))
      XCTAssertEqual(commands, ["|", title,
                                uk ? "Перевірити наявність оновлень…" : "Check for Updates…",
                                "|", "Quit MiniMon"])
      let interval = controller.intervalPicker
      XCTAssertEqual(interval.accessibilityLabel(), uk ? "Інтервал" : "Interval")
      XCTAssertEqual(controller.dockPicker.accessibilityLabel(), uk ? "Іконка Dock" : "Dock Icon")
      XCTAssertEqual(controller.showInDock.accessibilityLabel(), uk ? "Показувати в Dock" : "Show in Dock")
      let login = controller.loginButton
      XCTAssertTrue(controller.loginLabel.stringValue.hasPrefix(uk ? "Запускати при вході" : "Launch at Login"))
      XCTAssertTrue(login.target === controller)
      XCTAssertEqual(login.action, NSSelectorFromString("toggleLaunchAtLogin"))
      XCTAssertEqual(interval.numberOfItems, 4)
      for (index, seconds) in [0.5, 1, 2, 5].enumerated() {
        interval.selectItem(at: index)
        XCTAssertTrue(interval.sendAction(interval.action, to: interval.target))
        XCTAssertEqual(Preferences(defaults: defaults).refreshIntervalSeconds, seconds)
        XCTAssertEqual(interval.indexOfSelectedItem, index)
      }
      let period = controller.periodPicker
      XCTAssertEqual(period.accessibilityLabel(), uk ? "Період графіків" : "Chart Period")
      XCTAssertEqual(period.indexOfSelectedItem, 0)
      XCTAssertEqual(period.itemTitles.last, uk ? "1 год" : "1 hour")
      controller.update(with: Snapshot(cpu: 0.5, gpu: 0.5, ram: 0.5))
      for (index, minutes) in [5, 10, 15, 20, 30, 60].enumerated() {
        period.selectItem(at: index)
        XCTAssertTrue(period.sendAction(period.action, to: period.target))
        XCTAssertEqual(Preferences(defaults: defaults).chartMinutes, minutes)
        for item in root.items[4...6] {
          XCTAssertTrue(item.accessibilityLabel()?.contains(uk ? "протягом \(minutes) хвилин" : "over \(minutes) minutes") == true)
        }
        XCTAssertEqual(controller.cpuReading.slots.count, 60)
      }
    }
  }

  func testSwitchedOffAppStopsAndShowsAGrayChip() throws {
    for uk in [false, true] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let prefs = Preferences(defaults: defaults)
      prefs.showInDock = true
      var dock: [DockReading] = []
      let controller = StatusBarController(preferences: prefs, locale: Locale(identifier: uk ? "uk" : "en"),
                                           present: { _ in }) { dock = $0 }
      let menu = controller.menu
      var changes: [Bool] = []
      controller.onEnabledChange = { changes.append(prefs.isEnabled) }
      func rows() -> [String] {
        menu.items.filter { !$0.isHidden && !($0.view is LoadHistoryView) }.map { $0.isSeparatorItem ? "|" : $0.title }
      }
      let service = uk ? ["|", "Налаштування…", "Перевірити наявність оновлень…", "|", "Quit MiniMon"]
                       : ["|", "Settings…", "Check for Updates…", "|", "Quit MiniMon"]
      let head = [menu.items[0].title, "|", uk ? "Увімкнено" : "Enabled"]
      let all = rows()
      XCTAssertEqual(Array(all.prefix(5)), head + ["|", "CPU"])
      XCTAssertEqual(controller.enabledItem.state, .on)
      controller.update(with: Snapshot(cpu: 0.4, gpu: 0.5, ram: 0.6))

      menu.performActionForItem(at: 2)
      XCTAssertEqual(rows(), head + service)
      XCTAssertEqual(controller.enabledItem.state, .off)
      XCTAssertFalse(Preferences(defaults: defaults).isEnabled)
      XCTAssertEqual(controller.statusView.cells, .hidden)
      XCTAssertEqual(controller.statusWidth, StatusBarView.length(for: .hidden))
      XCTAssertEqual(dock.map(\.hasData), [false])
      // A late sample changes nothing.
      controller.update(with: Snapshot(cpu: 0.7, gpu: 0.7, ram: 0.7))
      XCTAssertEqual(dock.map(\.value), ["N/A"])
      XCTAssertEqual(controller.cpuReading.value, "Unavailable")
      XCTAssertEqual(prefs.menuBarCells, .defaults)

      menu.performActionForItem(at: menu.items.firstIndex { $0.keyEquivalent == "," }!)
      XCTAssertEqual(controller.enabledButton.state, .off)
      controller.enabledButton.performClick(nil)
      XCTAssertEqual(controller.enabledItem.state, .on)
      XCTAssertEqual(rows(), all)
      XCTAssertEqual(controller.statusView.cells, .defaults)
      controller.update(with: Snapshot(cpu: 0.2, gpu: 0.5, ram: 0.6))
      XCTAssertEqual(controller.cpuReading.value, "20%")
      XCTAssertEqual(dock.map(\.value), ["20%"])
      XCTAssertEqual(changes, [false, true])
      controller.settingsWindow?.close()
    }
  }

  func testMenuBarIconFollowsEnabledAndTheChosenMetrics() throws {
    for cells in [MenuBarCells.allCharts, MenuBarCells(cpu: .off, gpu: .value, ram: .off), .allOff] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let prefs = Preferences(defaults: defaults)
      for metric in Preferences.Metric.allCases { prefs.setMenuBarMode(cells[metric], for: metric) }
      let english = Locale(identifier: "en")
      let controller = StatusBarController(preferences: prefs, locale: english, present: { _ in }) { _ in }
      func assertShown(_ controller: StatusBarController, _ enabled: Bool) {
        XCTAssertIdentical(controller.statusImage,
                           !enabled ? StatusBarView.disabledIcon : cells == .allOff ? StatusBarView.offIcon : nil)
        XCTAssertEqual(controller.statusView.cells, enabled ? cells : .hidden)
        XCTAssertEqual(controller.statusWidth, StatusBarView.length(for: enabled ? cells : .hidden))
        XCTAssertEqual(controller.enabledItem.state, enabled ? .on : .off)
        XCTAssertEqual(controller.statusLabel, enabled ? "MiniMon" : "MiniMon, off")
        XCTAssertEqual(prefs.menuBarCells, cells)
      }
      assertShown(controller, true)
      for enabled in [false, true, false] {
        controller.menu.performActionForItem(at: 2)
        assertShown(controller, enabled)
      }
      // The next launch reads the same state.
      assertShown(StatusBarController(preferences: Preferences(defaults: defaults), locale: english,
                                      present: { _ in }) { _ in }, false)
    }
  }

  func testMenuPreservesActionsAndSeparatesPressureFromRAM() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = StatusBarController(preferences: Preferences(defaults: defaults), locale: Locale(identifier: "en"))
    let menu = controller.menu
    let view = try XCTUnwrap(menu.items[8].view as? LoadHistoryView)
    controller.update(with: Snapshot(cpu: 0.1, gpu: nil, ram: 0.95, memory: MemorySample(pressure: .normal)))
    XCTAssertFalse(view.isAccessibilityElement())
    XCTAssertEqual(menu.items[7].accessibilityLabel(), "Swap used: Unavailable")
    XCTAssertEqual(menu.items[4...6].map(\.title), ["CPU", "GPU", "RAM"])
    XCTAssertEqual(controller.cpuReading.value, "10%")
    XCTAssertEqual(controller.gpuReading.value, "Unavailable")
    XCTAssertEqual(controller.ramReading.value, "95%")
    XCTAssertTrue(menu.items[10].isSeparatorItem)
    XCTAssertNotNil(menu.item(withTitle: "Quit MiniMon")?.action)
    XCTAssertNotNil(menu.item(withTitle: "Settings…")?.action)
    controller.update(with: Snapshot(cpu: 0, gpu: 0, ram: 0.2, memory: MemorySample(pressure: .critical)))
    XCTAssertTrue(menu.items[6].accessibilityLabel()?.contains("Critical") == true)
    XCTAssertEqual(controller.gpuReading.value, "0%")
    XCTAssertEqual(controller.ramReading.value, "20%")
  }
}

private final class QuitProbe: NSObject {
  private(set) var called = false
  @objc func quitApp() { called = true }
}
