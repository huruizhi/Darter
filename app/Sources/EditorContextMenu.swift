import AppKit
import WebKit

struct EditorContextMenuSnapshot: Decodable {
  enum InlineMark: String, Decodable { case bold, italic, strike, code }

  let documentID: String
  let revision: Int
  let loadRequestID: String
  let viewMode: BridgeEditorViewMode
  let selectionAnchor: Int
  let selectionHead: Int
  let sourceDraftBinding: BridgeSourceDraftCommandBinding?
  let tableCommandBinding: String?
  let availableCommands: Set<BridgeEditorCommand>
  let activeInlineMarks: Set<InlineMark>
  let headingLevel: Int
  let taskListActive: Bool
  let inBlockquote: Bool
  let inCodeBlock: Bool
  let linkHref: String?
  let canOpenBlockSource: Bool
  let composing: Bool
  let x: CGFloat
  let y: CGFloat

  var isValid: Bool {
    let safePosition = 0...BridgeProtocolV1.maxSafeRevision
    guard !documentID.isEmpty, !loadRequestID.isEmpty, safePosition.contains(revision),
      safePosition.contains(selectionAnchor), safePosition.contains(selectionHead),
      (0...6).contains(headingLevel), x.isFinite, y.isFinite
    else { return false }
    guard let binding = sourceDraftBinding else { return true }
    return (try? binding.validate()) != nil && binding.loadRequestID == loadRequestID
      && binding.viewMode == viewMode
  }

  func matches(_ state: BridgeEditorState) -> Bool {
    documentID == state.documentID && revision == state.revision && viewMode == state.viewMode
      && selectionAnchor == state.selectionAnchor && selectionHead == state.selectionHead
      && sourceDraftBinding == state.sourceDraftBinding
  }
}

@MainActor
final class EditorContextMenu: NSObject, WKScriptMessageHandler {
  private struct Pending {
    let snapshot: EditorContextMenuSnapshot
    let epoch: UUID
    let receivedAt: TimeInterval
  }

  private final class ActionItem: NSMenuItem {
    private var perform: (() -> Void)?

    init(
      _ title: String, enabled: Bool = true, checked: Bool = false, perform: @escaping () -> Void
    ) {
      self.perform = perform
      super.init(title: title, action: #selector(invoke), keyEquivalent: "")
      target = self
      isEnabled = enabled
      state = checked ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func invoke() {
      guard isEnabled, let perform else { return }
      self.perform = nil
      perform()
    }
  }

  typealias CommandItem = (String, BridgeEditorCommand, Bool) -> NSMenuItem

  private let currentEpoch: (EditorContextMenuSnapshot) -> UUID?
  private let canWrite: () -> Bool
  private let pasteboard: () -> NSPasteboard
  private let performCommand:
    (BridgeEditorCommand, EditorContextMenuSnapshot, @escaping () -> Bool) -> Void
  private var pending: Pending?
  private var eventID = UUID()

  // A table group can use the same guarded command items and snapshot binding.
  var additionalItems: ((EditorContextMenuSnapshot, CommandItem) -> [NSMenuItem])?

  init(
    currentEpoch: @escaping (EditorContextMenuSnapshot) -> UUID?,
    canWrite: @escaping () -> Bool,
    pasteboard: @escaping () -> NSPasteboard,
    performCommand:
      @escaping (BridgeEditorCommand, EditorContextMenuSnapshot, @escaping () -> Bool) -> Void
  ) {
    self.currentEpoch = currentEpoch
    self.canWrite = canWrite
    self.pasteboard = pasteboard
    self.performCommand = performCommand
  }

  func userContentController(
    _ controller: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard message.name == "darterContextMenu", message.frameInfo.isMainFrame,
      message.frameInfo.securityOrigin.protocol == EditorResourceSchemeHandler.scheme,
      message.frameInfo.securityOrigin.host == "app"
    else { return }
    pending = nil
    eventID = UUID()
    guard let serialized = message.body as? String, serialized.utf8.count <= 32_768,
      let snapshot = try? JSONDecoder().decode(
        EditorContextMenuSnapshot.self, from: Data(serialized.utf8)),
      snapshot.isValid, let epoch = currentEpoch(snapshot)
    else { return }
    pending = Pending(
      snapshot: snapshot, epoch: epoch, receivedAt: ProcessInfo.processInfo.systemUptime)
  }

  func populate(_ menu: NSMenu, event: NSEvent, in webView: WKWebView) {
    let lookup = menu.items.first { $0.identifier?.rawValue == "WKMenuItemIdentifierLookUp" }
    menu.removeAllItems()
    let candidate = pending
    pending = nil
    let localPoint = webView.convert(event.locationInWindow, from: nil)
    let y = webView.isFlipped ? localPoint.y : webView.bounds.height - localPoint.y
    guard let candidate, ProcessInfo.processInfo.systemUptime - candidate.receivedAt < 1,
      abs(localPoint.x - candidate.snapshot.x) <= 2, abs(y - candidate.snapshot.y) <= 2,
      candidate.epoch == currentEpoch(candidate.snapshot)
    else { return }

    let snapshot = candidate.snapshot
    let menuEventID = eventID
    let isCurrent: () -> Bool = { [weak self] in
      guard let self else { return false }
      return self.eventID == menuEventID && self.currentEpoch(snapshot) == candidate.epoch
    }
    let canWriteNow: () -> Bool = { [weak self, weak webView] in
      isCurrent() && !snapshot.composing && webView?.inputContext?.client.hasMarkedText() != true
        && self?.canWrite() == true
    }
    let composing = snapshot.composing || webView.inputContext?.client.hasMarkedText() == true
    let writable = canWriteNow()
    let commandItem: CommandItem = { [weak self] title, command, checked in
      ActionItem(
        title, enabled: writable && snapshot.availableCommands.contains(command), checked: checked
      ) {
        guard canWriteNow() else { return }
        self?.performCommand(command, snapshot, canWriteNow)
      }
    }

    menu.autoenablesItems = false
    if let lookup {
      menu.addItem(lookup)
      menu.addItem(.separator())
    }
    if let items = additionalItems?(snapshot, commandItem), !items.isEmpty {
      for item in items { menu.addItem(item) }
      menu.addItem(.separator())
    }
    let hasSelection = snapshot.selectionAnchor != snapshot.selectionHead
    addStandardItem(
      "剪切", action: #selector(NSText.cut(_:)), enabled: writable && hasSelection, to: menu)
    addStandardItem("复制", action: #selector(NSText.copy(_:)), enabled: hasSelection, to: menu)
    addStandardItem("粘贴", action: #selector(NSText.paste(_:)), enabled: writable, to: menu)
    addStandardItem("全选", action: #selector(NSText.selectAll(_:)), enabled: !composing, to: menu)
    menu.addItem(.separator())

    if let href = snapshot.linkHref {
      menu.addItem(commandItem("编辑链接…", .insertLink, false))
      menu.addItem(
        ActionItem("复制链接地址") { [weak self] in
          guard isCurrent(), let pasteboard = self?.pasteboard() else { return }
          pasteboard.clearContents()
          pasteboard.setString(href, forType: .string)
        })
      menu.addItem(commandItem("移除链接", .removeLink, false))
    } else {
      menu.addItem(commandItem("插入链接…", .insertLink, false))
    }

    if !snapshot.inCodeBlock { appendFormats(to: menu, snapshot: snapshot, item: commandItem) }
    if snapshot.viewMode == .visual, snapshot.canOpenBlockSource {
      menu.addItem(.separator())
      menu.addItem(commandItem("编辑当前块源码…", .blockSource, false))
    }
  }

  private func addStandardItem(_ title: String, action: Selector, enabled: Bool, to menu: NSMenu) {
    menu.addItem(withTitle: title, action: action, keyEquivalent: "").isEnabled = enabled
  }

  private func appendFormats(
    to menu: NSMenu, snapshot: EditorContextMenuSnapshot, item: CommandItem
  ) {
    let inlineMarks: [BridgeEditorCommand: EditorContextMenuSnapshot.InlineMark] = [
      .formatBold: .bold, .formatItalic: .italic, .formatStrike: .strike, .formatInlineCode: .code,
    ]
    menu.addItem(.separator())
    for (title, command, _, _) in EditorCommandMenus.inlineFormatShortcuts {
      let active = inlineMarks[command].map(snapshot.activeInlineMarks.contains) ?? false
      menu.addItem(item(title, command, active))
    }

    let textStyles = addSubmenu("段落与标题", to: menu)
    for (level, shortcut) in EditorCommandMenus.textStyleShortcuts.enumerated() {
      textStyles.addItem(item(shortcut.0, shortcut.1, level == snapshot.headingLevel))
    }
    textStyles.addItem(.separator())
    for (title, command, _, _) in EditorCommandMenus.headingStepShortcuts {
      textStyles.addItem(item(title, command, false))
    }

    let blocks = addSubmenu("列表与块", to: menu)
    blocks.addItem(item("无序列表", .formatBulletList, false))
    blocks.addItem(item("有序列表", .formatOrderedList, false))
    blocks.addItem(item("任务列表", .formatTaskList, snapshot.taskListActive))
    blocks.addItem(.separator())
    blocks.addItem(item("增加列表缩进", .formatIndentList, false))
    blocks.addItem(item("减少列表缩进", .formatOutdentList, false))
    blocks.addItem(.separator())
    blocks.addItem(item("引用", .formatQuote, snapshot.inBlockquote))
    blocks.addItem(item("代码块", .insertCodeBlock, false))
  }

  private func addSubmenu(_ title: String, to menu: NSMenu) -> NSMenu {
    let submenu = NSMenu(title: title)
    submenu.autoenablesItems = false
    menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
    return submenu
  }
}
