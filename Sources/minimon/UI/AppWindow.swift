import AppKit

/// Shared by Settings, About and Check for Updates: modeless, closed by Cmd-W.
final class AppWindow: NSWindow {
  convenience init(title: String) {
    self.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    self.title = title
    isReleasedWhenClosed = false
    collectionBehavior = .moveToActiveSpace
    autorecalculatesKeyViewLoop = true
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
       event.charactersIgnoringModifiers == "w" {
      performClose(nil)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  /// Resize to the content and keep the title bar where it is.
  func fitContent() {
    guard let content = contentView else { return }
    let top = frame.maxY
    content.layoutSubtreeIfNeeded()
    setContentSize(content.fittingSize)
    if isVisible { setFrameTopLeftPoint(NSPoint(x: frame.minX, y: top)) }
  }

  /// A faint panel fill that follows the appearance of the view drawing it.
  static func tint(_ alpha: CGFloat) -> NSColor {
    NSColor(name: nil) { appearance in
      let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      return NSColor(white: dark ? 1 : 0, alpha: alpha)
    }
  }

  /// The bundle icon. The live Dock tile never replaces it.
  static func iconView(_ image: NSImage, size: CGFloat) -> NSImageView {
    let view = NSImageView(image: image)
    view.imageScaling = .scaleProportionallyUpOrDown
    view.setAccessibilityElement(false)
    NSLayoutConstraint.activate([
      view.widthAnchor.constraint(equalToConstant: size),
      view.heightAnchor.constraint(equalToConstant: size),
    ])
    return view
  }
}
