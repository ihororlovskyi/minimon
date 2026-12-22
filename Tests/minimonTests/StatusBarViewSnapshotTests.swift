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

  func testSwapAtBothScalesAndDifferentMagnitudes() throws {
    XCTAssertEqual(StatusBarView.compactSwap(nil), "—")
    XCTAssertEqual(StatusBarView.compactSwap(0), "0GB")
    XCTAssertEqual(StatusBarView.compactSwap(13_142_599_926), "12GB")
    XCTAssertEqual(StatusBarView.compactSwap(25 << 29), "13GB")
    XCTAssertEqual(StatusBarView.compactSwap(1234 << 30), "1234GB")
    for scale: CGFloat in [1, 2] {
      var outputs = Set<Data>()
      for bytes: UInt64? in [nil, 0, 13_142_599_926, 998_234_567_890] {
        let snapshot = Snapshot(cpu: 0.24, gpu: 0.71, ram: 0.78, memory: MemorySample(swapBytes: bytes))
        let visibility = MetricVisibility(cpu: true, gpu: true, ram: true, swap: true)
        let bitmap = SnapshotHelpers.render(visibility: visibility, snapshot: snapshot, scale: scale)
        let view = StatusBarView(frame: .zero)
        view.update(visibility: visibility)
        view.update(with: snapshot)
        XCTAssertEqual(view.swapValue == "—", bytes == nil)
        XCTAssertFalse(view.swapValue.contains("%"))
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let width = (view.swapValue as NSString).size(withAttributes: [.font: font]).width
        XCTAssertGreaterThanOrEqual(CGFloat(bitmap.pixelsWide) / scale - 110, width + 8)
        let base = SnapshotHelpers.render(visibility: .allOn, snapshot: snapshot, scale: scale)
        for y in 0..<bitmap.pixelsHigh {
          XCTAssertEqual(bitmap.colorAt(x: bitmap.pixelsWide - 1, y: y)?.alphaComponent, 0)
          for x in 0..<base.pixelsWide {
            XCTAssertEqual(bitmap.colorAt(x: x, y: y), base.colorAt(x: x, y: y))
          }
        }
        outputs.insert(try XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
      }
      XCTAssertEqual(outputs.count, 4)
    }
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
}
