import AppKit

@MainActor
final class AboutWindow: NSObject {
  private let info: [String: Any]
  private let locale: Locale
  private let icon: NSImage
  private let open: @MainActor (URL) -> Void
  private let showUpdate: @MainActor () -> Void
  private(set) lazy var updateButton = link("", #selector(openUpdate))
  private(set) lazy var links: [(button: NSButton, url: URL)] = makeLinks()
  private(set) lazy var window = makeWindow()

  init(info: [String: Any], locale: Locale, icon: NSImage,
       open: @escaping @MainActor (URL) -> Void, showUpdate: @escaping @MainActor () -> Void) {
    self.info = info
    self.locale = locale
    self.icon = icon
    self.open = open
    self.showUpdate = showUpdate
  }

  /// The line exists only while the last manual check says there is an update.
  func setAvailableUpdate(_ tag: String?) {
    let window = self.window
    updateButton.isHidden = tag == nil
    if let tag {
      let title = (AboutInfo.isUkrainian(locale) ? "Доступне оновлення " : "Update available ") + tag
      updateButton.attributedTitle = Self.linkTitle(title, size: 13)
      updateButton.setAccessibilityLabel(title)
    }
    window.fitContent()
  }

  private func makeLinks() -> [(button: NSButton, url: URL)] {
    let repository = StatusBarController.repositoryURL
    let uk = AboutInfo.isUkrainian(locale)
    return [
      (uk ? "Нотатки релізу" : "Release Notes", repository.appendingPathComponent("releases")),
      ("GitHub", repository),
      (uk ? "Повідомити про проблему" : "Report an Issue", repository.appendingPathComponent("issues/new")),
    ].map { (link($0.0, #selector(openLink)), $0.1) }
  }

  private static func linkTitle(_ title: String, size: CGFloat) -> NSAttributedString {
    NSAttributedString(string: title, attributes: [
      .foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: size),
    ])
  }

  private func link(_ title: String, _ action: Selector) -> NSButton {
    let button = NSButton(title: title, target: self, action: action)
    button.isBordered = false
    button.attributedTitle = Self.linkTitle(title, size: 12)
    return button
  }

  private func makeWindow() -> AppWindow {
    let window = AppWindow(title: AboutInfo.title(locale: locale))
    let name = NSTextField(labelWithString: "MiniMon")
    name.font = .boldSystemFont(ofSize: 20)
    let version = AboutInfo.versionLine(info: info, locale: locale).map { line in
      let field = NSTextField(labelWithString: line)
      field.font = .systemFont(ofSize: 13, weight: .medium)
      field.isSelectable = true
      return field
    }
    let released = AboutInfo.releasedLine(info: info, locale: locale).map { line in
      let field = NSTextField(labelWithString: line)
      field.textColor = .secondaryLabelColor
      return field
    }
    let row = NSStackView()
    row.spacing = 4
    for (index, entry) in links.enumerated() {
      if index > 0 {
        let dot = NSTextField(labelWithString: "·")
        dot.textColor = .secondaryLabelColor
        row.addArrangedSubview(dot)
      }
      row.addArrangedSubview(entry.button)
    }
    let copyright = NSTextField(labelWithString: info["NSHumanReadableCopyright"] as? String ?? "")
    copyright.font = .systemFont(ofSize: 11)
    copyright.textColor = .secondaryLabelColor

    updateButton.isHidden = true
    let views: [NSView?] = [AppWindow.iconView(icon, size: 96), name, version, released, updateButton, row, copyright]
    let stack = NSStackView(views: views.compactMap { $0 })
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 8
    stack.setCustomSpacing(16, after: row)
    stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 18, right: 24)
    stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 340).isActive = true
    window.contentView = stack
    window.setContentSize(stack.fittingSize)
    window.center()
    return window
  }

  @objc private func openUpdate() { showUpdate() }

  @objc private func openLink(_ sender: NSButton) {
    if let url = links.first(where: { $0.button === sender })?.url { open(url) }
  }
}
