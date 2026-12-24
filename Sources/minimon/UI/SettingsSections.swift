import AppKit

/// Grouped sections in the style of System Settings: labels left, controls right.
@MainActor
enum SettingsSections {
  static let width: CGFloat = 420

  static func view(_ sections: [(title: String, rows: [(label: NSTextField?, control: NSView)])]) -> NSStackView {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
    for (index, section) in sections.enumerated() {
      let title = NSTextField(labelWithString: section.title)
      title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
      if index > 0, let previous = stack.arrangedSubviews.last { stack.setCustomSpacing(18, after: previous) }
      stack.addArrangedSubview(title)
      stack.addArrangedSubview(box(section.rows))
    }
    stack.widthAnchor.constraint(equalToConstant: width + 40).isActive = true
    return stack
  }

  /// A row without a label gives its whole width to the control.
  private static func box(_ rows: [(label: NSTextField?, control: NSView)]) -> NSBox {
    let list = NSStackView()
    list.orientation = .vertical
    list.spacing = 0
    list.translatesAutoresizingMaskIntoConstraints = false
    for (index, row) in rows.enumerated() {
      if index > 0 {
        let line = NSBox()
        line.boxType = .separator
        list.addArrangedSubview(line)
        line.widthAnchor.constraint(equalToConstant: width - 24).isActive = true
      }
      let line = NSView()
      for view in [row.label, row.control].compactMap({ $0 }) {
        view.translatesAutoresizingMaskIntoConstraints = false
        line.addSubview(view)
        view.centerYAnchor.constraint(equalTo: line.centerYAnchor).isActive = true
      }
      list.addArrangedSubview(line)
      NSLayoutConstraint.activate([
        line.widthAnchor.constraint(equalToConstant: width),
        line.heightAnchor.constraint(equalToConstant: 36),
        row.control.trailingAnchor.constraint(equalTo: line.trailingAnchor, constant: -12),
      ])
      if let label = row.label {
        NSLayoutConstraint.activate([
          label.leadingAnchor.constraint(equalTo: line.leadingAnchor, constant: 12),
          row.control.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 12),
        ])
      } else {
        row.control.leadingAnchor.constraint(equalTo: line.leadingAnchor, constant: 12).isActive = true
      }
    }
    let box = NSBox()
    box.boxType = .custom
    box.titlePosition = .noTitle
    box.cornerRadius = 8
    box.borderWidth = 1
    box.borderColor = .separatorColor
    box.fillColor = AppWindow.tint(0.03)
    box.contentViewMargins = .zero
    let content = NSView()
    content.addSubview(list)
    NSLayoutConstraint.activate([
      list.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      list.topAnchor.constraint(equalTo: content.topAnchor),
      list.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
    box.contentView = content
    box.widthAnchor.constraint(equalToConstant: width).isActive = true
    return box
  }
}
