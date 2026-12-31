// Looks at and operates the user interface of a guest through the Accessibility API.
// Runs inside the VM as a child of the Tart guest agent, whose permissions it uses, so it needs no
// Apple Events and no grant of its own. Every element is one JSON object per line.
import AppKit
import ApplicationServices

struct Failure: Error { let text: String }

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func text(_ element: AXUIElement, _ name: String) -> String {
  guard let value = attribute(element, name) else { return "" }
  if let string = value as? String { return string }
  if let number = value as? NSNumber { return number.stringValue }
  return ""
}

func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
  attribute(element, name) as? [AXUIElement] ?? []
}

func frame(_ element: AXUIElement) -> CGRect {
  var origin = CGPoint.zero, size = CGSize.zero
  if let value = attribute(element, kAXPositionAttribute) { AXValueGetValue(value as! AXValue, .cgPoint, &origin) }
  if let value = attribute(element, kAXSizeAttribute) { AXValueGetValue(value as! AXValue, .cgSize, &size) }
  return CGRect(origin: origin, size: size)
}

func application(_ name: String) throws -> AXUIElement {
  let running = NSWorkspace.shared.runningApplications.first {
    $0.bundleIdentifier == name || $0.localizedName == name || $0.executableURL?.lastPathComponent == name
  }
  guard let running else { throw Failure(text: "not running: \(name)") }
  let element = AXUIElementCreateApplication(running.processIdentifier)
  AXUIElementSetMessagingTimeout(element, 5)
  return element
}

func roots(_ app: AXUIElement) -> [AXUIElement] {
  var result = elements(app, kAXWindowsAttribute)
  for name in ["AXExtrasMenuBar", kAXMenuBarAttribute] {
    if let bar = attribute(app, name) { result.append(bar as! AXUIElement) }
  }
  // The Dock has neither windows nor a menu bar.
  return result.isEmpty ? elements(app, kAXChildrenAttribute) : result
}

func describe(_ element: AXUIElement, depth: Int) -> [String: Any] {
  let box = frame(element)
  var line: [String: Any] = ["depth": depth, "role": text(element, kAXRoleAttribute),
    "x": Int(box.minX), "y": Int(box.minY), "w": Int(box.width), "h": Int(box.height)]
  for (key, name) in [("title", kAXTitleAttribute), ("value", kAXValueAttribute),
                      ("label", kAXDescriptionAttribute), ("subrole", kAXSubroleAttribute),
                      ("shown", kAXValueDescriptionAttribute),
                      ("id", kAXIdentifierAttribute), ("enabled", kAXEnabledAttribute)] {
    let value = String(text(element, name).prefix(5000))
    if !value.isEmpty { line[key] = value }
  }
  return line
}

func visit(_ element: AXUIElement, depth: Int = 0, _ body: (AXUIElement, Int) -> Bool) -> Bool {
  if body(element, depth) { return true }
  guard depth < 25 else { return false }
  return elements(element, kAXChildrenAttribute).contains { visit($0, depth: depth + 1, body) }
}

func named(_ element: AXUIElement, _ name: String) -> Bool {
  [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXIdentifierAttribute]
    .contains { text(element, $0) == name }
}

/// The first element of the role with the name. An empty name takes any.
func find(_ app: String, _ role: String, _ name: String) throws -> AXUIElement {
  var found: AXUIElement?
  for root in roots(try application(app)) where found == nil {
    _ = visit(root) { element, _ in
      guard text(element, kAXRoleAttribute) == role, name.isEmpty || named(element, name) else { return false }
      found = element
      return true
    }
  }
  guard let found else { throw Failure(text: "no \(role) \"\(name)\" in \(app)") }
  return found
}

/// Web pages describe a selection with markers, other text with a string.
func selection(_ element: AXUIElement) -> String {
  let string = text(element, kAXSelectedTextAttribute)
  guard string.isEmpty, let range = attribute(element, "AXSelectedTextMarkerRange") else { return string }
  var value: CFTypeRef?
  AXUIElementCopyParameterizedAttributeValue(element, "AXStringForTextMarkerRange" as CFString, range, &value)
  return value as? String ?? ""
}

func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

func click(_ point: CGPoint, right: Bool) {
  let types: (CGEventType, CGEventType) = right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
  CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
  pause(0.2)
  for type in [types.0, types.1] {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: right ? .right : .left)?.post(tap: .cghidEventTap)
    pause(0.05)
  }
}

func key(_ code: CGKeyCode, _ modifiers: String) {
  var flags = CGEventFlags()
  for name in modifiers.split(separator: "+") {
    switch name {
    case "control": flags.insert(.maskControl)
    case "command": flags.insert(.maskCommand)
    case "option": flags.insert(.maskAlternate)
    case "shift": flags.insert(.maskShift)
    default: break
    }
  }
  for down in [true, false] {
    let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down)
    event?.flags = flags
    event?.post(tap: .cghidEventTap)
    pause(0.05)
  }
  guard !flags.isEmpty else { return }
  // Without this the guest takes the modifiers for held, and text typed next is lost.
  let release = CGEvent(source: CGEventSource(stateID: .hidSystemState))
  release?.type = .flagsChanged
  release?.flags = []
  release?.post(tap: .cghidEventTap)
  pause(0.05)
}

/// Types into whatever has the keyboard, one character per key press, whatever the keyboard layout is.
func type(_ text: String) {
  for character in text {
    let units = Array(String(character).utf16)
    for down in [true, false] {
      let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 0, keyDown: down)
      event?.flags = []
      event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
      event?.post(tap: .cghidEventTap)
      pause(0.01)
    }
  }
}

func run(_ arguments: [String]) throws {
  func argument(_ index: Int) -> String { index < arguments.count ? arguments[index] : "" }
  switch argument(0) {
  case "windows":
    for running in NSWorkspace.shared.runningApplications {
      let app = AXUIElementCreateApplication(running.processIdentifier)
      AXUIElementSetMessagingTimeout(app, 1)
      for window in elements(app, kAXWindowsAttribute) {
        print(running.bundleIdentifier ?? running.localizedName ?? "?", text(window, kAXTitleAttribute), separator: "\t")
      }
    }
  case "dump":
    for root in roots(try application(argument(1))) {
      _ = visit(root) { element, depth in
        let data = try? JSONSerialization.data(withJSONObject: describe(element, depth: depth), options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data ?? Data(), as: UTF8.self))
        return false
      }
    }
  case "press", "increment":
    let element = try find(argument(1), argument(2), argument(3))
    let action = argument(0) == "press" ? kAXPressAction : kAXIncrementAction
    // An opened menu or a modal dialog keeps the call busy until it closes.
    AXUIElementSetMessagingTimeout(element, 2)
    let result = AXUIElementPerformAction(element, action as CFString)
    guard result == .success || result == .cannotComplete else { throw Failure(text: "action failed: \(result.rawValue)") }
  case "click", "right-click":
    let point: CGPoint
    if let x = Double(argument(1)), let y = Double(argument(2)) {
      point = CGPoint(x: x, y: y)
    } else {
      let box = frame(try find(argument(1), argument(2), argument(3)))
      point = CGPoint(x: box.midX, y: box.midY)
    }
    click(point, right: argument(0) == "right-click")
  case "key":
    guard let code = CGKeyCode(argument(1)) else { throw Failure(text: "key needs a virtual key code") }
    key(code, argument(2))
  case "type":
    type(argument(1))
  case "selection":
    // The selected text of an element: shows whether the app under test cleared it.
    print(selection(try find(argument(1), argument(2), argument(3))))
  case "clipboard":
    print(NSPasteboard.general.string(forType: .string) ?? "")
  default:
    throw Failure(text: "commands: windows, dump APP, press|increment APP ROLE NAME, click|right-click X Y | APP ROLE NAME, key CODE [MODIFIERS], type TEXT, selection APP ROLE NAME, clipboard")
  }
}

do {
  try run(Array(CommandLine.arguments.dropFirst()))
} catch let failure as Failure {
  FileHandle.standardError.write(Data((failure.text + "\n").utf8))
  exit(1)
}
