import AppKit
import XCTest
@testable import minimon

@MainActor
final class StatusBarViewSnapshotTests: XCTestCase {
  func test_snapshotComparisonRequiresExactSamplesAndSize() throws {
    let snapshot = Snapshot(cpu: 0.5, gpu: 0, ram: 0)
    let bitmap = SnapshotHelpers.render(cells: .allValues, snapshot: snapshot)
    let original = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    let encodedAgain = try XCTUnwrap(bitmap.representation(using: .png, properties: [.interlaced: true]))
    XCTAssertTrue(SnapshotHelpers.samePixels(original, encodedAgain))

    // The top-left pixel is transparent. Change only its alpha by one step.
    var pixel = [0, 0, 0, 1]
    bitmap.setPixel(&pixel, atX: 0, y: 0)
    let changed = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    XCTAssertFalse(SnapshotHelpers.samePixels(original, changed))

    let narrow = SnapshotHelpers.render(
      cells: MenuBarCells(cpu: .value, gpu: .off, ram: .off),
      snapshot: snapshot
    )
    let smaller = try XCTUnwrap(narrow.representation(using: .png, properties: [:]))
    XCTAssertFalse(SnapshotHelpers.samePixels(original, smaller))
  }

  func test_cpuOnlyAt50() throws {
    try SnapshotHelpers.assertSnapshot(
      cells: MenuBarCells(cpu: .value, gpu: .off, ram: .off),
      snapshot: Snapshot(cpu: 0.5, gpu: 0, ram: 0),
      named: "cpu-only-50"
    )
  }

  func test_gpuOnlyAt25() throws {
    try SnapshotHelpers.assertSnapshot(
      cells: MenuBarCells(cpu: .off, gpu: .value, ram: .off),
      snapshot: Snapshot(cpu: 0, gpu: 0.25, ram: 0),
      named: "gpu-only-25"
    )
  }

  func test_cpuPlusGpu5And25() throws {
    try SnapshotHelpers.assertSnapshot(
      cells: MenuBarCells(cpu: .value, gpu: .value, ram: .off),
      snapshot: Snapshot(cpu: 0.05, gpu: 0.25, ram: 0),
      named: "cpu-gpu-5-25"
    )
  }

  func test_threeCellsAt50_75_100() throws {
    try SnapshotHelpers.assertSnapshot(
      cells: .allValues,
      snapshot: Snapshot(cpu: 0.5, gpu: 0.75, ram: 1.0),
      named: "all-50-75-100"
    )
  }

  func test_threeCellsAtZero() throws {
    try SnapshotHelpers.assertSnapshot(
      cells: .allValues,
      snapshot: Snapshot(cpu: 0, gpu: 0, ram: 0),
      named: "all-zero"
    )
  }

  /// Reads every combination back from the pixels: equal cells across the whole width,
  /// charts up to the outer edges, rounded corners, and nothing between neighbors.
  func test_everyCombinationDrawsItsCellsInOrder() throws {
    let full = LoadHistory.Slot(pressure: .critical, pressureAmount: 1, cpuUsage: CPUUsage(total: 1, system: 0), gpu: 1)
    let slots = Array(repeating: full, count: 60)
    XCTAssertEqual(MenuBarCells.combinations.count, 27)
    for scale in [1, 2] {
      for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        for cells in MenuBarCells.combinations where cells != .allOff {
          let view = StatusBarView(frame: .zero)
          view.update(cells: cells)
          view.update(with: Snapshot(cpu: 0.5, gpu: 0.5, ram: 0.5))
          view.update(slots: slots)
          let bitmap = try draw(view, width: StatusBarView.span(for: cells), scale: scale, appearance: appearance)
          let metrics = cells.visible
          let edges = (0...metrics.count).map {
            Int((CGFloat(bitmap.pixelsWide) * CGFloat($0) / CGFloat(metrics.count)).rounded())
          }
          let gap = Int(StatusBarView.chartGap) * scale
          for y in [0, bitmap.pixelsHigh / 2, bitmap.pixelsHigh - 1] {
            for x in 0..<bitmap.pixelsWide {
              let index = edges.dropFirst().firstIndex { x < $0 }! - 1
              let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
              let (r, g, b) = (color.redComponent, color.greenComponent, color.blueComponent)
              let place = "\(cells) \(x), \(y) @\(scale)x"
              let left = edges[index] + (index == 0 ? 0 : gap)
              let right = edges[index + 1] - (index == metrics.count - 1 ? 0 : gap)
              if cells[metrics[index]] != .chart {
                // The text color is never opaque, and nothing else is drawn here.
                XCTAssertLessThan(color.alphaComponent, 1, place)
              } else if x < left || x >= right {
                XCTAssertEqual(color.alphaComponent, 0, "gap \(place)")
              } else if y != bitmap.pixelsHigh / 2, x == left || x == right - 1 {
                XCTAssertLessThan(color.alphaComponent, 1, "corner \(place)")
              } else if x >= left + 2 * scale, x < right - 2 * scale {
                XCTAssertEqual(color.alphaComponent, 1, place)
                let drawn: Preferences.Metric = g > r && g > b ? .cpu : (b > g && g > r ? .gpu : .ram)
                XCTAssertEqual(drawn, metrics[index], place)
              }
            }
          }
        }
      }
    }
  }

  func test_widthDependsOnlyOnTheNumberOfVisibleCells() {
    for cells in MenuBarCells.combinations {
      let expected = [NSStatusItem.squareLength, 37, 74, 110][cells.visible.count]
      XCTAssertEqual(StatusBarView.length(for: cells), expected, "\(cells)")
    }
  }

  func test_offIconIsATemplateChipWithAnM() throws {
    let icon = StatusBarView.offIcon
    XCTAssertTrue(icon.isTemplate)
    XCTAssertEqual(icon.size, NSSize(width: 22, height: 22))
    for scale in [1, 2] {
      let bitmap = try render(22, scale: scale) { icon.draw(in: NSRect(x: 0, y: 0, width: 22, height: 22)) }
      func alpha(_ x: Double, _ y: Double) -> CGFloat {
        bitmap.colorAt(x: Int(x * Double(scale)), y: Int(y * Double(scale)))?.alphaComponent ?? -1
      }
      // The outline, three pins on every side and the strokes of the letter.
      for (x, y) in [(9.0, 2.4), (9.0, 19.4), (2.4, 9.0), (19.4, 9.0)] {
        XCTAssertGreaterThan(alpha(x, y), 0.9, "\(x), \(y) @\(scale)x")
      }
      for pin in [6.2, 11, 15.6] {
        for (x, y) in [(pin, 1.0), (pin, 20.5), (1.0, pin), (20.5, pin)] {
          XCTAssertGreaterThan(alpha(x, y), 0.4, "\(x), \(y) @\(scale)x")
        }
      }
      for (x, y) in [(4.5, 11.0), (17.0, 11.0), (7.5, 13.0), (14.0, 13.0), (11.0, 11.4), (8.5, 8.0), (13.0, 8.0)] {
        XCTAssertGreaterThan(alpha(x, y), 0.4, "\(x), \(y) @\(scale)x")
      }
      // Nothing is filled: not the chip, not the corners.
      for (x, y) in [(0.0, 0.0), (21.5, 21.5), (5.0, 5.0), (11.0, 5.0), (11.0, 8.0), (11.0, 16.0), (4.5, 8.0), (16.5, 8.0)] {
        XCTAssertLessThan(alpha(x, y), 0.05, "\(x), \(y) @\(scale)x")
      }
      guard scale == 2 else { continue }
      // The letter is 15.2 x 9 pt in the middle of the chip.
      var columns = Set<Int>(), rows = Set<Int>()
      for x in 6..<38 {
        for y in 12..<32 where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
          columns.insert(x)
          rows.insert(y)
        }
      }
      XCTAssertEqual([columns.min(), columns.max(), rows.min(), rows.max()], [6, 37, 13, 30])
    }
  }

  func test_disabledIconIsTheSameChipInGray() throws {
    XCTAssertTrue(StatusBarView.disabledIcon.isTemplate)
    let bitmap = try render(22, scale: 2) { StatusBarView.disabledIcon.draw(in: NSRect(x: 0, y: 0, width: 22, height: 22)) }
    let full = try render(22, scale: 2) { StatusBarView.offIcon.draw(in: NSRect(x: 0, y: 0, width: 22, height: 22)) }
    for x in 0..<44 {
      for y in 0..<44 {
        let gray = bitmap.colorAt(x: x, y: y)?.alphaComponent ?? -1
        XCTAssertEqual(gray, 0.43 * (full.colorAt(x: x, y: y)?.alphaComponent ?? -1), accuracy: 0.02)
      }
    }
  }

  private func draw(_ view: StatusBarView, width: CGFloat, scale: Int,
                    appearance: NSAppearance.Name) throws -> NSBitmapImageRep {
    view.appearance = NSAppearance(named: appearance)
    view.frame = NSRect(x: 0, y: 0, width: width, height: 22)
    return try render(Int(width), scale: scale) {
      view.appearance?.performAsCurrentDrawingAppearance { view.draw(view.bounds) }
    }
  }

  private func render(_ width: Int, scale: Int, drawing: () -> Void) throws -> NSBitmapImageRep {
    let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale,
      pixelsHigh: 22 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    bitmap.size = NSSize(width: width, height: 22)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    drawing()
    return bitmap
  }

  func test_viewCoversTheMarginsBesideItsHostAfterEveryResize() {
    let span = NSView(frame: NSRect(x: 0, y: 0, width: 126, height: 37))
    let host = NSView(frame: NSRect(x: 8, y: 7.5, width: 110, height: 22))
    span.addSubview(host)
    let view = StatusBarView(frame: .zero)
    view.pin(to: host, across: span)
    for width: CGFloat in [110, 74, 37, 74, 110] {
      span.setFrameSize(NSSize(width: width + 16, height: 37))
      host.setFrameSize(NSSize(width: width, height: 22))
      span.layoutSubtreeIfNeeded()
      XCTAssertEqual(view.frame, NSRect(x: -8, y: 0, width: width + 16, height: 22), "\(width)")
    }
  }

  func test_settingsChangeEveryMetricAloneAndAtOnce() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = StatusBarController(preferences: Preferences(defaults: defaults), locale: Locale(identifier: "en"),
                                         present: { _ in }) { _ in }
    let settings = try XCTUnwrap(controller.menu.item(withTitle: "Settings…"))
    controller.menu.performActionForItem(at: controller.menu.index(of: settings))
    XCTAssertEqual(controller.menuBarPickers.map(\.itemTitles), Array(repeating: ["Off", "Value", "Chart"], count: 3))
    controller.update(with: Snapshot(cpu: 0.5, gpu: 0.25, ram: 0.5))
    XCTAssertEqual(controller.statusView.slots.last?.cpu, 0.5)

    for cells in MenuBarCells.combinations {
      for metric in Preferences.Metric.allCases {
        var expected = controller.statusView.cells
        expected[metric] = cells[metric]
        controller.choose(cells[metric], for: metric)
        XCTAssertEqual(controller.statusView.cells, expected)
        XCTAssertEqual(controller.statusWidth, StatusBarView.length(for: expected))
      }
      let restarted = StatusBarController(preferences: Preferences(defaults: defaults),
                                          locale: Locale(identifier: "en"), present: { _ in }) { _ in }
      XCTAssertEqual(restarted.statusView.cells, cells)
      XCTAssertEqual(restarted.statusWidth, StatusBarView.length(for: cells))
    }
  }

  func test_submenusAndSettingsShowTheSameMode() throws {
    for language in ["en", "uk"] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let controller = StatusBarController(preferences: Preferences(defaults: defaults),
                                           locale: Locale(identifier: language), present: { _ in }) { _ in }
      let submenus = try controller.menu.items[4...6].map { try XCTUnwrap($0.submenu) }
      func marked() -> [Int?] {
        submenus.map { menu in
          XCTAssertLessThanOrEqual(menu.items.filter { $0.state == .on }.count, 1)
          return menu.items.firstIndex { $0.state == .on }
        }
      }
      let titles = language == "uk" ? ["Вимк.", "Значення", "Графік"] : ["Off", "Value", "Chart"]
      XCTAssertEqual(submenus.map { $0.items.map(\.title) }, Array(repeating: titles, count: 3))
      // A new installation shows CPU and GPU and hides RAM.
      XCTAssertEqual(marked(), [1, 1, 0])

      let settings = try XCTUnwrap(controller.menu.items.first { $0.keyEquivalent == "," })
      controller.menu.performActionForItem(at: controller.menu.index(of: settings))
      for cells in MenuBarCells.combinations {
        for (submenu, metric) in zip(submenus, Preferences.Metric.allCases) {
          submenu.performActionForItem(at: MenuBarMode.allCases.firstIndex(of: cells[metric])!)
        }
        let expected = Preferences.Metric.allCases.map { MenuBarMode.allCases.firstIndex(of: cells[$0]) }
        XCTAssertEqual(controller.statusView.cells, cells)
        XCTAssertEqual(Preferences(defaults: defaults).menuBarCells, cells)
        XCTAssertEqual(marked(), expected)
        XCTAssertEqual(controller.menuBarPickers.map(\.indexOfSelectedItem), expected)
      }
      controller.choose(.value, for: .ram)
      XCTAssertEqual(marked()[2], 1)
    }
  }

  func test_menuBarRowFitsTheSettingsWindow() throws {
    for language in ["en", "uk"] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let controller = StatusBarController(preferences: Preferences(defaults: defaults),
                                           locale: Locale(identifier: language), present: { _ in }) { _ in }
      let settings = try XCTUnwrap(controller.menu.items.first { $0.keyEquivalent == "," })
      controller.menu.performActionForItem(at: controller.menu.index(of: settings))
      let content = try XCTUnwrap(controller.settingsWindow?.contentView)
      content.layoutSubtreeIfNeeded()
      XCTAssertEqual(content.frame.width, SettingsSections.width + 40)
      let frames = controller.menuBarPickers.map { $0.convert($0.bounds, to: content) }
      XCTAssertEqual(Set(frames.map(\.width)).count, 1, "\(language) \(frames)")
      XCTAssertEqual(Set(frames.map(\.midY)).count, 1)
      for (picker, frame) in zip(controller.menuBarPickers, frames) {
        XCTAssertGreaterThanOrEqual(frame.width, picker.intrinsicContentSize.width, language)
        XCTAssertLessThanOrEqual(frame.maxX, content.frame.width - 20)
      }
      let groups = try XCTUnwrap(controller.menuBarPickers[0].superview?.superview as? NSStackView).arrangedSubviews
      let gaps = zip(groups, groups.dropFirst()).map { $1.frame.minX - $0.frame.maxX }
      XCTAssertEqual(gaps[0], gaps[1], accuracy: 1, language)
      XCTAssertGreaterThanOrEqual(gaps[0], 8, language)
    }
  }
}
