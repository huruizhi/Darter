import AppKit

@MainActor
final class SidebarContextMenu: NSMenu {
  enum Action: String {
    case open = "打开"
    case newMarkdown = "新建 Markdown 文件…"
    case newFolder = "新建文件夹…"
    case rename = "重命名…"
    case trash = "移到废纸篓"
    case copyPath = "复制相对路径"
    case reveal = "在访达中显示"
  }

  enum Prompt {
    case name(action: Action, initial: String)
    case confirmTrash(name: String)
    case error(String)
  }

  enum Answer {
    case name(String)
    case confirmed
    case cancelled
  }

  typealias MenuPresenter = (NSMenu, NSPoint, NSView?) -> Void
  typealias PromptPresenter = (Prompt, NSWindow?, @escaping (Answer) -> Void) -> Void
  typealias WorkspaceRevealer = (URL) -> Void
  typealias DocumentReviewer = (InkoraDocument, @escaping (Bool) -> Void) -> Void

  private var handler: ((Action) -> Void)?

  init(kind: SidebarCatalog.MenuTarget.Kind, handler: @escaping (Action) -> Void) {
    self.handler = handler
    super.init(title: "")
    autoenablesItems = false
    if kind == .file {
      add(.open)
      addItem(.separator())
    }
    add(.newMarkdown)
    add(.newFolder)
    addItem(.separator())
    if kind != .root {
      add(.rename)
      add(.trash)
      addItem(.separator())
      add(.copyPath)
    }
    add(.reveal)
  }

  @available(*, unavailable)
  required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  private func add(_ action: Action) {
    let item = NSMenuItem(title: action.rawValue, action: #selector(invoke(_:)), keyEquivalent: "")
    item.target = self
    item.representedObject = action.rawValue
    addItem(item)
  }

  @objc private func invoke(_ item: NSMenuItem) {
    guard let raw = item.representedObject as? String, let action = Action(rawValue: raw) else {
      return
    }
    let selected = handler
    handler = nil
    selected?(action)
  }

  static let showMenu: MenuPresenter = { menu, point, view in
    guard let view, view.window != nil else { return }
    menu.popUp(positioning: nil, at: point, in: view)
  }

  static let showPrompt: PromptPresenter = { prompt, window, completion in
    guard let window, window.attachedSheet == nil else {
      completion(.cancelled)
      return
    }
    let alert = NSAlert()
    switch prompt {
    case .name(let action, let initial):
      alert.messageText = String(action.rawValue.dropLast())
      alert.informativeText = "请输入名称。"
      alert.addButton(withTitle: action == .rename ? "重命名" : "新建")
      alert.addButton(withTitle: "取消")
      let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
      input.stringValue = initial
      alert.accessoryView = input
      alert.window.initialFirstResponder = input
      alert.beginSheetModal(for: window) { response in
        completion(response == .alertFirstButtonReturn ? .name(input.stringValue) : .cancelled)
      }
    case .confirmTrash(let name):
      alert.alertStyle = .warning
      alert.messageText = "确定要将“\(name)”移到废纸篓吗？"
      alert.addButton(withTitle: "取消")
      alert.addButton(withTitle: Action.trash.rawValue)
      alert.beginSheetModal(for: window) { response in
        completion(response == .alertSecondButtonReturn ? .confirmed : .cancelled)
      }
    case .error(let message):
      alert.alertStyle = .warning
      alert.messageText = message
      alert.addButton(withTitle: "好")
      alert.beginSheetModal(for: window) { _ in completion(.cancelled) }
    }
  }

  static let reviewDocument: DocumentReviewer = { document, completion in
    guard document.encodingError == nil, !document.isBareCRReadOnly,
      let editor = document.windowControllers.lazy.compactMap({
        $0.window?.contentViewController as? EditorViewController
      }).first
    else {
      completion(true)
      return
    }
    // The snapshot rejects a pending draft or unresolved input without committing IME.
    editor.requestRecoverySnapshot { result in
      guard case .success(let snapshot) = result else {
        completion(false)
        return
      }
      completion(
        snapshot.documentID == document.bridgeDocumentID
          && snapshot.revision == document.bridgeRevision)
    }
  }
}
