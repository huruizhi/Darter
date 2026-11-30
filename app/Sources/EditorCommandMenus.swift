import AppKit

final class EditorViewMenu: NSMenu {}

@MainActor
final class EditorCommandMenus: NSObject, NSMenuDelegate {
  func install(in mainMenu: NSMenu, editMenu: NSMenu) {
    editMenu.addItem(.separator())
    addEditorAction("查找…", .find, to: editMenu, key: "f")
    editMenu.delegate = self

    let insertMenu = NSMenu(title: "插入")
    addEditorAction("表格", .insertTable, to: insertMenu, key: "t", modifiers: [.command, .option])
    addEditorAction("图片…", .insertImage, to: insertMenu, key: "i", modifiers: [.command, .shift])
    let insertItem = NSMenuItem(title: "插入", action: nil, keyEquivalent: "")
    insertItem.submenu = insertMenu
    insertMenu.delegate = self
    mainMenu.addItem(insertItem)

    let viewMenu = EditorViewMenu(title: "显示")
    addEditorAction(
      "可视模式", .visualMode, to: viewMenu, key: "1", modifiers: [.command, .option, .shift])
    addEditorAction(
      "源码模式", .sourceMode, to: viewMenu, key: "2", modifiers: [.command, .option, .shift])
    addEditorAction(
      "切换源码分栏预览", .splitMode, to: viewMenu,
      key: String(UnicodeScalar(NSF6FunctionKey)!), modifiers: [.shift])
    addEditorAction(
      "编辑当前块源码…", .blockSource, to: viewMenu,
      key: String(UnicodeScalar(NSF5FunctionKey)!), modifiers: [])
    addEditorAction(
      "提交源码草稿", .applySource, to: viewMenu, key: "\r", modifiers: [.command, .option])
    addEditorAction("取消源码草稿", .cancelSource, to: viewMenu)
    viewMenu.addItem(.separator())
    addEditorAction(
      "显示/隐藏大纲", .toggleOutline, to: viewMenu, key: "o", modifiers: [.command, .shift])
    viewMenu.addItem(.separator())
    addEditorAction("阅读宽度 760 px", .readingWidth760, to: viewMenu)
    addEditorAction("阅读宽度 900 px", .readingWidth900, to: viewMenu)
    let viewItem = NSMenuItem(title: "显示", action: nil, keyEquivalent: "")
    viewItem.submenu = viewMenu
    viewMenu.delegate = self
    mainMenu.addItem(viewItem)

  }

  private func addEditorAction(
    _ title: String, _ command: BridgeEditorCommand, to menu: NSMenu,
    key: String = "", modifiers: NSEvent.ModifierFlags = [.command]
  ) {
    let item = menu.addItem(
      withTitle: title,
      action: #selector(EditorViewController.inkoraEditorAction(_:)), keyEquivalent: key)
    item.keyEquivalentModifierMask = modifiers
    item.representedObject = command.rawValue
    // A nil target follows the active document window's responder chain.
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    let action = #selector(EditorViewController.inkoraEditorAction(_:))
    // AppKit can resolve a responder in the main window even when a panel is key.
    if let controller = NSApplication.shared.target(forAction: action) as? EditorViewController,
      !(menu is EditorViewMenu) || controller.isViewMenuTarget
    {
      return
    }
    for item in menu.items where item.action == action && item.state != .off {
      item.state = .off
    }
  }

  func menuWillOpen(_ menu: NSMenu) {
    guard
      let controller = NSApplication.shared.target(
        forAction: #selector(EditorViewController.inkoraEditorAction(_:))) as? EditorViewController,
      !(menu is EditorViewMenu) || controller.isViewMenuTarget
    else { return }
    controller.refreshEditorCommands { [weak menu] in menu?.update() }
  }

}
