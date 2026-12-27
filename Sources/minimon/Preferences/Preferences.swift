import Foundation
import Combine

/// What a metric draws in the menu bar.
enum MenuBarMode: String, CaseIterable, Sendable {
  case off, value, chart
}

struct MenuBarCells: Equatable, Sendable {
  var cpu: MenuBarMode
  var gpu: MenuBarMode
  var ram: MenuBarMode

  static let defaults = MenuBarCells(cpu: .value, gpu: .value, ram: .off)
  static let hidden = MenuBarCells(cpu: .off, gpu: .off, ram: .off)

  subscript(metric: Preferences.Metric) -> MenuBarMode {
    get {
      switch metric {
      case .cpu: return cpu
      case .gpu: return gpu
      case .ram: return ram
      }
    }
    set {
      switch metric {
      case .cpu: cpu = newValue
      case .gpu: gpu = newValue
      case .ram: ram = newValue
      }
    }
  }

  /// The metrics that take up space, in their fixed order.
  var visible: [Preferences.Metric] {
    Preferences.Metric.allCases.filter { self[$0] != .off }
  }
}

final class Preferences {
  static let refreshIntervalKey = "minimon.refreshIntervalSeconds"
  static let allowedIntervals: [Double] = [0.5, 1, 2, 5]
  static let defaultInterval: Double = 1

  static let chartMinutesKey = "minimon.chartMinutes"
  static let allowedChartMinutes = [5, 10, 15, 20, 30, 60]

  /// Visibility and the common style up to 0.0.11-rc3, read once by `migrateMenuBarCells`.
  static let menuBarStyleKey = "minimon.menuBarStyle"
  static let showCPUKey = "minimon.show.cpu"
  static let showGPUKey = "minimon.show.gpu"
  static let showRAMKey = "minimon.show.ram"

  /// Settings domain of releases shipped under the previous name (bundle id
  /// `com.ihororlovskyi.sysbar`), read once to carry the user's choices over.
  static let legacyDomain = "com.ihororlovskyi.sysbar"
  static let legacyMigrationDoneKey = "minimon.legacySettingsMigrated"
  static let legacyKeyMap: [(old: String, new: String)] = [
    ("sysbar.refreshIntervalSeconds", refreshIntervalKey),
    ("sysbar.show.cpu", showCPUKey),
    ("sysbar.show.gpu", showGPUKey),
    ("sysbar.show.ram", showRAMKey),
  ]

  private let defaults: UserDefaults
  private let intervalSubject: CurrentValueSubject<Double, Never>
  private(set) var menuBarCells: MenuBarCells

  init(defaults: UserDefaults = .standard, legacyDefaults: UserDefaults? = nil) {
    self.defaults = defaults
    Self.migrateLegacySettings(from: legacyDefaults, to: defaults)

    let initialInterval = Self.loadInterval(defaults: defaults)
    self.intervalSubject = CurrentValueSubject(initialInterval)
    self.menuBarCells = Self.migrateMenuBarCells(in: defaults)
  }

  var refreshIntervalSeconds: Double {
    get { intervalSubject.value }
    set {
      let value = Self.isAllowed(newValue) ? newValue : Self.defaultInterval
      defaults.set(value, forKey: Self.refreshIntervalKey)
      intervalSubject.send(value)
    }
  }

  var refreshIntervalSecondsPublisher: AnyPublisher<Double, Never> {
    intervalSubject.eraseToAnyPublisher()
  }

  static func menuBarKey(_ metric: Metric) -> String { "minimon.menuBar.\(metric.rawValue)" }

  func setMenuBarMode(_ mode: MenuBarMode, for metric: Metric) {
    menuBarCells[metric] = mode
    defaults.set(mode.rawValue, forKey: Self.menuBarKey(metric))
  }

  /// Switched off, the app takes no readings and keeps every other setting.
  var isEnabled: Bool {
    get { defaults.object(forKey: "minimon.enabled") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "minimon.enabled") }
  }

  var showInDock: Bool {
    get { defaults.bool(forKey: "minimon.showInDock") }
    set { defaults.set(newValue, forKey: "minimon.showInDock") }
  }

  var chartMinutes: Int {
    get {
      let minutes = defaults.integer(forKey: Self.chartMinutesKey)
      return Self.allowedChartMinutes.contains(minutes) ? minutes : 5
    }
    set { defaults.set(newValue, forKey: Self.chartMinutesKey) }
  }

  var dockMetric: DockMetric {
    get { defaults.string(forKey: "minimon.dockMetric").flatMap(DockMetric.init(rawValue:)) ?? .cpu }
    set { defaults.set(newValue.rawValue, forKey: "minimon.dockMetric") }
  }

  enum Metric: String, CaseIterable {
    case cpu, gpu, ram
  }

  enum DockMetric: String, CaseIterable {
    case cpu, gpu, ram, all

    var metrics: [Metric] { Metric(rawValue: rawValue).map { [$0] } ?? Metric.allCases }
  }

  /// Copies settings saved under the previous name into `defaults` once.
  /// Keys already present in `defaults` win; the legacy domain is left untouched.
  static func migrateLegacySettings(from legacy: UserDefaults?, to defaults: UserDefaults) {
    guard let legacy, !defaults.bool(forKey: legacyMigrationDoneKey) else { return }
    for (old, new) in legacyKeyMap where defaults.object(forKey: new) == nil {
      if let value = legacy.object(forKey: old) {
        defaults.set(value, forKey: new)
      }
    }
    defaults.set(true, forKey: legacyMigrationDoneKey)
  }

  /// Loads the mode of every metric. A metric without one gets it from the older
  /// visibility and style settings, which stay untouched, and keeps it from then on.
  private static func migrateMenuBarCells(in defaults: UserDefaults) -> MenuBarCells {
    let shown: [(metric: Metric, visible: Bool)] = [
      (.cpu, loadFlag(defaults: defaults, key: showCPUKey, default: true)),
      (.gpu, loadFlag(defaults: defaults, key: showGPUKey, default: true)),
      (.ram, loadFlag(defaults: defaults, key: showRAMKey, default: false)),
    ]
    // The older settings could not hide everything and showed the defaults instead.
    let allHidden = !shown.contains { $0.visible }
    let mode: MenuBarMode = defaults.string(forKey: menuBarStyleKey) == "charts" ? .chart : .value
    var cells = MenuBarCells.defaults
    for (metric, visible) in shown {
      let key = menuBarKey(metric)
      if let saved = defaults.string(forKey: key).flatMap(MenuBarMode.init(rawValue:)) {
        cells[metric] = saved
        continue
      }
      let wasVisible = allHidden ? MenuBarCells.defaults[metric] != .off : visible
      cells[metric] = wasVisible ? mode : .off
      defaults.set(cells[metric].rawValue, forKey: key)
    }
    return cells
  }

  private static func isAllowed(_ value: Double) -> Bool {
    allowedIntervals.contains(value)
  }

  private static func loadInterval(defaults: UserDefaults) -> Double {
    if let raw = defaults.object(forKey: refreshIntervalKey) as? Double, isAllowed(raw) {
      return raw
    }
    return defaultInterval
  }

  private static func loadFlag(defaults: UserDefaults, key: String, default fallback: Bool) -> Bool {
    if defaults.object(forKey: key) == nil { return fallback }
    return defaults.bool(forKey: key)
  }
}
