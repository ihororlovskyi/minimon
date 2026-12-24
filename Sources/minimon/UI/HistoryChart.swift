import AppKit

@MainActor
enum HistoryChart {
  /// Divides adjacent charts, which all have a black background.
  static let separator = NSColor(white: 0.4, alpha: 1)

  static func draw(_ metric: Preferences.Metric, slots: [LoadHistory.Slot], in chart: NSRect, pixel: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSBezierPath(rect: chart).addClip()
    NSColor.black.setFill()
    chart.fill()
    guard !slots.isEmpty else { return }
    switch metric {
    case .ram:
      drawPressure(slots, in: chart, pixel: pixel)
    case .cpu:
      // The total gives the outer contour. System covers only its own share.
      area(slots, in: chart, pixel: pixel, fill: 0x0B7A24, stroke: 0x3BF759) { $0.cpu }
      area(slots, in: chart, pixel: pixel, fill: 0x9C171A, stroke: 0xFF5252,
           showIdle: false) { $0.cpuUsage?.system }
    case .gpu:
      area(slots, in: chart, pixel: pixel, fill: 0x0F5C7D, stroke: 0x55C7EF) { $0.gpu }
    }
  }

  private static func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
  }

  /// Draw each run separately. Never join samples across a missing bucket.
  private static func area(_ slots: [LoadHistory.Slot], in chart: NSRect, pixel: CGFloat,
                           fill: Int, stroke: Int, showIdle: Bool = true,
                           value: (LoadHistory.Slot) -> Double?) {
    let pitch = chart.width / CGFloat(slots.count)
    let weight = max(pixel, chart.height / 110)
    var start = 0
    while start < slots.count {
      guard value(slots[start]) != nil else { start += 1; continue }
      var end = start
      let line = NSBezierPath()
      let x0 = chart.minX + CGFloat(start) * pitch
      var y = chart.minY
      while end < slots.count, let amount = value(slots[end]) {
        let height = amount * chart.height
        y = chart.minY + max(showIdle ? weight / 2 : -weight / 2, height - weight / 2)
        if end == start { line.move(to: NSPoint(x: x0, y: y)) }
        line.line(to: NSPoint(x: chart.minX + (CGFloat(end) + 0.5) * pitch, y: y))
        end += 1
      }
      let x1 = chart.minX + CGFloat(end) * pitch
      line.line(to: NSPoint(x: x1, y: y))
      let region = line.copy() as! NSBezierPath
      region.line(to: NSPoint(x: x1, y: chart.minY))
      region.line(to: NSPoint(x: x0, y: chart.minY))
      region.close()
      color(fill).setFill()
      region.fill()
      color(stroke).setStroke()
      line.lineWidth = weight
      line.lineJoinStyle = .round
      line.stroke()
      start = end
    }
  }

  private static func drawPressure(_ slots: [LoadHistory.Slot], in chart: NSRect, pixel: CGFloat) {
    // These heights encode ordered macOS states, not a percentage or a RAM sample.
    func levelHeight(_ level: MemoryPressure) -> CGFloat {
      switch level {
      case .normal: return chart.height * 0.45
      case .warning: return chart.height * 0.75
      case .critical: return chart.height
      }
    }
    // On small Dock tiles, keep the worst recorded state per physical column.
    let width = max(1, Int((chart.width / pixel).rounded()))
    let count = min(width, slots.count)
    var levels = [MemoryPressure?](repeating: nil, count: count)
    for (index, slot) in slots.enumerated() {
      let column = index * count / slots.count
      if let state = slot.pressure, state.rawValue > (levels[column]?.rawValue ?? 0) {
        levels[column] = state
      }
    }
    func boundary(_ index: Int) -> CGFloat {
      chart.minX + (CGFloat(index * width) / CGFloat(count)).rounded() * pixel
    }
    var previousTop: CGFloat?
    for (index, level) in levels.enumerated() {
      guard let pressure = level else {
        previousTop = nil
        continue
      }
      let height = levelHeight(pressure)
      let fill: NSColor
      let edge: NSColor
      switch pressure {
      case .normal:
        fill = NSColor(srgbRed: 48/255, green: 104/255, blue: 40/255, alpha: 1)
        edge = NSColor(srgbRed: 0.50, green: 0.91, blue: 0.34, alpha: 1)
      case .warning:
        fill = NSColor(srgbRed: 130/255, green: 108/255, blue: 50/255, alpha: 1)
        edge = NSColor(srgbRed: 1, green: 0.81, blue: 0.30, alpha: 1)
      case .critical:
        fill = NSColor(srgbRed: 0.63, green: 0.16, blue: 0.15, alpha: 1)
        edge = NSColor(srgbRed: 1, green: 0.42, blue: 0.37, alpha: 1)
      }
      let x = boundary(index)
      let pitch = boundary(index + 1) - x
      let top = chart.minY + height
      fill.setFill()
      NSRect(x: x, y: chart.minY, width: pitch, height: height).fill()
      edge.setFill()
      NSRect(x: x, y: top - pixel, width: pitch, height: pixel).fill()
      // Keep the vertical step inside the taller bucket, in its own color.
      if let previousTop, previousTop < top {
        NSRect(x: x, y: previousTop, width: pixel, height: top - previousTop).fill()
      }
      if index + 1 < levels.count, let next = levels[index + 1], next.rawValue < pressure.rawValue {
        let nextHeight = levelHeight(next)
        NSRect(x: x + pitch - pixel, y: chart.minY + nextHeight, width: pixel, height: height - nextHeight).fill()
      }
      previousTop = top
    }
  }
}
