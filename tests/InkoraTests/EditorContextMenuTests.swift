import AppKit
import WebKit
import XCTest

final class EditorContextMenuTests: XCTestCase {
  private final class EditorWindow: NSWindow {
    override var isKeyWindow: Bool { true }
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
    _ raw: String, pasteboard: NSPasteboard = .general,
    body: (EditorViewController, InkoraWebView) throws -> Void
  ) throws {
    let document = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self),
      clipboardPasteboard: { pasteboard })
    let window = EditorWindow(contentViewController: controller)
    window.setContentSize(NSSize(width: 900, height: 600))
    let web = try XCTUnwrap(controller.view as? InkoraWebView)
    XCTAssertTrue(window.makeFirstResponder(web))
    defer { window.close() }
    try wait("!!document.querySelector('#editor.ProseMirror')", web)
    XCTAssertEqual(try snapshot(controller), raw)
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
    var response: Result<BridgeSnapshot, Error>?
    controller.requestSnapshot { response = $0 }
    try spin { response != nil }
    return try XCTUnwrap(response).get().text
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
