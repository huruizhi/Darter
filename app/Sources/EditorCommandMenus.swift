import AppKit

final class EditorViewMenu: NSMenu {}

@MainActor
final class EditorCommandMenus: NSObject, NSMenuDelegate {
  static let inlineFormatShortcuts: [(String, BridgeEditorCommand, String, NSEvent.ModifierFlags)] =
    [
      ("粗体", .formatBold, "b", [.command]),
      ("斜体", .formatItalic, "i", [.command]),
      ("删除线", .formatStrike, "X", [.command, .shift]),
      ("行内代码", .formatInlineCode, "e", [.command]),
      ("清除行内格式", .formatClearInline, "\\", [.command]),
    ]
  static let removeLinkShortcut: (String, BridgeEditorCommand, String, NSEvent.ModifierFlags) =
    ("移除链接", .removeLink, "K", [.command, .shift])
  private static let textStyles: [(String, BridgeEditorCommand)] = [
    ("正文", .formatParagraph), ("一级标题", .formatHeading1), ("二级标题", .formatHeading2),
    ("三级标题", .formatHeading3), ("四级标题", .formatHeading4), ("五级标题", .formatHeading5),
    ("六级标题", .formatHeading6),
  ]
  static let textStyleShortcuts: [(String, BridgeEditorCommand, String, NSEvent.ModifierFlags)] =
    textStyles.enumerated().map { index, style in
      (style.0, style.1, String(index), [.command, .option])
    }
  static let headingStepShortcuts: [(String, BridgeEditorCommand, String, NSEvent.ModifierFlags)] =
    [
      ("提升标题级别", .formatIncreaseHeading, "]", [.command, .option]),
      ("降低标题级别", .formatDecreaseHeading, "[", [.command, .option]),
    ]
  static let listFormatShortcuts: [(String, BridgeEditorCommand, String, NSEvent.ModifierFlags)] = [
    ("任务列表", .formatTaskList, "x", [.command, .option]),
    ("增加列表缩进", .formatIndentList, "]", [.command]),
    ("减少列表缩进", .formatOutdentList, "[", [.command]),
  ]
  static let containerFormatShortcuts:
    [(String, BridgeEditorCommand, String, NSEvent.ModifierFlags)] =
      [
        ("有序列表", .formatOrderedList, "&", [.command, .shift]),
        ("无序列表", .formatBulletList, "*", [.command, .shift]),
      ]
      + listFormatShortcuts + [("引用", .formatQuote, ">", [.command, .shift])]

  private weak var formatMenu: NSMenu?
  private weak var tableMenu: NSMenu?
  private weak var tableAlignmentMenu: NSMenu?
  private weak var insertMenu: NSMenu?
  private weak var insertMenuEditor: EditorViewController?
  private weak var insertMenuResponder: NSView?

  func install(in mainMenu: NSMenu, editMenu: NSMenu) {
    editMenu.addItem(.separator())
    addEditorAction("查找…", .find, to: editMenu, key: "f")
    addEditorAction(
      "替换…", .showReplace, to: editMenu, key: "f", modifiers: [.command, .option])
    addEditorAction("查找下一个", .findNext, to: editMenu, key: "g")
    addEditorAction("查找上一个", .findPrevious, to: editMenu, key: "G", modifiers: [.command, .shift])
    editMenu.addItem(.separator())
    addEditorAction(
      "在文件夹中查找…", .findInFolder, to: editMenu, key: "F", modifiers: [.command, .shift])
    editMenu.delegate = self

    installFormatMenu(in: mainMenu)

    let insertMenu = NSMenu(title: "插入")
    installTableMenu(in: insertMenu)
    insertMenu.addItem(.separator())
    addEditorAction("图片…", .insertImage, to: insertMenu, key: "I", modifiers: [.command, .shift])
    addEditorAction("从剪贴板插入图片…", .insertClipboardImage, to: insertMenu, modifiers: [])
    addEditorAction("链接…", .insertLink, to: insertMenu, key: "k")
    addEditorAction("从剪贴板插入链接…", .insertClipboardLink, to: insertMenu, modifiers: [])
    let (unlinkTitle, unlink, unlinkKey, unlinkModifiers) = Self.removeLinkShortcut
    addEditorAction(unlinkTitle, unlink, to: insertMenu, key: unlinkKey, modifiers: unlinkModifiers)
    insertMenu.addItem(.separator())
    addEditorAction(
      "代码块", .insertCodeBlock, to: insertMenu, key: "c", modifiers: [.command, .option])
    addEditorAction("行内数学公式…", .insertInlineMath, to: insertMenu, modifiers: [])
    addEditorAction("数学公式块…", .insertMathBlock, to: insertMenu, modifiers: [])
    addEditorAction("水平分隔线", .insertHorizontalRule, to: insertMenu, modifiers: [])
    addEditorAction("Mermaid 图表", .insertMermaid, to: insertMenu, modifiers: [])
    addEditorAction("脚注", .insertFootnote, to: insertMenu, modifiers: [])
    let insertItem = NSMenuItem(title: "插入", action: nil, keyEquivalent: "")
    insertItem.submenu = insertMenu
    insertMenu.delegate = self
    self.insertMenu = insertMenu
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
      "显示/隐藏侧栏", .toggleOutline, to: viewMenu, key: "O", modifiers: [.command, .shift])
    addEditorAction("大纲视图", .showOutlineView, to: viewMenu)
    addEditorAction("文件夹视图", .showFolderView, to: viewMenu)
    viewMenu.addItem(.separator())
    addEditorAction("阅读宽度 760 px", .readingWidth760, to: viewMenu)
    addEditorAction("阅读宽度 900 px", .readingWidth900, to: viewMenu)
    let viewItem = NSMenuItem(title: "显示", action: nil, keyEquivalent: "")
    viewItem.submenu = viewMenu
    viewMenu.delegate = self
    mainMenu.addItem(viewItem)

  }

  private func installTableMenu(in insertMenu: NSMenu) {
    let menu = NSMenu(title: "表格")
    addEditorAction(
      "插入表格…", .insertTable, to: menu, key: "t", modifiers: [.command, .option])
    let groups: [[(String, BridgeEditorCommand)]] = [
      [
        ("在上方插入行", .tableAddRowBefore), ("在下方插入行", .tableAddRowAfter),
        ("删除当前行", .tableDeleteRow),
      ],
      [
        ("在左侧插入列", .tableAddColumnBefore), ("在右侧插入列", .tableAddColumnAfter),
        ("删除当前列", .tableDeleteColumn),
      ],
      [
        ("左对齐", .tableAlignLeft), ("居中", .tableAlignCenter), ("右对齐", .tableAlignRight),
        ("取消对齐", .tableAlignNone),
      ],
    ]
    for group in groups {
      menu.addItem(.separator())
      for (title, command) in group { addEditorAction(title, command, to: menu) }
    }
    let alignment = NSMenu(title: "整表对齐")
    addEditorAction("左对齐", .tableAlignAllLeft, to: alignment)
    addEditorAction("居中", .tableAlignAllCenter, to: alignment)
    addEditorAction("右对齐", .tableAlignAllRight, to: alignment)
    let alignmentItem = NSMenuItem(title: "整表对齐", action: nil, keyEquivalent: "")
    alignmentItem.submenu = alignment
    menu.addItem(alignmentItem)
    alignment.delegate = self
    tableAlignmentMenu = alignment
    menu.addItem(.separator())
    addEditorAction("格式化表格", .tableFormat, to: menu)
    menu.addItem(.separator())
    addEditorAction("删除表格", .tableDelete, to: menu)
    let item = NSMenuItem(title: "表格", action: nil, keyEquivalent: "")
    item.submenu = menu
    menu.delegate = self
    tableMenu = menu
    insertMenu.addItem(item)
  }

  private func installFormatMenu(in mainMenu: NSMenu) {
    let menu = NSMenu(title: "格式")
    // AppKit matches the shifted characters produced by these key equivalents.
    for (title, command, key, modifiers) in Self.inlineFormatShortcuts {
      addEditorAction(title, command, to: menu, key: key, modifiers: modifiers)
    }
    menu.addItem(.separator())
    for (title, command, key, modifiers) in Self.textStyleShortcuts + Self.headingStepShortcuts {
      addEditorAction(title, command, to: menu, key: key, modifiers: modifiers)
    }
    menu.addItem(.separator())
    for (title, command, key, modifiers) in Self.containerFormatShortcuts {
      addEditorAction(title, command, to: menu, key: key, modifiers: modifiers)
    }
    let item = NSMenuItem(title: "格式", action: nil, keyEquivalent: "")
    item.submenu = menu
    formatMenu = menu
    menu.delegate = self
    mainMenu.addItem(item)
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

  func menuDidClose(_ menu: NSMenu) {
    guard menu === insertMenu else { return }
    defer {
      insertMenuEditor = nil
      insertMenuResponder = nil
    }
    guard let event = NSApplication.shared.currentEvent, event.type == .keyDown,
      event.charactersIgnoringModifiers == "\u{1B}",
      let responder = insertMenuResponder
    else { return }
    insertMenuEditor?.prepareMenuCompositionCancellation(from: responder, clearMarkedText: true)
  }

  func menuWillOpen(_ menu: NSMenu) {
    guard
      let controller = NSApplication.shared.target(
        forAction: #selector(EditorViewController.inkoraEditorAction(_:))) as? EditorViewController,
      !(menu is EditorViewMenu) || controller.isViewMenuTarget
    else { return }
    if menu === insertMenu,
      let responder = NSApplication.shared.keyWindow?.firstResponder as? NSView
    {
      insertMenuEditor = controller
      insertMenuResponder = responder
      controller.prepareMenuCompositionCancellation(from: responder, clearMarkedText: false)
    }
    refreshCommands(in: menu, using: controller)
  }

  func refreshCommands(
    in menu: NSMenu, using controller: EditorViewController, completion: @escaping () -> Void = {}
  ) {
    controller.refreshEditorCommands(
      verifyFormats: menu === formatMenu,
      verifyTables: menu === tableMenu || menu === tableAlignmentMenu,
      verifyInlineMath: menu === insertMenu, verifyMathBlock: menu === insertMenu,
      verifyHorizontalRule: menu === insertMenu,
      verifySourceLink: menu === insertMenu, verifySourceCodeBlock: menu === insertMenu,
      verifySourceTable: menu === tableMenu,
      verifyMermaid: menu === insertMenu, verifyFootnote: menu === insertMenu
    ) { [weak menu] in
      menu?.update()
      completion()
    }
  }

}
