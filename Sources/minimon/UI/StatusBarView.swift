import AppKit

@MainActor
final class StatusBarView: NSView {
  /// Charts are this tall, so the system highlight shows 1.5 pt above and below them.
  static let chartHeight: CGFloat = 22
  private static let chartRadius: CGFloat = 2
  /// A chart stops this far from a neighbor. The menu bar shows through the gap.
  static let chartGap: CGFloat = 2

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
    let height = min(Self.chartHeight, bounds.height)
    let block = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    func edge(_ index: Int) -> CGFloat {
      (bounds.width * CGFloat(index) / CGFloat(metrics.count) / pixel).rounded() * pixel
    }
    for (index, metric) in metrics.enumerated() {
      let cell = NSRect(x: edge(index), y: block.minY, width: edge(index + 1) - edge(index), height: height)
      guard cells[metric] == .chart else {
        drawValue(metric, in: cell)
        continue
      }
      let left = index == 0 ? 0 : Self.chartGap
      let right = index == metrics.count - 1 ? 0 : Self.chartGap
      let chart = NSRect(x: cell.minX + left, y: cell.minY, width: cell.width - left - right, height: height)
      context.saveGState()
      NSBezierPath(roundedRect: chart, xRadius: Self.chartRadius, yRadius: Self.chartRadius).addClip()
      HistoryChart.draw(metric, slots: slots, in: chart, pixel: pixel)
      context.restoreGState()
    }
  }

  /// Keeps the menu reachable while every metric is off: the chip with an M from the
  /// app icon, drawn as lines. The system tints the template.
  static let offIcon: NSImage = {
    let image = NSImage(size: NSSize(width: 22, height: 22), flipped: true) { _ in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
      context.setStrokeColor(.black)
      context.setLineCap(.round)
      context.setLineJoin(.round)
      context.addPath(CGPath(roundedRect: CGRect(x: 2.45, y: 2.45, width: 17.1, height: 17.1),
                             cornerWidth: 3.25, cornerHeight: 3.25, transform: nil))
      for pin in [6.192, 11, 15.808] as [CGFloat] {
        for end in [0.5, 19.5] as [CGFloat] {
          context.addLines(between: [point(pin, end), point(pin, end + 2)])
          context.addLines(between: [point(end, pin), point(end + 2, pin)])
        }
      }
      context.setLineWidth(1)
      context.strokePath()
      // The letter is a chart line, 15.2 x 9 pt with its stroke. AppIcon.svg has the same path.
      context.translateBy(x: 11, y: 11)
      context.move(to: point(-7, 0))
      context.addLine(to: point(-6.37, 0))
      context.addCurve(to: point(-5.53, 1.721), control1: point(-5.84, 0), control2: point(-6.15, 1.721))
      context.addCurve(to: point(-4.3, 3.9), control1: point(-4.73, 1.721), control2: point(-5.15, 3.9))
      context.addCurve(to: point(-3.59, 2.528), control1: point(-3.83, 3.9), control2: point(-3.76, 3.443))
      context.addLine(to: point(-2.47, -3.9))
      context.addLine(to: point(0, 0.834))
      context.addLine(to: point(2.47, -3.9))
      context.addLine(to: point(3.59, 2.528))
      context.addCurve(to: point(4.3, 3.9), control1: point(3.76, 3.443), control2: point(3.83, 3.9))
      context.addCurve(to: point(5.53, 1.721), control1: point(5.15, 3.9), control2: point(4.73, 1.721))
      context.addCurve(to: point(6.37, 0), control1: point(6.15, 1.721), control2: point(5.84, 0))
      context.addLine(to: point(7, 0))
      context.setLineWidth(1.2)
      context.strokePath()
      return true
    }
    image.isTemplate = true
    return image
  }()

  /// The same chip in gray, while the app is switched off: #919191 on white, #6c6c6c on black.
  static let disabledIcon: NSImage = {
    let image = NSImage(size: offIcon.size, flipped: false) { rect in
      offIcon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.43)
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
