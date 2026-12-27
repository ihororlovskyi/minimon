import AppKit

struct DockReading: Equatable {
  let metric: Preferences.Metric
  let percent: Int?

  let pressure: MemoryPressure?
  let history: [LoadHistory.Slot]
  let breakdown: String?
  let minutes: Int

  init(metric: Preferences.Metric, snapshot: Snapshot?, slots: [LoadHistory.Slot] = [], minutes: Int = 5) {
    self.minutes = minutes
    pressure = metric == .ram ? snapshot?.memory.pressure : nil
    self.metric = metric
    let value: Double?
    switch metric {
    case .cpu: value = snapshot?.cpu
    case .gpu: value = snapshot?.gpu
    case .ram: value = snapshot?.ram
    }
    percent = value.map { Int(($0 * 100).rounded()) }
    let samples = slots.isEmpty
      ? [LoadHistory.Slot(pressure: pressure, pressureAmount: snapshot?.memory.pressureAmount,
                          cpuUsage: snapshot?.cpuUsage, gpu: snapshot?.gpu)]
      : slots
    // Store only the selected series, so unrelated changes do not redraw the Dock.
    switch metric {
    case .cpu: history = samples.map { LoadHistory.Slot(cpuUsage: $0.cpuUsage) }
    case .gpu: history = samples.map { LoadHistory.Slot(gpu: $0.gpu) }
    case .ram: history = samples.map { LoadHistory.Slot(pressure: $0.pressure, pressureAmount: $0.pressureAmount) }
    }
    breakdown = metric == .cpu ? snapshot?.cpuUsage?.breakdown : nil
  }

  var title: String { metric.rawValue.uppercased() }
  var value: String { percent.map { "\($0)%" } ?? "N/A" }

  var hasData: Bool {
    history.contains { $0.cpuUsage != nil || $0.gpu != nil || ($0.pressure != nil && $0.pressureAmount != nil) }
  }

  var accessibilityLabel: String {
    let level = metric == .ram ? ", pressure \(pressure?.label ?? "Unavailable"), \(minutes)-minute pressure history" : ""
    let split = breakdown.map { ", \($0)" } ?? ""
    return "\(title) \(value)\(split)\(level)"
  }
}

@MainActor
final class DockMetricView: NSView {
  private(set) var readings: [DockReading] {
    didSet { updateAccessibility() }
  }

  private func updateAccessibility() {
    setAccessibilityLabel(readings.map(\.accessibilityLabel).joined(separator: "; "))
  }

  init(readings: [DockReading]) {
    self.readings = readings
    super.init(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    updateAccessibility()
  }

  required init?(coder: NSCoder) { nil }

  /// No readings hide the Dock icon.
  static func display(_ readings: [DockReading]) {
    let tile = NSApp.dockTile
    guard !readings.isEmpty else {
      if tile.contentView is DockMetricView { tile.contentView = nil }
      if NSApp.activationPolicy() == .regular { NSApp.setActivationPolicy(.accessory) }
      return
    }
    if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    if let view = tile.contentView as? DockMetricView {
      guard view.readings != readings else { return }
      view.readings = readings
    } else {
      tile.contentView = DockMetricView(readings: readings)
    }
    tile.display()
  }

  override func draw(_ dirtyRect: NSRect) {
    // Draw in a fixed design space even when the Dock resizes the tile.
    let scale = min(bounds.width, bounds.height) / 128
    guard scale > 0, let context = NSGraphicsContext.current?.cgContext else { return }
    context.saveGState()
    defer { context.restoreGState() }
    context.translateBy(x: bounds.midX - 64 * scale, y: bounds.midY - 64 * scale)
    context.scaleBy(x: scale, y: scale)
    NSColor.black.setFill()
    let square = NSRect(x: 0, y: 0, width: 128, height: 128)
    square.fill()
    guard readings.contains(where: \.hasData) else { drawUnavailable(); return }
    let pixel = 1 / abs(context.ctm.a)
    // Stack from the top. Whole-pixel edges leave no seams between charts.
    func edge(_ index: Int) -> CGFloat {
      square.maxY - (square.height * CGFloat(index) / CGFloat(readings.count) / pixel).rounded() * pixel
    }
    for (index, reading) in readings.enumerated() {
      let band = NSRect(x: square.minX, y: edge(index + 1), width: square.width, height: edge(index) - edge(index + 1))
      HistoryChart.draw(reading.metric, slots: reading.history, in: band, pixel: pixel)
      if index > 0 {
        HistoryChart.separator.setFill()
        NSRect(x: band.minX, y: band.maxY - pixel, width: band.width, height: pixel).fill()
      }
    }
  }

  private func drawUnavailable() {
    let mark = NSBezierPath(ovalIn: NSRect(x: 35, y: 35, width: 58, height: 58))
    mark.move(to: NSPoint(x: 44, y: 84))
    mark.line(to: NSPoint(x: 84, y: 44))
    mark.lineWidth = 7
    NSColor(white: 0.62, alpha: 1).setStroke()
    mark.stroke()
  }
}
