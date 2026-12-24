import AppKit

@MainActor
final class LoadHistoryView: NSView {
  private(set) var history = LoadHistory()
  // A disabled layout anchor keeps the native rows aligned with the history axis.
  init() {
    super.init(frame: NSRect(x: 0, y: 0, width: MenuValueColumn.minimumWidth, height: 1))
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { nil }

  func update(_ sample: Snapshot) {
    history.record(sample, at: Date.timeIntervalSinceReferenceDate)
  }

  // The native title column includes the widest chart label (RAM).
  static let titleEnd: CGFloat = 53.5
  static let gutter: CGFloat = 8
  static let chartStart = titleEnd + gutter
  static let segmentPitch: CGFloat = 2
  static let chartHeight: CGFloat = 20
  static let chartEnd = chartStart + CGFloat(LoadHistory.count) * segmentPitch

  static func chartRect(in bounds: NSRect, scale: CGFloat) -> NSRect {
    NSRect(x: (chartStart * scale).rounded() / scale, y: bounds.midY - chartHeight / 2,
           width: chartEnd - chartStart, height: chartHeight)
  }
}

@MainActor
enum MenuValueColumn {
  static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

  static let minimumWidth: CGFloat = 235
  static let start = LoadHistoryView.chartEnd + 1
  static let trailingInset: CGFloat = 13

  static func width(for values: [String]) -> CGFloat {
    let widest = values.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
    return max(minimumWidth, start + ceil(widest) + trailingInset)
  }

  static func rect(in bounds: NSRect, spansChart: Bool = false) -> NSRect {
    let start = spansChart ? LoadHistoryView.chartStart : Self.start
    return NSRect(x: start, y: floor(bounds.midY - 9), width: max(0, bounds.maxX - start - trailingInset), height: 17)
  }

  static func draw(_ value: String, in bounds: NSRect, highlighted: Bool, spansChart: Bool = false, color: NSColor = .labelColor) {
    let style = NSMutableParagraphStyle()
    style.alignment = .right
    style.lineBreakMode = .byClipping
    // Keep the metric axis independent of long localized commands and missing labels.
    var area = bounds
    if spansChart || value.hasSuffix("%") { area.size.width = min(bounds.width, minimumWidth) }
    let column = rect(in: area, spansChart: spansChart)
    // A reading may become unavailable during menu tracking, when width is fixed.
    let fits = (value as NSString).size(withAttributes: [.font: font]).width <= column.width
    ((fits ? value : "—") as NSString).draw(in: column, withAttributes: [
      .paragraphStyle: style, .font: font,
      .foregroundColor: highlighted ? NSColor.selectedMenuItemTextColor : color,
    ])
  }
}

/// An informational menu row. AppKit grays the title of a disabled native item,
/// so the row draws its own, at the inset of the native titles, and cannot be selected.
@MainActor
class MenuReadingView: NSView {
  static let titleInset: CGFloat = 14
  static let rowHeight: CGFloat = 22

  var title = "" { didSet { needsDisplay = true } }

  init() {
    super.init(frame: NSRect(x: 0, y: 0, width: MenuValueColumn.minimumWidth, height: Self.rowHeight))
    autoresizingMask = .width
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
  }

  required init?(coder: NSCoder) { nil }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    let text = NSAttributedString(string: title, attributes: [
      .font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor,
    ])
    text.draw(at: NSPoint(x: Self.titleInset, y: floor(bounds.midY - text.size().height / 2)))
  }
}

@MainActor
final class SwapReadingView: MenuReadingView {
  private(set) var value = "Unavailable"
  // Keep the original localized value for accessibility and the status item.
  static func displayValue(_ value: String) -> String {
    value.replacingOccurrences(of: #"(?<=\d)\h+(?=(?:GB|ГБ)$)"#, with: "", options: .regularExpression)
  }

  private static let formatter: ByteCountFormatter = {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .memory
    formatter.allowsNonnumericFormatting = false
    return formatter
  }()

  func update(bytes: UInt64?, unavailable: String) {
    value = bytes.map { Self.formatter.string(fromByteCount: Int64(clamping: $0)) } ?? unavailable
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    // Swap has no graph, so its complete localized amount can extend left.
    MenuValueColumn.draw(Self.displayValue(value), in: bounds, highlighted: false, spansChart: true)
  }
}

@MainActor
final class UptimeReadingView: MenuReadingView {
  private(set) var value = ""

  static func format(_ seconds: TimeInterval, locale: Locale) -> String {
    let formatter = DateComponentsFormatter()
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = locale
    formatter.calendar = calendar
    formatter.allowedUnits = [.day, .hour, .minute]
    formatter.unitsStyle = .abbreviated
    formatter.maximumUnitCount = 2
    // Round down: the formatter would otherwise turn 1 d 23 h 59 min into 2 days.
    let unit: TimeInterval = seconds < 86_400 ? 60 : 3_600
    return formatter.string(from: (seconds / unit).rounded(.down) * unit) ?? "—"
  }

  func update(_ text: String) {
    guard value != text else { return }
    value = text
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    MenuValueColumn.draw(value, in: bounds, highlighted: false, spansChart: true)
  }
}

@MainActor
final class MetricReadingView: MenuReadingView {
  let metric: Preferences.Metric
  private(set) var value = "Unavailable"
  private(set) var slots: [LoadHistory.Slot] = []
  private(set) var valueColor = NSColor.labelColor

  init(_ metric: Preferences.Metric) {
    self.metric = metric
    super.init()
  }

  required init?(coder: NSCoder) { nil }

  func update(value: String, slots: [LoadHistory.Slot], pressure: MemoryPressure? = nil) {
    self.value = value
    valueColor = metric == .ram ? MemoryPressure.usageColor(pressure) : .labelColor
    self.slots = slots
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    MenuValueColumn.draw(value, in: bounds, highlighted: false, color: valueColor)
    let scale = max(1, abs(NSGraphicsContext.current?.cgContext.ctm.a ?? 1))
    let chart = LoadHistoryView.chartRect(in: bounds, scale: scale)
    HistoryChart.draw(metric, slots: slots, in: chart, pixel: 1 / scale)
  }
}
