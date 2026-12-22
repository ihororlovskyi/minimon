import AppKit
import XCTest
@testable import minimon

final class AboutInfoTests: XCTestCase {
  @MainActor
  func testNativeAboutPanelWiringAndAccessibility() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = StatusBarController(preferences: Preferences(defaults: defaults)) { _ in }
    let menu = controller.menu
    let about = try XCTUnwrap(menu.item(withTitle: AboutInfo.title(locale: AboutInfo.menuLocale())))
    let version = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    XCTAssertTrue(about.accessibilityLabel()?.hasPrefix(about.title + " v" + version) == true)
    XCTAssertNil(about.view)
    XCTAssertEqual(controller.versionLabel.stringValue, "v" + version)
    XCTAssertFalse(controller.versionLabel.isAccessibilityElement())
    XCTAssertNil(controller.versionLabel.hitTest(.zero))
    XCTAssertEqual(about.keyEquivalent, "")
    controller.menu(menu, willHighlight: about)
    XCTAssertEqual(controller.versionLabel.textColor, .selectedMenuItemTextColor)
    controller.menu(menu, willHighlight: nil)
    XCTAssertEqual(controller.versionLabel.textColor, .tertiaryLabelColor)
    XCTAssertFalse(about.hasSubmenu)
    XCTAssertTrue(about.isEnabled)
    XCTAssertTrue(about.target === controller)
    XCTAssertEqual(about.action, NSSelectorFromString("showAbout"))
    XCTAssertTrue(controller.responds(to: about.action))
    XCTAssertEqual(StatusBarController.repositoryURL.absoluteString, "https://github.com/ihororlovskyi/minimon")
    XCTAssertEqual(menu.item(withTitle: "Quit Minimon")?.keyEquivalent, "q")

    let info = ["CFBundleShortVersionString": version, AboutInfo.buildDateKey: "2026-12-21"]
    for (locale, date) in [(english, "21 Dec 2026"), (ukrainian, "21 груд. 2026")] {
      let options = StatusBarController.aboutOptions(info: info, locale: locale)
      XCTAssertEqual(options[.applicationName] as? String, "Minimon")
      XCTAssertEqual(options[.applicationVersion] as? String, "v" + version + "\n" + date)
      XCTAssertEqual(options[.version] as? String, "")
      let credits = try XCTUnwrap(options[.credits] as? NSAttributedString)
      let note = locale == ukrainian ? "Використовує системні API macOS" : "Uses macOS system APIs"
      XCTAssertEqual(credits.string, note + "\nGitHub")
      var linkRange = NSRange()
      XCTAssertNil(credits.attribute(.link, at: 0, effectiveRange: &linkRange))
      XCTAssertEqual(linkRange, NSRange(location: 0, length: note.utf16.count + 1))
      XCTAssertEqual((credits.attribute(.font, at: credits.length - 1, effectiveRange: nil) as? NSFont)?.pointSize, 11)
      XCTAssertEqual(credits.attribute(.link, at: credits.length - 1, effectiveRange: nil) as? URL,
                     StatusBarController.repositoryURL)
    }

    let index = menu.index(of: about)
    let previous = NSApp.windows.filter(\.isVisible)
    menu.performActionForItem(at: index)
    try await Task.sleep(for: .milliseconds(150))
    let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !previous.contains($0) && $0.canBecomeKey })
    menu.performActionForItem(at: index)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertTrue(panel.isVisible)
    func versionField(in view: NSView) -> NSTextField? {
      if let field = view as? NSTextField, field.stringValue.hasPrefix("v" + version) { return field }
      return view.subviews.lazy.compactMap { versionField(in: $0) }.first
    }
    let content = try XCTUnwrap(panel.contentView)
    let field = try XCTUnwrap(versionField(in: content))
    XCTAssertEqual(field.font?.pointSize, 10)
    XCTAssertGreaterThanOrEqual(field.bounds.height, field.fittingSize.height)
    XCTAssertEqual(NSApp.windows.filter { $0.isVisible && !previous.contains($0) && $0.canBecomeKey }.count, 1)
    try XCTUnwrap(panel.standardWindowButton(.closeButton)).performClick(nil)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertFalse(panel.isVisible)
    menu.performActionForItem(at: index)
    try await Task.sleep(for: .milliseconds(150))
    let reopened = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !previous.contains($0) && $0.canBecomeKey })
    XCTAssertTrue(reopened === panel)
    try XCTUnwrap(reopened.standardWindowButton(.closeButton)).performClick(nil)
    try await Task.sleep(for: .milliseconds(150))
  }

  func testPreferredLanguageChoosesSupportedMenuLocale() {
    XCTAssertEqual(AboutInfo.menuLocale(preferences: ["uk-UA", "en"]), ukrainian)
    XCTAssertEqual(AboutInfo.menuLocale(preferences: ["de", "uk"]), ukrainian)
    XCTAssertEqual(AboutInfo.menuLocale(preferences: ["en-GB", "uk"]), english)
    XCTAssertEqual(AboutInfo.menuLocale(preferences: ["de"]), english)
  }

  func testLocalizedAboutWithoutInventedDatesOrDuplicateVersions() {
    XCTAssertEqual(AboutInfo.title(locale: english), "About Minimon")
    XCTAssertEqual(AboutInfo.title(locale: ukrainian), "Про Minimon")
    XCTAssertEqual(AboutInfo.displayVersion(info: [:]), "")
    XCTAssertEqual(AboutInfo.versionBlock(info: ["CFBundleShortVersionString": "v0.0.7"], locale: english), "v0.0.7")
    XCTAssertEqual(AboutInfo.versionBlock(info: [AboutInfo.buildDateKey: "2026-12-21"], locale: english), "21 Dec 2026")
    let info = ["CFBundleShortVersionString": " v0.0.7 ", AboutInfo.buildDateKey: "2026-07-26"]
    XCTAssertEqual(AboutInfo.displayVersion(info: info), "v0.0.7")
    XCTAssertEqual(AboutInfo.dateLine(info: info, locale: ukrainian), "26 лип. 2026")
  }

  private let english = Locale(identifier: "en_US")
  private let ukrainian = Locale(identifier: "uk_UA")

  func testBuildStampIsNotAPublicationDate() {
    let info = [AboutInfo.buildDateKey: "2026-07-26"]
    XCTAssertEqual(AboutInfo.dateLine(info: info, locale: english), "26 Jul 2026")
    XCTAssertEqual(AboutInfo.dateLine(info: info, locale: ukrainian), "26 лип. 2026")
  }

  func testExplicitDistributionDateTakesPrecedence() {
    let info = [AboutInfo.buildDateKey: "2026-07-26", AboutInfo.distributionDateKey: "2026-08-01"]
    XCTAssertEqual(AboutInfo.dateLine(info: info, locale: english), "Released 1 Aug 2026")
    XCTAssertEqual(AboutInfo.dateLine(info: info, locale: ukrainian), "Випущено 1 серп. 2026")
  }

  func testNoFallbackToLegacyStampOrFileTime() {
    XCTAssertNil(AboutInfo.dateLine(info: [:], locale: english))
    XCTAssertNil(AboutInfo.dateLine(info: ["MinimonReleaseDate": "2026-07-26"], locale: english))
    for value in ["", "invalid", "2026-02-30", "2026-7-2", "2026-07-26T00:00:00Z"] {
      XCTAssertNil(AboutInfo.dateLine(info: [AboutInfo.buildDateKey: value], locale: english))
    }
  }

  func testInvalidDistributionDateStillAllowsVerifiedBuild() {
    let info = [AboutInfo.buildDateKey: "2024-02-29", AboutInfo.distributionDateKey: "2026-02-29"]
    XCTAssertEqual(AboutInfo.dateLine(info: info, locale: english), "29 Feb 2024")
  }
}
