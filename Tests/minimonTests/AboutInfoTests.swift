import AppKit
import XCTest
@testable import minimon

final class AboutInfoTests: XCTestCase {
  private let english = Locale(identifier: "en_US")
  private let ukrainian = Locale(identifier: "uk_UA")
  private let release: [String: Any] = [
    "CFBundleShortVersionString": "0.0.11", AboutInfo.prereleaseKey: "rc1", AboutInfo.commitKey: "abc1234",
    AboutInfo.buildDateKey: "2026-12-04", "NSHumanReadableCopyright": "© 2026 Ihor Orlovskyi",
  ]

  func testVersionCommitAndDateComeFromTheBuild() {
    XCTAssertEqual(AboutInfo.displayVersion(info: release), "v0.0.11-rc1")
    XCTAssertEqual(AboutInfo.versionLine(info: release, locale: english), "Version 0.0.11-rc1 (abc1234)")
    XCTAssertEqual(AboutInfo.releasedLine(info: release, locale: english), "Released 04 Dec 2026")
    XCTAssertEqual(AboutInfo.releasedLine(info: release, locale: ukrainian), "Випущено 04 Dec 2026")
  }

  func testMissingKeysHideTheirPart() {
    let stable = ["CFBundleShortVersionString": " v0.0.11 "]
    XCTAssertEqual(AboutInfo.versionLine(info: stable, locale: english), "Version 0.0.11")
    XCTAssertEqual(AboutInfo.displayVersion(info: [:]), "")
    XCTAssertNil(AboutInfo.versionLine(info: [:], locale: english))
    XCTAssertNil(AboutInfo.releasedLine(info: [:], locale: english))
    XCTAssertNil(AboutInfo.releasedLine(info: ["MinimonBuildDate": "2026-07-26"], locale: english))
    for value in ["", "invalid", "2026-02-30", "2026-7-2", "2026-07-26T00:00:00Z"] {
      XCTAssertNil(AboutInfo.releasedLine(info: [AboutInfo.buildDateKey: value], locale: english))
    }
  }

  func testPreferredLanguageChoosesSupportedMenuLocale() {
    XCTAssertEqual(AboutInfo.menuLocale(preferences: ["uk-UA", "en"]), ukrainian)
    XCTAssertEqual(AboutInfo.menuLocale(preferences: ["de", "uk"]), ukrainian)
    XCTAssertEqual(AboutInfo.menuLocale(preferences: ["en-GB", "uk"]), english)
    XCTAssertEqual(AboutInfo.menuLocale(preferences: ["de"]), english)
    XCTAssertEqual(AboutInfo.title(locale: english), "About MiniMon")
    XCTAssertEqual(AboutInfo.title(locale: ukrainian), "Про MiniMon")
  }

  @MainActor
  func testAboutIsTheFirstRowAndOpensOneWindow() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var opened: [URL] = []
    let controller = StatusBarController(preferences: Preferences(defaults: defaults), locale: english,
      info: release, icon: { NSImage(size: NSSize(width: 96, height: 96)) }, open: { opened.append($0) }) { _ in }
    XCTAssertNil(controller.statusItem, "tests must not add a menu bar item")
    let menu = controller.menu
    let about = menu.items[0]
    XCTAssertEqual(about.title, "About MiniMon")
    XCTAssertEqual(about.accessibilityLabel(), "About MiniMon v0.0.11-rc1, Released 04 Dec 2026")
    XCTAssertTrue(menu.items[1].isSeparatorItem)
    XCTAssertEqual(controller.versionLabel.stringValue, "v0.0.11-rc1")
    XCTAssertFalse(controller.versionLabel.isAccessibilityElement())
    XCTAssertNil(controller.versionLabel.hitTest(.zero))
    controller.menu(menu, willHighlight: about)
    XCTAssertEqual(controller.versionLabel.textColor, .selectedMenuItemTextColor)
    controller.menu(menu, willHighlight: nil)
    XCTAssertEqual(controller.versionLabel.textColor, .tertiaryLabelColor)

    menu.performActionForItem(at: 0)
    let window = controller.aboutWindow.window
    defer { window.close() }
    XCTAssertTrue(window.isVisible)
    let content = try XCTUnwrap(window.contentView)
    let shown = texts(in: content)
    for line in ["MiniMon", "Version 0.0.11-rc1 (abc1234)", "Released 04 Dec 2026", "© 2026 Ihor Orlovskyi"] {
      XCTAssertTrue(shown.contains(line), line)
    }
    XCTAssertFalse(shown.contains { $0.contains("macOS system APIs") || $0.contains("License") })
    XCTAssertTrue(controller.aboutWindow.updateButton.isHidden)
    for entry in controller.aboutWindow.links { entry.button.performClick(nil) }
    XCTAssertEqual(opened.map(\.absoluteString), [
      "https://github.com/ihororlovskyi/minimon/releases",
      "https://github.com/ihororlovskyi/minimon",
      "https://github.com/ihororlovskyi/minimon/issues/new",
    ])
    window.performClose(nil)
    XCTAssertFalse(window.isVisible)
    menu.performActionForItem(at: 0)
    XCTAssertTrue(controller.aboutWindow.window === window)
    XCTAssertTrue(window.isVisible)
  }

  @MainActor
  private func texts(in view: NSView) -> [String] {
    let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
    return own + view.subviews.flatMap { texts(in: $0) }
  }
}
