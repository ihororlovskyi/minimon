import AppKit
import XCTest
@testable import minimon

@MainActor
final class DockTests: XCTestCase {
  func testDefaultsPersistenceAndMenuActions() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    XCTAssertFalse(prefs.showInDock)
    XCTAssertEqual(prefs.dockMetric, .cpu)
    var output: [DockReading?] = []
    let controller = StatusBarController(preferences: prefs, locale: Locale(identifier: "en")) { output.append($0.first) }
    let settings = try XCTUnwrap(controller.menu.item(withTitle: "Settings…"))
    controller.menu.performActionForItem(at: controller.menu.index(of: settings))
    defer { controller.settingsWindow?.close() }
    func choose(_ title: String) throws {
      if title == "Show in Dock" {
        controller.showInDock.performClick(nil)
      } else {
        let picker = controller.dockPicker
        picker.select(try XCTUnwrap(picker.item(withTitle: title)))
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
      }
    }

    controller.update(with: Snapshot(cpu: 0.25, gpu: nil, ram: 0.95, memory: MemorySample(pressure: .normal)))
    XCTAssertEqual(output, [nil])
    try choose("Show in Dock")
    XCTAssertEqual(output.last??.value, "25%")
    try choose("GPU")
    XCTAssertEqual(output.last??.value, "N/A")
    controller.update(with: Snapshot(cpu: 0.5, gpu: 0, ram: 0.95, memory: MemorySample(pressure: .normal)))
    XCTAssertEqual(output.last??.value, "0%")
    try choose("RAM")
    XCTAssertEqual(output.last??.value, "95%")
    XCTAssertEqual(controller.showInDock.state, .on)
    XCTAssertEqual(controller.dockPicker.titleOfSelectedItem, "RAM")
    XCTAssertEqual(prefs.menuBarCells, .defaults)
    let restored = Preferences(defaults: defaults)
    XCTAssertTrue(restored.showInDock)
    XCTAssertEqual(restored.dockMetric, .ram)
    try choose("Show in Dock")
    XCTAssertNil(output.last ?? nil)
    XCTAssertFalse(Preferences(defaults: defaults).showInDock)
    XCTAssertEqual(Preferences(defaults: defaults).dockMetric, .ram)
    try choose("CPU")
    XCTAssertNil(output.last ?? nil)
    try choose("Show in Dock")
    XCTAssertEqual(output.last??.value, "50%")
  }

  func testRenderedTileDistinguishesUnavailableFromIdle() throws {
    @MainActor func render(_ gpu: Double?) throws -> Data {
      let sample = Snapshot(cpu: 0, gpu: gpu, ram: 0)
      let view = DockMetricView(readings: [DockReading(metric: .gpu, snapshot: sample)])
      let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
      view.cacheDisplay(in: view.bounds, to: bitmap)
      return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
    XCTAssertNotEqual(try render(nil), try render(0))
    XCTAssertNotEqual(try render(0), try render(1))
  }

  func testGraphicsOnlyDockAtSmallSizes() throws {
    for size in [16, 24, 32, 48, 64, 128] {
      var placeholder: Data?
      for metric in Preferences.Metric.allCases {
        let missing = DockMetricView(readings: [DockReading(metric: metric, snapshot: nil)])
        missing.setFrameSize(NSSize(width: size, height: size))
        let rep = try XCTUnwrap(missing.bitmapImageRepForCachingDisplay(in: missing.bounds))
        missing.cacheDisplay(in: missing.bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        if metric == .gpu {
          let center = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
          XCTAssertGreaterThan(center.greenComponent, 0.1)
          XCTAssertEqual(center.redComponent, center.blueComponent, accuracy: 0.05)
        }
        if let placeholder { XCTAssertEqual(data, placeholder) }
        placeholder = data
        XCTAssertTrue(missing.accessibilityLabel()?.contains(metric.rawValue.uppercased() + " N/A") == true)
      }
    }
  }

  func testGPUAreaReachesEveryEdgeAndPreservesTimeRange() throws {
    for size in [16, 24, 32, 48, 64, 128] {
      for scale in [1, 2] {
        let pixels = size * scale
        let full = try gpuBitmap(Array(repeating: 1, count: 16), size: size, scale: scale)
        let last = pixels - 1
        for edge in [0, last] {
          XCTAssertTrue(isBlue(full, edge, 0))
          XCTAssertTrue(isBlue(full, edge, last))
          XCTAssertTrue(isBlue(full, edge, pixels / 2))
          XCTAssertTrue(isBlue(full, pixels / 2 - 1, edge))
        }
        let widths = (0..<pixels).map { isBlue(full, $0, 0) }.split(separator: false).map(\.count)
        XCTAssertEqual(widths, [pixels])
        XCTAssertEqual(Set(widths).count, 1)
        var peaks = [Double?](repeating: nil, count: 16)
        peaks[0] = 1
        peaks[1] = 0
        peaks[15] = 0
        let sparse = try gpuBitmap(peaks, size: size, scale: scale)
        XCTAssertTrue(isBlue(sparse, 0, 0))
        XCTAssertFalse(isBlue(sparse, last, 0))
        XCTAssertTrue(isBlue(sparse, last, last))
        XCTAssertFalse(isBlue(sparse, pixels / 4, last))
        peaks[15] = nil
        let missing = try gpuBitmap(peaks, size: size, scale: scale)
        XCTAssertTrue(isBlue(missing, 0, 0))
        XCTAssertFalse(isBlue(missing, last, last))
      }
    }
  }

  func testCPUAndRAMReachEveryEdgeAtDockSizes() throws {
    let sample = Snapshot(cpuUsage: CPUUsage(total: 1, system: 0.5), gpu: nil, ram: 0.5)
    let slots = Array(repeating: LoadHistory.Slot(pressure: .critical, pressureAmount: 1, cpuUsage: sample.cpuUsage), count: 60)
    for size in [16, 24, 32, 48, 64, 128] {
      for scale in [1, 2] {
        let pixels = size * scale
        for metric in [Preferences.Metric.cpu, .ram] {
          let view = DockMetricView(readings: [DockReading(metric: metric, snapshot: sample, slots: slots)])
          let tile = try renderTile(view, size: size, scale: scale)
          let missing = DockMetricView(readings: [DockReading(metric: metric, snapshot: nil)])
          let blank = try renderTile(missing, size: size, scale: scale)
          let last = pixels - 1
          for index in 0..<pixels {
            for (x, y) in [(0, index), (last, index), (index, 0), (index, last)] {
              let color = try XCTUnwrap(tile.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
              let background = try XCTUnwrap(blank.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
              let expected: Bool
              if metric == .cpu {
                // Bitmap rows start at the top. User sits above System.
                expected = y < pixels / 2
                  ? color.greenComponent > color.redComponent
                  : color.redComponent > color.greenComponent
              } else {
                expected = color.redComponent > color.greenComponent && color.redComponent > color.blueComponent
              }
              guard expected, color.alphaComponent == 1, background.alphaComponent == 1,
                    background.redComponent == 0, background.greenComponent == 0,
                    background.blueComponent == 0 else {
                return XCTFail("\(metric) at \(size) pt @\(scale)x, pixel (\(x), \(y)): \(color), missing: \(background)")
              }
            }
          }
        }
      }
    }
  }

  func testAllStacksThreeChartsWithoutSeams() throws {
    let sample = Snapshot(cpuUsage: CPUUsage(total: 1, system: 0), gpu: 1, ram: 0.5,
                          memory: MemorySample(pressure: .critical, pressureAmount: 1))
    var history = LoadHistory()
    for i in 0..<60 { history.record(sample, at: Double(i * 5)) }
    let slots = history.columns(minutes: 5)
    let view = DockMetricView(readings: Preferences.DockMetric.all.metrics.map {
      DockReading(metric: $0, snapshot: sample, slots: slots)
    })
    XCTAssertEqual(view.accessibilityLabel(),
                   "CPU 100%, User 100%, System 0%; GPU 100%; RAM 50%, pressure Critical, 5-minute pressure history")
    for size in [16, 24, 32, 48, 64, 128] {
      for scale in [1, 2] {
        let pixels = size * scale
        let tile = try renderTile(view, size: size, scale: scale)
        for x in [0, pixels / 2, pixels - 1] {
          // Every row belongs to one chart, in order, with no black or blended row between them.
          var order: [String] = []
          var dividers = 0
          for y in 0..<pixels {
            let c = try XCTUnwrap(tile.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            let (r, g, b) = (c.redComponent, c.greenComponent, c.blueComponent)
            XCTAssertGreaterThan(max(r, g, b), 0.3, "\(size) pt @\(scale)x, row \(y)")
            // One neutral pixel row divides neighbouring charts.
            if abs(r - g) < 0.02 && abs(g - b) < 0.02 { dividers += 1; continue }
            let name = g > r && g > b ? "cpu" : (b > g && g > r ? "gpu" : "ram")
            if order.last != name { order.append(name) }
          }
          // System at zero may leave its line on the last CPU row.
          XCTAssertEqual(order, ["cpu", "gpu", "ram"], "\(size) pt @\(scale)x, column \(x)")
          XCTAssertEqual(dividers, 2, "\(size) pt @\(scale)x, column \(x)")
        }
      }
    }
  }

  func testAllIsSelectableAndPersists() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.showInDock = true
    var dock: [DockReading] = []
    let controller = StatusBarController(preferences: prefs, locale: Locale(identifier: "en")) { dock = $0 }
    let settings = try XCTUnwrap(controller.menu.item(withTitle: "Settings…"))
    controller.menu.performActionForItem(at: controller.menu.index(of: settings))
    defer { controller.settingsWindow?.close() }
    let picker = controller.dockPicker
    XCTAssertEqual(picker.itemTitles, ["CPU", "GPU", "RAM", "All"])
    picker.selectItem(at: 3)
    XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
    controller.update(with: Snapshot(cpu: 0.25, gpu: nil, ram: 0.95))
    XCTAssertEqual(dock.map(\.metric), [.cpu, .gpu, .ram])
    XCTAssertEqual(dock.map(\.value), ["25%", "N/A", "95%"])
    XCTAssertEqual(picker.titleOfSelectedItem, "All")
    XCTAssertEqual(Preferences(defaults: defaults).dockMetric, .all)
    controller.showInDock.performClick(nil)
    XCTAssertTrue(dock.isEmpty)
  }

  private func gpuBitmap(_ peaks: [Double?], size: Int, scale: Int) throws -> NSBitmapImageRep {
    let sample = Snapshot(cpu: 0, gpu: peaks.last ?? nil, ram: 0)
    let slots = peaks.map { LoadHistory.Slot(gpu: $0) }
    let view = DockMetricView(readings: [DockReading(metric: .gpu, snapshot: sample, slots: slots)])
    let bitmap = try renderTile(view, size: size, scale: scale)
    XCTAssertEqual(view.accessibilityLabel(), "GPU " + view.readings[0].value)
    return bitmap
  }

  private func renderTile(_ view: DockMetricView, size: Int, scale: Int) throws -> NSBitmapImageRep {
    view.setFrameSize(NSSize(width: size, height: size))
    let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size * scale,
      pixelsHigh: size * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    view.draw(view.bounds)
    return bitmap
  }

  private func isBlue(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> Bool {
    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
    return color.blueComponent > color.greenComponent && color.greenComponent > color.redComponent
  }

  func testDockHistoryRetainsPeaksAndGapsWhenSwitching() {
    var history = LoadHistory()
    let first = Snapshot(cpu: 0.2, gpu: 0.8, ram: 0.9)
    let last = Snapshot(cpu: 0.5, gpu: 0.3, ram: 0.9)
    history.record(first, at: 0)
    history.record(last, at: 10)
    let cpu = DockReading(metric: .cpu, snapshot: last, slots: history.columns(minutes: 5))
    let gpu = DockReading(metric: .gpu, snapshot: last, slots: history.columns(minutes: 5))
    XCTAssertEqual(cpu.history.map { $0.cpuUsage }.count, 60)
    XCTAssertEqual(cpu.history.map { $0.cpuUsage }.suffix(3).map { $0?.total }, [0.2, nil, 0.5])
    XCTAssertEqual(Array(gpu.history.map { $0.gpu }.suffix(3)), [0.8, nil, 0.3])
    XCTAssertEqual(cpu.value, "50%")
  }

  func testDockPressureKeepsFiveMinutesAndCurrentState() throws {
    var history = LoadHistory()
    let now = Snapshot(cpu: 0, gpu: 0, ram: 0.78, memory: MemorySample(pressure: .normal))
    for i in 0..<60 where i != 30 {
      let level: MemoryPressure = i == 0 ? .critical : (i == 20 ? .warning : .normal)
      let memory = MemorySample(pressure: level, pressureAmount: level == .normal ? 0.1 : 1)
      history.record(Snapshot(cpu: 0, gpu: 0, ram: 0.78, memory: memory), at: Double(i * 5))
    }
    let reading = DockReading(metric: .ram, snapshot: now, slots: history.columns(minutes: 5))
    XCTAssertEqual(reading.pressure, .normal)
    XCTAssertEqual(reading.history.count, 60)
    XCTAssertNil(reading.history[30].pressure)
    let view = DockMetricView(readings: [reading])
    for size in [16, 32, 64, 128] {
      for scale in [1, 2] {
        let tile = try renderTile(view, size: size, scale: scale)
        let n = size * scale
        let first = try XCTUnwrap(tile.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(first.redComponent, first.greenComponent)
        let last = try XCTUnwrap(tile.colorAt(x: n - 1, y: n - 1)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(last.greenComponent, last.redComponent)
        if n >= 60 {
          let gap = try XCTUnwrap(tile.colorAt(x: n / 2, y: n - 1)?.usingColorSpace(.sRGB))
          XCTAssertEqual(gap.greenComponent, 0)
        }
      }
    }
  }

  func testRAMColorUsesPressureAndDoesNotLeakIntoCPUOrGPU() throws {
    @MainActor func render(_ metric: Preferences.Metric, _ level: MemoryPressure?) throws -> Data {
      let sample = Snapshot(cpu: 1, gpu: 1, ram: 0.98, memory: MemorySample(pressure: level, pressureAmount: 0.5))
      let view = DockMetricView(readings: [DockReading(metric: metric, snapshot: sample)])
      XCTAssertTrue(view.accessibilityLabel()?.contains(view.readings[0].value) == true)
      let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
      view.cacheDisplay(in: view.bounds, to: bitmap)
      return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
    XCTAssertNotEqual(try render(.ram, nil), try render(.ram, .normal))
    XCTAssertNotEqual(try render(.ram, .normal), try render(.ram, .warning))
    XCTAssertNotEqual(try render(.ram, .warning), try render(.ram, .critical))
    for metric in [Preferences.Metric.cpu, .gpu] {
      XCTAssertEqual(try render(metric, .normal), try render(metric, .critical))
    }
  }

  func testDisplayMapsSelectedMetricAndHandlesMissingReadings() {
    let sample = Snapshot(cpu: 1, gpu: 0.426, ram: 0.32)
    XCTAssertEqual(DockReading(metric: .cpu, snapshot: sample).value, "100%")
    XCTAssertEqual(DockReading(metric: .gpu, snapshot: sample).value, "43%")
    XCTAssertEqual(DockReading(metric: .ram, snapshot: sample).value, "32%")
    XCTAssertEqual(DockReading(metric: .gpu, snapshot: nil).value, "N/A")
  }
}
