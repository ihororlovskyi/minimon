import AppKit
import XCTest
@testable import minimon

@MainActor
final class StatusBarViewSnapshotTests: XCTestCase {
  func test_snapshotComparisonRequiresExactSamplesAndSize() throws {
    let snapshot = Snapshot(cpu: 0.5, gpu: 0, ram: 0)
    let bitmap = SnapshotHelpers.render(visibility: .allOn, snapshot: snapshot)
    let original = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    let encodedAgain = try XCTUnwrap(bitmap.representation(using: .png, properties: [.interlaced: true]))
    XCTAssertTrue(SnapshotHelpers.samePixels(original, encodedAgain))

    // The top-left pixel is transparent. Change only its alpha by one step.
    var pixel = [0, 0, 0, 1]
    bitmap.setPixel(&pixel, atX: 0, y: 0)
    let changed = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    XCTAssertFalse(SnapshotHelpers.samePixels(original, changed))

    let narrow = SnapshotHelpers.render(
      visibility: MetricVisibility(cpu: true, gpu: false, ram: false),
      snapshot: snapshot
    )
    let smaller = try XCTUnwrap(narrow.representation(using: .png, properties: [:]))
    XCTAssertFalse(SnapshotHelpers.samePixels(original, smaller))
  }

  func test_cpuOnlyAt50() throws {
    try SnapshotHelpers.assertSnapshot(
      visibility: MetricVisibility(cpu: true, gpu: false, ram: false),
      snapshot: Snapshot(cpu: 0.5, gpu: 0, ram: 0),
      named: "cpu-only-50"
    )
  }

  func test_gpuOnlyAt25() throws {
    try SnapshotHelpers.assertSnapshot(
      visibility: MetricVisibility(cpu: false, gpu: true, ram: false),
      snapshot: Snapshot(cpu: 0, gpu: 0.25, ram: 0),
      named: "gpu-only-25"
    )
  }

  func test_cpuPlusGpu5And25() throws {
    try SnapshotHelpers.assertSnapshot(
      visibility: MetricVisibility(cpu: true, gpu: true, ram: false),
      snapshot: Snapshot(cpu: 0.05, gpu: 0.25, ram: 0),
      named: "cpu-gpu-5-25"
    )
  }

  func test_threeCellsAt50_75_100() throws {
    try SnapshotHelpers.assertSnapshot(
      visibility: .allOn,
      snapshot: Snapshot(cpu: 0.5, gpu: 0.75, ram: 1.0),
      named: "all-50-75-100"
    )
  }

  func test_threeCellsAtZero() throws {
    try SnapshotHelpers.assertSnapshot(
      visibility: .allOn,
      snapshot: Snapshot(cpu: 0, gpu: 0, ram: 0),
      named: "all-zero"
    )
  }

  func test_chartsFillEveryEdgeWithThinDividers() throws {
    let sample = Snapshot(cpuUsage: CPUUsage(total: 1, system: 0), gpu: 1, ram: 1,
                          memory: MemorySample(pressure: .critical))
    let slots = Array(repeating: LoadHistory.Slot(pressure: .critical, cpuUsage: sample.cpuUsage, gpu: 1), count: 60)
    for scale in [1, 2] {
      for (visibility, order) in [(MetricVisibility.allOn, ["cpu", "gpu", "ram"]),
                                  (MetricVisibility(cpu: false, gpu: true, ram: true), ["gpu", "ram"])] {
        let view = StatusBarView(frame: .zero)
        view.update(visibility: visibility)
        view.update(style: .charts)
        view.update(slots: slots)
        let width = Int(view.intrinsicContentSize.width)
        XCTAssertEqual(width, order.count * 28)
        view.frame = NSRect(x: 0, y: 0, width: width, height: 22)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale,
          pixelsHigh: 22 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
          isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = view.bounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        for y in [0, 11 * scale, 22 * scale - 1] {
          var seen: [String] = []
          var dividers = 0
          for x in 0..<bitmap.pixelsWide {
            let c = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            let (r, g, b) = (c.redComponent, c.greenComponent, c.blueComponent)
            XCTAssertEqual(c.alphaComponent, 1, "\(x), \(y)")
            XCTAssertGreaterThan(max(r, g, b), 0.3, "no margin at \(x), \(y) @\(scale)x")
            if abs(r - g) < 0.02 && abs(g - b) < 0.02 { dividers += 1; continue }
            let name = g > r && g > b ? "cpu" : (b > g && g > r ? "gpu" : "ram")
            if seen.last != name { seen.append(name) }
          }
          XCTAssertEqual(seen, order)
          XCTAssertEqual(dividers, order.count - 1)
        }
      }
    }
  }

  func test_statusWidthFollowsEveryStyleAndMetricChange() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    XCTAssertTrue(prefs.setMetricVisible(.ram, true))
    prefs.menuBarStyle = .charts
    let controller = StatusBarController(preferences: prefs, locale: Locale(identifier: "en"),
                                         present: { _ in }) { _ in }
    let settings = try XCTUnwrap(controller.menu.item(withTitle: "Settings…"))
    controller.menu.performActionForItem(at: controller.menu.index(of: settings))
    func choose(_ segment: Int) {
      controller.stylePicker.selectedSegment = segment
      XCTAssertTrue(controller.stylePicker.sendAction(controller.stylePicker.action, to: controller.stylePicker.target))
    }
    choose(0)
    XCTAssertEqual(controller.statusWidth, StatusBarView.cellWidth * 3)
    choose(1)
    XCTAssertEqual(controller.statusWidth, 84, "three charts")
    for (metric, width) in [(2, 56), (1, 28)] {
      controller.menuBarBoxes[metric].performClick(nil)
      XCTAssertEqual(controller.statusWidth, CGFloat(width))
    }
  }

  func test_viewFollowsItsHostAfterEveryResize() {
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 110, height: 22))
    let view = StatusBarView(frame: .zero)
    view.pin(to: host)
    for width: CGFloat in [110, 84, 28, 84, 110] {
      host.setFrameSize(NSSize(width: width, height: 22))
      host.layoutSubtreeIfNeeded()
      XCTAssertEqual(view.frame, host.bounds, "\(width)")
    }
  }

  func test_menuBarStylePersistsAndResizes() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    XCTAssertEqual(prefs.menuBarStyle, .values)
    let controller = StatusBarController(preferences: prefs, locale: Locale(identifier: "en")) { _ in }
    let settings = try XCTUnwrap(controller.menu.item(withTitle: "Settings…"))
    controller.menu.performActionForItem(at: controller.menu.index(of: settings))
    defer { controller.settingsWindow?.close() }
    controller.stylePicker.selectedSegment = 1
    XCTAssertTrue(controller.stylePicker.sendAction(controller.stylePicker.action, to: controller.stylePicker.target))
    XCTAssertEqual(Preferences(defaults: defaults).menuBarStyle, .charts)
    XCTAssertEqual(controller.statusView.intrinsicContentSize.width, 56)
    controller.update(with: Snapshot(cpu: 0.5, gpu: 0.25, ram: 0.5))
    XCTAssertEqual(controller.statusView.slots.last?.cpu, 0.5)
    // The last visible metric stays.
    controller.menuBarBoxes[0].performClick(nil)
    controller.menuBarBoxes[1].performClick(nil)
    XCTAssertEqual(controller.menuBarBoxes.map(\.state), [.off, .on, .off])
    XCTAssertEqual(prefs.metricVisibility, MetricVisibility(cpu: false, gpu: true, ram: false))
  }
}
