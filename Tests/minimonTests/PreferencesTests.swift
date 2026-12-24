import XCTest
import Combine
@testable import minimon

final class PreferencesTests: XCTestCase {
  private var defaults: UserDefaults!
  private var suiteName: String!
  private var cancellables: Set<AnyCancellable> = []

  override func setUp() {
    suiteName = "minimon-tests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)!
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suiteName)
    cancellables.removeAll()
  }

  func test_defaultIsOneSecondWhenKeyMissing() {
    let prefs = Preferences(defaults: defaults)
    XCTAssertEqual(prefs.refreshIntervalSeconds, 1)
  }

  func test_writeAndReadRoundTrip() {
    let prefs = Preferences(defaults: defaults)
    prefs.refreshIntervalSeconds = 2
    XCTAssertEqual(prefs.refreshIntervalSeconds, 2)

    let prefs2 = Preferences(defaults: defaults)
    XCTAssertEqual(prefs2.refreshIntervalSeconds, 2)
  }

  func test_allowsHalfSecondAndFiveSeconds() {
    let prefs = Preferences(defaults: defaults)
    prefs.refreshIntervalSeconds = 0.5
    XCTAssertEqual(prefs.refreshIntervalSeconds, 0.5)
    prefs.refreshIntervalSeconds = 5
    XCTAssertEqual(prefs.refreshIntervalSeconds, 5)

    let prefs2 = Preferences(defaults: defaults)
    XCTAssertEqual(prefs2.refreshIntervalSeconds, 5)
  }

  func test_invalidValuesFallBackToOne() {
    defaults.set(0.0, forKey: Preferences.refreshIntervalKey)
    XCTAssertEqual(Preferences(defaults: defaults).refreshIntervalSeconds, 1)

    defaults.set(3.0, forKey: Preferences.refreshIntervalKey)
    XCTAssertEqual(Preferences(defaults: defaults).refreshIntervalSeconds, 1)

    defaults.set(-5.0, forKey: Preferences.refreshIntervalKey)
    XCTAssertEqual(Preferences(defaults: defaults).refreshIntervalSeconds, 1)
  }

  func test_publisherEmitsOnChange() {
    let prefs = Preferences(defaults: defaults)
    let exp = expectation(description: "publisher fired")
    var received: [Double] = []

    prefs.refreshIntervalSecondsPublisher
      .dropFirst() // drop initial value
      .sink { value in
        received.append(value)
        if received == [2] { exp.fulfill() }
      }
      .store(in: &cancellables)

    prefs.refreshIntervalSeconds = 2
    wait(for: [exp], timeout: 1.0)
    XCTAssertEqual(received, [2])
  }

  func test_newInstallShowsCPUAndGPUValues() {
    XCTAssertEqual(Preferences(defaults: defaults).menuBarCells, MenuBarCells(cpu: .value, gpu: .value, ram: .off))
  }

  func test_everyMenuBarCombinationSurvivesARestart() {
    for cpu in MenuBarMode.allCases {
      for gpu in MenuBarMode.allCases {
        for ram in MenuBarMode.allCases {
          let prefs = Preferences(defaults: defaults)
          prefs.setMenuBarMode(cpu, for: .cpu)
          prefs.setMenuBarMode(gpu, for: .gpu)
          prefs.setMenuBarMode(ram, for: .ram)
          let expected = MenuBarCells(cpu: cpu, gpu: gpu, ram: ram)
          XCTAssertEqual(prefs.menuBarCells, expected)
          XCTAssertEqual(Preferences(defaults: defaults).menuBarCells, expected)
        }
      }
    }
  }

  func test_olderVisibilityAndStyleBecomeModes() {
    let styles: [(String?, MenuBarMode)] = [(nil, .value), ("values", .value), ("charts", .chart)]
    for (style, mode) in styles {
      for mask in 1..<8 {
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(style, forKey: Preferences.menuBarStyleKey)
        defaults.set(mask & 1 != 0, forKey: Preferences.showCPUKey)
        defaults.set(mask & 2 != 0, forKey: Preferences.showGPUKey)
        defaults.set(mask & 4 != 0, forKey: Preferences.showRAMKey)
        XCTAssertEqual(Preferences(defaults: defaults).menuBarCells,
                       MenuBarCells(cpu: mask & 1 != 0 ? mode : .off, gpu: mask & 2 != 0 ? mode : .off,
                                    ram: mask & 4 != 0 ? mode : .off), "\(style ?? "no style") \(mask)")
      }
    }
  }

  func test_olderStyleAloneAppliesToTheDefaultMetrics() {
    defaults.set("charts", forKey: Preferences.menuBarStyleKey)
    XCTAssertEqual(Preferences(defaults: defaults).menuBarCells, MenuBarCells(cpu: .chart, gpu: .chart, ram: .off))
  }

  func test_olderAllHiddenStateKeepsShowingTheDefaults() {
    for key in [Preferences.showCPUKey, Preferences.showGPUKey, Preferences.showRAMKey] {
      defaults.set(false, forKey: key)
    }
    XCTAssertEqual(Preferences(defaults: defaults).menuBarCells, .defaults)
  }

  func test_migrationNeverOverwritesSavedModes() {
    defaults.set("charts", forKey: Preferences.menuBarStyleKey)
    defaults.set(true, forKey: Preferences.showRAMKey)
    defaults.set("off", forKey: Preferences.menuBarKey(.cpu))
    let expected = MenuBarCells(cpu: .off, gpu: .chart, ram: .chart)
    XCTAssertEqual(Preferences(defaults: defaults).menuBarCells, expected)

    // The older keys have no effect after the first launch.
    defaults.set("values", forKey: Preferences.menuBarStyleKey)
    defaults.set(false, forKey: Preferences.showRAMKey)
    XCTAssertEqual(Preferences(defaults: defaults).menuBarCells, expected)
  }

  func test_legacySettingsAreMigratedOnce() {
    let legacyName = "minimon-legacy-tests-\(UUID().uuidString)"
    let legacy = UserDefaults(suiteName: legacyName)!
    defer { legacy.removePersistentDomain(forName: legacyName) }
    legacy.set(5.0, forKey: "sysbar.refreshIntervalSeconds")
    legacy.set(false, forKey: "sysbar.show.gpu")
    legacy.set(true, forKey: "sysbar.show.ram")

    let prefs = Preferences(defaults: defaults, legacyDefaults: legacy)
    XCTAssertEqual(prefs.refreshIntervalSeconds, 5)
    XCTAssertEqual(prefs.menuBarCells, MenuBarCells(cpu: .value, gpu: .off, ram: .value))
    XCTAssertTrue(defaults.bool(forKey: Preferences.legacyMigrationDoneKey))

    // Later changes in the new domain are not overwritten by a second launch.
    prefs.refreshIntervalSeconds = 2
    legacy.set(0.5, forKey: "sysbar.refreshIntervalSeconds")
    XCTAssertEqual(Preferences(defaults: defaults, legacyDefaults: legacy).refreshIntervalSeconds, 2)
  }

  func test_legacyMigrationKeepsExistingNewValues() {
    let legacyName = "minimon-legacy-tests-\(UUID().uuidString)"
    let legacy = UserDefaults(suiteName: legacyName)!
    defer { legacy.removePersistentDomain(forName: legacyName) }
    legacy.set(5.0, forKey: "sysbar.refreshIntervalSeconds")
    defaults.set(0.5, forKey: Preferences.refreshIntervalKey)

    XCTAssertEqual(Preferences(defaults: defaults, legacyDefaults: legacy).refreshIntervalSeconds, 0.5)
  }

  func test_noLegacyDomainKeepsDefaults() {
    let prefs = Preferences(defaults: defaults, legacyDefaults: nil)
    XCTAssertEqual(prefs.refreshIntervalSeconds, 1)
    XCTAssertEqual(prefs.menuBarCells, .defaults)
  }
}
