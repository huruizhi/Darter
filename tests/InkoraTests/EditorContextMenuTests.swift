import AppKit
import WebKit
import XCTest

final class EditorContextMenuTests: XCTestCase {
  private final class EditorWindow: NSWindow {
    override var isKeyWindow: Bool { true }
  }

  @MainActor
  func testTableMenuEditsTheClickedCellAndSupportsOneStepUndoAndRedo() throws {
    let bom = "\u{FEFF}"
    let prefix = "正文  \r\n\r\n"
    let table = "|A|B|\r\n|---|---|\r\n|甲|乙丙|\r\n|丁|戊|\r\n"
    let suffix = "\r\n保留  \r\n"
    let raw = prefix + table + suffix
    let actions: [(String?, String, String)] = [
      (nil, "下方插入行", "rows === 'A,B;甲,乙丙;,;丁,戊'"),
      (nil, "左侧插入列", "rows === 'A,,B;甲,,乙丙;丁,,戊'"),
      ("列对齐", "居中", "alignments === ',center'"),
      ("整表对齐", "全部右对齐", "alignments === 'right,right'"),
      (nil, "格式化表格", "rows === 'A,B;甲,乙丙;丁,戊'"),
      (nil, "删除当前行", "rows === 'A,B;丁,戊'"),
      (nil, "删除当前列", "rows === 'A;甲;丁'"),
    ]
    for (submenu, title, expected) in actions {
      try withEditor(bom + raw, expectedSnapshotText: raw) { controller, web in
        _ = try js(
          """
          document.querySelector('#editor').focus();
          getSelection().collapse(document.querySelector('#editor > p').firstChild, 1);
          """, web)
        let menu = try openMenu(
          in: web, target: "tbody tr:first-child td:last-child", textOffset: 1)
        XCTAssertEqual(
          try js(
            """
            (() => {
              const selection = getSelection();
              return selection.isCollapsed && selection.anchorOffset === 0 &&
                document.querySelector('tbody tr:first-child td:last-child').contains(selection.anchorNode);
            })()
            """, web) as? Bool, true, title)
        let tableItems = menu.items.dropFirst(7).prefix(12).map(\.title)
        XCTAssertEqual(
          tableItems,
          [
            "上方插入行", "下方插入行", "左侧插入列", "右侧插入列", "",
            "删除当前行", "删除当前列", "删除表格", "", "列对齐", "整表对齐", "格式化表格",
          ])
        XCTAssertNotNil(menu.item(withTitle: "粗体"))
        XCTAssertNotNil(menu.item(withTitle: "插入链接…"))
        XCTAssertNil(menu.item(withTitle: "段落与标题"))
        XCTAssertNil(menu.item(withTitle: "列表与块"))
        let actionMenu =
          try submenu.map { try XCTUnwrap(menu.item(withTitle: $0)?.submenu) } ?? menu
        let item = try XCTUnwrap(actionMenu.item(withTitle: title))
        XCTAssertTrue(item.isEnabled, title)
        actionMenu.performActionForItem(at: actionMenu.index(of: item))

        let edited = try waitForSnapshot(controller, revision: 1)
        XCTAssertTrue(edited.hasPrefix(prefix), title)
        XCTAssertTrue(edited.hasSuffix(suffix), title)
        XCTAssertNotEqual(edited, raw, title)
        XCTAssertEqual(
          try js(
            """
            (() => {
              const table = document.querySelector('#editor table');
              const rows = Array.from(table.rows, row => Array.from(row.cells, cell => cell.textContent).join(',')).join(';');
              const alignments = Array.from(table.rows[0].cells, cell => cell.style.textAlign).join(',');
              return \(expected);
            })()
            """, web) as? Bool, true, title)
        if title == "格式化表格" {
          XCTAssertEqual(
            edited, prefix + "| A | B |\r\n| --- | --- |\r\n| 甲 | 乙丙 |\r\n| 丁 | 戊 |\r\n" + suffix
          )
        }
        controller.inkoraUndo(nil)
        XCTAssertEqual(try waitForSnapshot(controller, revision: 2), raw, title)
        XCTAssertFalse(controller.canPerformEditorCommand(.undo), title)
        controller.inkoraRedo(nil)
        XCTAssertEqual(try waitForSnapshot(controller, revision: 3), edited, title)
        if title == "格式化表格" {
          let document = try XCTUnwrap(controller.document)
          let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString + ".md")
          defer { try? FileManager.default.removeItem(at: url) }
          document.attachSidebarEditor(controller)
          var saved: Result<Void, Error>?
          document.save(to: url, ofType: "net.daringfireball.markdown", for: .saveAsOperation) {
            saved = $0.map(Result.failure) ?? .success(())
          }
          try spin { saved != nil }
          try XCTUnwrap(saved).get()
          XCTAssertEqual(try Data(contentsOf: url), Data((bom + edited).utf8))
        }
      }
    }
  }

  @MainActor
  func testTableMenuDisablesDeletionForAnEmptyHeaderAndSingleColumn() throws {
    try withEditor("| |\n| --- |\n| |\n") { _, web in
      let header = try openMenu(in: web, target: "#editor th")
      XCTAssertEqual(header.item(withTitle: "删除当前行")?.isEnabled, false)
      XCTAssertEqual(header.item(withTitle: "删除当前列")?.isEnabled, false)
      XCTAssertEqual(
        try js("document.querySelector('#editor th').contains(getSelection().anchorNode)", web)
          as? Bool,
        true)
      let body = try openMenu(in: web, target: "#editor td")
      XCTAssertEqual(body.item(withTitle: "删除当前行")?.isEnabled, true)
      XCTAssertEqual(body.item(withTitle: "删除当前列")?.isEnabled, false)
      XCTAssertEqual(
        body.item(withTitle: "列对齐")?.submenu?.item(withTitle: "默认对齐")?.state, .on)
    }
  }

  @MainActor
  func testTableLinkActionsFollowTheSelectionWhileCopyUsesTheClickedLink() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let raw = "正文\n\n| A | B |\n| --- | --- |\n| 甲 | 前缀 [链接](./table-link) |\n"
    try withEditor(raw, pasteboard: pasteboard) { controller, web in
      _ = try js(
        """
        document.querySelector('#editor').focus();
        getSelection().collapse(document.querySelector('#editor > p').firstChild, 1);
        """, web)
      let link = "tbody td a"
      let fromParagraph = try openMenu(in: web, target: link, textOffset: 0)
      XCTAssertTrue(fromParagraph.item(withTitle: "插入链接…")?.isEnabled == true)
      XCTAssertNil(fromParagraph.item(withTitle: "编辑链接…"))
      let copy = try XCTUnwrap(fromParagraph.item(withTitle: "复制链接地址"))
      fromParagraph.performActionForItem(at: fromParagraph.index(of: copy))
      XCTAssertEqual(pasteboard.string(forType: .string), "./table-link")

      _ = try js("getSelection().collapse(document.querySelector('\(link)').firstChild, 1)", web)
      let withinLink = try openMenu(in: web, target: link, textOffset: 0)
      XCTAssertTrue(withinLink.item(withTitle: "编辑链接…")?.isEnabled == true)
      let remove = try XCTUnwrap(withinLink.item(withTitle: "移除链接"))
      XCTAssertTrue(remove.isEnabled)
      withinLink.performActionForItem(at: withinLink.index(of: remove))
      XCTAssertEqual(
        try waitForSnapshot(controller, revision: 1),
        raw.replacingOccurrences(of: "[链接](./table-link)", with: "链接"))
    }
  }

  @MainActor
  func testOpenLinkMenuUsesClickedDestinationAndNavigatesLocalAnchors() throws {
    let raw = """
      | 表格 |
      | --- |
      | 前缀 [打开](https://example.test/table) |

      [跳转](#中文标题)

      # 中文标题
      """
    var opened: [URL] = []
    try withEditor(
      raw,
      linkOpenCoordinator: LinkOpenCoordinator(externalURLOpener: {
        opened.append($0)
        return true
      })
    ) { controller, web in
      let menu = try openMenu(in: web, target: "td a", textOffset: 0)
      let open = try XCTUnwrap(menu.item(withTitle: "打开链接"))
      let copy = try XCTUnwrap(menu.item(withTitle: "复制链接地址"))
      XCTAssertEqual(menu.index(of: open) + 1, menu.index(of: copy))
      XCTAssertTrue(open.isEnabled)
      menu.performActionForItem(at: menu.index(of: open))
      XCTAssertEqual(opened.map(\.absoluteString), ["https://example.test/table"])

      let anchorMenu = try openMenu(in: web, target: "#editor > p a", textOffset: 0)
      let anchor = try XCTUnwrap(anchorMenu.item(withTitle: "打开链接"))
      anchorMenu.performActionForItem(at: anchorMenu.index(of: anchor))
      try wait("document.querySelector('h1').contains(getSelection().anchorNode)", web)
      XCTAssertEqual(opened.count, 1)
      XCTAssertEqual(try waitForSnapshot(controller, revision: 0), raw)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    }
  }

  @MainActor
  func testNativeMenuAppliesBoldInVisualSourceAndSplit() throws {
    for mode in ["visual", "source", "split"] {
      try withEditor("甲乙正文\r\n") { controller, web in
        if mode != "visual" {
          _ = try js("document.querySelector('.editor-mode-\(mode)').click()", web)
        }
        _ = try js(
          """
          (() => {
            const editor = document.querySelector('#editor'); editor.focus();
            if (editor instanceof HTMLTextAreaElement) editor.setSelectionRange(0, 2, 'backward');
            else getSelection().setBaseAndExtent(editor.querySelector('p').firstChild, 2,
              editor.querySelector('p').firstChild, 0);
          })()
          """, web)
        let menu = try openMenu(in: web, target: "#editor", textOffset: mode == "visual" ? 0 : nil)
        XCTAssertNil(menu.item(withTitle: "Reload"))
        let bold = try XCTUnwrap(menu.item(withTitle: "粗体"), mode)
        XCTAssertTrue(bold.isEnabled, mode)
        menu.performActionForItem(at: menu.index(of: bold))
        if mode != "visual" {
          try wait("document.querySelector('#editor').value === '**甲乙**正文\\n'", web)
          _ = try js("document.querySelector('.source-draft-apply').click()", web)
          _ = try js("document.querySelector('.editor-mode-visual').click()", web)
        }
        try wait("document.querySelector('#editor strong')?.textContent === '甲乙'", web)
        XCTAssertEqual(try snapshot(controller), "**甲乙**正文\r\n", mode)
      }
    }
  }

  @MainActor
  func testVisualMenuUsesClickedLinkAndConsumesSnapshotOnce() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try withEditor("**bold** [label](./old)\r\n", pasteboard: pasteboard) { controller, web in
      _ = try js(
        """
        (() => {
          document.querySelector('#editor').focus();
          const text = document.querySelector('#editor strong').firstChild;
          getSelection().setBaseAndExtent(text, 4, text, 0);
        })()
        """, web)
      let event = try postContextMenu(in: web, target: "#editor a", textOffset: 2)
      let menu = populatedMenu(in: web, event: event)
      XCTAssertEqual(menu.items.first?.title, "查询测试")
      XCTAssertNil(menu.item(withTitle: "Reload"))
      XCTAssertNil(menu.item(withTitle: "Open Link"))
      XCTAssertEqual(menu.item(withTitle: "全选")?.action, #selector(NSText.selectAll(_:)))
      XCTAssertEqual(menu.item(withTitle: "粗体")?.state, .off)
      XCTAssertEqual(
        try js("getSelection().isCollapsed && getSelection().anchorOffset === 2", web) as? Bool,
        true)
      let copyLink = try XCTUnwrap(menu.item(withTitle: "复制链接地址"))
      menu.performActionForItem(at: menu.index(of: copyLink))
      XCTAssertEqual(pasteboard.string(forType: .string), "./old")
      XCTAssertTrue(populatedMenu(in: web, event: event).items.isEmpty)
      let edit = try XCTUnwrap(menu.item(withTitle: "编辑链接…"))
      XCTAssertTrue(edit.isEnabled)
      menu.performActionForItem(at: menu.index(of: edit))
      try wait("document.querySelector('.link-editor-href')?.value === './old'", web)
      _ = try js(
        "document.querySelector('.link-editor-href').value = './new'; document.querySelector('.link-editor-save').click()",
        web)
      try wait("document.querySelector('#editor a')?.getAttribute('href') === './new'", web)
      XCTAssertEqual(try snapshot(controller), "**bold** [label](./new)\r\n")
    }
  }

  @MainActor
  func testSourceHitTestingAndCompositionProtectTheSelection() throws {
    try withEditor("## abcdef ghijkl\n") { controller, web in
      _ = try js(
        """
        document.querySelector('.editor-mode-source').click();
        document.querySelector('#editor').setSelectionRange(3, 9, 'backward');
        """, web)
      let selected = try openMenu(in: web, target: "#editor", textOffset: 5)
      XCTAssertEqual(
        try js("document.querySelector('#editor').selectionDirection", web) as? String, "backward")
      XCTAssertEqual(
        selected.item(withTitle: "段落与标题")?.submenu?.item(withTitle: "二级标题")?.state, .on)
      let oldBold = try XCTUnwrap(selected.item(withTitle: "粗体"))
      XCTAssertTrue(oldBold.isEnabled)
      _ = try js("document.querySelector('#editor').setSelectionRange(10, 16, 'backward')", web)
      selected.performActionForItem(at: selected.index(of: oldBold))
      var refreshed = false
      controller.refreshEditorCommands { refreshed = true }
      try spin { refreshed }
      XCTAssertEqual(
        try js("document.querySelector('#editor').value", web) as? String, "## abcdef ghijkl\n")

      let moved = try openMenu(in: web, target: "#editor", textOffset: 5)
      XCTAssertNotNil(moved.item(withTitle: "粗体"))
      XCTAssertEqual(try js("document.querySelector('#editor').selectionStart", web) as? Int, 5)
      XCTAssertEqual(try js("document.querySelector('#editor').selectionEnd", web) as? Int, 5)
      _ = try js(
        """
        document.querySelector('#editor').setSelectionRange(3, 9, 'backward');
        document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionstart', {bubbles: true}));
        """, web)
      let composing = try openMenu(in: web, target: "#editor", textOffset: 12)
      XCTAssertEqual(try js("document.querySelector('#editor').selectionStart", web) as? Int, 3)
      XCTAssertEqual(try js("document.querySelector('#editor').selectionEnd", web) as? Int, 9)
      XCTAssertEqual(
        try js("document.querySelector('#editor').selectionDirection", web) as? String, "backward")
      for title in ["剪切", "粘贴", "全选", "粗体", "插入链接…"] {
        XCTAssertEqual(composing.item(withTitle: title)?.isEnabled, false, title)
      }
      _ = try js(
        "document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionend', {bubbles:true}))",
        web)
    }
  }

  @MainActor
  func testCodeBlockHidesFormattingAndOpensItsBoundSource() throws {
    try withEditor("```text\ncode\n```\n") { controller, web in
      XCTAssertTrue(try openMenu(in: web, target: ".editor-topbar").items.isEmpty)
      let menu = try openMenu(in: web, target: "#editor code", textOffset: 2)
      XCTAssertNil(menu.item(withTitle: "粗体"))
      XCTAssertNil(menu.item(withTitle: "段落与标题"))
      XCTAssertNil(menu.item(withTitle: "列表与块"))
      let source = try XCTUnwrap(menu.item(withTitle: "编辑当前块源码…"))
      XCTAssertTrue(source.isEnabled)
      menu.performActionForItem(at: menu.index(of: source))
      try wait(
        "document.querySelector('.block-source-editor textarea')?.value.includes('code')", web)
      XCTAssertEqual(try snapshot(controller), "```text\ncode\n```\n")
    }
  }

  @MainActor
  private func openMenu(in web: InkoraWebView, target: String, textOffset: Int? = nil) throws
    -> NSMenu
  {
    try populatedMenu(
      in: web, event: postContextMenu(in: web, target: target, textOffset: textOffset))
  }

  @MainActor
  private func postContextMenu(in web: InkoraWebView, target: String, textOffset: Int?) throws
    -> NSEvent
  {
    let coordinates = try XCTUnwrap(
      try js(
        """
        (() => {
          const target = document.querySelector('\(target)');
          let x = 0, y = 0;
          if (target instanceof HTMLTableCellElement) {
            const bounds = target.getBoundingClientRect();
            x = bounds.left + bounds.width / 2; y = bounds.top + bounds.height / 2;
          }
          const offset = \(textOffset ?? -1);
          if (offset >= 0) {
            if (target instanceof HTMLTextAreaElement) {
              const box = target.getBoundingClientRect(), style = getComputedStyle(target);
              const context = document.createElement('canvas').getContext('2d');
              context.font = style.fontSize + ' ' + style.fontFamily;
              x = box.left + target.clientLeft + parseFloat(style.paddingLeft) +
                context.measureText(target.value.slice(0, offset)).width + 1;
              y = box.top + target.clientTop + parseFloat(style.paddingTop) + parseFloat(style.fontSize) / 2;
            } else {
              const text = (target.querySelector('p') ?? target).firstChild;
              const range = new Range(); range.setStart(text, offset); range.setEnd(text, offset + 1);
              const rect = range.getBoundingClientRect();
              x = rect.x + 1; y = rect.y + rect.height / 2;
            }
          }
          target.dispatchEvent(new MouseEvent('contextmenu',
            { bubbles: true, cancelable: true, button: 2, clientX: x, clientY: y }));
          return [x, y];
        })()
        """, web) as? [Double])
    let x = coordinates[0]
    let y = coordinates[1]
    return try XCTUnwrap(
      NSEvent.mouseEvent(
        with: .rightMouseDown,
        location: web.convert(.init(x: x, y: web.isFlipped ? y : web.bounds.height - y), to: nil),
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: web.window?.windowNumber ?? 0, context: nil, eventNumber: 1,
        clickCount: 1, pressure: 1))
  }

  @MainActor
  private func populatedMenu(in web: InkoraWebView, event: NSEvent) -> NSMenu {
    let menu = NSMenu()
    menu.addItem(withTitle: "Reload", action: nil, keyEquivalent: "")
    menu.addItem(withTitle: "Open Link", action: nil, keyEquivalent: "")
    let lookup = menu.addItem(withTitle: "查询测试", action: nil, keyEquivalent: "")
    lookup.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierLookUp")
    web.willOpenMenu(menu, with: event)
    XCTAssertFalse(web.window?.isVisible ?? true)
    return menu
  }

  @MainActor
  private func withEditor(
    _ raw: String, expectedSnapshotText: String? = nil, pasteboard: NSPasteboard = .general,
    linkOpenCoordinator: LinkOpenCoordinator = LinkOpenCoordinator(),
    body: (EditorViewController, InkoraWebView) throws -> Void
  ) throws {
    let document = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self),
      clipboardPasteboard: { pasteboard }, linkOpenCoordinator: linkOpenCoordinator)
    let window = EditorWindow(contentViewController: controller)
    window.setContentSize(NSSize(width: 900, height: 600))
    let web = try XCTUnwrap(controller.view as? InkoraWebView)
    XCTAssertTrue(window.makeFirstResponder(web))
    defer { window.close() }
    try wait("!!document.querySelector('#editor.ProseMirror')", web)
    XCTAssertEqual(try snapshot(controller), expectedSnapshotText ?? raw)
    try body(controller, web)
  }

  @MainActor
  private func js(_ script: String, _ web: WKWebView) throws -> Any? {
    var response: Result<Any?, Error>?
    web.evaluateJavaScript(script) { value, error in
      response = error.map(Result.failure) ?? .success(value)
    }
    try spin { response != nil }
    return try XCTUnwrap(response).get()
  }

  @MainActor
  private func wait(_ script: String, _ web: WKWebView) throws {
    try spin { try js(script, web) as? Bool == true }
  }

  @MainActor
  private func snapshot(_ controller: EditorViewController) throws -> String {
    try readSnapshot(controller).text
  }

  @MainActor
  private func waitForSnapshot(_ controller: EditorViewController, revision: Int) throws -> String {
    var snapshot = try readSnapshot(controller)
    try spin {
      if snapshot.revision == revision { return true }
      snapshot = try readSnapshot(controller)
      return snapshot.revision == revision
    }
    return snapshot.text
  }

  @MainActor
  private func readSnapshot(_ controller: EditorViewController) throws -> BridgeSnapshot {
    var response: Result<BridgeSnapshot, Error>?
    controller.requestSnapshot { response = $0 }
    try spin { response != nil }
    return try XCTUnwrap(response).get()
  }

  @MainActor
  private func spin(_ condition: () throws -> Bool) throws {
    let deadline = Date().addingTimeInterval(5)
    while try !condition() {
      guard Date() < deadline else { throw EditorBridgeError.requestTimedOut }
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
  }
}
