import AppKit

@MainActor
final class MainMenuController: NSObject, NSMenuItemValidation {
  private let application: NSApplication
  private let documentController: NSDocumentController
  private let openRecentMenu: OpenRecentMenuController
  private let presentKeyboardShortcuts: (NSPanel) -> Void
  private let chooseFolder: (@escaping (URL?) -> Void) -> Void
  private let editorResourceBundle: Bundle
  private let showFolderDocument: (InkoraDocument) -> Void
  private let defaultMarkdownApp: DefaultMarkdownAppService
  private let presentDefaultMarkdownAlert: (String, String, NSAlert.Style) -> Void
  private var choosingFolder = false
  private var settingDefaultMarkdownApp = false
  private lazy var keyboardShortcutsPanel = KeyboardShortcutsPanel()
  private let editorCommandMenus = EditorCommandMenus()
  private let applicationMenu = NSMenu(title: "Darter")
  private lazy var defaultMarkdownAppItem: NSMenuItem = {
    let item = NSMenuItem(
      title: "设为默认 Markdown 应用…", action: #selector(setDefaultMarkdownApp(_:)), keyEquivalent: "")
    item.target = self
    return item
  }()
  private lazy var servicesMenu = application.servicesMenu ?? NSMenu(title: "服务")
  private var updateMenu: UpdateMenuController?

  init(
    application: NSApplication, documentController: NSDocumentController,
    openRecentMenu: OpenRecentMenuController,
    presentKeyboardShortcuts: @escaping (NSPanel) -> Void = { $0.makeKeyAndOrderFront(nil) },
    chooseFolder: @escaping (@escaping (URL?) -> Void) -> Void = {
      SidebarWorkspaceBridge.chooseDirectory(for: nil, completion: $0)
    },
    showFolderDocument: @escaping (InkoraDocument) -> Void = { $0.showWindows() },
    editorResourceBundle: Bundle = .main,
    defaultMarkdownApp: DefaultMarkdownAppService = DefaultMarkdownAppService(),
    presentDefaultMarkdownAlert: @escaping (String, String, NSAlert.Style) -> Void = {
      title, information, style in
      let alert = NSAlert()
      alert.messageText = title
      alert.informativeText = information
      alert.alertStyle = style
      alert.addButton(withTitle: "好")
      alert.runModal()
    }
  ) {
    self.application = application
    self.documentController = documentController
    self.openRecentMenu = openRecentMenu
    self.presentKeyboardShortcuts = presentKeyboardShortcuts
    self.chooseFolder = chooseFolder
    self.showFolderDocument = showFolderDocument
    self.editorResourceBundle = editorResourceBundle
    self.defaultMarkdownApp = defaultMarkdownApp
    self.presentDefaultMarkdownAlert = presentDefaultMarkdownAlert
  }

  func install() {
    let mainMenu = NSMenu()
    buildApplicationMenu()
    addSubmenu(applicationMenu, to: mainMenu)
    addSubmenu(makeFileMenu(), to: mainMenu)
    let editMenu = makeEditMenu()
    addSubmenu(editMenu, to: mainMenu)
    editorCommandMenus.install(in: mainMenu, editMenu: editMenu)
    let windowsMenu = makeWindowsMenu()
    addSubmenu(windowsMenu, to: mainMenu)
    let helpMenu = makeHelpMenu()
    addSubmenu(helpMenu, to: mainMenu)

    application.mainMenu = mainMenu
    application.servicesMenu = servicesMenu
    application.windowsMenu = windowsMenu
    application.helpMenu = helpMenu
  }

  func installUpdateMenu(_ controller: UpdateMenuController) {
    let defaultAppIndex = applicationMenu.index(of: defaultMarkdownAppItem)
    guard defaultAppIndex >= 0, updateMenu == nil else { return }
    updateMenu = controller
    applicationMenu.insertItem(controller.checkItem, at: defaultAppIndex)
    applicationMenu.insertItem(controller.settingsItem, at: defaultAppIndex + 1)
  }

  private func buildApplicationMenu() {
    addItem(
      "关于 Darter", #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      to: applicationMenu, target: application)
    applicationMenu.addItem(.separator())
    applicationMenu.addItem(defaultMarkdownAppItem)
    applicationMenu.addItem(.separator())
    // AppKit can keep its original Services menu when the main menu is replaced.
    servicesMenu.supermenu?.items.first { $0.submenu === servicesMenu }?.submenu = nil
    let servicesItem = NSMenuItem(title: "服务", action: nil, keyEquivalent: "")
    servicesItem.submenu = servicesMenu
    applicationMenu.addItem(servicesItem)
    applicationMenu.addItem(.separator())
    addItem(
      "隐藏 Darter", #selector(NSApplication.hide(_:)),
      to: applicationMenu, key: "h", target: application)
    addItem(
      "隐藏其他", #selector(NSApplication.hideOtherApplications(_:)),
      to: applicationMenu, key: "h", modifiers: [.command, .option], target: application)
    addItem(
      "全部显示", #selector(NSApplication.unhideAllApplications(_:)),
      to: applicationMenu, target: application)
    applicationMenu.addItem(.separator())
    addItem(
      "退出 Darter", #selector(NSApplication.terminate(_:)),
      to: applicationMenu, key: "q", target: application)
  }

  private func makeFileMenu() -> NSMenu {
    let menu = NSMenu(title: "文件")
    addItem(
      "新建", #selector(NSDocumentController.newDocument(_:)),
      to: menu, key: "n", target: documentController)
    addItem(
      "打开…", #selector(NSDocumentController.openDocument(_:)),
      to: menu, key: "o", target: documentController)
    addItem(
      "打开文件夹…", #selector(openFolder(_:)),
      to: menu, key: "o", modifiers: [.command, .option], target: self)
    menu.addItem(openRecentMenu.menuItem)
    menu.addItem(.separator())
    addItem("关闭", #selector(NSWindow.performClose(_:)), to: menu, key: "w")
    addItem("保存", #selector(saveCurrentDocument(_:)), to: menu, key: "s", target: self)
    addItem(
      "另存为…", #selector(saveCurrentDocumentAs(_:)),
      to: menu, key: "S", modifiers: [.command, .shift], target: self)
    return menu
  }

  private func makeEditMenu() -> NSMenu {
    let menu = NSMenu(title: "编辑")
    addItem("撤销", #selector(EditorViewController.inkoraUndo(_:)), to: menu, key: "z")
    addItem(
      "重做", #selector(EditorViewController.inkoraRedo(_:)),
      to: menu, key: "Z", modifiers: [.command, .shift])
    menu.addItem(.separator())
    addItem("剪切", #selector(NSText.cut(_:)), to: menu, key: "x")
    addItem("复制", #selector(NSText.copy(_:)), to: menu, key: "c")
    addItem("粘贴", #selector(NSText.paste(_:)), to: menu, key: "v")
    addItem("全选", #selector(NSText.selectAll(_:)), to: menu, key: "a")
    return menu
  }

  private func makeWindowsMenu() -> NSMenu {
    let menu = NSMenu(title: "窗口")
    addItem("最小化", #selector(NSWindow.performMiniaturize(_:)), to: menu, key: "m")
    addItem("缩放", #selector(NSWindow.performZoom(_:)), to: menu)
    menu.addItem(.separator())
    addItem("前置全部窗口", #selector(NSApplication.arrangeInFront(_:)), to: menu, target: application)
    return menu
  }

  private func makeHelpMenu() -> NSMenu {
    let menu = NSMenu(title: "帮助")
    addItem("键盘快捷键", #selector(showKeyboardShortcuts(_:)), to: menu, target: self)
    return menu
  }

  private func addSubmenu(_ submenu: NSMenu, to menu: NSMenu) {
    let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
    item.submenu = submenu
    menu.addItem(item)
  }

  private func addItem(
    _ title: String, _ action: Selector, to menu: NSMenu, key: String = "",
    modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil
  ) {
    let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
    item.keyEquivalentModifierMask = modifiers
    item.target = target
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(setDefaultMarkdownApp(_:)):
      guard !settingDefaultMarkdownApp else { return false }
      item.state = defaultMarkdownApp.isDefault ? .on : .off
      return true
    case #selector(openFolder(_:)):
      return canOpenFolder
    case #selector(saveCurrentDocument(_:)), #selector(saveCurrentDocumentAs(_:)):
      return documentForSave != nil
    default:
      return true
    }
  }

  @objc private func setDefaultMarkdownApp(_ sender: Any?) {
    guard !settingDefaultMarkdownApp else { return }
    let extensions = DefaultMarkdownAppService.fileExtensions.map { "." + $0 }.joined(
      separator: "、")
    let associated = "\(extensions) 文件默认由 Darter 打开。"
    if defaultMarkdownApp.isDefault {
      defaultMarkdownAppItem.state = .on
      presentDefaultMarkdownAlert("Darter 已是默认 Markdown 应用", associated, .informational)
      return
    }

    settingDefaultMarkdownApp = true
    defaultMarkdownAppItem.isEnabled = false
    Task {
      let result: Result<DefaultMarkdownAppService.SettingResult, Error>
      do {
        result = .success(try await defaultMarkdownApp.setAsDefault())
      } catch {
        result = .failure(error)
      }
      settingDefaultMarkdownApp = false
      defaultMarkdownAppItem.isEnabled = validateMenuItem(defaultMarkdownAppItem)
      let manual = "也可以在访达中对相应文件选择「显示简介 → 打开方式 → 全部更改…」。"
      switch result {
      case .success(let setting) where setting.failures.isEmpty:
        presentDefaultMarkdownAlert("已将 Darter 设为默认 Markdown 应用", associated, .informational)
      case .success(let setting):
        let title = setting.succeeded.isEmpty ? "未能设置默认 Markdown 应用" : "已设置部分 Markdown 文件类型"
        let reasons = setting.failures.map { failure in
          let typeLabel =
            failure.type.preferredFilenameExtension.map { "." + $0 }
            ?? failure.type.identifier
          return "\(typeLabel)（\(failure.type.identifier)）\n\(failure.reason)"
        }
        let guidance = "如果 macOS 弹出系统确认框，请点击确认。\(manual)"
        presentDefaultMarkdownAlert(title, (reasons + [guidance]).joined(separator: "\n"), .warning)
      case .failure(let error):
        presentDefaultMarkdownAlert(
          "未能设置默认 Markdown 应用", "\(error.localizedDescription)\n\(manual)", .warning)
      }
    }
  }

  private var activeEditor: EditorViewController? {
    documentController.documents.lazy.flatMap(\.windowControllers)
      .compactMap(\.window).first(where: \.isKeyWindow)?
      .contentViewController as? EditorViewController
  }

  private var canOpenFolder: Bool {
    guard !choosingFolder, application.modalWindow == nil else { return false }
    if let activeEditor { return activeEditor.canOpenSidebarFolder }
    return documentController.documents.allSatisfy { $0.windowControllers.isEmpty }
  }

  @objc private func openFolder(_ sender: Any?) {
    guard canOpenFolder else { return }
    if let activeEditor {
      activeEditor.openSidebarFolder()
      return
    }
    choosingFolder = true
    chooseFolder { [weak self] url in
      guard let self, self.choosingFolder else { return }
      self.choosingFolder = false
      guard let url else { return }
      let document = InkoraDocument(editorResourceBundle: self.editorResourceBundle)
      document.fileType = self.documentController.defaultType ?? "net.daringfireball.markdown"
      document.sidebarFolderAccess = SidebarWorkspaceBridge.FolderAccess(url)
      document.opensSidebarFolderWhenReady = true
      self.documentController.addDocument(document)
      document.makeWindowControllers()
      self.showFolderDocument(document)
    }
  }

  private var documentForSave: NSDocument? {
    guard !(application.keyWindow is KeyboardShortcutsPanel) else { return nil }
    return documentController.currentDocument
  }

  @objc private func saveCurrentDocument(_ sender: Any?) {
    documentForSave?.save(nil)
  }

  @objc private func saveCurrentDocumentAs(_ sender: Any?) {
    documentForSave?.saveAs(nil)
  }

  @objc private func showKeyboardShortcuts(_ sender: Any?) {
    guard let mainMenu = application.mainMenu else { return }
    keyboardShortcutsPanel.update(from: mainMenu)
    presentKeyboardShortcuts(keyboardShortcutsPanel)
  }
}
