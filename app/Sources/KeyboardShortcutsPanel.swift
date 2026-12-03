import AppKit

@MainActor
final class KeyboardShortcutsPanel: NSPanel {
  private let shortcutsView: NSTextView

  init() {
    let scrollView = NSTextView.scrollableTextView()
    shortcutsView = scrollView.documentView as! NSTextView
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    title = "键盘快捷键"
    isReleasedWhenClosed = false
    isExcludedFromWindowsMenu = true
    contentMinSize = NSSize(width: 370, height: 220)
    contentView = scrollView
    shortcutsView.isEditable = false
    shortcutsView.isSelectable = true
    shortcutsView.textContainerInset = NSSize(width: 20, height: 16)
    shortcutsView.setAccessibilityLabel("菜单快捷键")
    initialFirstResponder = shortcutsView
    center()
  }

  override var canBecomeMain: Bool { false }

  // AppKit also searches the main window for nil-target actions when a panel is key.
  // Consume editor commands here so they cannot fall through to the document.
  @objc private func inkoraEditorAction(_ sender: NSMenuItem) {}
  @objc private func inkoraUndo(_ sender: Any?) {}
  @objc private func inkoraRedo(_ sender: Any?) {}

  override func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(inkoraEditorAction(_:)), #selector(inkoraUndo(_:)), #selector(inkoraRedo(_:)):
      false
    default:
      super.validateMenuItem(item)
    }
  }

  func update(from menu: NSMenu) {
    let content = NSMutableAttributedString()
    for item in menu.items {
      if let submenu = item.submenu {
        appendShortcuts(in: submenu, path: [item.title], to: content)
      }
    }
    if content.length == 0 {
      content.append(NSAttributedString(string: "当前菜单没有绑定快捷键。"))
    }
    shortcutsView.textStorage?.setAttributedString(content)
    shortcutsView.setSelectedRange(NSRange(location: 0, length: 0))
    shortcutsView.scrollRangeToVisible(NSRange(location: 0, length: 0))
  }

  private func appendShortcuts(
    in menu: NSMenu, path: [String], to content: NSMutableAttributedString
  ) {
    let rows = menu.items.compactMap { item -> String? in
      guard !item.keyEquivalent.isEmpty else { return nil }
      return "\(item.title)\t\(shortcut(for: item))"
    }
    if !rows.isEmpty {
      let heading = path.joined(separator: " → ") + "\n"
      content.append(
        NSAttributedString(
          string: heading, attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]))
      let rowStyle = NSMutableParagraphStyle()
      rowStyle.tabStops = [NSTextTab(textAlignment: .left, location: 240)]
      rowStyle.lineSpacing = 3
      content.append(
        NSAttributedString(
          string: rows.joined(separator: "\n") + "\n\n",
          attributes: [.font: NSFont.systemFont(ofSize: 13), .paragraphStyle: rowStyle]))
    }
    for item in menu.items {
      if let submenu = item.submenu {
        appendShortcuts(in: submenu, path: path + [item.title], to: content)
      }
    }
  }

  private func shortcut(for item: NSMenuItem) -> String {
    let key = item.keyEquivalent
    let modifiers = item.keyEquivalentModifierMask
    var display = ""
    if modifiers.contains(.control) { display += "⌃" }
    if modifiers.contains(.option) { display += "⌥" }
    if modifiers.contains(.shift) || key == key.uppercased() && key != key.lowercased() {
      display += "⇧"
    }
    if modifiers.contains(.command) { display += "⌘" }
    return display + keyLabel(key)
  }

  private func keyLabel(_ key: String) -> String {
    if key.unicodeScalars.count == 1, let scalar = key.unicodeScalars.first {
      if (NSF1FunctionKey...NSF35FunctionKey).contains(Int(scalar.value)) {
        return "F\(Int(scalar.value) - NSF1FunctionKey + 1)"
      }
      switch Int(scalar.value) {
      case NSCarriageReturnCharacter, NSNewlineCharacter: return "↩"
      case 0x09: return "⇥"
      case NSBackspaceCharacter: return "⌫"
      case NSDeleteCharacter, NSDeleteFunctionKey: return "⌦"
      case 0x1B: return "⎋"
      case 0x20: return "空格"
      case NSLeftArrowFunctionKey: return "←"
      case NSRightArrowFunctionKey: return "→"
      case NSUpArrowFunctionKey: return "↑"
      case NSDownArrowFunctionKey: return "↓"
      case NSHomeFunctionKey: return "↖"
      case NSEndFunctionKey: return "↘"
      case NSPageUpFunctionKey: return "⇞"
      case NSPageDownFunctionKey: return "⇟"
      default: break
      }
    }
    return key.uppercased()
  }
}
