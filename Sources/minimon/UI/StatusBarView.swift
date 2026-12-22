import AppKit

@MainActor
final class StatusBarView: NSView {
  static let cellWidth: CGFloat = 110.0 / 3.0
  static let preferredWidth: CGFloat = cellWidth * 3
  static let minimumWidth: CGFloat = 8

  private var snapshot = Snapshot(cpuUsage: nil, gpu: nil, ram: nil)
  private var visibility: MetricVisibility = .allOn
  private let labelFont = NSFont.systemFont(ofSize: 9, weight: .medium)
  private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

  private(set) var swapValue = "—"
  static func compactSwap(_ bytes: UInt64?) -> String {
    guard let bytes else { return "—" }
    // Match ByteCountFormatter's .memory units (2^30 bytes), rounding half up.
    let unit: UInt64 = 1 << 30
    let rounded = bytes / unit + (bytes % unit >= unit / 2 ? 1 : 0)
    return "\(rounded)GB"
  }

  private static func swapWidth(_ text: String) -> CGFloat {
    // Reserve space for ordinary changes in magnitude without moving the other cells.
    max(41, ceil((text as NSString).size(withAttributes: [.font: valueFont]).width) + 8)
  }

  override var intrinsicContentSize: NSSize {
    NSSize(width: Self.width(for: visibility, swap: swapValue), height: NSStatusBar.system.thickness)
  }

  static func width(for visibility: MetricVisibility, swap: String = "—") -> CGFloat {
    guard visibility.visibleCount > 0 else { return minimumWidth }
    let count = visibility.visibleCount - (visibility.swap ? 1 : 0)
    return cellWidth * CGFloat(count) + (visibility.swap ? swapWidth(swap) : 0)
  }

  func update(with snapshot: Snapshot) {
    if self.snapshot.memory.swapBytes != snapshot.memory.swapBytes {
      swapValue = Self.compactSwap(snapshot.memory.swapBytes)
      if visibility.swap { invalidateIntrinsicContentSize() }
    }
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

    let visibleCells: [(String, Double?)] = [
      ("CPU", snapshot.cpu, visibility.cpu),
      ("GPU", snapshot.gpu, visibility.gpu),
      ("RAM", snapshot.ram, visibility.ram),
    ].compactMap { $0.2 ? ($0.0, $0.1) : nil }

    let swapWidth = visibility.swap ? Self.swapWidth(swapValue) : 0
    let cellWidth = (bounds.width - swapWidth) / CGFloat(max(1, visibleCells.count))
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
    if visibility.swap {
      let frame = NSRect(x: bounds.width - swapWidth, y: 0, width: swapWidth, height: bounds.height)
      drawCell(label: "Swap", value: swapValue, in: frame)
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
