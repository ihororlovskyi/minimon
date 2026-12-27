import Foundation

enum MemoryPressure: UInt32, Sendable {
  // kern.memorystatus_vm_pressure_level returns Dispatch pressure flags.
  case normal = 1, warning = 2, critical = 4

  var label: String {
    switch self {
    case .normal: return "Normal"
    case .warning: return "Warning"
    case .critical: return "Critical"
    }
  }
}

struct MemorySample: Equatable, Sendable {
  var pressure: MemoryPressure?
  /// 0...1, the height of the memory pressure graph in Activity Monitor.
  var pressureAmount: Double?
  var swapBytes: UInt64?

  static func read() -> Self {
    var level: UInt32 = 0
    var available: UInt32 = 0
    var swap = xsw_usage()
    var levelSize = MemoryLayout.size(ofValue: level)
    var availableSize = MemoryLayout.size(ofValue: available)
    var swapSize = MemoryLayout.size(ofValue: swap)
    let hasLevel = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0) == 0
    let hasAvailable = sysctlbyname("kern.memorystatus_level", &available, &availableSize, nil, 0) == 0
    let hasSwap = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0
    return Self(
      pressure: hasLevel && levelSize == MemoryLayout<UInt32>.size ? MemoryPressure(rawValue: level) : nil,
      pressureAmount: hasAvailable && availableSize == MemoryLayout<UInt32>.size ? amount(availablePercent: available) : nil,
      swapBytes: hasSwap && swapSize == MemoryLayout<xsw_usage>.size ? swap.xsu_used : nil
    )
  }

  static func amount(availablePercent: UInt32) -> Double {
    Double(100 - min(100, availablePercent)) / 100
  }
}

/// Five-second peaks keep brief warnings visible across refresh rates.
/// Empty slots stay empty after sleep or when a driver omits its counters.
struct LoadHistory {
  struct Slot: Equatable {
    var pressure: MemoryPressure?
    var pressureAmount: Double?
    var cpuUsage: CPUUsage?
    var cpu: Double? { cpuUsage?.total }
    var gpu: Double?
    var ram: Double?

    mutating func keepPeaks(of other: Slot) {
      if let level = other.pressure, level.rawValue > (pressure?.rawValue ?? 0) { pressure = level }
      if let value = other.pressureAmount { pressureAmount = max(value, pressureAmount ?? value) }
      // Keep the entire winning sample. Independent maxima can exceed the actual peak.
      if let usage = other.cpuUsage, usage.total > (cpu ?? -1) { cpuUsage = usage }
      if let value = other.gpu { gpu = max(value, gpu ?? value) }
      if let value = other.ram { ram = max(value, ram ?? value) }
    }
  }

  /// Columns in every chart. A column covers as many seconds as the period has minutes.
  static let count = 60
  private static let slotSeconds = 5
  private static let capacity = Preferences.allowedChartMinutes.max()! * 60 / slotSeconds
  // Always record the longest period, so a longer chart shows past samples at once.
  private var recorded = Array(repeating: Slot(), count: capacity)
  private var lastBucket: Int?

  mutating func record(_ sample: Snapshot, at time: TimeInterval) {
    let bucket = Int(time / Double(Self.slotSeconds))
    if let previous = lastBucket, previous != bucket {
      let shift = bucket < previous ? Self.capacity : min(Self.capacity, bucket - previous)
      recorded.removeFirst(shift)
      recorded.append(contentsOf: repeatElement(Slot(), count: shift))
    }
    lastBucket = bucket
    recorded[Self.capacity - 1].keepPeaks(of: Slot(
      pressure: sample.memory.pressure, pressureAmount: sample.memory.pressureAmount,
      cpuUsage: sample.cpuUsage, gpu: sample.gpu, ram: sample.ram))
  }

  func columns(minutes: Int) -> [Slot] {
    let span = minutes / Self.slotSeconds
    var columns = Array(repeating: Slot(), count: Self.count)
    // Group by clock time. Peaks then move only when a new column starts.
    let newest = (lastBucket ?? 0) % span
    for (age, slot) in recorded.reversed().enumerated() {
      let column = Self.count - 1 - (age + span - 1 - newest) / span
      guard column >= 0 else { break }
      columns[column].keepPeaks(of: slot)
    }
    return columns
  }
}
