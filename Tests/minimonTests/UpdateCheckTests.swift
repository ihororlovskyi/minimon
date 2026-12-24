import AppKit
import XCTest
@testable import minimon

@MainActor
final class UpdateCheckTests: XCTestCase {
  private func response(_ tag: String, draft: Bool = false, prerelease: Bool = false) -> Data {
    Data(#"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(prerelease),"html_url":"https://example.com"}"#.utf8)
  }

  /// Detection over a fake disk that holds exactly these files and their parents.
  private func detect(_ bundle: String, files: [String], links: Set<String> = []) -> UpdateMethod {
    var paths: Set<String> = []
    for file in files {
      var url = URL(fileURLWithPath: file)
      while url.path != "/" {
        paths.insert(url.path)
        url.deleteLastPathComponent()
      }
    }
    return UpdateMethod.detect(bundlePath: bundle, exists: { paths.contains($0) }, list: { folder in
      paths.filter { URL(fileURLWithPath: $0).deletingLastPathComponent().path == folder }
        .map { URL(fileURLWithPath: $0).lastPathComponent }
    }, isLink: { links.contains($0) })
  }

  func testNumericComparisonAndInvalidReleases() throws {
    func compare(_ tag: String, _ current: String, rc: Bool = false) throws -> StableRelease.Comparison {
      try StableRelease.compare(data: response(tag), current: current, isPrerelease: rc)
    }
    XCTAssertEqual(try compare("v0.0.10", "0.0.9"), .available("v0.0.10"))
    XCTAssertEqual(try compare("1.0.0", "0.12.99"), .available("v1.0.0"))
    XCTAssertEqual(try compare("v0.0.9", "0.0.10"), .ahead)
    XCTAssertEqual(try compare("v0.0.7", "0.0.7"), .current)
    // A release candidate is older than its own stable release, and newer than the one before.
    XCTAssertEqual(try compare("v0.0.11", "0.0.11", rc: true), .available("v0.0.11"))
    XCTAssertEqual(try compare("v0.0.10", "0.0.11", rc: true), .ahead)
    for data in [Data(), response("v1.0.0", draft: true), response("v1.0.0", prerelease: true),
                 response("v1.0.0-beta"), response("v1.0.0/other"), response("1..3")] {
      XCTAssertThrowsError(try StableRelease.compare(data: data, current: "0.0.7")) {
        XCTAssertEqual($0 as? UpdateFailure, .response)
      }
    }
    XCTAssertThrowsError(try StableRelease.compare(data: response("v1.0.0"), current: "")) {
      XCTAssertEqual($0 as? UpdateFailure, .version)
    }
  }

  func testHTTPAnswersAreClassified() throws {
    func failure(_ status: Int, url: URL = StableRelease.endpoint) -> UpdateFailure? {
      let answer = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
      do { try StableRelease.check(answer) } catch { return error as? UpdateFailure }
      return nil
    }
    XCTAssertNil(failure(200))
    XCTAssertEqual(failure(403), .limited)
    XCTAssertEqual(failure(429), .limited)
    XCTAssertEqual(failure(500), .response)
    XCTAssertEqual(failure(200, url: URL(string: "https://example.com")!), .response)
  }

  func testInstallMethodAndItsCommand() {
    func detect(_ path: String = "/Applications/MiniMon.app", _ files: [String] = []) -> UpdateMethod {
      self.detect(path, files: files)
    }
    for prefix in ["/opt/homebrew", "/usr/local"] {
      let room = prefix + "/Caskroom/minimon"
      let metadata = room + "/.metadata"
      for name in ["minimon.json", "minimon.rb"] {
        let caskfile = metadata + "/0.0.10/20261223022240.377/Casks/" + name
        XCTAssertEqual(detect("/Applications/MiniMon.app", [caskfile]), .homebrew(prefix))
        // Homebrew skips a linked cask folder, and install.sh refuses it.
        XCTAssertEqual(self.detect("/Applications/MiniMon.app", files: [caskfile], links: [room]), .unknown)
        XCTAssertEqual(self.detect("/Applications/MiniMon.app", files: [], links: [room]), .unknown)
      }
      // Leftovers without a caskfile: brew cannot upgrade and install.sh refuses.
      for leftover in [room + "/0.0.10", metadata + "/INSTALL_RECEIPT.json",
                       metadata + "/0.0.10/20261223022240.377/Casks/other.json"] {
        XCTAssertEqual(detect("/Applications/MiniMon.app", [leftover]), .unknown, leftover)
      }
      // Only the newest install counts, as in Homebrew.
      XCTAssertEqual(detect("/Applications/MiniMon.app", [
        metadata + "/0.0.9/20261101000000.000/Casks/minimon.json", metadata + "/0.0.10/20261223000000.000/Casks",
      ]), .unknown)
    }
    XCTAssertEqual(detect("/Applications/MiniMon.app", [
      "/opt/homebrew/Caskroom/minimon/0.0.10", "/usr/local/Caskroom/minimon/.metadata/0.0.10/1/Casks/minimon.rb",
    ]), .homebrew("/usr/local"))
    XCTAssertEqual(detect(), .installer)
    XCTAssertEqual(detect("/Applications/MiniMon.app", ["/opt/homebrew/Caskroom/sysbar/1"]), .unknown)
    XCTAssertEqual(detect("/Users/me/build/MiniMon.app", ["/opt/homebrew/Caskroom/minimon/x"]), .unknown)
    XCTAssertEqual(UpdateMethod.homebrew("/opt/homebrew").command,
                   "/opt/homebrew/bin/brew update && /opt/homebrew/bin/brew upgrade --cask minimon")
    XCTAssertEqual(UpdateMethod.homebrew("/usr/local").command,
                   "/usr/local/bin/brew update && /usr/local/bin/brew upgrade --cask minimon")
    XCTAssertTrue(UpdateMethod.installer.command?.hasSuffix("/main/install.sh | sh -s -- update") == true)
    XCTAssertNil(UpdateMethod.unknown.command)
    XCTAssertFalse([UpdateMethod.homebrew("/opt/homebrew"), .installer].contains { $0.command!.contains("\n") })
    XCTAssertTrue(TerminalLauncher.script.contains("newline NO"))
  }

  func testOneWindowShowsEveryStateAndNeverRunsTheCommand() async throws {
    var results: [Result<Data, UpdateFailure>] = [
      .success(response("v0.0.12")), .success(response("v0.0.12")),
      .success(response("v0.0.11")), .success(response("v0.0.10")),
      .failure(.offline), .failure(.limited), .success(Data()),
    ]
    var opened: [URL] = [], prepared: [String] = [], copied: [String] = []
    var presented: [NSWindow] = []
    var terminals = 0, canPrepare = true, requests = 0
    var focused: [String] = []
    let check = UpdateCheck(info: ["CFBundleShortVersionString": "0.0.11"], fetch: {
      requests += 1
      await Task.yield()
      return try results.removeFirst().get()
    }, open: { opened.append($0) }, present: { presented.append($0) }, method: .homebrew("/opt/homebrew"),
      prepare: { prepared.append($0); return canPrepare }, copy: { copied.append($0) },
      openTerminalApp: { terminals += 1; return "test.terminal" }, focusTerminal: { focused.append($0) },
      icon: { NSImage(size: NSSize(width: 80, height: 80)) })
    let item = check.item(ukrainian: false)
    XCTAssertEqual(item.title, "Check for Updates…")
    XCTAssertEqual(requests, 0, "no request without a click")

    func checkNow() async {
      _ = item.target?.perform(item.action, with: item)
      XCTAssertEqual(check.state, .checking)
      XCTAssertFalse(check.checkButton.isEnabled)
      XCTAssertFalse(check.releaseButton.isEnabled)
      XCTAssertEqual(check.status.stringValue, "Checking")
      await check.task?.value
      XCTAssertTrue(check.checkButton.isEnabled)
    }

    await checkNow()
    XCTAssertEqual(check.availableTag, "v0.0.12")
    XCTAssertEqual(check.status.stringValue, "Available")
    XCTAssertEqual(check.version.stringValue, "Installed version: v0.0.11")
    XCTAssertTrue(check.details.stringValue.hasPrefix("MiniMon v0.0.12 is ready to install."))
    XCTAssertEqual(check.command.stringValue, "/opt/homebrew/bin/brew update && /opt/homebrew/bin/brew upgrade --cask minimon")
    XCTAssertFalse(check.commandBox.isHidden)
    let row = try XCTUnwrap(check.releaseButton.superview as? NSStackView)
    XCTAssertEqual(row.arrangedSubviews.compactMap { ($0 as? NSButton)?.title },
                   ["View Release on GitHub", "Check for Updates", "Run in Terminal"])
    XCTAssertTrue([check.releaseButton, check.checkButton, check.runButton].allSatisfy { $0.keyEquivalent.isEmpty })
    XCTAssertTrue(prepared.isEmpty)
    check.releaseButton.performClick(nil)
    XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/ihororlovskyi/minimon/releases/tag/v0.0.12"])
    check.runButton.performClick(nil)
    await check.prepareTask?.value
    XCTAssertEqual(prepared, ["/opt/homebrew/bin/brew update && /opt/homebrew/bin/brew upgrade --cask minimon"])
    XCTAssertTrue(check.copyRow.isHidden)
    XCTAssertEqual(check.hint.stringValue, "The command is ready in the terminal. Press Return there to run it.")
    // Clicking again only brings that terminal forward, also after reopening the window.
    check.runButton.performClick(nil)
    check.show()
    check.runButton.performClick(nil)
    XCTAssertNil(check.prepareTask)
    XCTAssertEqual(prepared.count, 1)
    XCTAssertEqual(terminals, 0, "nothing is opened again")
    XCTAssertEqual(focused, [TerminalLauncher.iTerm, TerminalLauncher.iTerm])
    focused = []

    // A new check result may prepare again. A failed attempt is not repeated either.
    canPrepare = false
    await checkNow()
    check.runButton.performClick(nil)
    await check.prepareTask?.value
    check.runButton.performClick(nil)
    XCTAssertNil(check.prepareTask)
    XCTAssertEqual(prepared.count, 2)
    XCTAssertEqual(terminals, 0)
    XCTAssertEqual(focused, [])
    XCTAssertFalse(check.copyRow.isHidden)
    check.copyButton.performClick(nil)
    // A double click on Open Terminal asks for one terminal, then only brings it forward.
    check.terminalButton.performClick(nil)
    check.terminalButton.performClick(nil)
    await check.openTask?.value
    check.terminalButton.performClick(nil)
    check.runButton.performClick(nil)
    XCTAssertEqual(copied, ["/opt/homebrew/bin/brew update && /opt/homebrew/bin/brew upgrade --cask minimon"])
    XCTAssertEqual(terminals, 1)
    XCTAssertEqual(focused, ["test.terminal", "test.terminal"])
    XCTAssertEqual(prepared.count, 2)

    let expected: [(UpdateCheck.State, String)] = [
      (.current, "Up to date"), (.ahead, "Up to date"), (.failed(.offline), "Update Failed"),
      (.failed(.limited), "Update Failed"), (.failed(.response), "Update Failed"),
    ]
    for (state, title) in expected {
      await checkNow()
      XCTAssertEqual(check.state, state)
      XCTAssertEqual(check.status.stringValue, title)
      XCTAssertFalse(check.details.stringValue.isEmpty)
      XCTAssertNil(check.availableTag)
      XCTAssertFalse(check.releaseButton.isEnabled)
      XCTAssertFalse(check.runButton.isEnabled)
      XCTAssertTrue(check.commandBox.isHidden)
      XCTAssertTrue(check.copyRow.isHidden)
      XCTAssertTrue(check.hint.isHidden)
    }
    XCTAssertEqual(requests, 7)
    XCTAssertTrue(presented.allSatisfy { $0 === check.window })
  }

  func testOnlyOneTerminalIsPreparedAtATime() async {
    var prepared: [String] = []
    var finish: CheckedContinuation<Bool, Never>?
    let check = UpdateCheck(info: ["CFBundleShortVersionString": "0.0.11", AboutInfo.prereleaseKey: "rc1"],
      fetch: { self.response("v0.0.11") }, present: { _ in }, method: .installer,
      prepare: { command in
        prepared.append(command)
        return await withCheckedContinuation { finish = $0 }
      }, icon: { NSImage(size: NSSize(width: 80, height: 80)) })
    check.check()
    await check.task?.value
    XCTAssertEqual(check.command.stringValue, UpdateMethod.installer.command)
    check.runButton.performClick(nil)
    for _ in 0..<1_000 where finish == nil { await Task.yield() }
    XCTAssertNotNil(finish)
    // Opening the window again while the terminal is prepared must not offer a second one.
    check.show()
    XCTAssertFalse(check.runButton.isEnabled)
    check.runButton.performClick(nil)
    check.runButton.performClick(nil)
    finish?.resume(returning: true)
    await check.prepareTask?.value
    XCTAssertEqual(prepared, [check.command.stringValue])
    XCTAssertTrue(check.runButton.isEnabled)
  }

  /// The way from an installed candidate to the next stable release, on mock data.
  func testCandidateSeesAndTakesTheNextStable() async {
    var latest = "v0.0.10"
    var prepared: [String] = []
    let method = detect("/Applications/MiniMon.app", files: [
      "/opt/homebrew/Caskroom/minimon/.metadata/0.0.10/20261223022240.377/Casks/minimon.json",
    ])
    let check = UpdateCheck(info: ["CFBundleShortVersionString": "0.0.11", AboutInfo.prereleaseKey: "rc1"],
      fetch: { self.response(latest) }, present: { _ in }, method: method,
      prepare: { prepared.append($0); return true }, icon: { NSImage(size: NSSize(width: 80, height: 80)) })
    check.check()
    await check.task?.value
    XCTAssertEqual(check.state, .ahead)
    XCTAssertFalse(check.runButton.isEnabled)
    latest = "v0.0.11"
    check.check()
    await check.task?.value
    XCTAssertEqual(check.availableTag, "v0.0.11")
    check.runButton.performClick(nil)
    await check.prepareTask?.value
    XCTAssertEqual(prepared, ["/opt/homebrew/bin/brew update && /opt/homebrew/bin/brew upgrade --cask minimon"])
  }

  func testAnOlderPreparationLeavesNothingOnANewerCheck() async {
    var finish: CheckedContinuation<Bool, Never>?
    var prepared = 0
    let check = UpdateCheck(info: ["CFBundleShortVersionString": "0.0.11"], fetch: { self.response("v0.0.12") },
      present: { _ in }, method: .homebrew("/opt/homebrew"), prepare: { _ in
        prepared += 1
        return await withCheckedContinuation { finish = $0 }
      }, openTerminalApp: { XCTFail("no terminal was asked for"); return nil },
      focusTerminal: { _ in XCTFail("nothing to focus") },
      icon: { NSImage(size: NSSize(width: 80, height: 80)) })
    for outcome in [false, true] {
      finish = nil
      check.check()
      await check.task?.value
      check.runButton.performClick(nil)
      for _ in 0..<1_000 where finish == nil { await Task.yield() }
      check.check()
      await check.task?.value
      XCTAssertFalse(check.runButton.isEnabled, "one preparation at a time")
      finish?.resume(returning: outcome)
      await check.prepareTask?.value
      XCTAssertTrue(check.runButton.isEnabled)
      XCTAssertTrue(check.hint.isHidden)
      XCTAssertTrue(check.copyRow.isHidden)
    }
    XCTAssertEqual(prepared, 2)
  }

  func testAFailedOpenCanBeRetriedAndAPendingOneIsNotDoubled() async {
    var opens = 0
    var finish: CheckedContinuation<String?, Never>?
    var focused: [String] = []
    let check = UpdateCheck(info: ["CFBundleShortVersionString": "0.0.11"], fetch: { self.response("v0.0.12") },
      present: { _ in }, method: .homebrew("/opt/homebrew"), prepare: { _ in false },
      openTerminalApp: {
        opens += 1
        return await withCheckedContinuation { finish = $0 }
      }, focusTerminal: { focused.append($0) }, icon: { NSImage(size: NSSize(width: 80, height: 80)) })
    check.check()
    await check.task?.value
    check.runButton.performClick(nil)
    await check.prepareTask?.value
    for result in [nil, "com.apple.Terminal"] {
      finish = nil
      check.terminalButton.performClick(nil)
      for _ in 0..<1_000 where finish == nil { await Task.yield() }
      check.terminalButton.performClick(nil)
      finish?.resume(returning: result)
      await check.openTask?.value
      XCTAssertEqual(check.hint.stringValue.hasPrefix("Could not open"), result == nil || opens == 2)
    }
    check.terminalButton.performClick(nil)
    XCTAssertEqual(opens, 2)
    XCTAssertEqual(focused, ["com.apple.Terminal"])
  }

  func testOnlyAKnownTerminalIsOpened() {
    XCTAssertEqual(TerminalLauncher.choose(scriptHandler: TerminalLauncher.iTerm), TerminalLauncher.iTerm)
    XCTAssertEqual(TerminalLauncher.choose(scriptHandler: "com.mitchellh.ghostty"), "com.mitchellh.ghostty")
    for editor in ["com.microsoft.VSCode", "com.apple.dt.Xcode", nil] {
      XCTAssertEqual(TerminalLauncher.choose(scriptHandler: editor), "com.apple.Terminal")
    }
  }

  func testUnknownInstallSuggestsNoCommand() async {
    let check = UpdateCheck(info: ["CFBundleShortVersionString": "0.0.11", AboutInfo.prereleaseKey: "rc1"],
      fetch: { self.response("v0.0.11") }, present: { _ in }, method: .unknown,
      icon: { NSImage(size: NSSize(width: 80, height: 80)) })
    check.check()
    await check.task?.value
    XCTAssertEqual(check.availableTag, "v0.0.11")
    XCTAssertEqual(check.version.stringValue, "Installed version: v0.0.11-rc1")
    XCTAssertTrue(check.releaseButton.isEnabled)
    XCTAssertFalse(check.runButton.isEnabled)
    XCTAssertTrue(check.commandBox.isHidden)
    XCTAssertFalse(check.hint.isHidden)
  }

  func testAboutLineFollowsTheLastCheckAndOpensTheSameWindow() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var answers = [response("v0.0.12"), response("v0.0.11")]
    var presented = 0
    let check = UpdateCheck(info: ["CFBundleShortVersionString": "0.0.11"],
      fetch: { answers.removeFirst() }, present: { _ in presented += 1 }, method: .homebrew("/opt/homebrew"),
      icon: { NSImage(size: NSSize(width: 80, height: 80)) })
    let controller = StatusBarController(preferences: Preferences(defaults: defaults),
      locale: Locale(identifier: "en_US"), updateCheck: check,
      icon: { NSImage(size: NSSize(width: 96, height: 96)) }) { _ in }
    controller.menu.performActionForItem(at: 0)
    let about = controller.aboutWindow
    defer { about.window.close() }
    XCTAssertTrue(about.updateButton.isHidden)
    check.check()
    await check.task?.value
    XCTAssertFalse(about.updateButton.isHidden)
    XCTAssertEqual(about.updateButton.title, "Update available v0.0.12")
    about.updateButton.performClick(nil)
    XCTAssertEqual(presented, 1)
    XCTAssertTrue(answers.count == 1, "opening the window from About requests nothing")
    check.check()
    await check.task?.value
    XCTAssertTrue(about.updateButton.isHidden)
  }
}
