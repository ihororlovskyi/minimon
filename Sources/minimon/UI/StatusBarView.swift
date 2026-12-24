import AppKit

@MainActor
final class StatusBarView: NSView {
  static let cellWidth: CGFloat = 110.0 / 3.0
  static let preferredWidth: CGFloat = cellWidth * 3
  // Three charts stay narrow enough to fit beside the notch.
  static let chartWidth: CGFloat = 28
  static let minimumWidth: CGFloat = 8

  private var snapshot = Snapshot(cpuUsage: nil, gpu: nil, ram: nil)
  private var visibility: MetricVisibility = .allOn
  private(set) var style = Preferences.MenuBarStyle.values
  private(set) var slots: [LoadHistory.Slot] = []
  private let labelFont = NSFont.systemFont(ofSize: 9, weight: .medium)
  private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

  override var intrinsicContentSize: NSSize {
    NSSize(width: Self.width(for: visibility, style: style), height: NSStatusBar.system.thickness)
  }

  static func width(for visibility: MetricVisibility, style: Preferences.MenuBarStyle = .values) -> CGFloat {
    guard visibility.visibleCount > 0 else { return minimumWidth }
    return (style == .charts ? chartWidth : cellWidth) * CGFloat(visibility.visibleCount)
  }

  func update(style: Preferences.MenuBarStyle) {
    self.style = style
    invalidateIntrinsicContentSize()
    needsDisplay = true
  }

  func update(slots: [LoadHistory.Slot]) {
    self.slots = slots
    if style == .charts { needsDisplay = true }
  }

  /// Constraints follow the host at any later size; a copied frame can go stale.
  func pin(to host: NSView) {
    translatesAutoresizingMaskIntoConstraints = false
    // The host decides the size. The intrinsic width must never hold an old one.
    for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
      setContentCompressionResistancePriority(.init(1), for: axis)
      setContentHuggingPriority(.init(1), for: axis)
    }
    host.addSubview(self)
    NSLayoutConstraint.activate([
      leadingAnchor.constraint(equalTo: host.leadingAnchor),
      trailingAnchor.constraint(equalTo: host.trailingAnchor),
      topAnchor.constraint(equalTo: host.topAnchor),
      bottomAnchor.constraint(equalTo: host.bottomAnchor),
    ])
  }

  func update(with snapshot: Snapshot) {
    self.snapshot = snapshot
    needsDisplay = true
  }

  func update(visibility: MetricVisibility) {
    self.visibility = visibility
    invalidateIntrinsicContentSize()
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    if style == .charts {
      drawCharts()
      return
    }

    let visibleCells: [(String, Double?)] = [
      ("CPU", snapshot.cpu, visibility.cpu),
      ("GPU", snapshot.gpu, visibility.gpu),
      ("RAM", snapshot.ram, visibility.ram),
    ].compactMap { $0.2 ? ($0.0, $0.1) : nil }

    let cellWidth = bounds.width / CGFloat(max(1, visibleCells.count))
    for (index, cell) in visibleCells.enumerated() {
      let frame = NSRect(
        x: CGFloat(index) * cellWidth,
        y: 0,
        width: cellWidth,
        height: bounds.height
      )
      let percent = cell.1.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
      drawCell(label: cell.0, value: percent, in: frame)
    }
  }

  /// Live history edge to edge, with only a one-pixel line between neighbours.
  private func drawCharts() {
    let shown = [visibility.cpu, visibility.gpu, visibility.ram]
    let metrics = zip(Preferences.Metric.allCases, shown).filter { $0.1 }.map { $0.0 }
    guard !metrics.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
    let pixel = 1 / max(1, abs(context.ctm.a))
    func edge(_ index: Int) -> CGFloat {
      (bounds.width * CGFloat(index) / CGFloat(metrics.count) / pixel).rounded() * pixel
    }
    for (index, metric) in metrics.enumerated() {
      let chart = NSRect(x: edge(index), y: 0, width: edge(index + 1) - edge(index), height: bounds.height)
      HistoryChart.draw(metric, slots: slots, in: chart, pixel: pixel)
      if index > 0 {
        HistoryChart.separator.setFill()
        NSRect(x: chart.minX, y: 0, width: pixel, height: bounds.height).fill()
      }
    }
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
