import AppKit
import UniformTypeIdentifiers
import WebKit
import XCTest

final class MainMenuControllerTests: XCTestCase {
  @MainActor
  func testOpenFolderWithoutDocumentsCreatesWindowOnlyAfterConfirmation() async throws {
    let app = NSApplication.shared
    let restoreMenus = restoreMenusAfterTesting(app)
    defer { restoreMenus() }
    let documents = NSDocumentController()
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    var pick: ((URL?) -> Void)?
    var shown: [InkoraDocument] = []
    let controller = MainMenuController(
      application: app, documentController: documents,
      openRecentMenu: OpenRecentMenuController(
        list: MenuRecentDocuments(), openDocument: { _, done in done(nil) }),
      chooseFolder: { pick = $0 }, showFolderDocument: { shown.append($0) },
      editorResourceBundle: Bundle(for: Self.self))
    controller.install()
    let menu = try XCTUnwrap(app.mainMenu?.item(withTitle: "文件")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "打开文件夹…"))
    let action = try XCTUnwrap(item.action)
    XCTAssertTrue(controller.validateMenuItem(item))
    XCTAssertTrue(app.sendAction(action, to: item.target, from: item))
    XCTAssertTrue(documents.documents.isEmpty)
    XCTAssertFalse(controller.validateMenuItem(item))
    try XCTUnwrap(pick)(nil)
    XCTAssertTrue(documents.documents.isEmpty)
    XCTAssertTrue(shown.isEmpty)
    XCTAssertTrue(controller.validateMenuItem(item))

    pick = nil
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "ø", charactersIgnoringModifiers: "o",
        isARepeat: false, keyCode: 31))
    XCTAssertTrue(menu.performKeyEquivalent(with: event))
    try XCTUnwrap(pick)(folder)
    let document = try XCTUnwrap(shown.first)
    defer {
      documents.removeDocument(document)
      document.close()
    }
    XCTAssertEqual(documents.documents.count, 1)
    XCTAssertNil(document.fileURL)
    XCTAssertEqual(document.sidebarFolderAccess?.url, folder)
    XCTAssertEqual(document.windowControllers.count, 1)
    let window = try XCTUnwrap(document.windowControllers.first?.window)
    let editor = try XCTUnwrap(window.contentViewController as? EditorViewController)
    let web = try XCTUnwrap(editor.view as? WKWebView)
    try await waitForFolderSidebar(in: web)
    XCTAssertFalse(window.isVisible)
  }

  @MainActor
  func testOpenFolderUsesTheActiveDocumentAndRejectsCompositionAndSheets() async throws {
    let app = NSApplication.shared
    let restoreMenus = restoreMenusAfterTesting(app)
    defer { restoreMenus() }
    let documents = NSDocumentController()
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let document = InkoraDocument()
    let raw = "# 标题\r\n\r\n正文\r\n"
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    var pickedWindows: [NSWindow] = []
    let editor = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self),
      sidebarFolderPicker: { window, done in
        pickedWindows.append(window)
        done(folder)
      })
    let window = MenuDocumentWindow(contentViewController: editor)
    let windowController = NSWindowController(window: window)
    document.addWindowController(windowController)
    documents.addDocument(document)
    defer {
      documents.removeDocument(document)
      document.close()
    }
    let controller = MainMenuController(
      application: app, documentController: documents,
      openRecentMenu: OpenRecentMenuController(
        list: MenuRecentDocuments(), openDocument: { _, done in done(nil) }),
      chooseFolder: { done in
        XCTFail("应在当前文档窗口选择目录")
        done(nil)
      })
    controller.install()
    let item = try XCTUnwrap(
      app.mainMenu?.item(withTitle: "文件")?.submenu?.item(withTitle: "打开文件夹…"))
    let action = try XCTUnwrap(item.action)
    let web = try XCTUnwrap(editor.view as? WKWebView)
    try await waitUntil { controller.validateMenuItem(item) }
    window.testSheet = NSWindow()
    XCTAssertFalse(controller.validateMenuItem(item))
    XCTAssertTrue(app.sendAction(action, to: item.target, from: item))
    XCTAssertTrue(pickedWindows.isEmpty)
    window.testSheet = nil

    func compose(_ event: String) async throws {
      _ = try await web.evaluateJavaScript(
        "document.querySelector('#editor').dispatchEvent(new CompositionEvent('\(event)', { bubbles: true }))"
      )
    }
    try await compose("compositionstart")
    try await waitUntil { !controller.validateMenuItem(item) }
    XCTAssertTrue(app.sendAction(action, to: item.target, from: item))
    XCTAssertTrue(pickedWindows.isEmpty)
    try await compose("compositionend")
    try await waitUntil { controller.validateMenuItem(item) }
    let revision = document.bridgeRevision
    XCTAssertTrue(app.sendAction(action, to: item.target, from: item))
    try await waitForFolderSidebar(in: web)
    XCTAssertEqual(pickedWindows, [window])
    XCTAssertEqual(documents.documents.count, 1)
    XCTAssertEqual(document.sidebarFolderAccess?.url, folder)
    XCTAssertEqual(document.text, raw)
    XCTAssertEqual(document.bridgeRevision, revision)
  }

  @MainActor
  func testDefaultMarkdownMenuChecksStateAndHandlesClicksWithoutReentry() async throws {
    let app = NSApplication.shared
    let restoreMenus = restoreMenusAfterTesting(app)
    defer { restoreMenus() }
    let markdown = try XCTUnwrap(UTType("net.daringfireball.markdown"))
    let alternate = try XCTUnwrap(UTType("dyn.age80445er2"))
    let workspace = MockDefaultApplicationWorkspace()
    let service = DefaultMarkdownAppService(
      applicationURL: URL(fileURLWithPath: "/Applications/Darter.app"), workspace: workspace
    ) { $0 == "mkdn" ? [alternate] : [] }
    workspace.refused = [alternate]
    var alerts: [(String, String, NSAlert.Style)] = []
    let controller = MainMenuController(
      application: app, documentController: NSDocumentController(),
      openRecentMenu: OpenRecentMenuController(
        list: MenuRecentDocuments(), openDocument: { _, done in done(nil) }),
      defaultMarkdownApp: service,
      presentDefaultMarkdownAlert: { alerts.append(($0, $1, $2)) })
    controller.install()

    let menu = try XCTUnwrap(app.mainMenu?.item(withTitle: "Darter")?.submenu)
    assertMenu(
      menu,
      [
        "关于 Darter", "-", "设为默认 Markdown 应用…", "-", "服务", "-", "隐藏 Darter", "隐藏其他",
        "全部显示", "-", "退出 Darter",
      ])
    let item = try XCTUnwrap(menu.item(withTitle: "设为默认 Markdown 应用…"))
    let action = try XCTUnwrap(item.action)
    XCTAssertEqual(item.keyEquivalent, "")
    XCTAssertTrue(controller.validateMenuItem(item))
    XCTAssertEqual(item.state, .off)

    XCTAssertTrue(app.sendAction(action, to: item.target, from: item))
    XCTAssertFalse(controller.validateMenuItem(item))
    XCTAssertTrue(app.sendAction(action, to: item.target, from: item))
    try await waitUntil { alerts.count == 1 }
    XCTAssertEqual(workspace.attempts, [markdown, alternate])
    XCTAssertEqual(item.state, .off)
    XCTAssertTrue(controller.validateMenuItem(item))
    XCTAssertEqual(alerts[0].2, .warning)
    XCTAssertTrue(alerts[0].1.contains("系统拒绝更改"))
    XCTAssertTrue(alerts[0].1.contains("显示简介 → 打开方式 → 全部更改…"))

    workspace.refused = []
    XCTAssertTrue(app.sendAction(action, to: item.target, from: item))
    try await waitUntil { alerts.count == 2 }
    XCTAssertEqual(item.state, .on)
    XCTAssertEqual(alerts[1].2, .informational)
    XCTAssertTrue(alerts[1].1.contains(".mkdn"))

    XCTAssertTrue(app.sendAction(action, to: item.target, from: item))
    XCTAssertEqual(alerts.last?.0, "Darter 已是默认 Markdown 应用")
    XCTAssertEqual(workspace.attempts, [markdown, alternate, markdown, alternate])
  }

  @MainActor
  func testInstallsChineseMenuGroupsAndRegistersSystemMenus() throws {
    let app = NSApplication.shared
    let restoreMenus = restoreMenusAfterTesting(app)
    defer { restoreMenus() }
    let controller = MainMenuController(
      application: app, documentController: .shared,
      openRecentMenu: OpenRecentMenuController(
        list: MenuRecentDocuments(), openDocument: { _, completion in completion(nil) }))
    controller.install()
    let suite = "Darter.MainMenuControllerTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let updateDriver = MenuUpdateDriver()
    let updateMenu = UpdateMenuController(
      service: UpdateService(
        preferences: UpdatePreferences(defaults: defaults), driver: updateDriver))
    controller.installUpdateMenu(updateMenu)

    let main = try XCTUnwrap(app.mainMenu)
    XCTAssertEqual(main.items.map(\.title), ["Darter", "文件", "编辑", "格式", "插入", "显示", "窗口", "帮助"])

    let application = try XCTUnwrap(main.item(withTitle: "Darter")?.submenu)
    assertMenu(
      application,
      [
        "关于 Darter", "-", "检查更新…", "更新设置", "设为默认 Markdown 应用…", "-", "服务", "-",
        "隐藏 Darter", "隐藏其他", "全部显示", "-", "退出 Darter",
      ])
    assertShortcuts(
      application,
      [
        ("隐藏 Darter", "h", .command), ("隐藏其他", "h", [.command, .option]),
        ("退出 Darter", "q", .command),
      ])
    let checkUpdate = try XCTUnwrap(application.item(withTitle: "检查更新…"))
    XCTAssertTrue(checkUpdate.target === updateMenu)
    XCTAssertTrue(
      app.sendAction(try XCTUnwrap(checkUpdate.action), to: checkUpdate.target, from: checkUpdate))
    XCTAssertEqual(updateDriver.checkCount, 1)
    XCTAssertTrue(application.item(withTitle: "更新设置")?.submenu === updateMenu.menu)
    XCTAssertTrue(try XCTUnwrap(app.servicesMenu) === application.item(withTitle: "服务")?.submenu)
    XCTAssertEqual(
      application.item(withTitle: "隐藏其他")?.action,
      #selector(NSApplication.hideOtherApplications(_:)))

    let file = try XCTUnwrap(main.item(withTitle: "文件")?.submenu)
    assertMenu(file, ["新建", "打开…", "打开文件夹…", "打开最近使用", "-", "关闭", "保存", "另存为…"])
    assertShortcuts(
      file,
      [
        ("新建", "n", .command), ("打开…", "o", .command),
        ("打开文件夹…", "o", [.command, .option]), ("关闭", "w", .command),
        ("保存", "s", .command), ("另存为…", "S", [.command, .shift]),
      ])
    let recent = try XCTUnwrap(file.item(withTitle: "打开最近使用")?.submenu)
    recent.delegate?.menuNeedsUpdate?(recent)
    assertMenu(recent, ["笔记.md", "-", "清除菜单"])
    assertShortcuts(recent, [])

    let edit = try XCTUnwrap(main.item(withTitle: "编辑")?.submenu)
    let basicEditingItems = Array(edit.items.prefix(8))
    XCTAssertEqual(
      basicEditingItems.map { $0.isSeparatorItem ? "-" : $0.title },
      ["撤销", "重做", "-", "剪切", "复制", "粘贴", "全选", "-"])
    XCTAssertEqual(edit.items.dropFirst(basicEditingItems.count).first?.title, "查找…")
    XCTAssertNotNil(edit.item(withTitle: "替换…"))
    let editItems = Array(edit.items.suffix(6))
    XCTAssertEqual(
      editItems.map { $0.isSeparatorItem ? "-" : $0.title },
      ["查找…", "替换…", "查找下一个", "查找上一个", "-", "在文件夹中查找…"])
    assertShortcuts(
      editItems,
      [
        ("查找…", "f", .command), ("替换…", "f", [.command, .option]),
        ("查找下一个", "g", .command), ("查找上一个", "G", [.command, .shift]),
        ("在文件夹中查找…", "F", [.command, .shift]),
      ])
    assertShortcuts(
      basicEditingItems,
      [
        ("撤销", "z", .command), ("重做", "Z", [.command, .shift]), ("剪切", "x", .command),
        ("复制", "c", .command), ("粘贴", "v", .command), ("全选", "a", .command),
      ])
    XCTAssertEqual(
      edit.item(withTitle: "重做")?.action, #selector(EditorViewController.inkoraRedo(_:)))

    let view = try XCTUnwrap(main.item(withTitle: "显示")?.submenu)
    assertMenu(
      view,
      [
        "可视模式", "源码模式", "切换源码分栏预览", "编辑当前块源码…", "提交源码草稿", "取消源码草稿",
        "-", "显示/隐藏侧栏", "大纲视图", "文件夹视图", "-", "阅读宽度 760 px", "阅读宽度 900 px",
      ])
    assertShortcuts(
      Array(view.items[7...9]), [("显示/隐藏侧栏", "O", [.command, .shift])])

    let windows = try XCTUnwrap(main.item(withTitle: "窗口")?.submenu)
    XCTAssertTrue(windows === app.windowsMenu)
    assertMenu(windows, ["最小化", "缩放", "-", "前置全部窗口"])
    assertShortcuts(windows, [("最小化", "m", .command)])
    XCTAssertEqual(windows.item(withTitle: "缩放")?.action, #selector(NSWindow.performZoom(_:)))

    let help = try XCTUnwrap(main.item(withTitle: "帮助")?.submenu)
    XCTAssertTrue(help === app.helpMenu)
    assertMenu(help, ["键盘快捷键"])
    assertShortcuts(help, [])
  }

  @MainActor
  func testHelpActionShowsReadOnlyShortcutsAndRefreshesFromTheInstalledMenu() throws {
    let app = NSApplication.shared
    let restoreMenus = restoreMenusAfterTesting(app)
    defer { restoreMenus() }
    var presentedPanel: NSPanel?
    let controller = MainMenuController(
      application: app, documentController: .shared,
      openRecentMenu: OpenRecentMenuController(
        list: MenuRecentDocuments(), openDocument: { _, completion in completion(nil) }),
      presentKeyboardShortcuts: { presentedPanel = $0 })
    controller.install()
    let helpItem = try XCTUnwrap(app.helpMenu?.item(withTitle: "键盘快捷键"))
    let helpAction = try XCTUnwrap(helpItem.action)

    XCTAssertTrue(app.sendAction(helpAction, to: helpItem.target, from: helpItem))
    let panel = try XCTUnwrap(presentedPanel)
    let scrollView = try XCTUnwrap(panel.contentView as? NSScrollView)
    let textView = try XCTUnwrap(scrollView.documentView as? NSTextView)
    XCTAssertEqual(panel.title, "键盘快捷键")
    XCTAssertTrue(panel.canBecomeKey)
    XCTAssertFalse(panel.canBecomeMain)
    XCTAssertTrue(panel.isExcludedFromWindowsMenu)
    XCTAssertTrue(panel.styleMask.contains(.closable))
    XCTAssertFalse(textView.isEditable)
    XCTAssertTrue(textView.isSelectable)
    for entry in [
      "文件", "新建\t⌘N", "另存为…\t⇧⌘S", "清除行内格式\t⌘\\",
      "切换源码分栏预览\t⇧F6", "提交源码草稿\t⌥⌘↩",
      "提升标题级别\t⌥⌘]", "降低标题级别\t⌥⌘[",
    ] {
      XCTAssertTrue(textView.string.contains(entry), entry)
    }
    XCTAssertFalse(textView.string.contains("打开最近使用"))
    let viewMenu = try XCTUnwrap(app.mainMenu?.item(withTitle: "显示")?.submenu)
    let visualMode = try XCTUnwrap(viewMenu.item(withTitle: "可视模式"))
    XCTAssertTrue(panel.responds(to: try XCTUnwrap(visualMode.action)))
    XCTAssertFalse(panel.validateMenuItem(visualMode))
    let undo = try XCTUnwrap(app.mainMenu?.item(withTitle: "编辑")?.submenu?.item(withTitle: "撤销"))
    XCTAssertTrue(panel.responds(to: try XCTUnwrap(undo.action)))
    XCTAssertFalse(panel.validateMenuItem(undo))

    let liveMenu = NSMenu()
    let group = liveMenu.addItem(withTitle: "工具", action: nil, keyEquivalent: "")
    let toolsMenu = NSMenu(title: "工具")
    group.submenu = toolsMenu
    let subgroup = toolsMenu.addItem(withTitle: "自定义", action: nil, keyEquivalent: "")
    let customMenu = NSMenu(title: "自定义")
    subgroup.submenu = customMenu
    let shortcut = customMenu.addItem(
      withTitle: "新增动作", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "P")
    shortcut.keyEquivalentModifierMask = [.command, .option]
    app.mainMenu = liveMenu

    XCTAssertTrue(app.sendAction(helpAction, to: helpItem.target, from: helpItem))
    XCTAssertTrue(presentedPanel === panel)
    XCTAssertEqual(
      textView.string.trimmingCharacters(in: .whitespacesAndNewlines),
      "工具 → 自定义\n新增动作\t⌥⇧⌘P")
    panel.close()
    XCTAssertFalse(panel.isVisible)
  }

  @MainActor
  private func restoreMenusAfterTesting(_ app: NSApplication) -> @MainActor () -> Void {
    let previous = (app.mainMenu, app.windowsMenu, app.helpMenu)
    let servicesMenu = app.servicesMenu
    let originalItem = servicesMenu?.supermenu?.items.first { $0.submenu === servicesMenu }
    return {
      // AppKit keeps the registered Services menu for this process.
      if let registered = app.servicesMenu,
        let item = registered.supermenu?.items.first(where: { $0.submenu === registered }),
        item !== originalItem
      {
        item.submenu = nil
      }
      if let originalItem, originalItem.submenu !== servicesMenu {
        originalItem.submenu = servicesMenu
      }
      (app.mainMenu, app.windowsMenu, app.helpMenu) = previous
    }
  }

  @MainActor
  private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("目录中的笔记".utf8).write(to: folder.appendingPathComponent("笔记.md"))
    return folder
  }

  @MainActor
  private func waitUntil(_ ready: () async throws -> Bool) async throws {
    for _ in 0..<100 {
      if try await ready() { return }
      try await Task.sleep(for: .milliseconds(30))
    }
    XCTFail("等待菜单或侧栏状态超时")
  }

  @MainActor
  private func waitForFolderSidebar(in web: WKWebView) async throws {
    try await waitUntil {
      let visible = try? await web.evaluateJavaScript(
        """
        !document.querySelector('.analysis-panel-collapsed') &&
          !document.querySelector('.sidebar-library').hidden &&
          document.querySelector('.sidebar-file-list').textContent.includes('笔记')
        """)
      return visible as? Bool == true
    }
  }

  @MainActor
  private func assertMenu(
    _ menu: NSMenu, _ titles: [String], file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertEqual(
      menu.items.map { $0.isSeparatorItem ? "-" : $0.title }, titles, file: file, line: line)
  }

  @MainActor
  private func assertShortcuts(
    _ menu: NSMenu, _ expected: [(String, String, NSEvent.ModifierFlags)],
    file: StaticString = #filePath, line: UInt = #line
  ) {
    assertShortcuts(menu.items, expected, file: file, line: line)
  }

  @MainActor
  private func assertShortcuts(
    _ menuItems: [NSMenuItem], _ expected: [(String, String, NSEvent.ModifierFlags)],
    file: StaticString = #filePath, line: UInt = #line
  ) {
    let items = menuItems.filter { !$0.keyEquivalent.isEmpty }
    XCTAssertEqual(items.map(\.title), expected.map(\.0), file: file, line: line)
    for (item, shortcut) in zip(items, expected) {
      XCTAssertEqual(item.keyEquivalent, shortcut.1, item.title, file: file, line: line)
      XCTAssertEqual(item.keyEquivalentModifierMask, shortcut.2, item.title, file: file, line: line)
    }
  }
}

@MainActor
private final class MenuDocumentWindow: NSWindow {
  var testSheet: NSWindow?
  override var isKeyWindow: Bool { true }
  override var attachedSheet: NSWindow? { testSheet }
}

@MainActor
private final class MenuUpdateDriver: NativeUpdateDriver {
  var sessionInProgress = false
  var canCheckForUpdates = true
  private(set) var checkCount = 0

  func checkForUpdates() { checkCount += 1 }
  func apply(automaticChecks: Bool, automaticDownloads: Bool) {}
  func resetUpdateCycle() {}
}

@MainActor
private final class MenuRecentDocuments: RecentDocumentListManaging {
  var recentDocumentURLs = [URL(fileURLWithPath: "/tmp/笔记.md")]
  func noteNewRecentDocumentURL(_ url: URL) { recentDocumentURLs.insert(url, at: 0) }
  func clearRecentDocuments() { recentDocumentURLs.removeAll() }
}
