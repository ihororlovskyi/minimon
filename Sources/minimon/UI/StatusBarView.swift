import AppKit

@MainActor
final class StatusBarView: NSView {
  /// Charts are this tall, so the system highlight shows 1.5 pt above and below them.
  static let chartHeight: CGFloat = 22
  private static let chartRadius: CGFloat = 2
  private static let divider = NSColor(white: 0.57, alpha: 1)

  private var snapshot = Snapshot(cpuUsage: nil, gpu: nil, ram: nil)
  private(set) var cells = MenuBarCells.defaults
  private(set) var slots: [LoadHistory.Slot] = []
  private let labelFont = NSFont.systemFont(ofSize: 9, weight: .medium)
  private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

  /// Depends only on how many cells are visible, so Value and Chart swap without a jump.
  static func length(for cells: MenuBarCells) -> CGFloat {
    let count = cells.visible.count
    return count == 0 ? NSStatusItem.squareLength : (110 * CGFloat(count) / 3).rounded(.up)
  }

  func update(slots: [LoadHistory.Slot]) {
    self.slots = slots
    if cells.visible.contains(where: { cells[$0] == .chart }) { needsDisplay = true }
  }

  /// Constraints follow the host at any later size; a copied frame can go stale.
  /// The system keeps empty margins beside the button. `span` covers them, up to
  /// 2 pt from the edge of the highlight.
  func pin(to host: NSView, across span: NSView) {
    translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(self)
    NSLayoutConstraint.activate([
      leadingAnchor.constraint(equalTo: span.leadingAnchor),
      trailingAnchor.constraint(equalTo: span.trailingAnchor),
      topAnchor.constraint(equalTo: host.topAnchor),
      bottomAnchor.constraint(equalTo: host.bottomAnchor),
    ])
  }

  func update(with snapshot: Snapshot) {
    self.snapshot = snapshot
    needsDisplay = true
  }

  func update(cells: MenuBarCells) {
    self.cells = cells
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let metrics = cells.visible
    guard !metrics.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
    let pixel = 1 / max(1, abs(context.ctm.a))
    let hasChart = metrics.contains { cells[$0] == .chart }
    let height = min(Self.chartHeight, bounds.height)
    let block = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    func edge(_ index: Int) -> CGFloat {
      (bounds.width * CGFloat(index) / CGFloat(metrics.count) / pixel).rounded() * pixel
    }
    if hasChart {
      // Rounds only the outer corners. Text never reaches them.
      NSBezierPath(roundedRect: block, xRadius: Self.chartRadius, yRadius: Self.chartRadius).addClip()
    }
    for (index, metric) in metrics.enumerated() {
      let cell = NSRect(x: edge(index), y: block.minY, width: edge(index + 1) - edge(index), height: height)
      if cells[metric] == .chart {
        HistoryChart.draw(metric, slots: slots, in: cell, pixel: pixel)
      } else {
        drawValue(metric, in: cell)
      }
    }
    guard hasChart else { return }
    Self.divider.setFill()
    for index in 1..<metrics.count {
      NSRect(x: ((edge(index) - 0.5) / pixel).rounded() * pixel, y: block.minY, width: 1, height: height).fill()
    }
  }

  /// Keeps the menu reachable while every metric is off: the app icon as a solid
  /// tile with its three charts cut out. The system tints the template.
  static let offIcon: NSImage = {
    let image = NSImage(size: NSSize(width: 22, height: 22), flipped: true) { _ in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
      let cpu = CGMutablePath()
      cpu.move(to: point(3, 6.6))
      cpu.addQuadCurve(to: point(6.1, 5.4), control: point(4.4, 7.2))
      cpu.addCurve(to: point(9.7, 6.3), control1: point(7.4, 3.8), control2: point(7.9, 7.2))
      cpu.addCurve(to: point(13.5, 6.6), control1: point(11.5, 5.4), control2: point(12, 6.2))
      cpu.addCurve(to: point(16.7, 5.3), control1: point(15, 7), control2: point(15.1, 4))
      cpu.addQuadCurve(to: point(19, 6.4), control: point(18, 6.6))
      let gpu = CGMutablePath()
      gpu.move(to: point(3, 10))
      gpu.addQuadCurve(to: point(5, 10.2), control: point(4, 11.2))
      gpu.addQuadCurve(to: point(7, 10.1), control: point(6, 9.2))
      gpu.addLine(to: point(9.7, 10.1))
      gpu.addCurve(to: point(11.4, 12), control1: point(10.5, 10.1), control2: point(10.1, 12.4))
      gpu.addQuadCurve(to: point(13.9, 11.2), control: point(13, 12.5))
      gpu.addCurve(to: point(15.9, 10), control1: point(14.5, 10), control2: point(14.9, 12.6))
      gpu.addCurve(to: point(19, 10.6), control1: point(16.9, 7.4), control2: point(17.5, 11))
      let ram = CGMutablePath()
      ram.move(to: point(3, 15.8))
      ram.addLine(to: point(19, 15.8))

      // The layer keeps the cut-outs away from whatever the image is drawn on.
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      context.setFillColor(.black)
      context.addPath(CGPath(roundedRect: CGRect(x: 1, y: 1, width: 20, height: 20),
                             cornerWidth: 4.7, cornerHeight: 4.7, transform: nil))
      context.fillPath()
      context.addPath(CGPath(roundedRect: CGRect(x: 3, y: 3, width: 16, height: 16),
                             cornerWidth: 2.8, cornerHeight: 2.8, transform: nil))
      context.clip()
      context.setBlendMode(.destinationOut)
      context.setLineWidth(1.08)
      context.setLineJoin(.round)
      for (line, bottom) in [(cpu, 7.9), (gpu, 13.6), (ram, 19)] as [(CGMutablePath, CGFloat)] {
        context.addPath(line)
        context.addLine(to: point(19, bottom))
        context.addLine(to: point(3, bottom))
        context.closePath()
        context.fillPath()
        context.addPath(line)
        context.strokePath()
      }
      context.endTransparencyLayer()
      return true
    }
    image.isTemplate = true
    return image
  }()

  private func drawValue(_ metric: Preferences.Metric, in rect: NSRect) {
    let usage: Double?
    switch metric {
    case .cpu: usage = snapshot.cpu
    case .gpu: usage = snapshot.gpu
    case .ram: usage = snapshot.ram
    }
    let percent = usage.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
    drawCell(label: metric.rawValue.uppercased(), value: percent, in: rect)
  }

  private func drawCell(label: String, value: String, in rect: NSRect) {
    let labelAttrs: [NSAttributedString.Key: Any] = [
      .font: labelFont,
      .foregroundColor: NSColor.labelColor,
    ]
    let labelAS = NSAttributedString(string: label, attributes: labelAttrs)
    let labelSize = labelAS.size()

    let valueAttrs: [NSAttributedString.Key: Any] = [
      .font: Self.valueFont,
      .foregroundColor: label == "RAM" ? MemoryPressure.usageColor(snapshot.memory.pressure) : NSColor.labelColor,
    ]
    let valueAS = NSAttributedString(string: value, attributes: valueAttrs)
    let valueSize = valueAS.size()

    let spacing: CGFloat = 0
    let totalHeight = labelSize.height + spacing + valueSize.height
    let originY = (rect.height - totalHeight) / 2

    let labelRect = NSRect(
      x: rect.midX - labelSize.width / 2,
      y: originY + valueSize.height + spacing,
      width: labelSize.width,
      height: labelSize.height
    )
    labelAS.draw(in: labelRect)

    let valueRect = NSRect(
      x: rect.midX - valueSize.width / 2,
      y: originY,
      width: valueSize.width,
      height: valueSize.height
    )
    valueAS.draw(in: valueRect)
  }
}

extension MemoryPressure {
  // Only the current OS pressure signal affects the RAM percentage tint.
  static func usageColor(_ level: MemoryPressure?) -> NSColor {
    switch level {
    case .warning: return warningText
    case .critical: return criticalText
    case .normal, nil: return .labelColor
    }
  }

  // Darken yellow and red on light surfaces to keep the digits legible.
  private static let warningText = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      ? .systemYellow : NSColor(srgbRed: 0.48, green: 0.36, blue: 0, alpha: 1)
  }
  private static let criticalText = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      ? NSColor(srgbRed: 1, green: 0.48, blue: 0.46, alpha: 1)
      : NSColor(srgbRed: 0.72, green: 0.08, blue: 0.08, alpha: 1)
  }
}
