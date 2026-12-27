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

  /// The height is the amount of pressure, the color is the state macOS reports.
  private static func drawPressure(_ slots: [LoadHistory.Slot], in chart: NSRect, pixel: CGFloat) {
    // On small Dock tiles, keep the worst sample per physical column.
    let width = max(1, Int((chart.width / pixel).rounded()))
    let count = min(width, slots.count)
    var columns = [LoadHistory.Slot](repeating: LoadHistory.Slot(), count: count)
    for (index, slot) in slots.enumerated() { columns[index * count / slots.count].keepPeaks(of: slot) }
    func boundary(_ index: Int) -> CGFloat {
      chart.minX + (CGFloat(index * width) / CGFloat(count)).rounded() * pixel
    }
    // One contour runs through all states. Each stretch shows its part of it in its own color.
    var start = 0
    while start < count {
      guard let pressure = columns[start].pressure else { start += 1; continue }
      var end = start + 1
      while end < count, columns[end].pressure == pressure { end += 1 }
      let (fill, stroke): (Int, Int)
      switch pressure {
      case .normal: (fill, stroke) = (0x306828, 0x80E857)
      case .warning: (fill, stroke) = (0x826C32, 0xFFCF4D)
      case .critical: (fill, stroke) = (0xA12926, 0xFF6B5E)
      }
      NSGraphicsContext.saveGraphicsState()
      NSBezierPath(rect: NSRect(x: boundary(start), y: chart.minY,
                                width: boundary(end) - boundary(start), height: chart.height)).addClip()
      area(columns, in: chart, pixel: pixel, fill: fill, stroke: stroke) {
        $0.pressure == nil ? nil : $0.pressureAmount
      }
      NSGraphicsContext.restoreGraphicsState()
      start = end
    }
  }
}
