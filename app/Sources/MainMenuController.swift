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
  private var choosingFolder = false
  private lazy var keyboardShortcutsPanel = KeyboardShortcutsPanel()
  private let editorCommandMenus = EditorCommandMenus()
  private let applicationMenu = NSMenu(title: "Darter")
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
    editorResourceBundle: Bundle = .main
  ) {
    self.application = application
    self.documentController = documentController
    self.openRecentMenu = openRecentMenu
    self.presentKeyboardShortcuts = presentKeyboardShortcuts
    self.chooseFolder = chooseFolder
    self.showFolderDocument = showFolderDocument
    self.editorResourceBundle = editorResourceBundle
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
    let servicesIndex = applicationMenu.indexOfItem(withSubmenu: servicesMenu)
    guard servicesIndex >= 0, updateMenu == nil else { return }
    updateMenu = controller
    applicationMenu.insertItem(controller.checkItem, at: servicesIndex)
    applicationMenu.insertItem(controller.settingsItem, at: servicesIndex + 1)
    applicationMenu.insertItem(.separator(), at: servicesIndex + 2)
  }

  private func buildApplicationMenu() {
    addItem(
      "关于 Darter", #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      to: applicationMenu, target: application)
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
    case #selector(openFolder(_:)):
      canOpenFolder
    case #selector(saveCurrentDocument(_:)), #selector(saveCurrentDocumentAs(_:)):
      documentForSave != nil
    default:
      true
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
