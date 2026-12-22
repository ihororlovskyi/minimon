import AppKit

struct DockReading: Equatable {
  let metric: Preferences.Metric
  let percent: Int?

  let pressure: MemoryPressure?
  let history: [LoadHistory.Slot]
  let breakdown: String?

  init(metric: Preferences.Metric, snapshot: Snapshot?, slots: [LoadHistory.Slot] = []) {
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
      ? [LoadHistory.Slot(pressure: pressure, cpuUsage: snapshot?.cpuUsage, gpu: snapshot?.gpu)]
      : slots
    // Store only the selected series, so unrelated changes do not redraw the Dock.
    switch metric {
    case .cpu: history = samples.suffix(16).map { LoadHistory.Slot(cpuUsage: $0.cpuUsage) }
    case .gpu: history = samples.suffix(16).map { LoadHistory.Slot(gpu: $0.gpu) }
    case .ram: history = samples.suffix(LoadHistory.count).map { LoadHistory.Slot(pressure: $0.pressure) }
    }
    breakdown = metric == .cpu ? snapshot?.cpuUsage?.breakdown : nil
  }

  var title: String { metric.rawValue.uppercased() }
  var value: String { percent.map { "\($0)%" } ?? "N/A" }
}

@MainActor
final class DockMetricView: NSView {
  private(set) var reading: DockReading {
    didSet { updateAccessibility() }
  }

  private func updateAccessibility() {
    let pressure = reading.metric == .ram ? ", pressure \(reading.pressure?.label ?? "Unavailable"), five-minute pressure history" : ""
    let split = reading.breakdown.map { ", \($0)" } ?? ""
    setAccessibilityLabel("\(reading.title) \(reading.value)\(split)\(pressure)")
  }

  init(reading: DockReading) {
    self.reading = reading
    super.init(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    updateAccessibility()
  }

  required init?(coder: NSCoder) { nil }

  static func display(_ reading: DockReading?) {
    let tile = NSApp.dockTile
    guard let reading else {
      if tile.contentView is DockMetricView { tile.contentView = nil }
      if NSApp.activationPolicy() == .regular { NSApp.setActivationPolicy(.accessory) }
      return
    }
    if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    if let view = tile.contentView as? DockMetricView {
      guard view.reading != reading else { return }
      view.reading = reading
    } else {
      tile.contentView = DockMetricView(reading: reading)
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
    let hasData = reading.history.contains {
      $0.cpuUsage != nil || $0.gpu != nil || $0.pressure != nil
    }
    guard hasData else { drawUnavailable(); return }
    HistoryChart.draw(reading.metric, slots: reading.history, in: square,
                      pixel: 1 / abs(context.ctm.a))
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
