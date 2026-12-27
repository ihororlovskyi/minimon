import AppKit
import XCTest
@testable import minimon

extension MenuBarCells {
  static let allValues = MenuBarCells(cpu: .value, gpu: .value, ram: .value)
  static let allCharts = MenuBarCells(cpu: .chart, gpu: .chart, ram: .chart)
  static let allOff = MenuBarCells(cpu: .off, gpu: .off, ram: .off)
  static let combinations = MenuBarMode.allCases.flatMap { cpu in
    MenuBarMode.allCases.flatMap { gpu in MenuBarMode.allCases.map { MenuBarCells(cpu: cpu, gpu: gpu, ram: $0) } }
  }
}

extension StatusBarView {
  /// The width the view gets in the menu bar: the system keeps 8 pt on each side of the item.
  static func span(for cells: MenuBarCells) -> CGFloat { length(for: cells) + 16 }
}

extension StatusBarController {
  /// Picks a mode the way a click in Settings does.
  func choose(_ mode: MenuBarMode, for metric: Preferences.Metric) {
    let picker = menuBarPickers[Preferences.Metric.allCases.firstIndex(of: metric)!]
    picker.selectItem(at: MenuBarMode.allCases.firstIndex(of: mode)!)
    XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
  }
}

enum SnapshotHelpers {
  static let scale: CGFloat = 2
  static let height: CGFloat = 22

  @MainActor
  static func render(cells: MenuBarCells, snapshot: Snapshot, scale: CGFloat = 2) -> NSBitmapImageRep {
    let view = StatusBarView(frame: .zero)
    // Manual offscreen drawing must resolve dynamic colors in the reference appearance.
    let appearance = NSAppearance(named: .darkAqua)!
    view.appearance = appearance
    view.update(cells: cells)
    view.update(with: snapshot)

    let width = StatusBarView.span(for: cells)
    view.frame = NSRect(x: 0, y: 0, width: width, height: height)
    let pixelsWide = Int((width * scale).rounded())
    let pixelsHigh = Int((height * scale).rounded())
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: pixelsWide,
      pixelsHigh: pixelsHigh,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    )!
    bitmap.size = NSSize(width: width, height: height)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    appearance.performAsCurrentDrawingAppearance {
      view.draw(view.bounds)
    }
    NSGraphicsContext.restoreGraphicsState()

    return bitmap
  }

  static func snapshotsDir(for file: StaticString) -> URL {
    URL(fileURLWithPath: String(describing: file))
      .deletingLastPathComponent()
      .appendingPathComponent("__Snapshots__")
  }

  // Compare every decoded sample, ignoring PNG compression and row padding.
  static func samePixels(_ actual: Data, _ reference: Data) -> Bool {
    guard let lhs = NSBitmapImageRep(data: actual), let rhs = NSBitmapImageRep(data: reference),
          lhs.pixelsWide == rhs.pixelsWide, lhs.pixelsHigh == rhs.pixelsHigh,
          lhs.colorSpace == rhs.colorSpace, lhs.bitmapFormat == rhs.bitmapFormat,
          lhs.bitsPerSample == rhs.bitsPerSample, lhs.samplesPerPixel == rhs.samplesPerPixel,
          lhs.hasAlpha == rhs.hasAlpha else { return false }

    var a = [Int](repeating: 0, count: lhs.samplesPerPixel)
    var b = a
    for y in 0..<lhs.pixelsHigh {
      for x in 0..<lhs.pixelsWide {
        lhs.getPixel(&a, atX: x, y: y)
        rhs.getPixel(&b, atX: x, y: y)
        if a != b { return false }
      }
    }
    return true
  }

  @MainActor
  static func assertSnapshot(
    cells: MenuBarCells,
    snapshot: Snapshot,
    named name: String,
    file: StaticString = #file,
    line: UInt = #line
  ) throws {
    let bitmap = render(cells: cells, snapshot: snapshot)
    guard let actualData = bitmap.representation(using: .png, properties: [:]) else {
      XCTFail("failed to encode actual PNG for \(name)", file: file, line: line)
      return
    }

    let dir = snapshotsDir(for: file)
    let referenceURL = dir.appendingPathComponent("\(name).png")
    let recordMode = ProcessInfo.processInfo.environment["MINIMON_SNAPSHOT_RECORD"] == "1"
    let referenceExists = FileManager.default.fileExists(atPath: referenceURL.path)

    if recordMode || !referenceExists {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      do {
        try actualData.write(to: referenceURL)
      } catch {
        XCTFail("failed to write reference \(referenceURL.path): \(error)", file: file, line: line)
        return
      }
      XCTFail(
        "recorded reference \(name).png at \(referenceURL.path); re-run without MINIMON_SNAPSHOT_RECORD to verify",
        file: file,
        line: line
      )
      return
    }

    guard let referenceData = try? Data(contentsOf: referenceURL) else {
      XCTFail("failed to read reference at \(referenceURL.path)", file: file, line: line)
      return
    }

    if !samePixels(actualData, referenceData) {
      let actualURL = dir.appendingPathComponent("\(name)-actual.png")
      try actualData.write(to: actualURL)
      XCTFail(
        "snapshot mismatch for \(name); actual saved at \(actualURL.path). Re-record with MINIMON_SNAPSHOT_RECORD=1 if change is intended.",
        file: file,
        line: line
      )
    }
  }
}
