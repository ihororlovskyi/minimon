import AppKit
import XCTest
@testable import minimon

@MainActor
final class UpdateCheckTests: XCTestCase {
  private func response(_ tag: String, draft: Bool = false, prerelease: Bool = false) -> Data {
    Data(#"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(prerelease),"html_url":"https://example.com"}"#.utf8)
  }

  func testNumericComparisonAndInvalidReleases() throws {
    XCTAssertEqual(try StableRelease.newerTag(data: response("v0.0.10"), current: "0.0.9"), "v0.0.10")
    XCTAssertEqual(try StableRelease.newerTag(data: response("1.0.0"), current: "0.12.99"), "1.0.0")
    XCTAssertNil(try StableRelease.newerTag(data: response("v0.0.9"), current: "0.0.10"))
    XCTAssertNil(try StableRelease.newerTag(data: response("v0.0.7"), current: "0.0.7"))
    for data in [Data(), response("v1.0.0", draft: true), response("v1.0.0", prerelease: true),
                 response("v1.0.0-beta"), response("v1.0.0/other"), response("1..3")] {
      XCTAssertThrowsError(try StableRelease.newerTag(data: data, current: "0.0.7"))
    }
    XCTAssertThrowsError(try StableRelease.newerTag(data: response("v1.0.0"), current: ""))
  }

  func testMenuIsManualAsynchronousAndRequiresSeparateOpenAction() async throws {
    for uk in [false, true] {
      let suite = UUID().uuidString
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let newer = response("v0.0.10")
      var results: [Data?] = [newer, newer, response("v0.0.7"), response("0.0.6"), nil, Data()]
      var alerts: [NSAlert] = []
      var opened: [URL] = []
      let check = UpdateCheck(current: "0.0.7", fetch: {
        await Task.yield()
        guard let next = results.removeFirst() else { throw URLError(.timedOut) }
        return next
      }, present: { alert in
        alerts.append(alert)
        return alerts.count == 2 ? .alertSecondButtonReturn : .alertFirstButtonReturn
      }, open: { opened.append($0) })
      let controller = StatusBarController(preferences: Preferences(defaults: defaults),
        locale: Locale(identifier: uk ? "uk_UA" : "en_US"), updateCheck: check) { _ in }
      let menu = controller.menu
      let title = uk ? "Перевірити наявність оновлень…" : "Check for Updates…"
      let item = try XCTUnwrap(menu.item(withTitle: title))
      let index = menu.index(of: item)
      menu.update()
      XCTAssertEqual(results.count, 6)
      XCTAssertNil(check.task)
      XCTAssertNil(item.submenu)
      XCTAssertTrue(item.isEnabled)
      for i in 0..<6 {
        menu.performActionForItem(at: index)
        let pending = try XCTUnwrap(check.task)
        XCTAssertEqual(alerts.count, i)
        XCTAssertFalse(check.validateMenuItem(item))
        menu.performActionForItem(at: index)
        await pending.value
        XCTAssertEqual(results.count, 5 - i)
        XCTAssertEqual(alerts.count, i + 1)
        XCTAssertEqual(item.title, title)
        XCTAssertTrue(check.validateMenuItem(item))
        let alert = try XCTUnwrap(alerts.last)
        XCTAssertEqual(alert.buttons.count, i < 2 ? 2 : 1)
        if i < 2 {
          XCTAssertEqual(alert.messageText, uk ? "Доступне оновлення Minimon" : "Minimon Update Available")
          XCTAssertTrue(alert.informativeText.contains("v0.0.10"))
          XCTAssertTrue(alert.informativeText.contains("0.0.7"))
          XCTAssertEqual(alert.buttons.last?.title, uk ? "Відкрити реліз на GitHub" : "View Release on GitHub")
        } else if i < 4 {
          XCTAssertEqual(alert.messageText, uk ? "Версія Minimon актуальна" : "Minimon Is Up to Date")
        } else {
          XCTAssertEqual(alert.messageText, uk ? "Не вдалося перевірити оновлення" : "Unable to Check for Updates")
        }
        XCTAssertEqual(opened.map(\.absoluteString), i == 0 ? [] : ["https://github.com/ihororlovskyi/minimon/releases/tag/v0.0.10"])
      }
    }
  }
}
