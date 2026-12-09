import WebKit
import XCTest

final class EditorWebViewTests: XCTestCase {
  @MainActor
  func testViewMenuChecksFollowEachDocumentAndReadingWidth() async throws {
    let type = "net.daringfireball.markdown"
    let raw = "\u{FEFF}# 第一份\r\n\r\n__正文__  \n"
    let document = InkoraDocument()
    let other = InkoraDocument()
    let readOnly = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: type)
    try other.read(from: Data("# 第二份\n".utf8), ofType: type)
    try readOnly.read(from: Data("# 只读\r保留原文\r".utf8), ofType: type)
    let controllers = [document, other, readOnly].map {
      EditorViewController(document: $0, resourceBundle: Bundle(for: Self.self))
    }
    for controller in controllers {
      controller.loadViewIfNeeded()
      _ = try await waitForSnapshot(from: controller)
    }
    let first = controllers[0]
    let second = controllers[1]
    let viewer = controllers[2]
    let web = try XCTUnwrap(first.view as? WKWebView)
    let menu = NSMenu()
    let commandMenus = EditorCommandMenus()
    commandMenus.install(in: menu, editMenu: NSMenu())
    let viewMenu = try XCTUnwrap(menu.item(withTitle: "显示")?.submenu)
    let modes: [BridgeEditorCommand] = [.visualMode, .sourceMode, .splitMode]
    let widths: [BridgeEditorCommand] = [.readingWidth760, .readingWidth900]
    let items = try (modes + widths).map { command in
      try XCTUnwrap(viewMenu.items.first { $0.representedObject as? String == command.rawValue })
    }
    for item in items { XCTAssertNil(item.target) }
    XCTAssertEqual(items[0].keyEquivalent, "1")
    XCTAssertEqual(items[1].keyEquivalent, "2")
    for item in items.prefix(2) {
      XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .option, .shift])
    }
    XCTAssertEqual(items[2].keyEquivalent, String(UnicodeScalar(NSF6FunctionKey)!))
    XCTAssertEqual(items[2].keyEquivalentModifierMask, [.shift])

    func checked(using controller: EditorViewController) -> [String] {
      items.compactMap { item in
        _ = controller.validateUserInterfaceItem(item)
        return item.state == .on ? item.representedObject as? String : nil
      }
    }

    func pressShortcut(_ item: NSMenuItem, character: String, keyCode: UInt16) throws {
      // A hostless menu needs an explicit target to dispatch a synthetic key event.
      item.target = first
      defer { item.target = nil }
      let event = try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: item.keyEquivalentModifierMask,
          timestamp: 0, windowNumber: 0, context: nil, characters: character,
          charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
      XCTAssertTrue(viewMenu.performKeyEquivalent(with: event))
    }

    XCTAssertEqual(checked(using: first), ["visualMode", "readingWidth900"])
    first.inkoraEditorAction(items[2])
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('.source-split-preview')"
    ) {
      $0 as? Bool == true
    }
    try await waitForEditorCommand(.sourceMode, enabled: true, in: first)
    XCTAssertEqual(checked(using: first), ["splitMode", "readingWidth900"])
    first.inkoraEditorAction(items[3])
    _ = try await waitForJavaScriptValue(
      in: web,
      script:
        "document.querySelector('.editor-workspace').style.getPropertyValue('--writing-width')"
    ) { $0 as? String == "760px" }
    XCTAssertEqual(checked(using: first), ["splitMode", "readingWidth760"])
    XCTAssertEqual(checked(using: second), ["visualMode", "readingWidth900"])
    XCTAssertEqual(checked(using: first), ["splitMode", "readingWidth760"])

    let toggled = try await web.evaluateJavaScript(
      """
      !document.querySelector('#editor').dispatchEvent(new KeyboardEvent('keydown', {
        key: 'F6', shiftKey: true, bubbles: true, cancelable: true
      }))
      """)
    XCTAssertEqual(toggled as? Bool, true)
    try await waitForEditorCommand(.sourceMode, enabled: false, in: first)
    XCTAssertEqual(checked(using: first), ["sourceMode", "readingWidth760"])
    _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-visual').click()")
    try await waitForEditorCommand(.sourceMode, enabled: true, in: first)
    XCTAssertEqual(checked(using: first), ["visualMode", "readingWidth760"])

    try pressShortcut(items[1], character: "2", keyCode: 19)
    try await waitForEditorCommand(.visualMode, enabled: true, in: first)
    XCTAssertEqual(checked(using: first), ["sourceMode", "readingWidth760"])
    try pressShortcut(items[0], character: "1", keyCode: 18)
    try await waitForEditorCommand(.sourceMode, enabled: true, in: first)
    XCTAssertEqual(checked(using: first), ["visualMode", "readingWidth760"])

    XCTAssertEqual(checked(using: viewer), ["readingWidth900"])
    for item in items.prefix(3) { XCTAssertFalse(viewer.validateUserInterfaceItem(item)) }
    XCTAssertTrue(viewer.validateUserInterfaceItem(items[3]))
    XCTAssertEqual(checked(using: first), ["visualMode", "readingWidth760"])
    viewMenu.delegate?.menuNeedsUpdate?(viewMenu)
    XCTAssertTrue(items.allSatisfy { $0.state == .off })

    let snapshots = try await [
      requestText(from: first), requestText(from: second), requestText(from: viewer),
    ]
    XCTAssertEqual(snapshots, [String(raw.dropFirst()), "# 第二份\n", "# 只读\r保留原文\r"])
    XCTAssertEqual(try document.data(ofType: type), Data(raw.utf8))
  }

  @MainActor
  func testViewMenuDisablesCommandsForADocumentWithoutAKeyWindow() async throws {
    let document = InkoraDocument()
    let type = "net.daringfireball.markdown"
    let raw = "# 文档\r\n\r\n正文  \n"
    try document.read(from: Data(raw.utf8), ofType: type)
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    let window = NSWindow(contentViewController: controller)
    let web = try XCTUnwrap(controller.view as? WKWebView)
    XCTAssertTrue(controller.view.window === window)
    XCTAssertFalse(window.isVisible)
    XCTAssertNil(NSApplication.shared.keyWindow)
    _ = try await waitForSnapshot(from: controller)
    controller.performEditorCommand(.splitMode)
    try await waitForEditorCommand(.sourceMode, enabled: true, in: controller)
    controller.performEditorCommand(.readingWidth760)
    _ = try await waitForJavaScriptValue(
      in: web,
      script:
        "document.querySelector('.editor-workspace').style.getPropertyValue('--writing-width')"
    ) { $0 as? String == "760px" }

    let menu = NSMenu()
    let edit = NSMenu()
    let commandMenus = EditorCommandMenus()
    commandMenus.install(in: menu, editMenu: edit)
    let view = try XCTUnwrap(menu.item(withTitle: "显示")?.submenu)
    for name in ["visualMode", "sourceMode", "splitMode", "readingWidth760", "readingWidth900"] {
      let item = try XCTUnwrap(view.items.first { $0.representedObject as? String == name })
      XCTAssertNil(item.target)
      item.state = .on
      XCTAssertFalse(controller.validateUserInterfaceItem(item), name)
      XCTAssertEqual(item.state, .off, name)
    }
    let find = try XCTUnwrap(edit.items.first { $0.representedObject as? String == "find" })
    XCTAssertTrue(controller.validateUserInterfaceItem(find))
    XCTAssertEqual(try document.data(ofType: type), Data(raw.utf8))
  }

  @MainActor
  func testSplitPreviewPairsAndCompositionKeepTheNativeRevisionStableUntilApply() async throws {
    let raw = "# 原题\r\n\r\n公式 $x^2$\n"
    let document = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('#editor math')"
    ) { $0 as? Bool == true }
    let initial = try await requestText(from: controller)
    XCTAssertEqual(initial, raw)
    let revision = document.bridgeRevision
    try await waitForEditorCommand(.splitMode, enabled: true, in: controller)
    controller.performEditorCommand(.splitMode)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('.source-split-preview math msup')"
    ) { $0 as? Bool == true }
    let layout = try await web.evaluateJavaScript(
      "getComputedStyle(document.querySelector('.editor-host')).display")
    XCTAssertEqual(layout as? String, "grid")
    web.setFrameSize(NSSize(width: 480, height: 320))
    let toolbarClearsTitlebar = try await web.evaluateJavaScript(
      """
      (() => {
        const title = document.querySelector('.editor-titlebar').getBoundingClientRect();
        const submit = document.querySelector('.source-draft-apply').getBoundingClientRect();
        return document.documentElement.classList.contains('native-chrome') &&
          title.height > 0 && submit.height > 0 && submit.top >= title.bottom;
      })()
      """)
    XCTAssertEqual(toolbarClearsTitlebar as? Bool, true)
    let paired = try await web.evaluateJavaScript(
      """
      (() => {
        const area = document.querySelector('textarea#editor');
        area.focus();
        area.setSelectionRange(4, 4);
        area.dispatchEvent(new KeyboardEvent('keydown', {key:'（',bubbles:true,cancelable:true}));
        return area.value.startsWith('# 原题（）') && area.selectionStart === 5;
      })()
      """)
    XCTAssertEqual(paired as? Bool, true)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.performEditorCommand(.undo)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!document.querySelector('textarea#editor').value.includes('（）')"
    ) { $0 as? Bool == true }
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.performEditorCommand(.redo)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.source-split-preview h1').textContent === '原题（）'"
    ) { $0 as? Bool == true }
    XCTAssertEqual(document.bridgeRevision, revision)
    let previewDuringComposition = try await web.evaluateJavaScript(
      """
      (() => {
        const area = document.querySelector('textarea#editor');
        area.dispatchEvent(new CompositionEvent('compositionstart', {bubbles:true}));
        area.value = area.value.replace('（）','（中文）');
        area.dispatchEvent(new InputEvent('input', {
          bubbles:true, isComposing:true, inputType:'insertCompositionText', data:'中文'
        }));
        return document.querySelector('.source-split-preview h1').textContent;
      })()
      """)
    XCTAssertEqual(previewDuringComposition as? String, "原题（）")
    try await waitForEditorCommand(.sourceMode, enabled: false, in: controller)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('textarea#editor').dispatchEvent(
        new CompositionEvent('compositionend', {bubbles:true,data:'中文'}))
      """)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.source-split-preview h1').textContent === '原题（中文）'"
    ) { $0 as? Bool == true }
    let menu = NSMenu()
    let commandMenus = EditorCommandMenus()
    commandMenus.install(in: menu, editMenu: NSMenu())
    let viewMenu = try XCTUnwrap(menu.item(withTitle: "显示")?.submenu)
    let sourceItem = try XCTUnwrap(
      viewMenu.items.first { $0.representedObject as? String == "sourceMode" })
    let visualItem = try XCTUnwrap(
      viewMenu.items.first { $0.representedObject as? String == "visualMode" })
    _ = try await web.evaluateJavaScript(
      "document.querySelector('#editor').setSelectionRange(2, 4, 'backward')")
    XCTAssertTrue(controller.validateUserInterfaceItem(sourceItem))
    controller.inkoraEditorAction(sourceItem)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!document.querySelector('.source-split-preview')"
    ) { $0 as? Bool == true }
    try await waitForEditorCommand(.sourceMode, enabled: false, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(sourceItem))
    XCTAssertEqual(sourceItem.state, .on)
    XCTAssertFalse(controller.validateUserInterfaceItem(visualItem))
    XCTAssertEqual(visualItem.state, .off)
    controller.inkoraEditorAction(visualItem)
    let sourceDraft =
      try await web.evaluateJavaScript(
        """
        (() => {
          const area = document.querySelector('textarea#editor');
          return [area.value, area.selectionStart, area.selectionEnd, area.selectionDirection];
        })()
        """) as? [Any]
    XCTAssertEqual(sourceDraft?[0] as? String, "# 原题（中文）\n\n公式 $x^2$\n")
    XCTAssertEqual(sourceDraft?[1] as? Int, 2)
    XCTAssertEqual(sourceDraft?[2] as? Int, 4)
    XCTAssertEqual(sourceDraft?[3] as? String, "backward")
    XCTAssertEqual(document.bridgeRevision, revision)
    XCTAssertEqual(try document.data(ofType: "net.daringfireball.markdown"), Data(raw.utf8))

    try await waitForEditorCommand(.applySource, enabled: true, in: controller)
    controller.performEditorCommand(.applySource)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.source-draft-apply').disabled"
    ) { $0 as? Bool == true }
    try await waitForEditorCommand(.visualMode, enabled: true, in: controller)
    controller.inkoraEditorAction(visualItem)
    try await waitForEditorCommand(.sourceMode, enabled: true, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(visualItem))
    XCTAssertEqual(visualItem.state, .on)
    let expected = "# 原题（中文）\r\n\r\n公式 $x^2$\n"
    let saved = try await requestText(from: controller)
    XCTAssertEqual(Data(saved.utf8), Data(expected.utf8))
    XCTAssertEqual(document.bridgeRevision, revision + 1)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.performEditorCommand(.undo)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestText(from: controller)
    XCTAssertEqual(Data(undone.utf8), Data(raw.utf8))
    controller.performEditorCommand(.redo)
    try await waitForEditorCommand(.redo, enabled: false, in: controller)
    let redone = try await requestText(from: controller)
    XCTAssertEqual(Data(redone.utf8), Data(expected.utf8))
  }

  @MainActor
  func testBlockSourceMenuPreviewsAndAppliesOneMarkdownEdit() async throws {
    let raw = "# 原题\r\n\r\n__保留__\n"
    let document = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "document.querySelector('#editor h1')?.textContent === '原题'"
    ) { $0 as? Bool == true }
    let initial = try await requestText(from: controller)
    XCTAssertEqual(initial, raw)

    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let item = try XCTUnwrap(
      menu.items.flatMap { $0.submenu?.items ?? [] }.first {
        $0.representedObject as? String == "blockSource"
      })
    try await waitForEditorCommand(.blockSource, enabled: true, in: controller)
    let before = document.bridgeRevision
    controller.inkoraEditorAction(item)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: """
        document.activeElement === document.querySelector('.block-source-editor[open] textarea')
        """
    ) { $0 as? Bool == true }
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const area = document.querySelector('.block-source-editor textarea');
        area.value = '## 新的**标题**';
        area.dispatchEvent(new InputEvent('input', {bubbles:true, inputType:'insertText'}));
      })()
      """)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: """
        document.querySelector('.block-source-preview h2 strong')?.textContent === '标题' &&
          !!document.querySelector('#editor h1')
        """
    ) { $0 as? Bool == true }
    XCTAssertEqual(document.bridgeRevision, before)
    try await waitForEditorCommand(.applySource, enabled: true, in: controller)
    controller.performEditorCommand(.applySource)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: """
        !document.querySelector('.block-source-editor') && !!document.querySelector('#editor h2 strong')
        """
    ) { $0 as? Bool == true }
    let applied = try await requestText(from: controller)
    XCTAssertEqual(applied, "## 新的**标题**\r\n\r\n__保留__\n")
    XCTAssertEqual(document.bridgeRevision, before + 1)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.performEditorCommand(.undo)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "document.activeElement?.id === 'editor' && !!document.querySelector('#editor h1')"
    ) { $0 as? Bool == true }
    let undone = try await requestText(from: controller)
    XCTAssertEqual(undone, raw)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.performEditorCommand(.redo)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "document.activeElement?.id === 'editor' && !!document.querySelector('#editor h2')"
    ) { $0 as? Bool == true }
    let redone = try await requestText(from: controller)
    XCTAssertEqual(redone, applied)
  }

  @MainActor
  func testShiftedFormatMenuShortcutsMatchAppKitKeyEvents() throws {
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let format = try XCTUnwrap(mainMenu.item(withTitle: "格式")?.submenu)
    let recorder = EditorMenuShortcutRecorder()
    for item in format.items where !item.isSeparatorItem {
      item.target = recorder
      item.action = #selector(EditorMenuShortcutRecorder.record(_:))
    }
    let shortcuts: [(String, UInt16, BridgeEditorCommand)] = [
      ("X", 7, .formatStrike), ("&", 26, .formatOrderedList), ("*", 28, .formatBulletList),
      (">", 47, .formatQuote),
    ]
    for (character, keyCode, command) in shortcuts {
      let event = try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
          timestamp: 0, windowNumber: 0, context: nil, characters: character,
          charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
      XCTAssertTrue(format.performKeyEquivalent(with: event))
      XCTAssertEqual(recorder.commands.last, command.rawValue)
    }
  }

  @MainActor
  func testHeadingStepMenuShortcutsOnlyMatchWithOption() throws {
    _ = NSApplication.shared
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let format = try XCTUnwrap(mainMenu.item(withTitle: "格式")?.submenu)
    let recorder = EditorMenuShortcutRecorder()
    for item in format.items where !item.isSeparatorItem {
      item.target = recorder
      item.action = #selector(EditorMenuShortcutRecorder.record(_:))
    }
    let shortcuts: [(String, String, UInt16, BridgeEditorCommand, BridgeEditorCommand)] = [
      ("]", "‘", 30, .formatIncreaseHeading, .formatIndentList),
      ("[", "“", 33, .formatDecreaseHeading, .formatOutdentList),
    ]
    for (key, optionCharacter, code, heading, list) in shortcuts {
      for (command, characters, modifiers) in [
        (heading, optionCharacter, NSEvent.ModifierFlags([.command, .option])),
        (list, key, NSEvent.ModifierFlags.command),
      ] {
        let event = try XCTUnwrap(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        let previousCount = recorder.commands.count
        XCTAssertTrue(format.performKeyEquivalent(with: event))
        XCTAssertEqual(Array(recorder.commands.dropFirst(previousCount)), [command.rawValue])
      }
    }
  }

  @MainActor
  func testInsertMenuShortcutsDispatchOnce() throws {
    _ = NSApplication.shared
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let recorder = EditorMenuShortcutRecorder()
    let shortcuts: [(String, String, String, UInt16, NSEvent.ModifierFlags, BridgeEditorCommand)] =
      [
        ("插入表格…", "†", "t", 17, [.command, .option], .insertTable),
        ("图片…", "I", "I", 34, [.command, .shift], .insertImage),
        ("链接…", "k", "k", 40, [.command], .insertLink),
        ("移除链接", "K", "K", 40, [.command, .shift], .removeLink),
        ("代码块", "ç", "c", 8, [.command, .option], .insertCodeBlock),
      ]
    let table = try XCTUnwrap(insert.item(withTitle: "表格")?.submenu)
    XCTAssertEqual(table.items.first?.title, "插入表格…")
    XCTAssertEqual(
      table.items.dropFirst().map { $0.isSeparatorItem ? "" : $0.title },
      [
        "", "在上方插入行", "在下方插入行", "删除当前行",
        "", "在左侧插入列", "在右侧插入列", "删除当前列",
        "", "左对齐", "居中", "右对齐", "取消对齐", "整表对齐", "", "格式化表格", "", "删除表格",
      ])
    let alignment = try XCTUnwrap(table.item(withTitle: "整表对齐")?.submenu)
    XCTAssertEqual(alignment.items.map(\.title), ["左对齐", "居中", "右对齐"])
    XCTAssertEqual(
      alignment.items.compactMap { $0.representedObject as? String },
      ["tableAlignAllLeft", "tableAlignAllCenter", "tableAlignAllRight"])
    XCTAssertTrue(alignment.items.allSatisfy { $0.keyEquivalent.isEmpty })
    XCTAssertEqual(
      insert.items.map { $0.isSeparatorItem ? "" : $0.title },
      [
        "表格", "", "图片…", "从剪贴板插入图片…", "链接…", "从剪贴板插入链接…", "移除链接", "",
        "代码块", "行内数学公式…", "数学公式块…", "水平分隔线", "Mermaid 图表", "脚注",
      ])
    XCTAssertEqual(insert.item(withTitle: "从剪贴板插入图片…")?.keyEquivalent, "")
    let clipboardLink = try XCTUnwrap(insert.item(withTitle: "从剪贴板插入链接…"))
    XCTAssertTrue(clipboardLink.keyEquivalent.isEmpty)
    XCTAssertEqual(clipboardLink.representedObject as? String, "insertClipboardLink")
    let inlineMath = try XCTUnwrap(insert.item(withTitle: "行内数学公式…"))
    XCTAssertTrue(inlineMath.keyEquivalent.isEmpty)
    XCTAssertTrue(inlineMath.keyEquivalentModifierMask.isEmpty)
    XCTAssertEqual(inlineMath.representedObject as? String, "insertInlineMath")
    XCTAssertEqual(insert.item(withTitle: "数学公式块…")?.keyEquivalent, "")
    XCTAssertEqual(
      insert.item(withTitle: "数学公式块…")?.representedObject as? String, "insertMathBlock")
    XCTAssertEqual(insert.item(withTitle: "水平分隔线")?.keyEquivalent, "")
    XCTAssertEqual(
      insert.item(withTitle: "水平分隔线")?.representedObject as? String, "insertHorizontalRule")
    XCTAssertEqual(insert.item(withTitle: "Mermaid 图表")?.keyEquivalent, "")
    XCTAssertEqual(
      insert.item(withTitle: "Mermaid 图表")?.representedObject as? String, "insertMermaid")
    XCTAssertEqual(insert.item(withTitle: "脚注")?.keyEquivalent, "")
    XCTAssertEqual(insert.item(withTitle: "脚注")?.representedObject as? String, "insertFootnote")
    for item in (Array(insert.items.dropFirst()) + table.items + alignment.items)
    where !item.isSeparatorItem && item.submenu == nil {
      XCTAssertNil(item.target)
      XCTAssertEqual(item.action, #selector(EditorViewController.inkoraEditorAction(_:)))
      item.target = recorder
      item.action = #selector(EditorMenuShortcutRecorder.record(_:))
    }
    for (title, character, unmodified, keyCode, modifiers, command) in shortcuts {
      let event = try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers,
          timestamp: 0, windowNumber: 0, context: nil, characters: character,
          charactersIgnoringModifiers: unmodified, isARepeat: false, keyCode: keyCode))
      let count = recorder.commands.count
      XCTAssertTrue(insert.performKeyEquivalent(with: event), title)
      XCTAssertEqual(Array(recorder.commands.dropFirst(count)), [command.rawValue])
    }
  }

  @MainActor
  func testNativeTableFormattingPreservesBytesAndRestoresDirectedSelection() async throws {
    let type = "net.daringfireball.markdown"
    let prefix = "__保留__  \r\n\r\n| 别处 |\r\n| --- |\r\n| 一 |\r\n\r\n"
    let table =
      "|\t甲  **乙**  | `a\\|b`\t|  [[x\\|y]]  |  \r\n"
      + "----:\t| :--  |  :-----: \t\n"
      + "|  \t| 😀中\\|文   |  末  \r\n"
      + "首| 中间\t| 末尾 |\t\n"
    let formatted =
      "| 甲  **乙** | `a\\|b` | [[x\\|y]] |  \r\n"
      + "---: | :--- | :---: \t\n"
      + "| | 😀中\\|文 | 末  \r\n"
      + "首 | 中间 | 末尾 |\t\n"
    let suffix = "\r\n# 相邻\n"
    let raw = prefix + table + suffix
    let expected = prefix + formatted + suffix
    let bom = Data([0xEF, 0xBB, 0xBF])
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("table-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try (bom + Data(raw.utf8)).write(to: url)
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let original = try await waitForSnapshot(from: controller)

    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "格式化表格"))
    let action = try XCTUnwrap(item.action)
    XCTAssertTrue(item.keyEquivalent.isEmpty)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      const text = editor.querySelectorAll('table')[1].querySelectorAll('td')[1].firstChild;
      getSelection().setBaseAndExtent(text, 5, text, 2);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    let selectionScript = """
      (() => {
        const selection = getSelection();
        return [selection.anchorOffset, selection.focusOffset,
          selection.getRangeAt(0).cloneContents().textContent];
      })()
      """
    let originalSelection = try await web.evaluateJavaScript(selectionScript) as? [AnyHashable]
    XCTAssertEqual(originalSelection, [5, 2, "中|文"])
    let cellScript = """
      (() => {
        const table = document.querySelectorAll('#editor table')[1];
        const protectedInline = table.querySelector('.protected-inline');
        return [table.querySelector('td').textContent, table.querySelector('code').textContent,
          protectedInline.dataset.inkoraRaw, protectedInline.getAttribute('contenteditable')];
      })()
      """
    let originalCells = try await web.evaluateJavaScript(cellScript) as? [String]
    XCTAssertEqual(originalCells, ["", "a|b", "[[x\\|y]]", "false"])
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(committed.text.utf8), Data(expected.utf8))
    XCTAssertEqual(committed.revision, original.revision + 1)
    let formattedSelection = try await web.evaluateJavaScript(selectionScript) as? [AnyHashable]
    XCTAssertEqual(formattedSelection, originalSelection)
    let formattedCells = try await web.evaluateJavaScript(cellScript) as? [String]
    XCTAssertEqual(formattedCells, originalCells)

    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    let noOp = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(noOp.text.utf8), Data(expected.utf8))
    XCTAssertEqual(noOp.revision, committed.revision)

    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
    XCTAssertEqual(undone.revision, committed.revision + 1)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    let undoneSelection = try await web.evaluateJavaScript(selectionScript) as? [AnyHashable]
    XCTAssertEqual(undoneSelection, originalSelection)

    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let redone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(redone.text.utf8), Data(expected.utf8))
    XCTAssertEqual(redone.revision, undone.revision + 1)
    let redoneSelection = try await web.evaluateJavaScript(selectionScript) as? [AnyHashable]
    XCTAssertEqual(redoneSelection, originalSelection)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let saved = bom + Data(expected.utf8)
    XCTAssertEqual(try Data(contentsOf: url), saved)
    document.close()
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), saved)
    reopened.close()
  }

  @MainActor
  func testNativeTableFormattingPreservesQuoteAndListPrefixesAtAnEmptyCell() async throws {
    let raw = "> - |甲|乙 |  \r\n>   |:-----|--:|\n>   || 中  | \t\r\n>\r\n> 后文\n"
    let expected = "> - | 甲 | 乙 |  \r\n>   | :--- | ---: |\n>   | | 中 | \t\r\n>\r\n> 后文\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { withExtendedLifetime(document) {} }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "格式化表格"))
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('#editor').focus();
      const cell = document.querySelector('#editor blockquote li td:first-child');
      getSelection().collapse(cell, 0);
      document.dispatchEvent(new Event('selectionchange'));
      true;
      """)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(snapshot.text.utf8), Data(expected.utf8))
    XCTAssertEqual(snapshot.revision, 1)
    let emptyCaret = try await web.evaluateJavaScript(
      "getSelection().anchorNode === document.querySelector('#editor blockquote li td:first-child') && getSelection().anchorOffset === 0"
    )
    XCTAssertEqual(emptyCaret as? Bool, true)
  }

  @MainActor
  func testNativeTableFormattingRejectsAChangeThatWouldStartAList() async throws {
    let raw = "| 甲 | 乙 |\n| --- | --- |\n-|二\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { withExtendedLifetime(document) {} }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "格式化表格"))
    let firstCell = try await web.evaluateJavaScript(
      """
      document.querySelector('#editor').focus();
      const cell = document.querySelector('#editor td:first-child');
      getSelection().collapse(cell.firstChild, 1);
      document.dispatchEvent(new Event('selectionchange'));
      cell.textContent;
      """)
    XCTAssertEqual(firstCell as? String, "-")
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(try XCTUnwrap(menu.item(withTitle: "居中"))))
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(snapshot.text.utf8), Data(raw.utf8))
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
  }

  @MainActor
  func testNativeTableMenuChangesOnlyTheSelectedTableAndRestoresDirectedSelection() async throws {
    try await exerciseNativeTableAlignment(wholeTable: false)
  }

  @MainActor
  func testNativeWholeTableAlignmentPreservesBytesAndRestoresDirectedSelection() async throws {
    try await exerciseNativeTableAlignment(wholeTable: true)
  }

  @MainActor
  private func exerciseNativeTableAlignment(wholeTable: Bool) async throws {
    let type = "net.daringfireball.markdown"
    let prefix = "__保留__  \r\n\r\n| 别处 |\r\n| --- |\r\n| 一 |\r\n\r\n"
    let table = "| 甲 | 乙 |\r\n|\t----: | :---  |\n| 一 | 😀中\\|文 | extra |"
    let suffix = "\r\n\r\n# 相邻\n"
    let raw = prefix + table + suffix
    let bom = Data([0xEF, 0xBB, 0xBF])
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("table-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try (bom + Data(raw.utf8)).write(to: url)
    var snapshotController: EditorViewController?
    let document = InkoraDocument(snapshotRequester: { completion in
      snapshotController!.requestSnapshot(completion: completion)
    })
    try document.read(from: url, ofType: type)
    document.fileURL = url
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    snapshotController = controller
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let original = try await waitForSnapshot(from: controller)

    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let submenu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let alignmentMenu =
      wholeTable ? try XCTUnwrap(submenu.item(withTitle: "整表对齐")?.submenu) : submenu
    let align = try XCTUnwrap(alignmentMenu.item(withTitle: "居中"))
    await refreshMenu(alignmentMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(align))
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('#editor').focus();
      const text = document.querySelectorAll('#editor table')[1].querySelector('td:last-child').firstChild;
      getSelection().setBaseAndExtent(text, 5, text, 2);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    await refreshMenu(alignmentMenu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(align))
    let dispatch = NSApplication.shared.sendAction(
      try XCTUnwrap(align.action), to: controller, from: align)
    XCTAssertTrue(dispatch)
    _ = try await waitForJavaScriptValue(
      in: web,
      script:
        "document.querySelectorAll('#editor table')[1].querySelector('td:last-child').style.textAlign"
    ) { $0 as? String == "center" }
    let committed = try await requestSnapshot(from: controller)
    let marker = wholeTable ? "|\t:----: | :---:  |" : "|\t----: | :---:  |"
    let expected = prefix + "| 甲 | 乙 |\r\n" + marker + "\n| 一 | 😀中\\|文 | extra |" + suffix
    XCTAssertEqual(Data(committed.text.utf8), Data(expected.utf8))
    XCTAssertEqual(committed.revision, original.revision + 1)

    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.performEditorCommand(.undo)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
    XCTAssertEqual(undone.revision, committed.revision + 1)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    let selection =
      try await web.evaluateJavaScript(
        """
        (() => {
          const selection = getSelection();
          return [selection.anchorOffset, selection.focusOffset,
            selection.getRangeAt(0).cloneContents().textContent];
        })()
        """) as? [Any]
    XCTAssertEqual(selection?[0] as? Int, 5)
    XCTAssertEqual(selection?[1] as? Int, 2)
    XCTAssertEqual(selection?[2] as? String, "中|文")
    controller.performEditorCommand(.redo)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let redone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(redone.text.utf8), Data(committed.text.utf8))
    XCTAssertEqual(redone.revision, undone.revision + 1)

    await refreshMenu(alignmentMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(align))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(align.action), to: controller, from: align))
    let noOp = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(noOp.text.utf8), Data(redone.text.utf8))
    XCTAssertEqual(noOp.revision, redone.revision)
    XCTAssertTrue(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let saved = try Data(contentsOf: url)
    XCTAssertEqual(saved, bom + Data(committed.text.utf8))
    document.close()
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), saved)
    reopened.close()
  }

  @MainActor
  func testNativeWholeTableAlignmentInNestedSingleColumnTable() async throws {
    let prefix = "> 引用\r\n>\r\n> | 甲 |\r\n> | --- |\r\n> | 一 |\r\n>\r\n> | 乙 |\n"
    let suffix = "\r\n> | 二 |\n\n尾部  "
    let raw = prefix + "> |\t:----- \t|  " + suffix
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let alignment = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu?
        .item(withTitle: "整表对齐")?.submenu)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('#editor').focus();
      const quoteCells = document.querySelectorAll('#editor blockquote td');
      getSelection().collapse(quoteCells[1].firstChild, 1);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    for (title, expected, style) in [
      ("右对齐", prefix + "> |\t-----: \t|  " + suffix, "right"),
      ("左对齐", raw, "left"),
    ] {
      let item = try XCTUnwrap(alignment.item(withTitle: title))
      await refreshMenu(alignment, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
      let revision = document.bridgeRevision
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelectorAll('#editor blockquote td')[1].style.textAlign"
      ) { $0 as? String == style }
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(expected.utf8))
      XCTAssertEqual(snapshot.revision, revision + 1)
      await refreshMenu(alignment, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(item))
    }
  }

  @MainActor
  func testNativeTableAlignmentMatrixPreservesDirectedMultiCellSelection() async throws {
    let before = "| 前 |\r\n| :---: |\r\n| 表 |\r\n\r\n"
    let start = "甲 | 乙 | 丙\n"
    let initialMarker = "---: |\t:----- | --  "
    let after = "\r\n一 | 二 | 三\n\n| 后 |\r\n| ---: |\r\n| 表 |\n"
    let raw = before + start + initialMarker + after
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let table = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let whole = try XCTUnwrap(table.item(withTitle: "整表对齐")?.submenu)
    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      const cells = editor.querySelectorAll('table')[1].querySelectorAll('td');
      window.selectAlignmentCell = (crossCell) => {
        editor.focus();
        if (crossCell) getSelection().setBaseAndExtent(cells[2].firstChild, 1, cells[0].firstChild, 0);
        else getSelection().collapse(editor.querySelectorAll('table')[1].querySelectorAll('td')[1].firstChild, 1);
        document.dispatchEvent(new Event('selectionchange'));
        return true;
      };
      selectAlignmentCell(true);
      """)
    for (menu, title, expectedMarker) in [
      (whole, "左对齐", ":--- |\t:----- | :--  "),
      (whole, "右对齐", "---: |\t-----: | --:  "),
      (whole, "居中", ":---: |\t:-----: | :--:  "),
      (table, "左对齐", ":---: |\t:----- | :--:  "),
      (table, "右对齐", ":---: |\t-----: | :--:  "),
      (table, "居中", ":---: |\t:-----: | :--:  "),
      (table, "取消对齐", ":---: |\t----- | :--:  "),
    ] {
      if menu === table { _ = try await web.evaluateJavaScript("selectAlignmentCell(false)") }
      await refreshMenu(menu, using: menus, in: controller)
      let item = try XCTUnwrap(menu.item(withTitle: title))
      XCTAssertTrue(controller.validateUserInterfaceItem(item), "\(menu.title) / \(title)")
      let oldRevision = document.bridgeRevision
      let action = try XCTUnwrap(item.action)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      let expected = before + start + expectedMarker + after
      for _ in 0..<40 {
        if document.bridgeRevision > oldRevision { break }
        try await Task.sleep(for: .milliseconds(25))
      }
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(expected.utf8), "\(menu.title) / \(title)")
      XCTAssertEqual(snapshot.revision, oldRevision + 1)
      if menu === whole {
        let selection =
          try await web.evaluateJavaScript(
            "[getSelection().anchorNode.textContent, getSelection().anchorOffset, getSelection().focusNode.textContent, getSelection().focusOffset]"
          ) as? [Any]
        XCTAssertEqual(selection?[0] as? String, "三")
        XCTAssertEqual(selection?[1] as? Int, 1)
        XCTAssertEqual(selection?[2] as? String, "一")
        XCTAssertEqual(selection?[3] as? Int, 0)
      }
      await refreshMenu(menu, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(item))
    }
  }

  @MainActor
  func testNativeWholeTableRejectsEarlierQueryAfterReturningToSameCaret() async throws {
    try await exerciseTableBindingAfterReturningToSameCaret()
  }

  @MainActor
  func testNativeTableFormattingRejectsEarlierQueryAfterReturningToSameCaret() async throws {
    try await exerciseTableBindingAfterReturningToSameCaret(formatting: true)
  }

  @MainActor
  private func exerciseTableBindingAfterReturningToSameCaret(formatting: Bool = false) async throws
  {
    let raw = "|  A | B |\n| --- | --- |\n| 一 | 二 |\n\n| C  | D |\n| --- | --- |\n| 三 | 四 |\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { withExtendedLifetime(document) {} }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let table = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let menu = formatting ? table : try XCTUnwrap(table.item(withTitle: "整表对齐")?.submenu)
    let align = try XCTUnwrap(menu.item(withTitle: formatting ? "格式化表格" : "右对齐"))
    let command = try XCTUnwrap(align.representedObject as? String)
    _ = try await web.evaluateJavaScript(
      """
      window.selectAlignmentCell = (index) => {
        const editor = document.querySelector('#editor');
        editor.focus();
        getSelection().collapse(editor.querySelectorAll('td')[index].firstChild, 1);
        document.dispatchEvent(new Event('selectionchange'));
        return getSelection().anchorNode.textContent;
      };
      const receive = window.darter.receive;
      window.darter.receive = serialized => {
        const message = JSON.parse(serialized);
        if (window.holdAlignmentQuery && message.type === 'queryState' && message.verifyTables) {
          window.holdAlignmentQuery = false;
          window.heldAlignmentQuery = serialized;
        } else {
          if (message.command === '\(command)') window.alignmentWasDispatched = true;
          receive(serialized);
        }
      };
      window.releaseAlignmentRequest = () => { receive(window.heldAlignmentQuery); return true; };
      selectAlignmentCell(0);
      """)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(align))
    _ = try await web.evaluateJavaScript("window.holdAlignmentQuery = true")
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(align.action), to: controller, from: align))
    _ = try await waitForJavaScriptValue(
      in: web, script: "typeof window.heldAlignmentQuery === 'string'"
    ) {
      $0 as? Bool == true
    }
    let second = try await web.evaluateJavaScript("selectAlignmentCell(2)") as? String
    XCTAssertEqual(second, "三")
    await refreshMenu(menu, using: menus, in: controller)
    let first = try await web.evaluateJavaScript("selectAlignmentCell(0)") as? String
    XCTAssertEqual(first, "一")
    await refreshMenu(menu, using: menus, in: controller)
    _ = try await web.evaluateJavaScript("releaseAlignmentRequest()")
    await refreshMenu(menu, using: menus, in: controller)
    let snapshot = try await requestSnapshot(from: controller)
    let dispatched =
      try await web.evaluateJavaScript("window.alignmentWasDispatched === true") as? Bool
    XCTAssertEqual(dispatched, false)
    XCTAssertEqual(Data(snapshot.text.utf8), Data(raw.utf8))
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))
    let selection =
      try await web.evaluateJavaScript(
        "[getSelection().anchorNode.textContent, getSelection().anchorOffset, getSelection().isCollapsed]"
      ) as? [Any]
    XCTAssertEqual(selection?[0] as? String, "一")
    XCTAssertEqual(selection?[1] as? Int, 1)
    XCTAssertEqual(selection?[2] as? Bool, true)
  }

  @MainActor
  func testNativeWholeTableRejectsDispatchedActionAfterWindowLosesKey() async throws {
    try await exerciseDispatchedWholeTableAction(becomesReadOnly: false)
  }

  @MainActor
  func testNativeWholeTableRejectsDispatchedActionAfterFileBecomesReadOnly() async throws {
    try await exerciseDispatchedWholeTableAction(becomesReadOnly: true)
  }

  @MainActor
  private func exerciseDispatchedWholeTableAction(becomesReadOnly: Bool) async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "| A | B |\n| --- | --- |\n| 一 | 二 |\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    document.attachSidebarEditor(controller)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "alignment-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(raw.utf8).write(to: url)
    document.fileURL = url
    document.refreshFileState()
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    XCTAssertTrue(window.makeFirstResponder(web))
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu?
        .item(withTitle: "整表对齐")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "右对齐"))
    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      getSelection().collapse(editor.querySelector('td').firstChild, 1);
      document.dispatchEvent(new Event('selectionchange'));
      const receive = window.darter.receive;
      window.darter.receive = serialized => {
        const message = JSON.parse(serialized);
        if (message.command === 'tableAlignAllRight' && !window.heldAlignmentAction) window.heldAlignmentAction = serialized;
        else {
          if (message.type === 'setBlockMathEditingAllowed') window.lastDocumentWritability = message.blockMathEditingAllowed;
          receive(serialized);
        }
      };
      window.releaseAlignmentRequest = () => {
        window.darter.receive = receive;
        receive(window.heldAlignmentAction);
        return true;
      };
      true;
      """)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    _ = try await waitForJavaScriptValue(
      in: web, script: "typeof window.heldAlignmentAction === 'string'"
    ) {
      $0 as? Bool == true
    }
    if becomesReadOnly {
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
      document.refreshFileState()
      XCTAssertEqual(document.fileState, .readOnly)
      await refreshMenu(menu, using: menus, in: controller)
      let writeFlag =
        try await web.evaluateJavaScript("window.lastDocumentWritability === false") as? Bool
      XCTAssertEqual(writeFlag, true)
    } else {
      window.editorIsKey = false
      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    }
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript("releaseAlignmentRequest()")
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(snapshot.text.utf8), Data(raw.utf8))
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))
    XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))

    if becomesReadOnly {
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
      document.refreshFileState()
      XCTAssertEqual(document.fileState, .current)
    } else {
      window.editorIsKey = true
      XCTAssertTrue(window.makeFirstResponder(web))
    }
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let applied = try await requestSnapshot(from: controller)
    XCTAssertEqual(applied.revision, 1)
    XCTAssertEqual(applied.text, "| A | B |\n| ---: | ---: |\n| 一 | 二 |\n")
  }

  @MainActor
  func testNativeWholeTableAlignsFirstQuotedTableWithDiskBOM() async throws {
    let raw = "> | 甲 |\r\n> | --- |\n> | 一 |\r\n"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "alignment-bom-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try (bom + Data(raw.utf8)).write(to: url)
    let document = InkoraDocument()
    try document.read(from: url, ofType: "net.daringfireball.markdown")
    document.fileURL = url
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let initial = try await waitForSnapshot(from: controller)
    XCTAssertEqual(initial.text, raw)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu?
        .item(withTitle: "整表对齐")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "居中"))
    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      getSelection().collapse(editor.querySelector('blockquote td').firstChild, 1);
      document.dispatchEvent(new Event('selectionchange'));
      true;
      """)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    for _ in 0..<20 {
      if document.bridgeRevision > 0 { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, "> | 甲 |\r\n> | :---: |\n> | 一 |\r\n")
    XCTAssertEqual(snapshot.revision, 1)
  }

  @MainActor
  func testNativeWholeTableAlignmentPreservesProtectedInlineThroughSave() async throws {
    let raw = "| Before [[a\\|b]] | Tail |\r\n| --- | --- |\r\n"
    let expected = "| Before [[a\\|b]] | Tail |\r\n| :---: | :---: |\r\n"
    let type = "net.daringfireball.markdown"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "protected-table-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(raw.utf8).write(to: url)
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu?
        .item(withTitle: "整表对齐")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "居中"))
    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      const text = editor.querySelector('th:last-child').firstChild;
      getSelection().setBaseAndExtent(text, 4, text, 1);
      document.dispatchEvent(new Event('selectionchange'));
      true;
      """)
    let atomScript = """
      (() => {
        const atom = document.querySelector('#editor th:first-child .protected-inline');
        return [atom.dataset.inkoraRaw, atom.dataset.inkoraKind, atom.getAttribute('contenteditable')];
      })()
      """
    let originalAtom = try await web.evaluateJavaScript(atomScript)
    let atom = try XCTUnwrap(originalAtom as? [String])
    XCTAssertEqual(atom[2], "false")
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(snapshot.text.utf8), Data(expected.utf8))
    XCTAssertEqual(snapshot.revision, 1)
    let alignedAtom = try await web.evaluateJavaScript(atomScript)
    XCTAssertEqual(alignedAtom as? [String], atom)

    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
    XCTAssertEqual(undone.revision, 2)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    let selection =
      try await web.evaluateJavaScript(
        """
        (() => {
          const selection = getSelection();
          return [selection.anchorOffset, selection.focusOffset,
            selection.getRangeAt(0).cloneContents().textContent];
        })()
        """)
      as? [Any]
    XCTAssertEqual(selection?[0] as? Int, 4)
    XCTAssertEqual(selection?[1] as? Int, 1)
    XCTAssertEqual(selection?[2] as? String, "ail")
    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let redone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(redone.text.utf8), Data(expected.utf8))
    XCTAssertEqual(redone.revision, 3)
    try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { completion.resume(throwing: error) } else { completion.resume() }
      }
    }
    let saved = try Data(contentsOf: url)
    XCTAssertEqual(saved, Data(expected.utf8))
    document.close()
    let reopened = InkoraDocument()
    defer { reopened.close() }
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), saved)
  }

  @MainActor
  func testNativeWholeTableAlignsFirstQuotedTableAfterSourceCommitWithBOM() async throws {
    let lines = "> | 甲 |\n> | --- |\n> | 一 |\n"
    let raw = "\u{FEFF}" + lines
    let (document, controller, web) = try await loadedEditor(initialText: lines)
    try await enterSourceMode(in: web)
    try await replaceSourceDraft(in: web, with: raw)
    _ = try await web.evaluateJavaScript(
      "const area = document.querySelector('textarea#editor'); area.setSelectionRange(area.value.indexOf('一')+1,area.value.indexOf('一')+1); true;"
    )
    try await applySourceDraft(in: web)
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.editor-mode-visual').click(); true;")
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor blockquote td') !== null"
    ) { $0 as? Bool == true }
    let initial = try await requestSnapshot(from: controller)
    XCTAssertEqual(initial.text, raw)
    XCTAssertEqual(initial.revision, 1)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu?
        .item(withTitle: "整表对齐")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "居中"))
    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      getSelection().collapse(editor.querySelector('blockquote td').firstChild, 1);
      document.dispatchEvent(new Event('selectionchange'));
      true;
      """)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    for _ in 0..<20 {
      if document.bridgeRevision > 1 { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, "\u{FEFF}> | 甲 |\n> | :---: |\n> | 一 |\n")
    XCTAssertEqual(snapshot.revision, 2)
  }

  @MainActor
  func testNativeWholeTableRejectsQueuedActionBeforeWindowRevocationMessage() async throws {
    try await exerciseQueuedWholeTableRevocation(becomesReadOnly: false, busyWebKit: false)
  }

  @MainActor
  func testNativeWholeTableRejectsQueuedActionBeforeWriteRevocationMessage() async throws {
    try await exerciseQueuedWholeTableRevocation(becomesReadOnly: true, busyWebKit: false)
  }

  @MainActor
  func testNativeTableFormattingRejectsQueuedActionBeforeWindowRevocationMessage() async throws {
    try await exerciseQueuedWholeTableRevocation(
      becomesReadOnly: false, busyWebKit: false, formatting: true)
  }

  @MainActor
  func testNativeTableFormattingRejectsQueuedActionBeforeWriteRevocationMessage() async throws {
    try await exerciseQueuedWholeTableRevocation(
      becomesReadOnly: true, busyWebKit: false, formatting: true)
  }

  @MainActor
  func testNativeWholeTableRejectsActionQueuedInBusyWebKitAfterWindowLosesKey() async throws {
    try await exerciseQueuedWholeTableRevocation(becomesReadOnly: false, busyWebKit: true)
  }

  @MainActor
  func testNativeWholeTableRejectsActionQueuedInBusyWebKitAfterFileBecomesReadOnly() async throws {
    try await exerciseQueuedWholeTableRevocation(becomesReadOnly: true, busyWebKit: true)
  }

  @MainActor
  private func exerciseQueuedWholeTableRevocation(
    becomesReadOnly: Bool, busyWebKit: Bool, formatting: Bool = false
  ) async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw =
      formatting
      ? "|  A | B |\n| ----- | --- |\n| 一 | 二 |\n"
      : "| A | B |\n| --- | --- |\n| 一 | 二 |\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    document.attachSidebarEditor(controller)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "alignment-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(raw.utf8).write(to: url)
    document.fileURL = url
    document.refreshFileState()
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    XCTAssertTrue(window.makeFirstResponder(web))
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let table = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let menu = formatting ? table : try XCTUnwrap(table.item(withTitle: "整表对齐")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: formatting ? "格式化表格" : "右对齐"))
    let command = try XCTUnwrap(item.representedObject as? String)
    let action = try XCTUnwrap(item.action)

    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      const cells = editor.querySelectorAll('td');
      editor.focus();
      getSelection().setBaseAndExtent(cells[1].firstChild, 1, cells[0].firstChild, 0);
      document.dispatchEvent(new Event('selectionchange'));
      const receive = window.darter.receive;
      const alignmentMessages = [];
      const busyWebKit = \(busyWebKit);
      let armAlignmentQuery = false;
      let heldAlignmentAction, heldRevocation;
      window.darter.receive = serialized => {
        const message = JSON.parse(serialized);
        if (busyWebKit && armAlignmentQuery && message.type === 'queryState' && message.verifyTables) {
          armAlignmentQuery = false;
          receive(serialized);
          const deadline = performance.now() + 1250;
          while (performance.now() < deadline) {}
        } else if (message.command === '\(command)') {
          alignmentMessages.push('execute');
          if (busyWebKit) receive(serialized);
          else heldAlignmentAction = serialized;
        } else if (message.type === 'setBlockMathEditingAllowed') {
          alignmentMessages.push('revoke');
          if (busyWebKit) receive(serialized);
          else heldRevocation = serialized;
        } else receive(serialized);
      };
      window.releaseAlignmentRequest = () => {
        window.darter.receive = receive;
        receive(heldAlignmentAction);
        receive(heldAlignmentAction);
        receive(heldRevocation);
        return true;
      };
      true;
      """)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript("armAlignmentQuery = true")
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    if busyWebKit {
      try await Task.sleep(for: .milliseconds(250))
    } else {
      _ = try await waitForJavaScriptValue(
        in: web, script: "typeof heldAlignmentAction === 'string'"
      ) {
        $0 as? Bool == true
      }
    }
    XCTAssertEqual(document.bridgeRevision, 0)
    if becomesReadOnly {
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
      document.refreshFileState()
      XCTAssertEqual(document.fileState, .readOnly)
    } else {
      window.editorIsKey = false
      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    }
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertEqual(document.bridgeRevision, 0)
    if !busyWebKit {
      _ = try await waitForJavaScriptValue(in: web, script: "typeof heldRevocation === 'string'") {
        $0 as? Bool == true
      }
    }
    let messages = try await web.evaluateJavaScript("alignmentMessages") as? [String]
    XCTAssertEqual(messages, ["execute", "revoke"])
    if !busyWebKit {
      let writable = try await web.evaluateJavaScript(
        "JSON.parse(heldRevocation).blockMathEditingAllowed")
      XCTAssertEqual(writable as? Bool, !becomesReadOnly)
      _ = try await web.evaluateJavaScript("releaseAlignmentRequest()")
    }
    let rejected = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(rejected.text.utf8), Data(raw.utf8))
    XCTAssertEqual(rejected.revision, 0)
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))
    XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))
    let selectionScript = """
      [getSelection().anchorNode.textContent, getSelection().anchorOffset,
        getSelection().focusNode.textContent, getSelection().focusOffset]
      """
    let selection = try await web.evaluateJavaScript(selectionScript) as? [Any]
    XCTAssertEqual(selection?[0] as? String, "二")
    XCTAssertEqual(selection?[1] as? Int, 1)
    XCTAssertEqual(selection?[2] as? String, "一")
    XCTAssertEqual(selection?[3] as? Int, 0)

    if becomesReadOnly {
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
      document.refreshFileState()
      XCTAssertEqual(document.fileState, .current)
    } else {
      window.editorIsKey = true
      XCTAssertTrue(window.makeFirstResponder(web))
    }
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let applied = try await requestSnapshot(from: controller)
    XCTAssertEqual(applied.revision, 1)
    let expected =
      formatting
      ? "| A | B |\n| --- | --- |\n| 一 | 二 |\n"
      : "| A | B |\n| ---: | ---: |\n| 一 | 二 |\n"
    XCTAssertEqual(applied.text, expected)
  }

  @MainActor
  func testNativeTableMenuKeepsHeaderAndAdjacentMarkdownThroughStructuralChanges() async throws {
    let prefix = "__上文__  \r\n\r\n"
    let header = "| 甲 | 乙 |\r\n| :---- | --- |"
    let row = "| 一 | 二 |"
    let suffix = "\r\n\r\n下文  \n"
    let raw = prefix + header + "\r\n" + row + suffix
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let submenu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let deleteRow = try XCTUnwrap(submenu.item(withTitle: "删除当前行"))
    let deleteColumn = try XCTUnwrap(submenu.item(withTitle: "删除当前列"))

    func select(_ selector: String) async throws {
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('#editor').focus();
        getSelection().collapse(document.querySelector('#editor \(selector)').firstChild, 1);
        document.dispatchEvent(new Event('selectionchange'));
        """)
      await refreshMenu(submenu, using: menus, in: controller)
    }

    func apply(_ title: String, expecting expected: String) async throws {
      let item = try XCTUnwrap(submenu.item(withTitle: title))
      XCTAssertTrue(controller.validateUserInterfaceItem(item), title)
      let revision = document.bridgeRevision
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      let result = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(result.text.utf8), Data(expected.utf8), title)
      XCTAssertEqual(result.revision, revision + 1, title)
    }

    func undo() async throws {
      controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      let result = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(result.text.utf8), Data(raw.utf8))
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    }

    for title in ["在上方插入行", "在下方插入行"] {
      try await select("th:last-child")
      XCTAssertFalse(controller.validateUserInterfaceItem(deleteRow))
      try await apply(title, expecting: prefix + header + "\r\n|  |  |\r\n" + row + suffix)
      try await undo()
    }
    try await select("td:last-child")
    try await apply("在下方插入行", expecting: prefix + header + "\r\n" + row + "\r\n|  |  |" + suffix)
    try await undo()
    try await select("td:last-child")
    try await apply("删除当前行", expecting: prefix + header + suffix)
    try await undo()
    try await select("td:last-child")
    try await apply(
      "在左侧插入列", expecting: prefix + "| 甲 |  | 乙 |\r\n| :---- | --- | --- |\r\n| 一 |  | 二 |" + suffix
    )
    try await undo()
    try await select("td:last-child")
    try await apply(
      "在右侧插入列", expecting: prefix + "| 甲 | 乙 |  |\r\n| :---- | --- | --- |\r\n| 一 | 二 |  |" + suffix
    )
    try await undo()
    try await select("td:last-child")
    try await apply("删除当前列", expecting: prefix + "| 甲 |\r\n| :---- |\r\n| 一 |" + suffix)
    try await select("td")
    XCTAssertFalse(controller.validateUserInterfaceItem(deleteColumn))
    try await undo()

    for (title, marker) in [("左对齐", ":---"), ("右对齐", "---:")] {
      try await select("td:last-child")
      try await apply(
        title, expecting: raw.replacingOccurrences(of: " --- |", with: " \(marker) |"))
      try await undo()
    }
    try await select("td:first-child")
    try await apply("取消对齐", expecting: raw.replacingOccurrences(of: ":----", with: "----"))
    try await undo()

    try await select("td:last-child")
    try await apply("删除表格", expecting: prefix + suffix)
    let caret =
      try await web.evaluateJavaScript(
        "[getSelection().anchorNode?.textContent, getSelection().anchorOffset]"
      ) as? [Any]
    XCTAssertEqual(caret?[0] as? String, "下文")
    XCTAssertEqual(caret?[1] as? Int, 0)
    let inserted = try await web.evaluateJavaScript(
      "document.execCommand('insertText', false, '新')")
    XCTAssertEqual(inserted as? Bool, true)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor p:last-child')?.textContent"
    ) { $0 as? String == "新下文" }
    let writing = try await requestSnapshot(from: controller)
    XCTAssertEqual(
      Data(writing.text.utf8), Data((prefix + "\r\n\r\n新下文  \n").utf8),
      writing.text.debugDescription)
  }

  @MainActor
  func testNativeTableActionDoesNotRetargetDuringItsStateQuery() async throws {
    try await exerciseNativeTableActionDuringStateQuery(wholeTable: false)
  }

  @MainActor
  func testNativeWholeTableActionDoesNotRetargetDuringItsStateQuery() async throws {
    try await exerciseNativeTableActionDuringStateQuery(wholeTable: true)
  }

  @MainActor
  private func exerciseNativeTableActionDuringStateQuery(wholeTable: Bool) async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "| A | B |\n| --- | --- |\n| 一 | 二 |\n\n| C | D |\n| --- | --- |\n| 三 | 四 |\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    XCTAssertTrue(window.makeFirstResponder(web))
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let table = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let alignmentMenu = wholeTable ? try XCTUnwrap(table.item(withTitle: "整表对齐")?.submenu) : table
    let align = try XCTUnwrap(alignmentMenu.item(withTitle: "右对齐"))
    let action = try XCTUnwrap(align.action)

    _ = try await web.evaluateJavaScript(
      """
      window.selectTableRange = (cell, anchor, head) => {
        document.querySelector('#editor').focus();
        const text = document.querySelectorAll('#editor td')[cell].firstChild;
        getSelection().setBaseAndExtent(text, anchor, text, head);
        document.dispatchEvent(new Event('selectionchange'));
      };
      const originalReceive = window.darter.receive;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (window.holdNextTableQuery && command.type === 'queryState' && command.verifyTables) {
          window.holdNextTableQuery = false;
          window.heldTableQuery = serialized;
        } else originalReceive(serialized);
      };
      window.releaseTableQuery = () => {
        const query = window.heldTableQuery;
        delete window.heldTableQuery;
        originalReceive(query);
      };
      true;
      """)

    for (cell, anchor, head) in [(2, 1, 0), (1, 1, 0), (0, 0, 1), (0, 1, 0)] {
      _ = try await web.evaluateJavaScript("selectTableRange(0, 1, 0)")
      await refreshMenu(alignmentMenu, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(align))
      _ = try await web.evaluateJavaScript("window.holdNextTableQuery = true")
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: align))
      _ = try await waitForJavaScriptValue(
        in: web, script: "typeof window.heldTableQuery === 'string'"
      ) { $0 as? Bool == true }
      if cell == 0 && anchor == 1 {
        window.editorIsKey = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(controller.validateUserInterfaceItem(align))
        window.editorIsKey = true
      }
      _ = try await web.evaluateJavaScript(
        "selectTableRange(\(cell), \(anchor), \(head)); releaseTableQuery()")
      await refreshMenu(alignmentMenu, using: menus, in: controller)
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.text, raw, "目标单元格 \(cell)，选区 \(anchor)…\(head)")
      XCTAssertEqual(snapshot.revision, 0)
      XCTAssertFalse(document.isDocumentEdited)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    }
  }

  @MainActor
  func testNativeTableDeletionKeepsWritableCaretInsideTheOriginalContainer() async throws {
    let markdown = "| A | B |\n| --- | --- |\n| 一 | 二 |"
    let cases = [
      (
        "- item\n\n  " + markdown.replacingOccurrences(of: "\n", with: "\n  ") + "\n\n  next\n",
        "- item\n\n\n\n  next\n", "- item\n\n\n\n  新next\n", "li p:last-child", "新next"
      ),
      (
        "> " + markdown.replacingOccurrences(of: "\n", with: "\n> ") + "\n\n邻居  \n",
        "> \n\n邻居  \n", "> 新\n\n邻居  \n", "blockquote p", "新"
      ),
      (
        markdown + "\n\n***\n",
        "\n\n***\n", "新\n\n***\n", "p", "新"
      ),
    ]
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let table = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let remove = try XCTUnwrap(table.item(withTitle: "删除表格"))
    let action = try XCTUnwrap(remove.action)

    for (raw, deleted, typed, owner, text) in cases {
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('#editor').focus();
        const cell = document.querySelector('#editor td:last-child').firstChild;
        getSelection().setBaseAndExtent(cell, 1, cell, 0);
        document.dispatchEvent(new Event('selectionchange'));
        """)
      await refreshMenu(table, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(remove), owner)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: remove))
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      let after = try await requestSnapshot(from: controller)
      XCTAssertEqual(after.text, deleted, owner)
      XCTAssertEqual(after.revision, 1, owner)
      XCTAssertEqual(document.bridgeRevision, 1, owner)
      guard after.text == deleted else { continue }
      controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      let undone = try await requestSnapshot(from: controller)
      XCTAssertEqual(undone.text, raw)
      XCTAssertEqual(undone.revision, 2)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      let reverse = try await web.evaluateJavaScript(
        "getSelection().anchorOffset === 1 && getSelection().focusOffset === 0")
      XCTAssertEqual(reverse as? Bool, true)
      controller.inkoraRedo(nil)
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      let redone = try await requestSnapshot(from: controller)
      XCTAssertEqual(redone.text, deleted)
      XCTAssertEqual(redone.revision, 3)
      let typedAtCaret = try await web.evaluateJavaScript(
        """
        const owner = document.querySelector('#editor \(owner)');
        if (!owner?.contains(getSelection().anchorNode)) false;
        else document.execCommand('insertText', false, '新');
        """)
      XCTAssertEqual(typedAtCaret as? Bool, true, owner)
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelector('#editor \(owner)')?.textContent"
      ) { $0 as? String == text }
      let result = try await requestSnapshot(from: controller)
      XCTAssertEqual(result.text, typed, owner)
      XCTAssertEqual(result.revision, 4, owner)
    }
  }

  @MainActor
  func testNativeDeleteLastTableRowPreservesTheSurvivingLineEndings() async throws {
    let header = "| A | B |\r\n| --- | --- |"
    let finalRow = "| 一 | 二 |"
    let cases = [
      (header + "\r\n" + finalRow + "\n\n下文  \r\n", header + "\r\n\n下文  \r\n"),
      (header + "\n" + finalRow + "\r\n\n下文  \r\n", header + "\n\n下文  \r\n"),
      (
        "上文\n\n" + header + "\n| 留 | 旧 |\r\n" + finalRow + "\n\n下文  \r\n",
        "上文\n\n" + header + "\n| 留 | 旧 |\r\n\n下文  \r\n"
      ),
      (header + "\r\n" + finalRow, header),
    ]
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let table = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let remove = try XCTUnwrap(table.item(withTitle: "删除当前行"))
    let action = try XCTUnwrap(remove.action)
    for (raw, expected) in cases {
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('#editor').focus();
        const cell = document.querySelector('#editor tr:last-child td:last-child').firstChild;
        getSelection().setBaseAndExtent(cell, 1, cell, 0);
        document.dispatchEvent(new Event('selectionchange'));
        """)
      await refreshMenu(table, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(remove))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: remove))
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      let deleted = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(deleted.text.utf8), Data(expected.utf8), deleted.text.debugDescription)
      XCTAssertEqual(deleted.revision, 1)
      controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      let undone = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
      XCTAssertEqual(undone.revision, 2)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      let reverse = try await web.evaluateJavaScript(
        "getSelection().anchorOffset === 1 && getSelection().focusOffset === 0")
      XCTAssertEqual(reverse as? Bool, true)
      controller.inkoraRedo(nil)
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      let redone = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(redone.text.utf8), Data(expected.utf8), redone.text.debugDescription)
      XCTAssertEqual(document.bridgeRevision, 3)
      if raw.hasPrefix("上文") {
        for (index, result) in [(0, "新上文"), (1, "新下文")] {
          _ = try await web.evaluateJavaScript(
            """
            (() => {
              const paragraph = document.querySelectorAll('#editor p')[\(index)];
              getSelection().collapse(paragraph.firstChild, 0);
              return document.execCommand('insertText', false, '新');
            })()
            """)
          _ = try await waitForJavaScriptValue(
            in: web, script: "document.querySelectorAll('#editor p')[\(index)]?.textContent"
          ) { $0 as? String == result }
        }
        let continued = try await requestSnapshot(from: controller)
        let written = expected.replacingOccurrences(of: "上文", with: "新上文")
          .replacingOccurrences(of: "下文", with: "新下文")
        XCTAssertEqual(Data(continued.text.utf8), Data(written.utf8))
        XCTAssertEqual(continued.revision, 5)
      }
    }
  }

  @MainActor
  func testNativeTableMenuEditsTheLastColumnOfAnUnframedTable() async throws {
    let raw = "A | B\n--- | ---\n一 | 二\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let table = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let cases = [
      ("右对齐", "A | B\n--- | ---:\n一 | 二\n"),
      ("在下方插入行", "A | B\n--- | ---\n一 | 二\n|  |  |\n"),
      ("在左侧插入列", "A |  | B\n--- | --- | ---\n一 |  | 二\n"),
      ("在右侧插入列", "A | B |  |\n--- | --- | --- |\n一 | 二 |  |\n"),
      ("删除当前列", "A |\n--- |\n一 |\n"),
    ]
    for (title, expected) in cases {
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          document.querySelector('#editor').focus();
          const cell = document.querySelector('td:last-child').firstChild;
          getSelection().setBaseAndExtent(cell, 1, cell, 0);
          document.dispatchEvent(new Event('selectionchange'));
        })()
        """)
      await refreshMenu(table, using: menus, in: controller)
      let item = try XCTUnwrap(table.item(withTitle: title))
      XCTAssertTrue(controller.validateUserInterfaceItem(item), title)
      let revision = document.bridgeRevision
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      let changed = try await requestSnapshot(from: controller)
      XCTAssertEqual(changed.text, expected, title)
      XCTAssertEqual(changed.revision, revision + 1)
      controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      let restored = try await requestSnapshot(from: controller)
      XCTAssertEqual(restored.text, raw)
      XCTAssertEqual(restored.revision, revision + 2)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    }
  }

  @MainActor
  func testNativeTableMenuRejectsDelayedActionAfterSelectionAndFocusChange() async throws {
    try await exerciseNativeDelayedTableAction(wholeTable: false)
  }

  @MainActor
  func testNativeWholeTableMenuRejectsDelayedActionAfterSelectionAndFocusChange() async throws {
    try await exerciseNativeDelayedTableAction(wholeTable: true)
  }

  @MainActor
  func testNativeTableFormattingRejectsUnsafeModesAndDelayedAction() async throws {
    try await exerciseNativeDelayedTableAction(wholeTable: false, formatting: true)
  }

  @MainActor
  private func exerciseNativeDelayedTableAction(wholeTable: Bool, formatting: Bool = false)
    async throws
  {
    let raw = "|  甲 | 乙 |\r\n| --- | --- |\r\n| 一 | 二 |\r\n\r\n|  丙 |\n| --- |\n| 三 |"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let (readOnly, viewer, _) = try await loadedEditor(
      initialText: raw.replacingOccurrences(of: "\r\n", with: "\r"))
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let submenu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let commandMenu =
      wholeTable ? try XCTUnwrap(submenu.item(withTitle: "整表对齐")?.submenu) : submenu
    let title = formatting ? "格式化表格" : (wholeTable ? "右对齐" : "删除当前行")
    let item = try XCTUnwrap(commandMenu.item(withTitle: title))
    let command = try XCTUnwrap(item.representedObject as? String)
    let insert = try XCTUnwrap(submenu.items.first)
    await refreshMenu(commandMenu, using: menus, in: viewer)
    XCTAssertFalse(viewer.validateUserInterfaceItem(item))
    XCTAssertFalse(viewer.validateUserInterfaceItem(insert))
    XCTAssertTrue(readOnly.isBareCRReadOnly)

    _ = try await web.evaluateJavaScript(
      """
      window.selectTableCell = (selector, index = 0) => {
        document.querySelector('#editor').focus();
        getSelection().collapse(document.querySelectorAll('#editor ' + selector)[index].firstChild, 1);
        document.dispatchEvent(new Event('selectionchange'));
      };
      const receiveTableTest = window.darter.receive;
      window.darter.receive = serialized => {
        if (JSON.parse(serialized).command === '\(command)') window.heldTableAction = serialized;
        else receiveTableTest(serialized);
      };
      window.resumeTableAction = () => {
        const action = window.heldTableAction;
        delete window.heldTableAction;
        receiveTableTest(action);
      };
      selectTableCell('td:first-child');
      """)
    await refreshMenu(commandMenu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(controller.validateUserInterfaceItem(insert))
    let nativeAction = try XCTUnwrap(item.action)
    let revision = document.bridgeRevision

    func holdAction() async throws {
      XCTAssertTrue(NSApplication.shared.sendAction(nativeAction, to: controller, from: item))
      _ = try await waitForJavaScriptValue(
        in: web, script: "typeof window.heldTableAction === 'string'"
      ) { $0 as? Bool == true }
    }

    func assertUnchanged() async throws {
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.text, raw)
      XCTAssertEqual(snapshot.revision, revision)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    }

    try await holdAction()
    // The first operation occupies the mutation queue while the second action
    // finishes its state query. Both still carry the original cell selection.
    XCTAssertTrue(NSApplication.shared.sendAction(nativeAction, to: controller, from: item))
    await refreshMenu(commandMenu, using: menus, in: controller)
    _ = try await web.evaluateJavaScript("selectTableCell('td', 2); resumeTableAction()")
    _ = try await waitForJavaScriptValue(
      in: web, script: "typeof window.heldTableAction === 'string'"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript("resumeTableAction()")
    try await assertUnchanged()

    await refreshMenu(commandMenu, using: menus, in: controller)
    try await holdAction()
    _ = try await web.evaluateJavaScript("document.querySelector('.search-toggle').click()")
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement?.closest('.search-panel') !== null"
    ) { $0 as? Bool == true }
    await refreshMenu(commandMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript("resumeTableAction()")
    try await assertUnchanged()

    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.search-panel-close').click();
      const tableEditor = document.querySelector('#editor');
      const tableCells = tableEditor.querySelectorAll('td');
      tableEditor.focus();
      getSelection().setBaseAndExtent(tableCells[2].firstChild, 1, tableCells[0].firstChild, 0);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    await refreshMenu(commandMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript("selectTableCell('td:last-child')")
    await refreshMenu(commandMenu, using: menus, in: controller)
    try await holdAction()
    _ = try await web.evaluateJavaScript(
      "tableEditor.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }))")
    await refreshMenu(commandMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript(
      """
      resumeTableAction();
      tableEditor.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));
      """)
    try await assertUnchanged()

    for mode in ["source", "split"] {
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-\(mode)').click()")
      await refreshMenu(commandMenu, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(item), mode)
      XCTAssertTrue(NSApplication.shared.sendAction(nativeAction, to: controller, from: item))
      if mode == "split" {
        let draft = try await web.evaluateJavaScript(
          "document.querySelector('textarea#editor')?.value")
        XCTAssertEqual(draft as? String, raw.replacingOccurrences(of: "\r\n", with: "\n"))
      }
      try await assertUnchanged()
    }
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-visual').click();
      selectTableCell('td:last-child');
      """)
    await refreshMenu(commandMenu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    let window = NSWindow(contentViewController: controller)
    defer { window.close() }
    XCTAssertFalse(window.isKeyWindow)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(nativeAction, to: controller, from: item))
    let stillHeld = try await web.evaluateJavaScript("typeof window.heldTableAction === 'string'")
    XCTAssertEqual(stillHeld as? Bool, false)
    try await assertUnchanged()
  }

  @MainActor
  func testNativeInlineMathMenuEditsSelectedFormulaAndChecksOriginalPermissions() async throws {
    let raw = "前 x^2 后  \r\n\r\n__保留__\n"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
    try Data(raw.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    document.fileURL = url
    document.attachSidebarEditor(controller)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "行内数学公式…"))
    let action = try XCTUnwrap(item.action)

    func open(expected: String) async throws {
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelector('.block-source-editor--formula textarea')?.value"
      ) { $0 as? String == expected }
    }
    func click(_ title: String) async throws {
      _ = try await web.evaluateJavaScript(
        """
        [...document.querySelectorAll('.block-source-editor--formula button')]
          .find(button => button.textContent === '\(title)').click();
        """)
    }
    try await selectFirstParagraph(in: web, anchor: 5, head: 2)
    try await open(expected: "$x^2$")
    try await click("取消")
    let original = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(original.text.utf8), Data(raw.utf8))
    XCTAssertEqual(original.revision, 0)
    let restored = try await web.evaluateJavaScript(
      "[getSelection().anchorOffset, getSelection().focusOffset]")
    XCTAssertEqual(restored as? [Int], [5, 2])
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))

    try await open(expected: "$x^2$")
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    try await click("应用")
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.block-source-status')?.textContent"
    ) { ($0 as? String)?.contains("草稿已保留") == true }
    XCTAssertFalse(document.isDocumentEdited)
    try await click("取消")
    let rejected = try await requestSnapshot(from: controller)
    XCTAssertEqual(rejected.revision, 0)
    XCTAssertEqual(Data(rejected.text.utf8), Data(raw.utf8))
    document.refreshFileState()
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    document.refreshFileState()

    try await open(expected: "$x^2$")
    try await click("应用")
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('#editor math msup')"
    ) {
      $0 as? Bool == true
    }
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(
      Data(committed.text.utf8), Data(raw.replacingOccurrences(of: "x^2", with: "$x^2$").utf8))
    XCTAssertEqual(committed.revision, 1)

    _ = try await web.evaluateJavaScript(
      """
      const paragraph = document.querySelector('#editor p');
      getSelection().setBaseAndExtent(paragraph, 2, paragraph, 1);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    try await open(expected: "$x^2$")
    let canDelete = try await web.evaluateJavaScript(
      "!!document.querySelector('.block-source-delete')")
    XCTAssertEqual(canDelete as? Bool, true)
    try await click("取消")
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
    let undoneSelection = try await web.evaluateJavaScript(
      "[getSelection().anchorOffset, getSelection().focusOffset]")
    XCTAssertEqual(undoneSelection as? [Int], [5, 2])
    XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))
  }

  @MainActor
  func testNativeSplitInlineMathMenuRequiresActiveSourceAndSettledComposition() async throws {
    let raw = "前 😀 x^2 后  \r\n\r\n尾段\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "行内数学公式…"))
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const field = document.querySelector('textarea#editor');
      const at = field.value.indexOf('x^2');
      field.setSelectionRange(at, at + 3, 'backward');
      document.querySelector('.source-split-preview').focus();
      """)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    controller.inkoraEditorAction(item)
    _ = try await web.evaluateJavaScript(
      """
      field.focus();
      field.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      """)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    controller.inkoraEditorAction(item)
    let unchanged = try await web.evaluateJavaScript("field.value")
    XCTAssertEqual(unchanged as? String, raw.replacingOccurrences(of: "\r\n", with: "\n"))
    _ = try await web.evaluateJavaScript(
      "field.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));")
    for _ in 0..<40 {
      await refreshMenu(insert, using: menus, in: controller)
      if controller.validateUserInterfaceItem(item) { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    controller.inkoraEditorAction(item)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('.source-split-preview math msup')"
    ) { $0 as? Bool == true }
    let wrapped = try await web.evaluateJavaScript("field.value")
    XCTAssertEqual(
      wrapped as? String,
      raw.replacingOccurrences(of: "x^2", with: "$x^2$").replacingOccurrences(
        of: "\r\n", with: "\n"))
    XCTAssertEqual(document.bridgeRevision, 0)
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let reverted = try await web.evaluateJavaScript(
      "field.value.indexOf('$') === -1 && field.selectionDirection === 'backward' && field.selectionStart === at && field.selectionEnd === at + 3"
    )
    XCTAssertEqual(reverted as? Bool, true)
    controller.inkoraRedo(nil)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('.source-split-preview math msup')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript("document.querySelector('.source-draft-cancel').click()")
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertEqual(Data(snapshot.text.utf8), Data(raw.utf8))
  }

  @MainActor
  func testNativeInlineMathDialogCannotCommitAfterSwitchingWindows() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = false
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "本窗口正文\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let (otherDocument, otherController, _) = try await loadedEditor(initialText: "其他窗口\n")
    let window = DocumentWindow(contentViewController: controller)
    let otherWindow = DocumentWindow(contentViewController: otherController)
    window.isReleasedWhenClosed = false
    otherWindow.isReleasedWhenClosed = false
    defer {
      window.close()
      otherWindow.close()
      document.close()
      otherDocument.close()
    }
    window.editorIsKey = true
    XCTAssertTrue(window.makeFirstResponder(web))
    try await selectFirstParagraph(in: web, anchor: 1, head: 1)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "行内数学公式…"))
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    controller.inkoraEditorAction(item)
    let dialog = "document.querySelector('.block-source-editor--formula')"
    _ = try await waitForJavaScriptValue(in: web, script: "!!\(dialog)") { $0 as? Bool == true }
    let preset = try await web.evaluateJavaScript(
      "[document.activeElement.value, document.activeElement.selectionStart, document.activeElement.selectionEnd]"
    )
    XCTAssertEqual(preset as? NSArray, ["$x$", 1, 2])
    window.editorIsKey = false
    otherWindow.editorIsKey = true
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    otherWindow.editorIsKey = false
    window.editorIsKey = true
    _ = try await web.evaluateJavaScript(
      "\(dialog).querySelector('.block-source-actions button:last-child').click()")
    _ = try await waitForJavaScriptValue(
      in: web, script: "\(dialog)?.querySelector('.block-source-status')?.textContent"
    ) { ($0 as? String)?.contains("草稿已保留") == true }
    _ = try await web.evaluateJavaScript(
      "\(dialog).querySelector('.block-source-actions button:first-of-type').click()")
    let first = try await requestSnapshot(from: controller)
    let other = try await requestSnapshot(from: otherController)
    XCTAssertEqual(first.text, raw)
    XCTAssertEqual(other.text, "其他窗口\n")
    XCTAssertEqual(first.revision, 0)
    XCTAssertEqual(other.revision, 0)
  }

  @MainActor
  func testNativeMathMenuDraftHistoryAndSavedBytes() async throws {
    let type = "net.daringfireball.markdown"
    let prefix = "# 标题  \r\n\r\n前😀中文后"
    let suffix = "\r\n\r\n后文  \r\n\r\n__保留__  \n"
    let raw = prefix + suffix
    let formula = "\r\n\r\n$$\r\nx^2\r\n$$"
    let bom = Data([0xEF, 0xBB, 0xBF])
    var snapshotController: EditorViewController?
    let document = InkoraDocument(snapshotRequester: { completion in
      snapshotController!.requestSnapshot(completion: completion)
    })
    try document.read(from: bom + Data(raw.utf8), ofType: type)
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    snapshotController = controller
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let original = try await waitForSnapshot(from: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let math = try XCTUnwrap(insert.item(withTitle: "数学公式块…"))
    let menuAction = try XCTUnwrap(math.action)
    let focused = "document.activeElement.matches('.block-math-editor textarea')"
    let selectionRestored = """
      (() => {
        const selection = getSelection();
        return [selection.anchorOffset, selection.focusOffset, selection.getRangeAt(0).cloneContents().textContent,
          document.activeElement.id, selection.anchorNode?.textContent];
      })()
      """

    func openDraft() async throws {
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(math))
      XCTAssertTrue(NSApplication.shared.sendAction(menuAction, to: controller, from: math))
      _ = try await waitForJavaScriptValue(in: web, script: focused) { $0 as? Bool == true }
    }

    func checkSnapshot(_ text: String, revision: Int) async throws {
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(text.utf8))
      XCTAssertEqual(snapshot.revision, original.revision + revision)
    }

    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const paragraphs = editor.querySelectorAll('p');
        getSelection().setBaseAndExtent(paragraphs[1].firstChild, 0, paragraphs[0].firstChild, 3);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    try await openDraft()
    let previousBlock = try await web.evaluateJavaScript(
      "document.querySelector('.block-math-editor').previousElementSibling.textContent")
    XCTAssertEqual(previousBlock as? String, "前😀中文后")
    _ = try await web.evaluateJavaScript(
      "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', bubbles:true}))"
    )
    try await checkSnapshot(raw, revision: 0)

    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const text = editor.querySelector('p').firstChild;
        getSelection().setBaseAndExtent(text, 5, text, 3);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    try await openDraft()
    let composing = try await web.evaluateJavaScript(
      """
      (() => {
        const field = document.activeElement;
        field.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
        field.value = 'nihao';
        field.dispatchEvent(new InputEvent('input', { bubbles: true, isComposing: true }));
        field.dispatchEvent(new KeyboardEvent('keydown', {
          key: 'Escape', bubbles: true, isComposing: true
        }));
        return document.activeElement === field &&
          document.querySelector('.block-math-editor button').disabled;
      })()
      """)
    XCTAssertEqual(composing as? Bool, true)
    XCTAssertFalse(document.isDocumentEdited)
    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const field = document.activeElement;
        field.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));
        field.value = '中文\\n  $$  \\nx';
        field.dispatchEvent(new InputEvent('input', { bubbles: true }));
      })()
      """)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.block-math-error').textContent"
    ) { ($0 as? String)?.contains("不能包含单独的 $$ 行") == true }
    try await Task.sleep(for: .milliseconds(100))
    let fenceRejected = try await web.evaluateJavaScript(
      """
      (() => {
        const field = document.activeElement;
        field.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', metaKey: true, bubbles: true }));
        return document.activeElement === field &&
          document.querySelector('.block-math-editor button').disabled;
      })()
      """)
    XCTAssertEqual(fenceRejected as? Bool, true)
    _ = try await web.evaluateJavaScript(
      "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', bubbles:true}))"
    )
    let restoredSelection = try await web.evaluateJavaScript(selectionRestored)
    XCTAssertEqual(restoredSelection as? NSArray, [5, 3, "中文", "editor", "前😀中文后"])
    try await checkSnapshot(raw, revision: 0)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))

    try await openDraft()
    _ = try await web.evaluateJavaScript(
      """
      document.activeElement.value = 'x^2';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('.block-math-editor .math-output math msup')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.block-math-editor button').click()")
    try await checkSnapshot(prefix + formula + suffix, revision: 1)
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    try await checkSnapshot(raw, revision: 2)
    let undoneSelection = try await web.evaluateJavaScript(selectionRestored)
    XCTAssertEqual(undoneSelection as? NSArray, [5, 3, "中文", "editor", "前😀中文后"])
    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    try await checkSnapshot(prefix + formula + suffix, revision: 3)

    let editFormula = "document.querySelector('button[aria-label=\"编辑块公式\"]').click()"
    _ = try await web.evaluateJavaScript(editFormula)
    _ = try await waitForJavaScriptValue(in: web, script: focused) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      [...document.querySelectorAll('.block-math-editor button')]
        .find(button => button.textContent === '删除').click()
      """)
    try await checkSnapshot(raw, revision: 4)
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    try await checkSnapshot(prefix + formula + suffix, revision: 5)
    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.redo, enabled: false, in: controller)
    try await checkSnapshot(raw, revision: 6)
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    try await checkSnapshot(prefix + formula + suffix, revision: 7)

    _ = try await web.evaluateJavaScript(editFormula)
    _ = try await web.evaluateJavaScript(
      """
      document.activeElement.value = 'x^';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.block-math-error').textContent"
    ) { ($0 as? String)?.contains("缺少上标或下标内容") == true }
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.block-math-editor button').click()")
    let typed = try await web.evaluateJavaScript("document.execCommand('insertText', false, '续写')")
    XCTAssertEqual(typed as? Bool, true)
    let savedText = prefix + "\r\n\r\n$$\r\nx^\r\n$$\r\n\r\n续写后文  \r\n\r\n__保留__  \n"
    try await checkSnapshot(savedText, revision: 9)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("math-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveAsOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    XCTAssertFalse(document.isDocumentEdited)
    let bytes = bom + Data(savedText.utf8)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    document.close()
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), bytes)
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopenedController.loadViewIfNeeded()
    let reopenedSnapshot = try await waitForSnapshot(from: reopenedController)
    XCTAssertEqual(Data(reopenedSnapshot.text.utf8), Data(savedText.utf8))
    reopened.close()
  }

  @MainActor
  func testNativeMermaidMenuInsertsClosedFenceInEmptyDocument() async throws {
    let (document, controller, web) = try await loadedEditor(initialText: "")
    defer { document.close() }
    try await blockMermaidTestNetwork(
      try await mermaidNetworkRules(), in: web, controller: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "Mermaid 图表"))
    XCTAssertTrue(item.keyEquivalent.isEmpty)
    let action = try XCTUnwrap(item.action)
    _ = try await web.evaluateJavaScript("document.querySelector('#editor').focus()")
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)

    let caretScript = """
      (() => {
        const selection = getSelection(), code = document.querySelector('.is-mermaid pre code');
        if (!code?.contains(selection.anchorNode)) return [document.activeElement.id, false];
        const range = document.createRange();
        range.selectNodeContents(code);
        range.setEnd(selection.anchorNode, selection.anchorOffset);
        return [document.activeElement.id, true, range.toString().length,
          selection.isCollapsed, getComputedStyle(code.closest('.inkora-code-body')).display];
      })()
      """
    func caret() async throws -> NSArray {
      let value = try await web.evaluateJavaScript(caretScript)
      return try XCTUnwrap(value as? NSArray)
    }
    func checkSnapshot(_ suffix: String, revision: Int) async throws {
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.revision, revision)
      XCTAssertEqual(snapshot.text, "```mermaid\nflowchart TD\nA --> B\(suffix)\n```")
      XCTAssertTrue(document.isDocumentEdited)
    }

    try await checkSnapshot("", revision: 1)
    let insertedCaret = try await caret()
    XCTAssertEqual(
      insertedCaret, ["editor", true, "flowchart TD\nA --> B".utf16.count, true, "grid"])
    try await checkMermaidPreview(in: web, label: "B")
    try await checkSnapshot("", revision: 1)
    let previewCaret = try await caret()
    XCTAssertEqual(previewCaret, insertedCaret)
    XCTAssertTrue(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))

    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(undone.revision, 2)
    XCTAssertEqual(undone.text, "")
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))

    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let redoneCaret = try await caret()
    XCTAssertEqual(redoneCaret, insertedCaret)
    let invalid = try await web.evaluateJavaScript("document.execCommand('insertText', false, '[')")
    XCTAssertEqual(invalid as? Bool, true)
    try await checkSnapshot("[", revision: 4)
    let invalidCaret = try await caret()
    try await checkVisibleMermaidError(in: web)
    try await checkSnapshot("[", revision: 4)
    let errorCaret = try await caret()
    XCTAssertEqual(errorCaret, invalidCaret)

    let continued = try await web.evaluateJavaScript(
      "document.execCommand('insertText', false, '续写]')")
    XCTAssertEqual(continued as? Bool, true)
    try await checkSnapshot("[续写]", revision: 5)
    let continuedCaret = try await caret()
    try await checkMermaidPreview(in: web, label: "续写")
    try await checkSnapshot("[续写]", revision: 5)
    let renderedCaret = try await caret()
    XCTAssertEqual(renderedCaret, continuedCaret)
  }

  @MainActor
  func testNativeMermaidMenuRendersWithNetworkBlockedAndReopensSavedBytes() async throws {
    let type = "net.daringfireball.markdown"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let prefix = "# 标题  \r\n\r\n中文正文  "
    let suffix = "\r\n\r\n__后文__  \n\n~~~~swift custom \r\nlet untouched = 1  \r\n~~~~\r\n"
    let raw = prefix + suffix
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("图表.md")
    try (bom + Data(raw.utf8)).write(to: url)

    let rules = try await mermaidNetworkRules()
    var snapshotController: EditorViewController?
    let document = InkoraDocument(snapshotRequester: { completion in
      snapshotController!.requestSnapshot(completion: completion)
    })
    defer { document.close() }
    try document.read(from: url, ofType: type)
    document.fileURL = url
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    snapshotController = controller
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    try await blockMermaidTestNetwork(rules, in: web, controller: controller)
    let initial = try await requestSnapshot(from: controller)
    XCTAssertEqual(initial.text, raw)

    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "Mermaid 图表"))
    let action = try XCTUnwrap(item.action)
    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      getSelection().setBaseAndExtent(editor.querySelector('p').firstChild, 2,
        editor.querySelector('h1').firstChild, 0);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    let selectBackward = """
      (() => {
        const selection = getSelection(), range = selection.getRangeAt(0);
        return [selection.anchorNode === range.endContainer && selection.anchorOffset === range.endOffset,
          selection.focusNode === range.startContainer && selection.focusOffset === range.startOffset,
          range.cloneContents().textContent];
      })()
      """
    let directed = try await web.evaluateJavaScript(selectBackward)
    XCTAssertEqual(directed as? NSArray, [true, true, "标题中文"])

    func checkSnapshot(_ lastLine: String, revision: Int) async throws -> String {
      let expected =
        prefix + "\r\n\r\n```mermaid\r\nflowchart TD\r\nA --> B\(lastLine)\r\n```" + suffix
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(expected.utf8))
      XCTAssertEqual(snapshot.revision, initial.revision + revision)
      return expected
    }

    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    _ = try await checkSnapshot("", revision: 1)
    try await checkMermaidPreview(in: web, label: "B")
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
    XCTAssertEqual(undone.revision, initial.revision + 2)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    let restored = try await web.evaluateJavaScript(selectBackward)
    XCTAssertEqual(restored as? NSArray, directed as? NSArray)

    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let invalid = try await web.evaluateJavaScript("document.execCommand('insertText', false, '[')")
    XCTAssertEqual(invalid as? Bool, true)
    _ = try await checkSnapshot("[", revision: 4)
    _ = try await web.evaluateJavaScript(
      """
      getSelection().collapse(document.querySelector('#editor p').firstChild, 0);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    try await checkVisibleMermaidError(in: web)
    _ = try await checkSnapshot("[", revision: 4)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.is-mermaid .mermaid-edit').click();
      const line = document.querySelector('.is-mermaid pre code').lastChild;
      getSelection().collapse(line, line.length);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    let continued = try await web.evaluateJavaScript(
      "document.execCommand('insertText', false, '续写]')")
    XCTAssertEqual(continued as? Bool, true)
    let saved = try await checkSnapshot("[续写]", revision: 5)
    try await checkMermaidPreview(in: web, label: "续写")

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let bytes = bom + Data(saved.utf8)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    document.close()

    let reopened = InkoraDocument()
    defer { reopened.close() }
    try reopened.read(from: url, ofType: type)
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopenedController.loadViewIfNeeded()
    let reopenedWeb = try XCTUnwrap(reopenedController.view as? WKWebView)
    try await blockMermaidTestNetwork(rules, in: reopenedWeb, controller: reopenedController)
    let snapshot = try await requestSnapshot(from: reopenedController)
    XCTAssertEqual(Data(snapshot.text.utf8), Data(saved.utf8))
    XCTAssertEqual(try reopened.data(ofType: type), bytes)
    try await checkMermaidPreview(in: reopenedWeb, label: "续写")
  }

  @MainActor
  func testNativeFootnoteMenuInsertsAndReopensOneSourceTransaction() async throws {
    let type = "net.daringfireball.markdown"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let prefix = "中文"
    let suffix = "正文[^1]与[^1]，代码 `[^3]`。  \r\n\r\n[^2]: 已有定义\r\n \t\r\n"
    let raw = prefix + suffix
    let inserted = prefix + "[^3]" + suffix + "[^3]: "
    let saved = inserted + "**续写**"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".md")
    defer { try? FileManager.default.removeItem(at: url) }
    try (bom + Data(raw.utf8)).write(to: url)
    var snapshotController: EditorViewController?
    let document = InkoraDocument(snapshotRequester: { completion in
      snapshotController!.requestSnapshot(completion: completion)
    })
    defer { document.close() }
    try document.read(from: url, ofType: type)
    document.fileURL = url
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    snapshotController = controller
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let initial = try await waitForSnapshot(from: controller)
    XCTAssertEqual(Data(initial.text.utf8), Data(raw.utf8))
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "脚注"))
    XCTAssertTrue(item.keyEquivalent.isEmpty)
    let action = try XCTUnwrap(item.action)
    let directedSelection = """
      (() => {
        const selection = getSelection();
        const text = document.querySelector('#editor p').firstChild;
        return [selection.anchorNode === text, selection.anchorOffset,
          selection.focusNode === text, selection.focusOffset,
          selection.rangeCount ? selection.getRangeAt(0).cloneContents().textContent : ''];
      })()
      """
    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      const text = editor.querySelector('p').firstChild;
      getSelection().setBaseAndExtent(text, 2, text, 0);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    let backward: NSArray = [true, 2, true, 0, "中文"]
    let originalSelection = try await web.evaluateJavaScript(directedSelection)
    XCTAssertEqual(originalSelection as? NSArray, backward)

    let draftScript = """
      (() => {
        const draft = document.querySelector('.block-source-editor textarea');
        return draft && [draft.value, draft.selectionStart, draft.selectionEnd,
          document.activeElement === draft];
      })()
      """
    func insertFootnote() async throws {
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      _ = try await waitForJavaScriptValue(in: web, script: draftScript) {
        ($0 as? NSArray) == ["[^3]: ", 6, 6, true]
      }
    }
    try await insertFootnote()
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.block-source-actions button').click()")
    let referenceSelector = ".footnote-reference[data-footnote-label='3'] button"
    let referenceFocused = try await web.evaluateJavaScript(
      "document.activeElement === document.querySelector(\"\(referenceSelector)\")")
    XCTAssertEqual(referenceFocused as? Bool, true)
    let accepted = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(accepted.text.utf8), Data(inserted.utf8))
    XCTAssertEqual(accepted.revision, initial.revision + 1)
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
    XCTAssertEqual(undone.revision, initial.revision + 2)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    let restored = try await web.evaluateJavaScript(directedSelection)
    XCTAssertEqual(restored as? NSArray, backward)

    try await insertFootnote()
    let typed = try await web.evaluateJavaScript(
      "document.execCommand('insertText', false, '**续写**')")
    XCTAssertEqual(typed as? Bool, true)
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.block-source-actions button:last-child').click()")
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(committed.text.utf8), Data(saved.utf8))
    XCTAssertEqual(committed.revision, initial.revision + 4)
    func checkNavigation(in web: WKWebView) async throws {
      let state = try await web.evaluateJavaScript(
        """
        (() => {
          const ref = document.querySelector("\(referenceSelector)");
          const def = document.querySelector(".footnote-definition[data-footnote-label='3']");
          const back = def.querySelector('.footnote-back');
          ref.click();
          const arrives = document.activeElement === back;
          back.click();
          return [arrives, document.activeElement === ref,
            def.querySelector('.footnote-body strong')?.textContent || ''];
        })()
        """)
      XCTAssertEqual(state as? NSArray, [true, true, "续写"])
    }
    try await checkNavigation(in: web)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let bytes = bom + Data(saved.utf8)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    XCTAssertFalse(document.isDocumentEdited)
    document.close()

    let reopened = InkoraDocument()
    defer { reopened.close() }
    try reopened.read(from: url, ofType: type)
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopenedController.loadViewIfNeeded()
    let reopenedWeb = try XCTUnwrap(reopenedController.view as? WKWebView)
    let snapshot = try await waitForSnapshot(from: reopenedController)
    XCTAssertEqual(Data(snapshot.text.utf8), Data(saved.utf8))
    XCTAssertEqual(try reopened.data(ofType: type), bytes)
    try await checkNavigation(in: reopenedWeb)
  }

  @MainActor
  func testNativeSourceFootnoteMenuKeepsDraftHistoryPreviewAndDiskBytes() async throws {
    let raw = "中文段落[^1]\r\n# 保留  \n\n[^3]: 三"
    let inserted = "中文[^2]段落[^1]\r\n\r\n[^2]: \r\n\r\n# 保留  \n\n[^3]: 三"
    let display = inserted.replacingOccurrences(of: "\r\n", with: "\n")
    let continued = inserted.replacingOccurrences(of: "[^2]: ", with: "[^2]: 续写")
    let bom = Data([0xEF, 0xBB, 0xBF])
    let original = bom + Data(raw.utf8)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".md")
    defer { try? FileManager.default.removeItem(at: url) }
    try original.write(to: url)
    let type = "net.daringfireball.markdown"
    let document = InkoraDocument()
    defer { document.close() }
    try document.read(from: url, ofType: type)
    document.fileURL = url
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "脚注"))
    let action = try XCTUnwrap(item.action)
    let selection = """
      (() => {
        const editor = document.querySelector('textarea#editor');
        return [editor.selectionStart, editor.selectionEnd, editor.selectionDirection];
      })()
      """
    let caret = try XCTUnwrap(display.range(of: "[^2]: ")).upperBound
    let offset = display[..<caret].utf16.count
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
    func insertFootnote() async throws {
      await refreshMenu(menu, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == display
      }
      let selected = try await web.evaluateJavaScript(selection) as? NSArray
      XCTAssertEqual(selected?.firstObject as? Int, offset)
      XCTAssertEqual(selected?[1] as? Int, offset)
      XCTAssertFalse(document.isDocumentEdited)
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertEqual(try Data(contentsOf: url), original)
    }
    for (mode, direction) in [("source", "forward"), ("split", "backward")] {
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-\(mode)').click()")
      _ = try await waitForJavaScriptValue(
        in: web, script: "!!document.querySelector('textarea#editor')"
      ) { $0 as? Bool == true }
      if mode == "split" {
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.source-split-preview').focus()")
        await refreshMenu(menu, using: menus, in: controller)
        XCTAssertFalse(controller.validateUserInterfaceItem(item))
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      }
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const area = document.querySelector('textarea#editor');
          area.focus();
          area.setSelectionRange(0, 2, '\(direction)');
        })()
        """)
      try await insertFootnote()
      if mode == "split" {
        let preview = try await web.evaluateJavaScript(
          """
          (() => {
            const preview = document.querySelector('.source-split-preview');
            return [
              preview.querySelector(".footnote-reference[data-footnote-label='2'] button")?.textContent ?? '',
              preview.querySelector(".footnote-definition[data-footnote-label='2'] .footnote-label")?.textContent ?? ''
            ];
          })()
          """)
        XCTAssertEqual(preview as? NSArray, ["2", "2."])
      }
      controller.inkoraUndo(nil)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == normalized
      }
      let restored = try await web.evaluateJavaScript(selection)
      XCTAssertEqual(restored as? NSArray, [0, 2, direction])
      try await waitForEditorCommand(.undo, enabled: false, in: controller)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      controller.inkoraRedo(nil)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == display
      }
      let redone = try await web.evaluateJavaScript(selection) as? NSArray
      XCTAssertEqual(redone?.firstObject as? Int, offset)
      XCTAssertEqual(redone?[1] as? Int, offset)
      let typed = try await web.evaluateJavaScript(
        "document.execCommand('insertText', false, '续写')")
      XCTAssertEqual(typed as? Bool, true)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == continued.replacingOccurrences(of: "\r\n", with: "\n")
      }
      XCTAssertEqual(document.bridgeRevision, 0)
      if mode == "source" {
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.source-draft-cancel').click()")
        let canceled = try await requestSnapshot(from: controller)
        XCTAssertEqual(canceled.revision, 0)
        XCTAssertEqual(Data(canceled.text.utf8), Data(raw.utf8))
        XCTAssertEqual(try Data(contentsOf: url), original)
      } else {
        try await applySourceDraft(in: web)
      }
    }
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(committed.revision, 1)
    XCTAssertEqual(Data(committed.text.utf8), Data(continued.utf8))
    XCTAssertEqual(try Data(contentsOf: url), original)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    XCTAssertEqual(try Data(contentsOf: url), bom + Data(continued.utf8))
  }

  @MainActor
  func testNativeFootnoteMenuRejectsProtectedStaleComposingAndReadOnlyTargets() async throws {
    let raw =
      "普通正文 [链接](https://example.com) 和 `代码`、$x$ 尾\r\n\r\n| 表 |\r\n| - |\r\n| 格 |"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    document.attachSidebarEditor(controller)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".md")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(raw.utf8).write(to: url)
    document.fileType = "net.daringfireball.markdown"
    document.fileURL = url
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "脚注"))
    let action = try XCTUnwrap(item.action)
    func send() {
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    }
    func checkUnchanged(_ context: String) async throws {
      await refreshMenu(menu, using: menus, in: controller)
      let closed = try await web.evaluateJavaScript(
        "!document.querySelector('.block-source-editor')")
      XCTAssertEqual(closed as? Bool, true, context)
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(raw.utf8), context)
      XCTAssertEqual(snapshot.revision, 0, context)
      XCTAssertFalse(document.isDocumentEdited, context)
    }
    _ = try await web.evaluateJavaScript(
      """
      const receiveFootnote = window.darter.receive;
      window.darter.receive = payload => {
        const cmd = JSON.parse(payload);
        if ((window.holdFootnote === 'queryState' && cmd.type === 'queryState' && cmd.verifyFootnote) ||
            (window.holdFootnote === 'executeCommand' && cmd.type === 'executeCommand' && cmd.command === 'insertFootnote')) {
          window.holdFootnote = '';
          window.heldFootnote = payload;
        } else receiveFootnote(payload);
      };
      window.releaseFootnote = () => {
        const payload = window.heldFootnote;
        delete window.heldFootnote;
        receiveFootnote(payload);
      };
      window.selectFootnoteTarget = (selector, offset) => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const target = editor.querySelector(selector);
        if (!target) return false;
        if (target.matches('.protected-inline button')) {
          target.focus();
          return document.activeElement === target;
        }
        getSelection().collapse(target.firstChild?.nodeType === Node.TEXT_NODE ? target.firstChild : target, offset);
        document.dispatchEvent(new Event('selectionchange'));
        return true;
      };
      true;
      """)
    for selector in ["a", "code", ".protected-inline button", "td"] {
      let selected = try await web.evaluateJavaScript("selectFootnoteTarget('\(selector)', 0)")
      XCTAssertEqual(selected as? Bool, true, selector)
      await refreshMenu(menu, using: menus, in: controller)
      guard !controller.validateUserInterfaceItem(item) else {
        return XCTFail("受保护位置启用了脚注菜单 \(selector)")
      }
      send()
      try await checkUnchanged(selector)
    }
    for (phase, change) in [
      ("queryState", "selectFootnoteTarget('p', 2)"),
      ("executeCommand", "selectFootnoteTarget('p', 2)"),
      ("executeCommand", "reload"),
      ("executeCommand", "composition"),
      ("executeCommand", "read-only"),
    ] {
      try await selectFirstParagraph(in: web, anchor: 3, head: 0)
      await refreshMenu(menu, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item), change)
      _ = try await web.evaluateJavaScript("window.holdFootnote = '\(phase)'")
      send()
      _ = try await waitForJavaScriptValue(
        in: web, script: "typeof window.heldFootnote === 'string'"
      ) {
        $0 as? Bool == true
      }
      if change == "reload" {
        controller.reloadDocument()
        _ = try await waitForSnapshot(from: controller)
        try await selectFirstParagraph(in: web, anchor: 3, head: 0)
      } else if change == "composition" {
        _ = try await web.evaluateJavaScript(
          "document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionstart', {bubbles: true}))"
        )
        await refreshMenu(menu, using: menus, in: controller)
        XCTAssertFalse(controller.validateUserInterfaceItem(item))
      } else if change == "read-only" {
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        document.refreshFileState()
        XCTAssertEqual(document.fileState, .readOnly)
        await refreshMenu(menu, using: menus, in: controller)
        XCTAssertFalse(controller.validateUserInterfaceItem(item))
      } else {
        _ = try await web.evaluateJavaScript(change)
      }
      _ = try await web.evaluateJavaScript("releaseFootnote()")
      if change == "composition" {
        await refreshMenu(menu, using: menus, in: controller)
        let unchanged = try await web.evaluateJavaScript(
          "!document.querySelector('.block-source-editor')")
        XCTAssertEqual(unchanged as? Bool, true)
        XCTAssertEqual(document.bridgeRevision, 0)
        _ = try await web.evaluateJavaScript(
          "document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionend', {bubbles: true}))"
        )
        try await waitForEditorCommand(.sourceMode, enabled: true, in: controller)
      }
      try await checkUnchanged("\(phase) \(change)")
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    document.refreshFileState()
    try await selectFirstParagraph(in: web, anchor: 2, head: 2)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    send()
    _ = try await waitForJavaScriptValue(in: web, script: "document.activeElement?.value") {
      $0 as? String == "[^1]: "
    }
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.block-source-actions button').click()")
    let inserted = try await requestSnapshot(from: controller)
    XCTAssertEqual(inserted.text, "普通[^1]" + String(raw.dropFirst(2)) + "\r\n\r\n[^1]: ")
    XCTAssertEqual(inserted.revision, 1)
  }

  @MainActor
  func testNativeFootnoteMenuRejectsQueuedActionAfterWindowLosesKey() async throws {
    try await exerciseQueuedFootnoteRevocation(becomesReadOnly: false)
  }

  @MainActor
  func testNativeFootnoteMenuRejectsQueuedActionAfterFileBecomesReadOnly() async throws {
    try await exerciseQueuedFootnoteRevocation(becomesReadOnly: true)
  }

  @MainActor
  func testNativeSourceFootnoteMenuRejectsQueuedActionAfterWindowLosesKey() async throws {
    try await exerciseQueuedFootnoteRevocation(becomesReadOnly: false, sourceDraft: true)
  }

  @MainActor
  func testNativeSourceFootnoteMenuRejectsQueuedActionAfterFileBecomesReadOnly() async throws {
    try await exerciseQueuedFootnoteRevocation(becomesReadOnly: true, sourceDraft: true)
  }

  @MainActor
  private func exerciseQueuedFootnoteRevocation(
    becomesReadOnly: Bool, sourceDraft: Bool = false
  ) async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "甲乙正文\r\n\r\n末段  "
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".md")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(raw.utf8).write(to: url)
    document.fileType = "net.daringfireball.markdown"
    document.fileURL = url
    document.attachSidebarEditor(controller)
    document.refreshFileState()
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    XCTAssertTrue(window.makeFirstResponder(web))
    let otherWindow = DocumentWindow(contentViewController: NSViewController())
    otherWindow.isReleasedWhenClosed = false
    otherWindow.editorIsKey = false
    defer { otherWindow.close() }

    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "脚注"))
    let action = try XCTUnwrap(item.action)
    let visualSelection = """
      [getSelection().anchorNode?.textContent, getSelection().anchorOffset,
        getSelection().focusNode?.textContent, getSelection().focusOffset]
      """
    let sourceSelection = """
      (() => {
        const area = document.querySelector('textarea#editor');
        return [area.selectionStart, area.selectionEnd, area.selectionDirection];
      })()
      """
    let draftClosed = "!document.querySelector('.block-source-editor')"
    func checkUnchanged() async throws -> Bool {
      let closed = try await web.evaluateJavaScript(draftClosed) as? Bool
      XCTAssertEqual(closed, true)
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      XCTAssertFalse(controller.canPerformEditorCommand(.redo))
      XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))
      guard closed == true else { return false }
      if sourceDraft {
        let text = try await web.evaluateJavaScript(editorTextScript)
        XCTAssertEqual(text as? String, raw.replacingOccurrences(of: "\r\n", with: "\n"))
        let selection = try await web.evaluateJavaScript(sourceSelection)
        XCTAssertEqual(selection as? NSArray, [0, 2, "backward"])
      } else {
        let rejected = try await requestSnapshot(from: controller)
        XCTAssertEqual(rejected.revision, 0)
        XCTAssertEqual(Data(rejected.text.utf8), Data(raw.utf8))
        let selection = try await web.evaluateJavaScript(visualSelection)
        XCTAssertEqual(selection as? NSArray, ["甲乙正文", 2, "甲乙正文", 0])
      }
      return true
    }
    if sourceDraft {
      try await enterSourceMode(in: web)
      _ = try await web.evaluateJavaScript(
        "document.querySelector('textarea#editor').setSelectionRange(0, 2, 'backward')")
    } else {
      try await selectFirstParagraph(in: web, anchor: 2, head: 0)
    }
    _ = try await web.evaluateJavaScript(
      """
      const receiveFootnote = window.darter.receive, footnoteMessages = [];
      let armFootnoteQuery = false, firstFootnoteAction;
      window.darter.receive = serialized => {
        const message = JSON.parse(serialized);
        if (armFootnoteQuery && message.type === 'queryState' && message.verifyFootnote) {
          armFootnoteQuery = false;
          receiveFootnote(serialized);
          const deadline = performance.now() + 1250;
          while (performance.now() < deadline) {}
        } else {
          if (message.command === 'insertFootnote') {
            firstFootnoteAction ??= serialized;
            footnoteMessages.push('execute');
          } else if (message.type === 'setBlockMathEditingAllowed') footnoteMessages.push('revoke');
          receiveFootnote(serialized);
        }
      };
      window.replayFootnoteAction = () => { receiveFootnote(firstFootnoteAction); return true; };
      true;
      """)
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript("armFootnoteQuery = true")
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    try await Task.sleep(for: .milliseconds(250))
    if becomesReadOnly {
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
      document.refreshFileState()
      XCTAssertEqual(document.fileState, .readOnly)
    } else {
      window.editorIsKey = false
      otherWindow.editorIsKey = true
      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    }
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    let messages = try await web.evaluateJavaScript("footnoteMessages") as? [String]
    XCTAssertEqual(messages, ["execute", "revoke"])
    guard try await checkUnchanged() else { return }

    if becomesReadOnly {
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
      document.refreshFileState()
      XCTAssertEqual(document.fileState, .current)
    } else {
      otherWindow.editorIsKey = false
      window.editorIsKey = true
      XCTAssertTrue(window.makeFirstResponder(web))
    }
    await refreshMenu(menu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript("replayFootnoteAction()")
    guard try await checkUnchanged() else { return }

    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    let expected =
      sourceDraft
      ? "甲乙[^1]正文\r\n\r\n[^1]: \r\n\r\n末段  "
      : "甲乙[^1]正文\r\n\r\n末段  \r\n\r\n[^1]: "
    if sourceDraft {
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == expected.replacingOccurrences(of: "\r\n", with: "\n")
      }
      XCTAssertEqual(document.bridgeRevision, 0)
      try await applySourceDraft(in: web)
    } else {
      _ = try await waitForJavaScriptValue(in: web, script: "document.activeElement?.value") {
        $0 as? String == "[^1]: "
      }
      _ = try await web.evaluateJavaScript(
        "document.querySelector('.block-source-actions button').click()")
    }
    let applied = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(applied.text.utf8), Data(expected.utf8))
    XCTAssertEqual(applied.revision, 1)
    XCTAssertTrue(document.isDocumentEdited)
    XCTAssertTrue(controller.canPerformEditorCommand(.undo))
    XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))
  }

  @MainActor
  func testNativeFootnoteMenuDistinguishesAdjacentTextFromProtectedAtom() async throws {
    let raw = "正文[^n]段落"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let menu = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "脚注"))
    let action = try XCTUnwrap(item.action)
    let select = """
      const footnoteEditor = document.querySelector('#editor');
      const reference = footnoteEditor.querySelector('.protected-inline button');
      reference.focus();
      getSelection().selectAllChildren(reference);
      document.dispatchEvent(new Event('selectionchange'));
      document.activeElement === reference || reference.contains(getSelection().anchorNode);
      """
    let inProtectedReference = try await web.evaluateJavaScript(select)
    XCTAssertEqual(inProtectedReference as? Bool, true)
    await refreshMenu(menu, using: menus, in: controller)
    guard !controller.validateUserInterfaceItem(item) else {
      return XCTFail("受保护脚注内部应禁用脚注菜单")
    }
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    let rejected = try await requestSnapshot(from: controller)
    XCTAssertEqual(rejected.text, raw)
    XCTAssertEqual(rejected.revision, 0)
    let noDraft = try await web.evaluateJavaScript(
      "!document.querySelector('.block-source-editor')")
    XCTAssertEqual(noDraft as? Bool, true)

    try await selectFirstParagraph(in: web, anchor: 2, head: 2)
    let anchor = try await web.evaluateJavaScript(
      "[getSelection().anchorNode?.nodeName, getSelection().anchorOffset]")
    XCTAssertEqual(anchor as? NSArray, ["#text", 2])
    await refreshMenu(menu, using: menus, in: controller)
    guard controller.validateUserInterfaceItem(item) else {
      return XCTFail("普通正文末尾应启用脚注菜单")
    }
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await waitForJavaScriptValue(in: web, script: "document.activeElement?.value") {
      $0 as? String == "[^1]: "
    }
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.block-source-actions button').click()")
    let applied = try await requestSnapshot(from: controller)
    XCTAssertEqual(applied.text, "正文[^1][^n]段落\n\n[^1]: ")
    XCTAssertEqual(applied.revision, 1)
  }

  @MainActor
  private func mermaidNetworkRules() async throws -> WKContentRuleList {
    let compiledRules = try await WKContentRuleListStore.default().compileContentRuleList(
      forIdentifier: "darter-test-block-http",
      encodedContentRuleList: """
        [{"trigger": {"url-filter": "^https?://"}, "action": {"type": "block"}}]
        """)
    return try XCTUnwrap(compiledRules)
  }

  @MainActor
  private func blockMermaidTestNetwork(
    _ rules: WKContentRuleList, in web: WKWebView, controller: EditorViewController
  ) async throws {
    web.setFrameSize(NSSize(width: 900, height: 850))
    _ = try await waitForSnapshot(from: controller)
    web.configuration.userContentController.add(rules)
    _ = try await web.evaluateJavaScript(
      "document.documentElement.dataset.inkoraTestPage = 'before-reload'")
    web.reload()
    try await waitForReloadedEditor(in: web)
    _ = try await waitForSnapshot(from: controller)
    _ = try await web.evaluateJavaScript(
      """
      document.addEventListener('securitypolicyviolation', event => {
        if (event.effectiveDirective === 'connect-src') window.mermaidNetworkProbe = 'blocked';
      });
      fetch('https://network-probe.invalid/mermaid').catch(() => {});
      void 0;
      """)
    _ = try await waitForJavaScriptValue(in: web, script: "window.mermaidNetworkProbe") {
      $0 as? String == "blocked"
    }
  }

  @MainActor
  private func checkMermaidPreview(
    in web: WKWebView, label: String, container: String = ".is-mermaid"
  ) async throws {
    // Let the same IntersectionObserver as the reader start the local preview.
    // Checking the viewport rectangle also rejects a hidden SVG already in the DOM.
    let expectedLabel = try XCTUnwrap(String(data: JSONEncoder().encode(label), encoding: .utf8))
    let visible = try await waitForJavaScriptValue(
      in: web,
      script: """
        (() => {
          const svg = document.querySelector('\(container) .mermaid-preview[data-state="ready"] > svg');
          const rect = svg?.getBoundingClientRect();
          return !!rect && rect.width > 0 && rect.height > 0 && rect.bottom > 0 && rect.top < innerHeight &&
            rect.right > 0 && rect.left < innerWidth && getComputedStyle(svg).visibility === 'visible' &&
            svg.textContent.includes(\(expectedLabel));
        })()
        """, attempts: 120
    ) { $0 as? Bool == true }
    let evidence = try await web.evaluateJavaScript(
      """
      (() => {
        const preview = document.querySelector('\(container) .mermaid-preview');
        return [preview.querySelector('svg')?.textContent || '',
          document.querySelector('script[src$="/vendor/mermaid-11.17.2.min.js"]')?.src || '',
          [...document.scripts].every(script => !script.src || script.src.startsWith('darter-editor://app/')),
          window.mermaidNetworkProbe,
          preview.dataset.state,
          preview.dataset.failure || ''];
      })()
      """)
    let fields = try XCTUnwrap(evidence as? [Any])
    _ = try XCTUnwrap(
      visible as? Bool == true ? visible : nil,
      "SVG 没有进入视口。预览状态 \(fields[4])，错误 \(fields[5])")
    XCTAssertTrue((fields[0] as? String)?.contains(label) == true)
    XCTAssertEqual(fields[1] as? String, "darter-editor://app/vendor/mermaid-11.17.2.min.js")
    XCTAssertEqual(fields[2] as? Bool, true)
    XCTAssertEqual(fields[3] as? String, "blocked")
  }

  @MainActor
  private func checkVisibleMermaidError(in web: WKWebView) async throws {
    _ = try await waitForJavaScriptValue(
      in: web,
      script: """
        (() => {
          const message = document.querySelector('.mermaid-preview[data-state="error"] .technical-preview-status');
          const rect = message?.getBoundingClientRect();
          return rect && rect.width > 0 && rect.height > 0 && rect.bottom > 0 && rect.top < innerHeight
            ? message.textContent : '';
        })()
        """
    ) { ($0 as? String)?.contains("原文已保留") == true }
  }

  @MainActor
  func testNativeSourceMermaidMenuPreviewsDraftAndReopensSavedBytesOffline() async throws {
    let type = "net.daringfireball.markdown"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let prefix = "前😀中文后  \r\n\r\n末段"
    let suffix = "\r\n\r\n__保留__  \n\n~~~~swift custom \r\nlet untouched = 1  \r\n~~~~\r\n"
    let raw = prefix + suffix
    let original = bom + Data(raw.utf8)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
    try original.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let (document, controller, web) = try await loadedEditor(
      initialText: "\u{FEFF}" + raw, expectedSnapshotText: raw)
    document.fileURL = url
    document.attachSidebarEditor(controller)
    defer { document.close() }
    let rules = try await mermaidNetworkRules()
    try await blockMermaidTestNetwork(rules, in: web, controller: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "Mermaid 图表"))
    let action = try XCTUnwrap(item.action)
    let selection = "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const area = document.querySelector('textarea#editor');
      area.focus();
      area.setSelectionRange(3, area.value.indexOf('末段') + 1, 'backward');
      """)
    let before = try await web.evaluateJavaScript(selection) as? NSArray
    let end = prefix.replacingOccurrences(of: "\r\n", with: "\n").utf16.count - 1
    XCTAssertEqual(before, [3, end, "backward"])
    await refreshMenu(insert, using: menus, in: controller)
    guard controller.validateUserInterfaceItem(item) else {
      return XCTFail("活动分栏源码的 Mermaid 图表菜单应启用")
    }
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))

    let split = ".source-split-preview"
    let throughBody = prefix + "\r\n\r\n```mermaid\r\nflowchart TD\r\nA --> B"
    let caret = throughBody.replacingOccurrences(of: "\r\n", with: "\n").utf16.count
    func withDiagram(_ continuation: String) -> String {
      throughBody + continuation + "\r\n```" + suffix
    }
    func waitForDraft(_ text: String) async throws {
      let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == normalized
      }
    }
    func checkCaret(_ offset: Int) async throws {
      let placed = try await web.evaluateJavaScript(
        "[area.selectionStart, area.selectionEnd, document.activeElement === area]")
      XCTAssertEqual(placed as? NSArray, [offset, offset, true])
    }
    func assertUncommitted() throws {
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
      XCTAssertEqual(try document.data(ofType: type), original)
      XCTAssertEqual(try Data(contentsOf: url), original)
    }
    try await waitForDraft(withDiagram(""))
    try await checkCaret(caret)
    try await checkMermaidPreview(in: web, label: "B", container: split)
    try await checkCaret(caret)
    try assertUncommitted()
    do {
      _ = try await requestSnapshot(from: controller)
      XCTFail("未提交的 Mermaid 草稿不能进入保存快照")
    } catch EditorBridgeError.remote(.editorNotReady, .retry, _) {}

    controller.inkoraUndo(nil)
    try await waitForDraft(raw)
    let restored = try await web.evaluateJavaScript(selection) as? NSArray
    XCTAssertEqual(restored, before)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.inkoraRedo(nil)
    try await waitForDraft(withDiagram(""))
    try await checkCaret(caret)
    let continued = try await web.evaluateJavaScript(
      "document.execCommand('insertText', false, '[续写]')")
    XCTAssertEqual(continued as? Bool, true)
    try await waitForDraft(withDiagram("[续写]"))
    try await checkMermaidPreview(in: web, label: "续写", container: split)
    let invalidated = try await web.evaluateJavaScript(
      "area.setSelectionRange(\(caret + 1), \(caret + 4)); document.execCommand('delete')")
    XCTAssertEqual(invalidated as? Bool, true)
    let expected = withDiagram("[")
    try await waitForDraft(expected)
    try await checkVisibleMermaidError(in: web)
    try await waitForDraft(expected)
    try assertUncommitted()

    try await applySourceDraft(in: web)
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(committed.revision, 1)
    XCTAssertEqual(Data(committed.text.utf8), Data(expected.utf8))
    XCTAssertEqual(try Data(contentsOf: url), original)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let saved = bom + Data(expected.utf8)
    XCTAssertEqual(try Data(contentsOf: url), saved)
    XCTAssertFalse(document.isDocumentEdited)
    document.close()

    let reopened = InkoraDocument()
    defer { reopened.close() }
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), saved)
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopenedController.loadViewIfNeeded()
    let reopenedWeb = try XCTUnwrap(reopenedController.view as? WKWebView)
    try await blockMermaidTestNetwork(rules, in: reopenedWeb, controller: reopenedController)
    let reopenedSnapshot = try await requestSnapshot(from: reopenedController)
    XCTAssertEqual(Data(reopenedSnapshot.text.utf8), Data(expected.utf8))
    _ = try await reopenedWeb.evaluateJavaScript(
      "document.querySelector('.editor-mode-split').click()")
    try await checkVisibleMermaidError(in: reopenedWeb)
    _ = try await reopenedWeb.evaluateJavaScript(
      """
      const reopenedArea = document.querySelector('textarea#editor');
      reopenedArea.setSelectionRange(\(caret + 1), \(caret + 1));
      document.execCommand('insertText', false, '修复]');
      """)
    try await checkMermaidPreview(in: reopenedWeb, label: "修复", container: split)
    XCTAssertEqual(try Data(contentsOf: url), saved)
    _ = try await reopenedWeb.evaluateJavaScript(
      "document.querySelector('.source-draft-cancel').click()")
    let canceled = try await requestSnapshot(from: reopenedController)
    XCTAssertEqual(canceled.revision, reopenedSnapshot.revision)
    XCTAssertEqual(Data(canceled.text.utf8), Data(expected.utf8))
  }

  @MainActor
  func testNativeSourceMermaidMenuPreservesSelectionAcrossClosedFence() async throws {
    let type = "net.daringfireball.markdown"
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let mermaid = try XCTUnwrap(insert.item(withTitle: "Mermaid 图表"))
    let math = try XCTUnwrap(insert.item(withTitle: "数学公式块…"))
    let fixtures = [
      ("source", "文段\n\n~~~js\nconst x = 1;\n~~~\n\n尾段", "\n", Data()),
      (
        "split", "文段  \r\n\r\n~~~js custom \nconst x = 1;  \r\n~~~\r\n\r\n尾段", "\r\n",
        Data([0xEF, 0xBB, 0xBF])
      ),
    ]
    for (mode, raw, eol, bom) in fixtures {
      let original = bom + Data(raw.utf8)
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
      try original.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let (document, controller, web) = try await loadedEditor(
        initialText: (bom.isEmpty ? "" : "\u{FEFF}") + raw, expectedSnapshotText: raw)
      document.fileURL = url
      document.attachSidebarEditor(controller)
      defer { document.close() }
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('.editor-mode-\(mode)').click();
        const area = document.querySelector('textarea#editor');
        area.focus();
        area.setSelectionRange(1, area.value.indexOf('尾段') + 1, 'backward');
        """)
      let selection = "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
      let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
      let directed: NSArray = [1, normalized.utf16.count - 1, "backward"]
      let before = try await web.evaluateJavaScript(selection)
      XCTAssertEqual(before as? NSArray, directed)

      func checkDraft(_ expected: String) async throws {
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == expected.replacingOccurrences(of: "\r\n", with: "\n")
        }
        XCTAssertEqual(document.bridgeRevision, 0)
        XCTAssertFalse(document.isDocumentEdited)
        XCTAssertEqual(try document.data(ofType: type), original)
        XCTAssertEqual(try Data(contentsOf: url), original)
      }
      func send(_ item: NSMenuItem) throws {
        XCTAssertTrue(
          NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      }
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(math))
      try send(math)
      try await checkDraft([raw, "", "$$", "", "$$"].joined(separator: eol))
      controller.inkoraUndo(nil)
      try await checkDraft(raw)
      let afterMathUndo = try await web.evaluateJavaScript(selection)
      XCTAssertEqual(afterMathUndo as? NSArray, directed)

      await refreshMenu(insert, using: menus, in: controller)
      guard controller.validateUserInterfaceItem(mermaid) else {
        XCTFail("\(mode) 反选完整闭合顶层围栏后应允许插入 Mermaid")
        continue
      }
      let body = [raw, "", "```mermaid", "flowchart TD", "A --> B"].joined(separator: eol)
      let inserted = body + eol + "```"
      try send(mermaid)
      try await checkDraft(inserted)
      controller.inkoraUndo(nil)
      try await checkDraft(raw)
      let restored = try await web.evaluateJavaScript(selection)
      XCTAssertEqual(restored as? NSArray, directed)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      controller.inkoraRedo(nil)
      try await checkDraft(inserted)
      let continued = try await web.evaluateJavaScript(
        "document.execCommand('insertText', false, '[续写]')")
      XCTAssertEqual(continued as? Bool, true)
      let expected = body + "[续写]" + eol + "```"
      try await checkDraft(expected)
      try await applySourceDraft(in: web)
      let committed = try await requestSnapshot(from: controller)
      XCTAssertEqual(committed.revision, 1)
      XCTAssertEqual(Data(committed.text.utf8), Data(expected.utf8))
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        document.save(to: url, ofType: type, for: .saveOperation) { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
      }
      XCTAssertEqual(try Data(contentsOf: url), bom + Data(expected.utf8))
    }
  }

  @MainActor
  func testNativeSourceMermaidMenuProvesTopLevelBoundaries() async throws {
    let type = "net.daringfireball.markdown"
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "Mermaid 图表"))
    let action = try XCTUnwrap(item.action)
    let diagram = "```mermaid\nflowchart TD\nA --> B\n```"
    let code = "~~~~swift custom \n原代码  \n~~~~"
    let nested = "> ```js\n> 原代码\n> ```"
    let unclosed = "正文\n\n```swift\n未闭合"
    let indented = "正文\n\n    原代码\n\n尾段"
    let cases: [(raw: String, from: Int, to: Int, expected: String?)] = [
      ("", 0, 0, diagram),
      ("\u{FEFF}", 0, 0, diagram),
      ("前段  \n\n后段", 1, 1, "前段  \n\n" + diagram + "\n\n后段"),
      ("文末", 2, 2, "文末\n\n" + diagram),
      (code, code.utf16.count, code.utf16.count, code + "\n\n" + diagram),
      (code, 0, code.utf16.count, code + "\n\n" + diagram),
      (
        code + "\n\n尾段", code.utf16.count + 1, code.utf16.count + 1,
        code + "\n\n" + diagram + "\n\n尾段"
      ),
      (code, code.utf16.count - 1, code.utf16.count - 1, nil),
      (code, 1, code.utf16.count, nil),
      (code, 0, code.utf16.count - 1, nil),
      (code, 20, 20, nil),
      (nested, nested.utf16.count, nested.utf16.count, nil),
      (nested, 0, nested.utf16.count, nil),
      (unclosed, 15, 15, nil),
      (unclosed, 1, unclosed.utf16.count, nil),
      (indented, 1, indented.utf16.count, nil),
      ("正文\n\n$$\n未闭合", 1, 1, nil),
      ("正文 [[保护]]", 6, 6, nil),
      ("正文\n\n[ref]: /地址", 14, 14, nil),
    ]
    for (raw, from, to, expected) in cases {
      let hasInvalidMath = raw.contains("$$")
      let body = raw == "\u{FEFF}" ? "" : raw
      let (document, controller, web) = try await loadedEditor(
        initialText: hasInvalidMath ? "" : raw, expectedSnapshotText: hasInvalidMath ? "" : body)
      defer { document.close() }
      try await enterSourceMode(in: web)
      if hasInvalidMath { try await replaceSourceDraft(in: web, with: raw) }
      _ = try await web.evaluateJavaScript(
        "document.activeElement.setSelectionRange(\(from), \(to), 'backward')")
      await refreshMenu(insert, using: menus, in: controller)
      let description = "\(raw.debugDescription) at \(from)..<\(to)"
      guard controller.validateUserInterfaceItem(item) == (expected != nil) else {
        XCTFail(description)
        continue
      }
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      if let expected {
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == expected
        }
        XCTAssertEqual(document.bridgeRevision, 0, description)
        XCTAssertEqual(try document.data(ofType: type), Data(raw.utf8), description)
        try await applySourceDraft(in: web)
        let snapshot = try await requestSnapshot(from: controller)
        XCTAssertEqual(snapshot.revision, 1, description)
        XCTAssertEqual(Data(snapshot.text.utf8), Data(expected.utf8), description)
      } else {
        let draft = try await web.evaluateJavaScript(editorTextScript)
        XCTAssertEqual(draft as? String, body, description)
        XCTAssertEqual(controller.canPerformEditorCommand(.undo), hasInvalidMath, description)
        XCTAssertEqual(document.bridgeRevision, 0, description)
      }
    }
  }

  @MainActor
  func testNativeHorizontalRuleMenuHistoryWritingAndSavedBytes() async throws {
    let type = "net.daringfireball.markdown"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let raw = "---\r\nname: 中文\r\n---\r\n# 标题  \r\n\r\n甲😀乙丙  \r\n"
    let ruleText = raw + "\r\n---\r\n\r\n"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rule-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    var snapshotController: EditorViewController?
    let document = InkoraDocument(snapshotRequester: { completion in
      snapshotController!.requestSnapshot(completion: completion)
    })
    try document.read(from: bom + Data(raw.utf8), ofType: type)
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    snapshotController = controller
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let original = try await waitForSnapshot(from: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)
    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        getSelection().setBaseAndExtent(editor.querySelector('p').firstChild, 4,
          editor.querySelector('h1').firstChild, 0);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)

    func checkSnapshot(_ text: String, revision: Int) async throws {
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(text.utf8))
      XCTAssertEqual(snapshot.revision, original.revision + revision)
    }

    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(rule))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
    _ = try await waitForJavaScriptValue(
      in: web,
      script: """
        getSelection().isCollapsed && document.querySelector('hr + p')?.contains(getSelection().anchorNode)
        """
    ) { $0 as? Bool == true }
    try await checkSnapshot(ruleText, revision: 1)
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    try await checkSnapshot(raw, revision: 2)
    let selection = try await web.evaluateJavaScript(
      """
      [document.querySelector('#editor p').contains(getSelection().anchorNode), getSelection().anchorOffset,
        document.querySelector('#editor h1').contains(getSelection().focusNode), getSelection().focusOffset]
      """)
    XCTAssertEqual(selection as? NSArray, [true, 4, true, 0])
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let typed = try await web.evaluateJavaScript("document.execCommand('insertText', false, '续写')")
    XCTAssertEqual(typed as? Bool, true)
    let saved = ruleText + "续写"
    try await checkSnapshot(saved, revision: 4)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveAsOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let bytes = bom + Data(saved.utf8)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    document.close()

    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopenedController.loadViewIfNeeded()
    let reopenedSnapshot = try await waitForSnapshot(from: reopenedController)
    XCTAssertEqual(Data(reopenedSnapshot.text.utf8), Data(saved.utf8))
    XCTAssertEqual(try reopened.data(ofType: type), bytes)
    reopened.close()
  }

  @MainActor
  func testNativeSourceLinkKeyboardRecoversAfterCompositionSettles() async throws {
    let raw = "甲段正文"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    try await enterSourceMode(in: web)
    func refresh() async {
      await withCheckedContinuation { done in controller.refreshEditorCommands { done.resume() } }
    }
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0,
        context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false,
        keyCode: 40))
    let running = "!!document.querySelector('.link-editor')"
    for split in [false, true] {
      if split {
        _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-split').click()")
      }
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const area = document.querySelector('textarea#editor');
          area.focus(); area.setSelectionRange(0, 2, 'backward');
        })()
        """)
      await refresh()
      XCTAssertTrue(web.performKeyEquivalent(with: shortcut))
      _ = try await waitForJavaScriptValue(in: web, script: running) { $0 as? Bool == true }
      _ = try await web.evaluateJavaScript("document.querySelector('.link-editor-cancel').click()")
      await refresh()
      _ = try await web.evaluateJavaScript(
        "document.querySelector('textarea').dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }))"
      )
      try await Task.sleep(for: .milliseconds(90))
      XCTAssertFalse(web.performKeyEquivalent(with: shortcut))
      let composingForm = try await web.evaluateJavaScript(running)
      XCTAssertEqual(composingForm as? Bool, false)
      _ = try await web.evaluateJavaScript(
        "document.querySelector('textarea').dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '' }))"
      )
      try await Task.sleep(for: .milliseconds(220))
      XCTAssertTrue(web.performKeyEquivalent(with: shortcut), "组字结算后的 ⌘K，分栏 \(split)")
      _ = try await waitForJavaScriptValue(in: web, script: running) { $0 as? Bool == true }
      _ = try await web.evaluateJavaScript("document.querySelector('.link-editor-cancel').click()")
      let selection = try await web.evaluateJavaScript(
        "[document.querySelector('textarea').selectionStart, document.querySelector('textarea').selectionEnd, document.querySelector('textarea').selectionDirection]"
      )
      XCTAssertEqual(selection as? NSArray, [0, 2, "backward"] as NSArray)
      let text = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(text as? String, raw)
      XCTAssertEqual(document.bridgeRevision, 0)
    }
  }

  @MainActor
  func testNativeSourceTableLinkWithPipeLabelRemainsEditableAfterReopen() async throws {
    let type = "net.daringfireball.markdown"
    let raw = "前文\r\n\r\n| key | val |\r\n| --- | --- |\r\n| a\\|b | next |\r\n\r\n尾段"
    let expected = raw.replacingOccurrences(of: #"a\|b"#, with: #"[a\|b](./x "ok")"#)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "review-pipe-\(UUID()).md")
    try Data(raw.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    defer { document.close() }
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let insert = try XCTUnwrap(menu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    let action = try XCTUnwrap(link.action)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const pipeArea = document.querySelector('textarea#editor');
      const start = pipeArea.value.indexOf('a\\\\|b');
      pipeArea.focus(); pipeArea.setSelectionRange(start, start+4, 'backward');
      """)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(link))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: link))
    let form = "!!document.querySelector('.link-editor')"
    _ = try await waitForJavaScriptValue(in: web, script: form) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.link-editor-href').value = './x';
      document.querySelector('.link-editor-title').value = 'ok';
      document.querySelector('.link-editor-save').click();
      """)
    let planningOutcome = try await waitForJavaScriptValue(
      in: web,
      script: """
        document.querySelector('.source-split-preview tbody a')?.textContent ||
          document.querySelector('.link-editor-status')?.textContent
        """
    ) { ($0 as? String)?.isEmpty == false }
    XCTAssertEqual(planningOutcome as? String, "a|b")
    let cells = try await web.evaluateJavaScript(
      "Array.from(document.querySelectorAll('.source-split-preview tbody td'), cell => cell.textContent)"
    )
    XCTAssertEqual(cells as? [String], ["a|b", "next"])
    try await applySourceDraft(in: web)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, expected)
    XCTAssertEqual(snapshot.revision, 1)
    func save(_ doc: InkoraDocument) async throws {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        doc.save(to: url, ofType: type, for: .saveOperation) { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
      }
    }
    try await save(document)
    XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    reopened.fileURL = url
    defer { reopened.close() }
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopened.attachSidebarEditor(reopenedController)
    reopenedController.loadViewIfNeeded()
    let reopenedWeb = try XCTUnwrap(reopenedController.view as? WKWebView)
    let reopenedLink = try await waitForJavaScriptValue(
      in: reopenedWeb, script: "document.querySelector('#editor tbody a')?.title"
    ) {
      $0 as? String == "ok"
    }
    XCTAssertEqual(reopenedLink as? String, "ok")
    let originalSnapshot = try await requestSnapshot(from: reopenedController)
    XCTAssertEqual(originalSnapshot.text, expected)
    XCTAssertEqual(originalSnapshot.revision, 0)
    _ = try await reopenedWeb.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      const node = editor.querySelector('tbody a').firstChild;
      getSelection().setBaseAndExtent(node,1,node,1);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    await refreshMenu(insert, using: menus, in: reopenedController)
    XCTAssertTrue(
      reopenedController.validateUserInterfaceItem(link), "link command must survive reopen")
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: reopenedController, from: link))
    _ = try await waitForJavaScriptValue(
      in: reopenedWeb, script: "document.querySelector('.link-editor-href')?.value"
    ) {
      $0 as? String == "./x"
    }
    let title = try await reopenedWeb.evaluateJavaScript(
      "document.querySelector('.link-editor-title')?.value")
    XCTAssertEqual(title as? String, "ok")
    _ = try await reopenedWeb.evaluateJavaScript(
      "document.querySelector('.link-editor-cancel').click()")
    let reopenedSnapshot = try await requestSnapshot(from: reopenedController)
    XCTAssertEqual(reopenedSnapshot.text, expected)
    XCTAssertEqual(reopenedSnapshot.revision, 0)
    try await save(reopened)
    XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
  }

  @MainActor
  func testNativeSourceLinkTrustedMouseAndKeyboardConfirmation() async throws {
    let type = "net.daringfireball.markdown"
    let raw = "甲段正文"
    let document = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: type)
    defer { document.close() }
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    web.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
    _ = try await waitForSnapshot(from: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    let action = try XCTUnwrap(link.action)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-source').click();
      document.querySelector('textarea').setSelectionRange(0, 2, 'backward');
      """)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(link))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: link))
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement?.matches('.link-editor-href')"
    ) {
      $0 as? Bool == true
    }
    let coordsValue = try await web.evaluateJavaScript(
      """
      (() => {
        document.querySelector('.link-editor-href').value = './valid';
        window.pointerTrace = [];
        for (const name of ['pointerdown','mousedown','focusout','focusin','pointerup','click','submit']) {
          document.addEventListener(name, e => window.pointerTrace.push([name,e.isTrusted,
            e.target.tagName,document.activeElement?.tagName,e.relatedTarget?.tagName]), true);
        }
        const r = document.querySelector('.link-editor-save').getBoundingClientRect();
        return [r.x+r.width/2,r.y+r.height/2];
      })()
      """)
    let coords = try XCTUnwrap(coordsValue as? [Double])
    let location = web.convert(
      NSPoint(x: coords[0], y: web.isFlipped ? coords[1] : web.bounds.height - coords[1]), to: nil)
    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let click = try XCTUnwrap(
        NSEvent.mouseEvent(
          with: kind, location: location, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
      if kind == .leftMouseDown { web.mouseDown(with: click) } else { web.mouseUp(with: click) }
    }
    let outcome = try await waitForJavaScriptValue(
      in: web,
      script: """
        document.querySelector('.link-editor-status')?.textContent || document.querySelector('textarea').value
        """
    ) { ($0 as? String)?.isEmpty == false && $0 as? String != raw }
    let trace = try await web.evaluateJavaScript("JSON.stringify(window.pointerTrace)")
    guard outcome as? String == "[甲段](./valid)正文" else {
      return XCTFail("可信鼠标未写入草稿 \(outcome ?? "") \(trace ?? "")")
    }
    let trusted = try await web.evaluateJavaScript(
      """
      ['mousedown', 'click', 'submit'].every(name => pointerTrace.some(e => e[0] === name && e[1]))
      """)
    XCTAssertEqual(trusted as? Bool, true)
    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) { $0 as? String == raw }
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: link))
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement?.matches('.link-editor-href')"
    ) {
      $0 as? Bool == true
    }
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.link-editor-href').value = './keyboard';
      document.querySelector('.link-editor').addEventListener('keydown', e => {
        window.trustedReturn = e.isTrusted && e.key === 'Enter';
      });
      """)
    let enter = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
        keyCode: 36))
    web.keyDown(with: enter)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == "[甲段](./keyboard)正文"
    }
    let keyboardTrusted = try await web.evaluateJavaScript("window.trustedReturn")
    XCTAssertEqual(keyboardTrusted as? Bool, true)
  }

  @MainActor
  func testNativeSourceLinksPreserveUsableIPv6AuthoritiesAfterSaveAndReopen() async throws {
    let type = "net.daringfireball.markdown"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let suffix = "正文\r\n\r\n尾段  \r\n"
    let original = bom + Data(("甲段" + suffix).utf8)
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let insert = try XCTUnwrap(menu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    let action = try XCTUnwrap(link.action)
    let cases = [
      ("ftp://127.0.0.1:2121/file", ["ftp:", "127.0.0.1", "2121", "/file"]),
      ("ftp://[::1]:2121/file", ["ftp:", "[::1]", "2121", "/file"]),
      ("https://[::1]:8443/path", ["https:", "[::1]", "8443", "/path"]),
      ("//[2001:db8::1]:9443/share", ["https:", "[2001:db8::1]", "9443", "/share"]),
    ]
    for (address, target) in cases {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID()).md")
      try original.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let document = InkoraDocument()
      try document.read(from: url, ofType: type)
      document.fileURL = url
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      document.attachSidebarEditor(controller)
      controller.loadViewIfNeeded()
      let web = try XCTUnwrap(controller.view as? WKWebView)
      _ = try await waitForSnapshot(from: controller)
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('.editor-mode-source').click();
        document.querySelector('textarea').focus();
        document.querySelector('textarea').setSelectionRange(0, 2, 'backward');
        """)
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(link), address)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: link))
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.activeElement?.matches('.link-editor-href')"
      ) { $0 as? Bool == true }
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('.link-editor-href').value = '\(address)';
        document.querySelector('.link-editor-title').value = '标题';
        document.querySelector('.link-editor-save').click();
        """)
      let expected = "[甲段](\(address) \"标题\")" + suffix
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == expected.replacingOccurrences(of: "\r\n", with: "\n")
      }
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertEqual(try document.data(ofType: type), original)

      // Observe the serialized preview target before the preview strips navigation.
      _ = try await web.evaluateJavaScript(
        """
        const originalRemoveAttribute = Element.prototype.removeAttribute;
        let previewHref;
        Element.prototype.removeAttribute = function(name) {
          if (this.matches('a[href]') && name === 'href' && this.textContent === '甲段') {
            previewHref = this.getAttribute(name);
          }
          return originalRemoveAttribute.call(this, name);
        };
        document.querySelector('.editor-mode-split').click();
        """)
      _ = try await waitForJavaScriptValue(
        in: web,
        script: "document.querySelector('.source-split-preview a:not([href])')?.textContent"
      ) { $0 as? String == "甲段" }
      let preview = try await readLinkTarget(in: web, href: "previewHref")
      XCTAssertEqual(preview, target, "分栏预览 \(address)")
      _ = try await web.evaluateJavaScript(
        "Element.prototype.removeAttribute = originalRemoveAttribute; true")

      try await applySourceDraft(in: web)
      let committed = try await requestSnapshot(from: controller)
      XCTAssertEqual(committed.text, expected)
      XCTAssertEqual(committed.revision, 1)
      XCTAssertEqual(try Data(contentsOf: url), original)
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-visual').click()")
      let visualHref = "document.querySelector('#editor a')?.getAttribute('href')"
      _ = try await waitForJavaScriptValue(in: web, script: visualHref) { $0 as? String != nil }
      let visual = try await readLinkTarget(in: web, href: visualHref)
      XCTAssertEqual(visual, target, "可视模式 \(address)")
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        document.save(to: url, ofType: type, for: .saveOperation) { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
      }
      document.close()
      let bytes = bom + Data(expected.utf8)
      XCTAssertEqual(try Data(contentsOf: url), bytes)

      let reopened = InkoraDocument()
      try reopened.read(from: url, ofType: type)
      defer { reopened.close() }
      XCTAssertEqual(try reopened.data(ofType: type), bytes)
      let reopenedController = EditorViewController(
        document: reopened, resourceBundle: Bundle(for: Self.self))
      reopenedController.loadViewIfNeeded()
      let reopenedWeb = try XCTUnwrap(reopenedController.view as? WKWebView)
      let reopenedSnapshot = try await waitForSnapshot(from: reopenedController)
      XCTAssertEqual(reopenedSnapshot.text, expected)
      let reopenedTarget = try await readLinkTarget(in: reopenedWeb, href: visualHref)
      XCTAssertEqual(reopenedTarget, target, "重开 \(address)")
      _ = try await reopenedWeb.evaluateJavaScript(
        """
        document.querySelector('#editor').focus();
        const label = document.querySelector('#editor a').firstChild;
        getSelection().setBaseAndExtent(label, 1, label, 1);
        document.dispatchEvent(new Event('selectionchange'));
        """)
      await refreshMenu(insert, using: menus, in: reopenedController)
      XCTAssertTrue(reopenedController.validateUserInterfaceItem(link), address)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: reopenedController, from: link))
      _ = try await waitForJavaScriptValue(
        in: reopenedWeb, script: "document.querySelector('.link-editor-title')?.value"
      ) { $0 as? String == "标题" }
      let formHref = "document.querySelector('.link-editor-href').value"
      let formTarget = try await readLinkTarget(in: reopenedWeb, href: formHref)
      XCTAssertEqual(formTarget, target, "重开链接面板 \(address)")
      _ = try await reopenedWeb.evaluateJavaScript(
        "document.querySelector('.link-editor-cancel').click()")
      let afterCancel = try await requestSnapshot(from: reopenedController)
      XCTAssertEqual(afterCancel.text, expected)
      XCTAssertEqual(afterCancel.revision, reopenedSnapshot.revision)
    }
  }

  @MainActor
  private func readLinkTarget(in web: WKWebView, href: String) async throws -> [String] {
    let result = try await web.evaluateJavaScript(
      """
      (() => {
        const href = \(href);
        try {
          const url = new URL(href, 'https://base.test/');
          return [url.protocol, url.hostname, url.port, url.pathname];
        } catch {
          return ['INVALID', href || ''];
        }
      })()
      """)
    return try XCTUnwrap(result as? [String])
  }

  @MainActor
  func testNativeSourceLinkRejectsMalformedFTPAndCommitsValidFTP() async throws {
    let raw = "甲段正文"
    let type = "net.daringfireball.markdown"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    try await enterSourceMode(in: web)
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let insert = try XCTUnwrap(menu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    let action = try XCTUnwrap(link.action)
    let selectionScript = """
      (() => {
        const area = document.querySelector('textarea#editor');
        return [area.selectionStart, area.selectionEnd, area.selectionDirection];
      })()
      """

    func confirm(_ address: String) async throws {
      _ = try await web.evaluateJavaScript(
        "document.querySelector('textarea').focus(); document.querySelector('textarea').setSelectionRange(0, 2, 'backward')"
      )
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(link))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: link))
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.activeElement?.matches('.link-editor-href')"
      ) {
        $0 as? Bool == true
      }
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('.link-editor-href').value = '\(address)';
        document.querySelector('.link-editor-save').click();
        """)
    }

    for invalid in ["ftp://", "ftp://example.com:invalid"] {
      try await confirm(invalid)
      _ = try await waitForJavaScriptValue(
        in: web,
        script:
          "document.querySelector('.link-editor-status')?.textContent || document.querySelector('textarea').value"
      ) { ($0 as? String)?.isEmpty == false && $0 as? String != raw }
      let draftText = try await web.evaluateJavaScript(editorTextScript) as? String
      XCTAssertEqual(draftText, raw, invalid)
      let selection = try await web.evaluateJavaScript(selectionScript)
      XCTAssertEqual(selection as? NSArray, [0, 2, "backward"] as NSArray, invalid)
      _ = try await web.evaluateJavaScript(
        "document.querySelector('.link-editor-cancel')?.click(); true;")
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo), invalid)
      XCTAssertFalse(controller.canPerformEditorCommand(.redo), invalid)
      XCTAssertEqual(document.bridgeRevision, 0, invalid)
      XCTAssertEqual(try document.data(ofType: type), Data(raw.utf8), invalid)
      if draftText != raw {
        controller.inkoraUndo(nil)
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == raw
        }
      } else {
        let snapshot = try await requestSnapshot(from: controller)
        XCTAssertEqual(snapshot.text, raw)
        XCTAssertEqual(snapshot.revision, 0)
      }
    }

    let linked = "[甲段](ftp://example.test/file)正文"
    try await confirm("ftp://example.test/file")
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == linked
    }
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertEqual(try document.data(ofType: type), Data(raw.utf8))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) { $0 as? String == raw }
    let restored = try await web.evaluateJavaScript(selectionScript)
    XCTAssertEqual(restored as? NSArray, [0, 2, "backward"] as NSArray)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.inkoraRedo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == linked
    }
    try await applySourceDraft(in: web)
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(committed.text, linked)
    XCTAssertEqual(committed.revision, 1)
  }

  @MainActor
  func testNativeSourceLinkRejectsHostlessHTTPAndPreservesTablePipes() async throws {
    let raw = "甲段正文\r\n\r\n| a | b |\r\n| --- | --- |\r\n| name | next |\r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let insert = try XCTUnwrap(menu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    let action = try XCTUnwrap(link.action)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const linkArea = document.querySelector('textarea#editor');
      """)
    func open(_ selection: String) async throws {
      _ = try await web.evaluateJavaScript(
        "linkArea.focus(); linkArea.setSelectionRange(\(selection));")
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(link))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: link))
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.activeElement?.matches('.link-editor-href')"
      ) {
        $0 as? Bool == true
      }
    }
    let projected = raw.replacingOccurrences(of: "\r\n", with: "\n")
    for invalid in ["https://", "//example.com:invalid", "//[broken"] {
      try await open("0, 2, 'backward'")
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('.link-editor-href').value = '\(invalid)';
        document.querySelector('.link-editor-save').click();
        """)
      _ = try await waitForJavaScriptValue(
        in: web,
        script: "document.querySelector('.link-editor-status')?.textContent || linkArea.value"
      ) {
        ($0 as? String)?.isEmpty == false && $0 as? String != projected
      }
      let rejectedDraft = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(rejectedDraft as? String, projected, invalid)
      _ = try await web.evaluateJavaScript("document.querySelector('.link-editor-cancel')?.click()")
      XCTAssertFalse(controller.canPerformEditorCommand(.undo), invalid)
      XCTAssertEqual(document.bridgeRevision, 0, invalid)
      XCTAssertEqual(
        try document.data(ofType: "net.daringfireball.markdown"), Data(raw.utf8), invalid)
    }

    for (destination, destinationSource) in [("./x", "./x"), ("./路径(a)|b", #"./路径\(a\)\|b"#)] {
      try await open(
        "linkArea.value.indexOf('name'), linkArea.value.indexOf('name') + 4, 'backward'")
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('.link-editor-href').value = '\(destination)';
        document.querySelector('.link-editor-title').value = '甲|乙';
        document.querySelector('.link-editor-save').click();
        """)
      let result = try await waitForJavaScriptValue(
        in: web,
        script: """
          document.querySelector('.source-split-preview tbody a')?.title || document.querySelector('.link-editor-status')?.textContent
          """
      ) { ($0 as? String)?.isEmpty == false }
      guard result as? String == "甲|乙" else { return XCTFail("表格链接标题回读失败 \(result ?? "")") }
      let cells = try await web.evaluateJavaScript(
        "Array.from(document.querySelectorAll('.source-split-preview tbody td'), cell => cell.textContent)"
      )
      XCTAssertEqual(cells as? [String], ["name", "next"])
      let expected = raw.replacingOccurrences(
        of: "name", with: "[name](\(destinationSource) \"甲\\|乙\")")
      let draft = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(draft as? String, expected.replacingOccurrences(of: "\r\n", with: "\n"))
      if destination == "./x" {
        controller.inkoraUndo(nil)
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == projected
        }
      } else {
        try await applySourceDraft(in: web)
        let snapshot = try await requestSnapshot(from: controller)
        XCTAssertEqual(snapshot.text, expected)
        XCTAssertEqual(snapshot.revision, 1)
      }
    }
  }

  @MainActor
  func testNativeSourceLinkShortcutKeepsOriginBeforeDelayedQuery() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "甲段正文"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    XCTAssertTrue(window.makeFirstResponder(web))
    XCTAssertTrue((window.firstResponder as? NSView)?.isDescendant(of: web) == true)
    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript(
      """
      const shortcutArea = document.querySelector('textarea#editor');
      const receiveShortcut = window.darter.receive;
      let holdLinkQuery, heldLinkQuery, linkDispatchCount = 0;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (command.type === 'queryState' && holdLinkQuery) {
          holdLinkQuery = false;
          heldLinkQuery = serialized;
        } else {
          if (command.type === 'executeCommand' && command.command === 'insertLink') ++linkDispatchCount;
          receiveShortcut(serialized);
        }
      };
      true;
      """)
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0,
        context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false,
        keyCode: 40))
    func refreshState() async {
      await withCheckedContinuation { done in controller.refreshEditorCommands { done.resume() } }
    }
    for (change, expectedDraft) in [
      ("shortcutArea.setSelectionRange(2, 4, 'forward')", raw),
      ("shortcutArea.setSelectionRange(0, 2, 'forward')", raw),
      (
        "shortcutArea.value = '甲段续写'; shortcutArea.dispatchEvent(new InputEvent('input', { bubbles: true })); shortcutArea.setSelectionRange(0, 2, 'backward')",
        "甲段续写"
      ),
      ("composition", "甲段已结算"),
      (
        "document.querySelector('.editor-mode-split').click(); document.querySelector('.editor-mode-source').click()",
        "甲段已结算"
      ),
      ("resignKey", "甲段已结算"),
    ] {
      _ = try await web.evaluateJavaScript(
        "shortcutArea.focus(); shortcutArea.setSelectionRange(0, 2, 'backward')")
      await refreshState()
      _ = try await web.evaluateJavaScript("holdLinkQuery = true; true;")
      XCTAssertTrue(web.performKeyEquivalent(with: shortcut))
      _ = try await waitForJavaScriptValue(in: web, script: "typeof heldLinkQuery === 'string'") {
        $0 as? Bool == true
      }
      let verifiesLink = try await web.evaluateJavaScript(
        "JSON.parse(heldLinkQuery).verifySourceLink")
      XCTAssertEqual(verifiesLink as? Bool, true)
      if change == "resignKey" {
        window.editorIsKey = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        window.editorIsKey = true
      } else if change == "composition" {
        _ = try await web.evaluateJavaScript(
          """
          shortcutArea.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
          shortcutArea.value = '甲段已结算';
          shortcutArea.setSelectionRange(2, 5, 'forward');
          shortcutArea.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '已结算' }));
          """)
        try await Task.sleep(for: .milliseconds(180))
      } else {
        _ = try await web.evaluateJavaScript(change)
      }
      _ = try await web.evaluateJavaScript(
        "receiveShortcut(heldLinkQuery); heldLinkQuery = undefined;")
      await refreshState()
      let dispatches = try await web.evaluateJavaScript("linkDispatchCount")
      guard dispatches as? Int == 0 else {
        let active = try await waitForJavaScriptValue(
          in: web, script: "!!document.querySelector('.link-editor')"
        ) { $0 as? Bool == true }
        if active as? Bool == true {
          _ = try await web.evaluateJavaScript(
            "document.querySelector('.link-editor-href').value = './new'; document.querySelector('.link-editor-save').click();"
          )
          let written = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
            ($0 as? String)?.contains("./new") == true
          }
          return XCTFail("过期键位改绑到新选区 \(written ?? "")")
        }
        return XCTFail("过期键位已发出执行命令 \(change)")
      }
      let formOpen = try await web.evaluateJavaScript("!!document.querySelector('.link-editor')")
      let text = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(formOpen as? Bool, false, change)
      XCTAssertEqual(text as? String, expectedDraft, change)
      XCTAssertEqual(document.bridgeRevision, 0, change)
    }
  }

  @MainActor
  func testNativeClearInlineMenuAndShortcutsPreserveAllThreeModes() async throws {
    let raw =
      "## __甲__ *乙* ~~丙~~ `` 丁 `` [戊](./a)  \r\n\r\n"
      + "> + __己__ *庚* ~~辛~~ `` 壬 `` [癸](./b)\n\n"
      + "前 __字__ *词* ~~句~~ `` 行 `` [尾](./c) 后\r\n\r\n__保留__  \n"
    let expected = "## 甲 乙 丙 丁 戊  \r\n\r\n> + 己 庚 辛 壬 癸\n\n前 字 词 句 行 尾 后\r\n\r\n__保留__  \n"
    let type = "net.daringfireball.markdown"
    let main = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: main, editMenu: NSMenu())
    let format = try XCTUnwrap(main.item(withTitle: "格式")?.submenu)
    let item = try XCTUnwrap(format.item(withTitle: "清除行内格式"))
    XCTAssertEqual(item.keyEquivalent, "\\")
    XCTAssertEqual(item.keyEquivalentModifierMask, [.command])
    XCTAssertEqual(format.items[format.index(of: item) - 1].title, "行内代码")
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: 0, context: nil, characters: "\\", charactersIgnoringModifiers: "\\",
        isARepeat: false, keyCode: 42))
    for mode in ["visual", "source", "split"] {
      let fixture = try ClipboardImageFixture(named: true, raw: raw)
      defer { fixture.close() }
      let (document, controller, web) = (fixture.document, fixture.controller, fixture.web)
      let initial = try await waitForSnapshot(from: controller)
      XCTAssertEqual(initial.text, raw)
      let visual = mode == "visual"
      if !visual {
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.editor-mode-\(mode)').click()")
      }
      _ = try await web.evaluateJavaScript(
        """
        const editor = document.querySelector('#editor'), visual = \(visual);
        const select = () => {
          editor.focus();
          if (visual) {
            const start = editor.querySelector('h2 strong').firstChild;
            const end = [...editor.querySelectorAll('p a')].at(-1).firstChild;
            getSelection().setBaseAndExtent(end, end.length, start, 0);
            document.dispatchEvent(new Event('selectionchange'));
          } else {
            editor.setSelectionRange(editor.value.indexOf('甲'), editor.value.indexOf('尾') + 1, 'backward');
          }
        };
        const selection = () => {
          if (!visual) return [editor.selectionStart, editor.selectionEnd, editor.selectionDirection];
          const selection = getSelection();
          const range = document.createRange();
          range.setStart(selection.anchorNode, selection.anchorOffset);
          range.setEnd(selection.focusNode, selection.focusOffset);
          return [selection.toString(), range.collapsed];
        };
        select();
        """)
      let before = try await web.evaluateJavaScript("selection()") as? NSArray
      let triggers = visual ? ["menu", "native", "keymap"] : ["menu", "native"]
      for trigger in triggers {
        await refreshMenu(format, using: menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(item), mode)
        switch trigger {
        case "native" where visual:
          item.target = controller
          XCTAssertTrue(format.performKeyEquivalent(with: shortcut))
          item.target = nil
        case "native":
          XCTAssertTrue(web.performKeyEquivalent(with: shortcut))
        case "keymap":
          let handled = try await web.evaluateJavaScript(
            """
            !document.querySelector('#editor').dispatchEvent(new KeyboardEvent('keydown', {
              key: '\\\\', metaKey: true, bubbles: true, cancelable: true
            }))
            """)
          XCTAssertEqual(handled as? Bool, true)
        default:
          XCTAssertTrue(
            NSApplication.shared.sendAction(
              try XCTUnwrap(item.action), to: controller, from: item))
        }
        if visual {
          try await waitForEditorCommand(.undo, enabled: true, in: controller)
          let snapshot = try await requestSnapshot(from: controller)
          XCTAssertEqual(Data(snapshot.text.utf8), Data(expected.utf8), trigger)
          let after = try await web.evaluateJavaScript("selection()")
          XCTAssertEqual(after as? NSArray, before, trigger)
        } else {
          _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
            $0 as? String == expected.replacingOccurrences(of: "\r\n", with: "\n")
          }
          if mode == "split" {
            let preview = try await web.evaluateJavaScript(
              """
              (() => {
                const preview = document.querySelector('.source-split-preview');
                return [preview.querySelector('h2').textContent, preview.querySelector('blockquote li').textContent,
                  preview.querySelectorAll('strong,em,del,code,a').length];
              })()
              """)
            XCTAssertEqual(preview as? NSArray, ["甲 乙 丙 丁 戊", "己 庚 辛 壬 癸", 1] as NSArray)
          }
          let after = try await web.evaluateJavaScript("selection()")
          let plain = expected.replacingOccurrences(of: "\r\n", with: "\n") as NSString
          XCTAssertEqual(
            after as? NSArray,
            [
              plain.range(of: "甲").location, NSMaxRange(plain.range(of: "尾")), "backward",
            ] as NSArray)
          XCTAssertEqual(document.bridgeRevision, 0)
          XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(raw.utf8))
        }
        await refreshMenu(format, using: menus, in: controller)
        XCTAssertFalse(controller.validateUserInterfaceItem(item), mode)
        controller.inkoraUndo(nil)
        try await waitForEditorCommand(.redo, enabled: true, in: controller)
        XCTAssertFalse(controller.canPerformEditorCommand(.undo))
        let restored = try await web.evaluateJavaScript("selection()")
        XCTAssertEqual(restored as? NSArray, before, mode)
        if visual {
          let undone = try await requestSnapshot(from: controller)
          XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
        } else {
          let draft = try await web.evaluateJavaScript(editorTextScript)
          XCTAssertEqual(draft as? String, raw.replacingOccurrences(of: "\r\n", with: "\n"))
          if mode == "split" {
            let marks = try await web.evaluateJavaScript(
              "document.querySelectorAll('.source-split-preview strong').length")
            XCTAssertEqual(marks as? Int, 4)
          }
        }
      }
      controller.inkoraRedo(nil)
      if visual {
        try await waitForEditorCommand(.undo, enabled: true, in: controller)
      } else {
        try await waitForEditorCommand(.applySource, enabled: true, in: controller)
        try await applySourceDraft(in: web)
        let accepted = try await requestSnapshot(from: controller)
        XCTAssertEqual(Data(accepted.text.utf8), Data(expected.utf8))
        XCTAssertEqual(accepted.revision, 1)
      }
      try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        document.save(to: fixture.url, ofType: type, for: .saveOperation) { error in
          if let error { done.resume(throwing: error) } else { done.resume() }
        }
      }
      XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(expected.utf8), mode)
    }
  }

  @MainActor
  func testNativeClearInlineStoredMarksKeepsRevisionAndHistory() async throws {
    let raw = "正文\r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let format = try XCTUnwrap(menu.item(withTitle: "格式")?.submenu)
    let item = try XCTUnwrap(format.item(withTitle: "清除行内格式"))
    try await selectFirstParagraph(in: web, anchor: 1, head: 1)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript(
      """
      for (const key of ['b', 'i']) {
        document.querySelector('#editor').dispatchEvent(new KeyboardEvent('keydown', {
          key, metaKey: true, bubbles: true, cancelable: true
        }));
      }
      true;
      """)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    try await waitForEditorCommand(.formatClearInline, enabled: false, in: controller)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    _ = try await web.evaluateJavaScript("document.execCommand('insertText', false, '中')")
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let typed = try await requestSnapshot(from: controller)
    XCTAssertEqual(typed.text, "正中文\r\n")
  }

  @MainActor
  func testNativeClearInlineRejectsCompositionReadOnlyAndWindowChanges() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = false
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "**正文**\r\n\r\n```\r\n代码块\r\n```\r\n\r\n[[保护]]\r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let (otherDocument, otherController, otherWeb) = try await loadedEditor(initialText: "__其他__\n")
    defer { otherDocument.close() }
    let (readOnly, readOnlyController, _) = try await loadedEditor(initialText: "**只读**\r末尾")
    defer { readOnly.close() }
    let window = DocumentWindow(contentViewController: controller)
    let otherWindow = DocumentWindow(contentViewController: otherController)
    window.isReleasedWhenClosed = false
    otherWindow.isReleasedWhenClosed = false
    defer {
      window.close()
      otherWindow.close()
    }
    window.editorIsKey = true
    XCTAssertTrue(window.makeFirstResponder(web))
    XCTAssertTrue(otherWindow.makeFirstResponder(otherWeb))
    let main = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: main, editMenu: NSMenu())
    let format = try XCTUnwrap(main.item(withTitle: "格式")?.submenu)
    let item = try XCTUnwrap(format.item(withTitle: "清除行内格式"))
    let action = try XCTUnwrap(item.action)
    await refreshMenu(format, using: menus, in: readOnlyController)
    XCTAssertFalse(readOnlyController.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: readOnlyController, from: item))
    XCTAssertEqual(readOnly.bridgeRevision, 0)

    for editor in [web, otherWeb] {
      _ = try await editor.evaluateJavaScript(
        """
        (() => {
          const editor = document.querySelector('#editor');
          editor.focus();
          const text = editor.querySelector('p strong').firstChild;
          getSelection().setBaseAndExtent(text, 2, text, 0);
          document.dispatchEvent(new Event('selectionchange'));
        })()
        """)
    }
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript(
      """
      const receive = window.darter.receive;
      let heldQuery, executions = 0;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (command.type === 'queryState' && command.verifyFormats && heldQuery === undefined) {
          heldQuery = serialized;
          return;
        }
        if (command.type === 'executeCommand' && command.command === 'formatClearInline') ++executions;
        receive(serialized);
      };
      true;
      """)
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await waitForJavaScriptValue(in: web, script: "typeof heldQuery === 'string'") {
      $0 as? Bool == true
    }
    window.editorIsKey = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    otherWindow.editorIsKey = true
    await refreshMenu(format, using: menus, in: otherController)
    XCTAssertTrue(otherController.validateUserInterfaceItem(item))
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    otherWindow.editorIsKey = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: otherWindow)
    window.editorIsKey = true
    _ = try await web.evaluateJavaScript(
      "receive(heldQuery); window.darter.receive = receive; true")
    await refreshMenu(format, using: menus, in: controller)
    let dispatched = try await web.evaluateJavaScript("executions")
    XCTAssertEqual(dispatched as? Int, 0)
    let original = try await requestSnapshot(from: controller)
    let other = try await requestSnapshot(from: otherController)
    XCTAssertEqual(original.text, raw)
    XCTAssertEqual(other.text, "__其他__\n")

    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const area = document.querySelector('textarea#editor');
      const select = text => {
        const start = area.value.indexOf(text);
        area.focus();
        area.setSelectionRange(start, start + text.length, 'backward');
      };
      true;
      """)
    for text in ["代码块", "保护"] {
      _ = try await web.evaluateJavaScript("select('\(text)')")
      await refreshMenu(format, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(item), text)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    }
    _ = try await web.evaluateJavaScript("document.querySelector('.source-split-preview').focus()")
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript(
      """
      select('正文');
      area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      """)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    let draft = try await web.evaluateJavaScript(editorTextScript)
    XCTAssertEqual(draft as? String, raw.replacingOccurrences(of: "\r\n", with: "\n"))
    XCTAssertEqual(document.bridgeRevision, 0)
    _ = try await web.evaluateJavaScript(
      "area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));")
    for _ in 0..<40 {
      await refreshMenu(format, using: menus, in: controller)
      if controller.validateUserInterfaceItem(item) { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String
        == raw.replacingOccurrences(of: "**正文**", with: "正文")
        .replacingOccurrences(of: "\r\n", with: "\n")
    }
    XCTAssertEqual(document.bridgeRevision, 0)
  }

  @MainActor
  func testNativeSourceInlineMenuAndShortcutPreserveDraftAndDirectedHistory() async throws {
    let main = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: main, editMenu: NSMenu())
    let format = try XCTUnwrap(main.item(withTitle: "格式")?.submenu)
    let insert = try XCTUnwrap(main.item(withTitle: "插入")?.submenu)
    let cases: [(String, String, String, String, UInt16, NSEvent.ModifierFlags, String)] = [
      ("粗体", "b", "**中文**", "strong", 11, [.command], "中文"),
      ("斜体", "i", "*中文*", "em", 34, [.command], "中文"),
      ("删除线", "X", "~~中文~~", "del", 7, [.command, .shift], "中文"),
      ("行内代码", "e", "`` 中文 ``", "code", 14, [.command], "中文"),
      ("移除链接", "K", #"[中文](<./目 标> "标题")"#, "a", 40, [.command, .shift], "中文"),
    ]
    for split in [false, true] {
      for (title, key, marked, tag, keyCode, modifiers, label) in cases {
        let raw = "前 \(marked) 后\r\n\r\n尾段  \n"
        let expected = "前 \(label) 后\r\n\r\n尾段  \n"
        let (document, controller, web) = try await loadedEditor(
          initialText: "\u{FEFF}" + raw,
          expectedSnapshotText: raw)
        defer { document.close() }
        let menu = tag == "a" ? insert : format
        let item = try XCTUnwrap(menu.item(withTitle: title))
        let shortcut = try XCTUnwrap(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: false, keyCode: keyCode))
        let modeSelector = split ? ".editor-mode-split" : ".editor-mode-source"
        _ = try await web.evaluateJavaScript(
          """
          document.querySelector('\(modeSelector)').click();
          const area = document.querySelector('textarea#editor');
          const selectLabel = reverse => {
            const from = area.value.indexOf('中文');
            area.focus();
            area.setSelectionRange(from, from + 2, reverse ? 'backward' : 'forward');
          };
          selectLabel(true);
          """)
        let selection = "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
        let before = try await web.evaluateJavaScript(selection) as? NSArray
        func runCommand(byShortcut: Bool) async throws {
          if byShortcut {
            await withCheckedContinuation { done in
              controller.refreshEditorCommands { done.resume() }
            }
            XCTAssertTrue(web.performKeyEquivalent(with: shortcut), title)
          } else {
            await refreshMenu(menu, using: menus, in: controller)
            XCTAssertTrue(controller.validateUserInterfaceItem(item), title)
            XCTAssertTrue(
              NSApplication.shared.sendAction(
                try XCTUnwrap(item.action), to: controller, from: item))
          }
        }
        if split {
          let initial = try await web.evaluateJavaScript(
            "document.querySelector('.source-split-preview \(tag)')?.textContent")
          XCTAssertEqual(initial as? String, label, title)
        }
        for byShortcut in [true, false] {
          try await runCommand(byShortcut: byShortcut)
          _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
            $0 as? String == expected.replacingOccurrences(of: "\r\n", with: "\n")
          }
          let selected = try await web.evaluateJavaScript(selection)
          XCTAssertEqual(selected as? NSArray, [2, 4, "backward"] as NSArray, title)
          if split {
            let stillMarked = try await web.evaluateJavaScript(
              "document.querySelector('.source-split-preview \(tag)') !== null")
            XCTAssertEqual(stillMarked as? Bool, false, title)
          }
          XCTAssertEqual(document.bridgeRevision, 0)
          XCTAssertFalse(document.isDocumentEdited)
          XCTAssertEqual(
            try document.data(ofType: "net.daringfireball.markdown"), Data(("\u{FEFF}" + raw).utf8))
          if byShortcut {
            _ = try await web.evaluateJavaScript(
              "area.dispatchEvent(new KeyboardEvent('keydown', {key:'z', metaKey:true, bubbles:true, cancelable:true}))"
            )
          } else {
            controller.inkoraUndo(nil)
          }
          _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
            $0 as? String == raw.replacingOccurrences(of: "\r\n", with: "\n")
          }
          let restored = try await web.evaluateJavaScript(selection)
          XCTAssertEqual(restored as? NSArray, before, title)
        }

        if tag != "a" {
          let delimiter = ["strong": "**", "em": "*", "del": "~~", "code": "`"][tag]!
          let wrapped = expected.replacingOccurrences(
            of: label, with: delimiter + label + delimiter)
          _ = try await web.evaluateJavaScript(
            "area.setRangeText('中文', 2, \(2 + marked.utf16.count))")
          _ = try await web.evaluateJavaScript(
            "area.dispatchEvent(new InputEvent('input', {bubbles:true, inputType:'insertText'})); selectLabel(false)"
          )
          for byShortcut in [false, true] {
            try await runCommand(byShortcut: byShortcut)
            _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
              $0 as? String == wrapped.replacingOccurrences(of: "\r\n", with: "\n")
            }
            let selected = try await web.evaluateJavaScript(selection)
            let contentStart = 2 + delimiter.utf16.count
            XCTAssertEqual(
              selected as? NSArray, [contentStart, contentStart + 2, "forward"] as NSArray, title)
            if split {
              let shown = try await web.evaluateJavaScript(
                "document.querySelector('.source-split-preview \(tag)')?.textContent")
              XCTAssertEqual(shown as? String, label, title)
            }
            if !byShortcut {
              controller.inkoraUndo(nil)
              _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
                $0 as? String == expected.replacingOccurrences(of: "\r\n", with: "\n")
              }
            }
          }
          if split && tag == "code" {
            try await applySourceDraft(in: web)
            let accepted = try await requestSnapshot(from: controller)
            XCTAssertEqual(Data(accepted.text.utf8), Data(wrapped.utf8))
            XCTAssertEqual(accepted.revision, 1)
            continue
          }
        }
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.source-draft-cancel').click()")
        let canceled = try await requestSnapshot(from: controller)
        XCTAssertEqual(Data(canceled.text.utf8), Data(raw.utf8), title)
        XCTAssertEqual(canceled.revision, 0)
      }
    }
  }

  @MainActor
  func testNativeSourceInlineRejectsStaleMenusAndInactiveSurfaces() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "中文和 [链接](./目标)\r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let (readOnly, readOnlyController, _) = try await loadedEditor(initialText: raw + "\r尾段")
    defer { readOnly.close() }
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    XCTAssertTrue(window.makeFirstResponder(web))
    let main = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: main, editMenu: NSMenu())
    let format = try XCTUnwrap(main.item(withTitle: "格式")?.submenu)
    let bold = try XCTUnwrap(format.item(withTitle: "粗体"))
    let action = try XCTUnwrap(bold.action)
    await refreshMenu(format, using: menus, in: readOnlyController)
    XCTAssertFalse(readOnlyController.validateUserInterfaceItem(bold))
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const area = document.querySelector('textarea#editor');
      const select = () => { area.focus(); area.setSelectionRange(0, 2, 'backward'); };
      const receive = window.darter.receive;
      let hold = false, heldQuery, executions = 0;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (hold && command.type === 'queryState' && command.verifyFormats) {
          hold = false;
          heldQuery = serialized;
          return;
        }
        if (command.type === 'executeCommand' && command.command === 'formatBold') ++executions;
        receive(serialized);
      };
      true;
      """)
    for invalidation in ["draft", "window"] {
      _ = try await web.evaluateJavaScript("select()")
      await refreshMenu(format, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(bold))
      _ = try await web.evaluateJavaScript("hold = true")
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: bold))
      _ = try await waitForJavaScriptValue(in: web, script: "typeof heldQuery === 'string'") {
        $0 as? Bool == true
      }
      if invalidation == "draft" {
        _ = try await web.evaluateJavaScript(
          """
          area.setRangeText('新段', 0, 2);
          area.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText' }));
          select();
          """)
      } else {
        window.editorIsKey = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        window.editorIsKey = true
      }
      _ = try await web.evaluateJavaScript("receive(heldQuery); heldQuery = undefined")
      await withCheckedContinuation { done in controller.refreshEditorCommands { done.resume() } }
      let executions = try await web.evaluateJavaScript("executions")
      XCTAssertEqual(executions as? Int, 0, invalidation)
    }

    _ = try await web.evaluateJavaScript("document.querySelector('.source-split-preview').focus()")
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(bold))
    _ = try await web.evaluateJavaScript(
      """
      select();
      area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      """)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(bold))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: bold))
    let draft = try await web.evaluateJavaScript(editorTextScript)
    XCTAssertEqual(draft as? String, "新段和 [链接](./目标)\n")
    let executions = try await web.evaluateJavaScript("executions")
    XCTAssertEqual(executions as? Int, 0)
    XCTAssertEqual(document.bridgeRevision, 0)

    _ = try await web.evaluateJavaScript(
      "area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));")
    try await waitForEditorCommand(.cancelSource, enabled: true, in: controller)
    _ = try await web.evaluateJavaScript("document.querySelector('.source-draft-cancel').click()")
    let canceled = try await requestSnapshot(from: controller)
    XCTAssertEqual(canceled.text, raw)
  }

  @MainActor
  func testNativeSourceLinkMenuAndShortcutKeepDraftHistoryAndSavedBytes() async throws {
    let type = "net.daringfireball.markdown"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let raw = "前😀中文(括号)\\[字\\]后\r\n\r\n尾段  \r\n"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID()).md")
    let original = bom + Data(raw.utf8)
    try original.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    defer { document.close() }
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    let action = try XCTUnwrap(link.action)
    let formFocused = "document.activeElement?.classList.contains('link-editor-href')"
    let selection = "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
    let select = "area.focus(); area.setSelectionRange(3, area.value.indexOf('后'), direction)"
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      let area = document.querySelector('textarea#editor'), direction = 'backward';
      \(select);
      """)
    let before = try await web.evaluateJavaScript(selection)
    await refreshMenu(insert, using: menus, in: controller)
    guard controller.validateUserInterfaceItem(link) else {
      return XCTFail("活动分栏源码的链接菜单应启用")
    }
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: link))
    _ = try await waitForJavaScriptValue(in: web, script: formFocused) { $0 as? Bool == true }

    func confirm(_ href: String) async throws {
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('.link-editor-href').value = '\(href)';
        document.querySelector('.link-editor-title').value = '标题';
        document.querySelector('.link-editor-save').click();
        """)
    }

    try await confirm("javascript:alert(1)")
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.link-editor-status').textContent"
    ) {
      ($0 as? String)?.isEmpty == false
    }
    let unchanged = try await web.evaluateJavaScript(editorTextScript)
    XCTAssertEqual(unchanged as? String, raw.replacingOccurrences(of: "\r\n", with: "\n"))
    try await confirm("./中文(目标)")
    let preview = "document.querySelector('.source-split-preview a')"
    _ = try await waitForJavaScriptValue(in: web, script: "\(preview)?.textContent") {
      $0 as? String == "中文(括号)[字]"
    }
    let title = try await web.evaluateJavaScript("\(preview)?.getAttribute('title')")
    XCTAssertEqual(title as? String, "标题")
    let draft = try await web.evaluateJavaScript(editorTextScript)
    let expectedLink = #"[中文\(括号\)\[字\]](./中文\(目标\) "标题")"#
    let expected = "前😀" + expectedLink + "后\r\n\r\n尾段  \r\n"
    let projected = expected.replacingOccurrences(of: "\r\n", with: "\n")
    XCTAssertEqual(draft as? String, projected)
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertEqual(try document.data(ofType: type), original)
    XCTAssertEqual(try Data(contentsOf: url), original)
    do {
      _ = try await requestSnapshot(from: controller)
      XCTFail("未提交的草稿不能进入保存快照")
    } catch EditorBridgeError.remote(.editorNotReady, .retry, _) {}

    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == unchanged as? String
    }
    let restored = try await web.evaluateJavaScript(selection)
    XCTAssertEqual(restored as? NSArray, before as? NSArray)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.inkoraRedo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == projected
    }
    let typed = try await web.evaluateJavaScript("document.execCommand('insertText', false, '续写')")
    XCTAssertEqual(typed as? Bool, true)
    let written = try await web.evaluateJavaScript(editorTextScript)
    XCTAssertEqual(written as? String, projected.replacingOccurrences(of: "后", with: "续写后"))
    _ = try await web.evaluateJavaScript("document.querySelector('.source-draft-cancel').click()")
    let canceled = try await requestSnapshot(from: controller)
    XCTAssertEqual(canceled.text, raw)
    XCTAssertEqual(canceled.revision, 0)

    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript(
      "area = document.querySelector('textarea#editor'); direction = 'forward'; \(select)")
    link.target = controller
    defer { link.target = nil }
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0,
        context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false,
        keyCode: 40))
    try await waitForEditorCommand(.visualMode, enabled: true, in: controller)
    // Wait for Native to observe the programmatic selection without verifying a link target.
    await withCheckedContinuation { done in controller.refreshEditorCommands { done.resume() } }
    XCTAssertFalse(controller.canPerformEditorCommand(.insertLink))
    XCTAssertTrue(web.performKeyEquivalent(with: shortcut))
    _ = try await waitForJavaScriptValue(in: web, script: formFocused) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript("document.querySelector('.link-editor-cancel').click()")
    let focusedAfterCancel = try await web.evaluateJavaScript(
      "document.activeElement === area && area.selectionDirection === 'forward'")
    XCTAssertEqual(focusedAfterCancel as? Bool, true)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(insert.performKeyEquivalent(with: shortcut))
    _ = try await waitForJavaScriptValue(in: web, script: formFocused) { $0 as? Bool == true }
    try await confirm("./中文(目标)")
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == projected
    }
    try await applySourceDraft(in: web)
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(committed.text, expected)
    XCTAssertEqual(committed.revision, 1)
    XCTAssertEqual(try Data(contentsOf: url), original)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let bytes = bom + Data(expected.utf8)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    XCTAssertFalse(document.isDocumentEdited)
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    defer { reopened.close() }
    XCTAssertEqual(try reopened.data(ofType: type), bytes)
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopenedController.loadViewIfNeeded()
    let reopenedWeb = try XCTUnwrap(reopenedController.view as? WKWebView)
    _ = try await waitForSnapshot(from: reopenedController)
    _ = try await waitForJavaScriptValue(
      in: reopenedWeb, script: "document.querySelector('#editor a')?.title"
    ) {
      $0 as? String == "标题"
    }
    _ = try await reopenedWeb.evaluateJavaScript(
      """
      document.querySelector('#editor').focus();
      const label = document.querySelector('#editor a').firstChild;
      getSelection().setBaseAndExtent(label, 1, label, 1);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    await refreshMenu(insert, using: menus, in: reopenedController)
    link.target = reopenedController
    XCTAssertTrue(insert.performKeyEquivalent(with: shortcut))
    _ = try await waitForJavaScriptValue(
      in: reopenedWeb, script: "document.querySelector('.link-editor-title')?.value"
    ) { $0 as? String == "标题" }
  }

  @MainActor
  func testNativeSourceLinkConfirmationRejectsChangedDraftAndInactiveSurfaces() async throws {
    let type = "net.daringfireball.markdown"
    let raw = "甲正文\n\n[旧](./old) 和 `代码`\n\n尾段"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "link-guard-\(UUID()).md")
    try Data(raw.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    defer { document.close() }
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let insert = try XCTUnwrap(menu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    let action = try XCTUnwrap(link.action)
    let formFocused = "document.activeElement?.classList.contains('link-editor-href')"
    let confirm = "document.querySelector('.link-editor-save').click()"
    let cancel = "document.querySelector('.link-editor-cancel').click()"
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      let area = document.querySelector('textarea#editor');
      function guardDraft(text) {
        area.value = text;
        area.dispatchEvent(new InputEvent('input', { bubbles: true }));
      }
      """)

    func openLink() async throws {
      _ = try await web.evaluateJavaScript("area.focus(); area.setSelectionRange(0, 2, 'backward')")
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(link))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: link))
      _ = try await waitForJavaScriptValue(in: web, script: formFocused) { $0 as? Bool == true }
      _ = try await web.evaluateJavaScript(
        "document.querySelector('.link-editor-href').value = './合法'")
    }

    func assertDraft(_ expected: String) async throws {
      let text = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(text as? String, expected)
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
      XCTAssertEqual(try document.data(ofType: type), Data(raw.utf8))
      XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))
    }

    func assertStale(_ expected: String) async throws {
      _ = try await web.evaluateJavaScript(confirm)
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelector('.link-editor-status').textContent"
      ) {
        ($0 as? String)?.contains("过期") == true
      }
      try await assertDraft(expected)
      _ = try await web.evaluateJavaScript(cancel)
    }

    try await openLink()
    _ = try await web.evaluateJavaScript("area.setSelectionRange(0, 2, 'forward')")
    try await assertStale(raw)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))

    try await openLink()
    _ = try await web.evaluateJavaScript(
      """
      area.setSelectionRange(2, 2);
      area.dispatchEvent(new Event('select', { bubbles: true }));
      area.setSelectionRange(0, 2, 'backward');
      """)
    try await assertStale(raw)

    try await openLink()
    _ = try await web.evaluateJavaScript(
      "guardDraft(area.value.replace('尾段', '修改')); area.setSelectionRange(0, 2, 'backward')")
    let edited = raw.replacingOccurrences(of: "尾段", with: "修改")
    try await assertStale(edited)

    try await openLink()
    _ = try await web.evaluateJavaScript(
      "window.dispatchEvent(new Event('blur')); window.dispatchEvent(new Event('focus'))")
    try await assertStale(edited)

    try await openLink()
    _ = try await web.evaluateJavaScript(
      """
      const hrefField = document.querySelector('.link-editor-href');
      hrefField.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      \(confirm);
      """)
    try await assertDraft(edited)
    _ = try await web.evaluateJavaScript(
      "hrefField.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true })); \(cancel)"
    )

    try await openLink()
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.source-split-preview').focus();
      document.querySelector('.link-editor-href').focus();
      """)
    try await assertStale(edited)

    try await openLink()
    _ = try await web.evaluateJavaScript(
      """
      const oldForm = document.querySelector('.link-editor');
      document.querySelector('.editor-mode-source').click();
      oldForm.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
      """)
    let previewClosed = try await web.evaluateJavaScript(
      "!document.querySelector('.source-split-preview')")
    XCTAssertEqual(previewClosed as? Bool, true)
    try await assertDraft(edited)
    _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-split').click()")

    for position in ["area.value.indexOf('[旧]')", "area.value.indexOf('代码') + 1"] {
      _ = try await web.evaluateJavaScript(
        "area.focus(); area.setSelectionRange(\(position), \(position))")
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(link))
    }
    _ = try await web.evaluateJavaScript("document.querySelector('.source-split-preview').focus()")
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(link))
    _ = try await web.evaluateJavaScript(
      """
      area.focus(); area.setSelectionRange(0, 2, 'backward');
      area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      """)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(link))
    _ = try await web.evaluateJavaScript(
      "area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }))")
    try await Task.sleep(for: .milliseconds(60))

    try await openLink()
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    document.refreshFileState()
    XCTAssertEqual(document.fileState, .readOnly)
    try await assertStale(edited)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(link))
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    document.refreshFileState()

    try await openLink()
    _ = try await web.evaluateJavaScript(
      "const unloadedForm = document.querySelector('.link-editor');")
    controller.reloadDocument()
    _ = try await waitForJavaScriptValue(in: web, script: "!document.querySelector('.link-editor')")
    { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      "unloadedForm.dispatchEvent(new Event('submit', { cancelable: true }))")
    let reloaded = try await waitForSnapshot(from: controller)
    XCTAssertEqual(reloaded.text, raw)
    XCTAssertEqual(reloaded.revision, 0)
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.editor-mode-split').click(); area = document.querySelector('textarea#editor'); true;"
    )
    try await openLink()
    let inactiveWindow = NSWindow(contentViewController: controller)
    defer { inactiveWindow.close() }
    XCTAssertFalse(inactiveWindow.isKeyWindow)
    try await assertStale(raw)
  }

  @MainActor
  func testNativeTableConfirmationRechecksFilePermissionsInEveryMode() async throws {
    let type = "net.daringfireball.markdown"
    let raw = "正文\r\n\r\n外侧\r\n\r\n__尾部__  \n"
    let first = raw.replacingOccurrences(of: "正文", with: "未保存正文")
    let second = first.replacingOccurrences(of: "外侧", with: "修改外侧")
    let original = Data([0xEF, 0xBB, 0xBF]) + Data(raw.utf8)
    for mode in ["visual", "source", "split"] {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
      try original.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let document = InkoraDocument()
      try document.read(from: url, ofType: type)
      document.fileURL = url
      defer { document.close() }
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      document.attachSidebarEditor(controller)
      controller.loadViewIfNeeded()
      let web = try XCTUnwrap(controller.view as? WKWebView)
      _ = try await waitForSnapshot(from: controller)
      let menu = NSMenu()
      let menus = EditorCommandMenus()
      menus.install(in: menu, editMenu: NSMenu())
      let tableMenu = try XCTUnwrap(
        menu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
      let table = try XCTUnwrap(tableMenu.item(withTitle: "插入表格…"))
      let action = try XCTUnwrap(table.action)
      let dialog = "document.querySelector('.inkora-table-size-dialog[open]')"

      let visual = mode == "visual"
      if visual {
        _ = try await web.evaluateJavaScript(
          """
          const editor = document.querySelector('#editor');
          function editParagraph(index, value) {
            editor.focus();
            const text = editor.querySelectorAll('p')[index].firstChild;
            getSelection().setBaseAndExtent(text, 0, text, text.length);
            return document.execCommand('insertText', false, value);
          }
          editParagraph(0, '未保存正文');
          """)
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == "未保存正文外侧尾部"
        }
        let changed = try await requestSnapshot(from: controller)
        XCTAssertEqual(changed.text, first)
        _ = try await web.evaluateJavaScript("editParagraph(1, '修改外侧')")
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == "未保存正文修改外侧尾部"
        }
        let changedAgain = try await requestSnapshot(from: controller)
        XCTAssertEqual(changedAgain.text, second)
      } else {
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.editor-mode-\(mode)').click()")
        try await replaceSourceDraft(
          in: web, with: first.replacingOccurrences(of: "\r\n", with: "\n"))
        try await replaceSourceDraft(
          in: web, with: second.replacingOccurrences(of: "\r\n", with: "\n"))
      }
      let firstDisplay = visual ? "未保存正文外侧尾部" : first.replacingOccurrences(of: "\r\n", with: "\n")
      let secondDisplay =
        visual ? "未保存正文修改外侧尾部" : second.replacingOccurrences(of: "\r\n", with: "\n")
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      controller.inkoraUndo(nil)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == firstDisplay
      }
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      let select =
        visual
        ? """
        editor.focus();
        const text = editor.querySelector('p').firstChild;
        getSelection().setBaseAndExtent(text, 2, text, 0);
        """
        : """
        const area = document.querySelector('textarea#editor');
        area.focus();
        area.setSelectionRange(0, 2, 'backward');
        """
      _ = try await web.evaluateJavaScript(select)
      let selection =
        mode == "visual"
        ? "[getSelection().anchorOffset, getSelection().focusOffset]"
        : "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
      let beforeText = try await web.evaluateJavaScript(editorTextScript) as? String
      let beforeSelection = try await web.evaluateJavaScript(selection) as? NSArray
      let beforeRevision = document.bridgeRevision

      func openPanel() async throws {
        await refreshMenu(tableMenu, using: menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(table), mode)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: table), mode)
        _ = try await waitForJavaScriptValue(in: web, script: "!!\(dialog)") { $0 as? Bool == true }
      }
      func confirmPanel() async throws {
        _ = try await web.evaluateJavaScript(
          "\(dialog).querySelector('button[type=submit]').click()")
        _ = try await waitForJavaScriptValue(in: web, script: "!\(dialog)") { $0 as? Bool == true }
      }

      try await openPanel()
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
      // Exercise a late permission change while Native and Web still have the opening state.
      XCTAssertEqual(document.fileState, .current, mode)
      try await confirmPanel()
      let afterText = try await web.evaluateJavaScript(editorTextScript) as? String
      let afterSelection = try await web.evaluateJavaScript(selection) as? NSArray
      XCTAssertEqual(afterText, beforeText, mode)
      XCTAssertEqual(afterSelection, beforeSelection, mode)
      XCTAssertEqual(document.bridgeRevision, beforeRevision, mode)
      XCTAssertEqual(try Data(contentsOf: url), original, mode)
      guard afterText == beforeText else { continue }
      if visual {
        let unchanged = try await requestSnapshot(from: controller)
        XCTAssertEqual(unchanged.text, first)
      } else {
        XCTAssertEqual(try document.data(ofType: type), original, mode)
      }

      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
      document.refreshFileState()
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      controller.inkoraRedo(nil)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == secondDisplay
      }
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      controller.inkoraUndo(nil)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == firstDisplay
      }
      try await openPanel()
      try await confirmPanel()
      let inserted =
        mode == "visual"
        ? "!!document.querySelector('#editor table')" : "area.value.includes('| --- | --- |')"
      let insertedTable = try await web.evaluateJavaScript(inserted) as? Bool
      XCTAssertEqual(insertedTable, true, mode)
    }
  }

  @MainActor
  func testNativeTableRejectsChmodAfterTheInitialReply() async throws {
    try await exerciseNativeTablePermissionWhileReplyIsInFlight(restoreBeforeReply: false)
  }

  @MainActor
  func testNativeTableRejectsAnOldReplyAfterObservedPermissionRestoration() async throws {
    try await exerciseNativeTablePermissionWhileReplyIsInFlight(restoreBeforeReply: true)
  }

  @MainActor
  private func exerciseNativeTablePermissionWhileReplyIsInFlight(restoreBeforeReply: Bool)
    async throws
  {
    let type = "net.daringfireball.markdown"
    let raw = "正文\r\n\r\n__尾部__  \n"
    let draft = "未提交正文\n\n__尾部__  \n"
    let bytes = Data([0xEF, 0xBB, 0xBF]) + Data(raw.utf8)
    for mode in ["visual", "source", "split"] {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
      try bytes.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let document = InkoraDocument()
      try document.read(from: url, ofType: type)
      document.fileURL = url
      defer { document.close() }
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      document.attachSidebarEditor(controller)
      controller.loadViewIfNeeded()
      let web = try XCTUnwrap(controller.view as? WKWebView)
      let loaded = try await waitForSnapshot(from: controller)
      XCTAssertEqual(loaded.text, raw)
      let menu = NSMenu()
      let menus = EditorCommandMenus()
      menus.install(in: menu, editMenu: NSMenu())
      let tableMenu = try XCTUnwrap(
        menu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
      let table = try XCTUnwrap(tableMenu.item(withTitle: "插入表格…"))
      let action = try XCTUnwrap(table.action)
      let dialog = "document.querySelector('.inkora-table-size-dialog[open]')"
      let visual = mode == "visual"
      if !visual {
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.editor-mode-\(mode)').click()")
        try await replaceSourceDraft(in: web, with: draft)
      }
      let selection =
        visual
        ? "[getSelection().anchorOffset, getSelection().focusOffset]"
        : "[selectionArea.selectionStart, selectionArea.selectionEnd, selectionArea.selectionDirection]"
      _ = try await web.evaluateJavaScript(
        """
        const selectionArea = document.querySelector('#editor');
        selectionArea.focus();
        if (selectionArea instanceof HTMLTextAreaElement) {
          selectionArea.setSelectionRange(0, 2, 'backward');
        } else {
          const text = selectionArea.querySelector('p').firstChild;
          getSelection().setBaseAndExtent(text, 2, text, 0);
        }
        const handlers = window.webkit.messageHandlers;
        const native = handlers.darterTableInsertion.postMessage.bind(handlers.darterTableInsertion);
        const tableReplyGate = new Promise(resolve => { window.releaseTableReply = resolve; });
        Object.defineProperty(handlers, 'darterTableInsertion', { configurable: true, value: {
          async postMessage(id) {
            const reply = await native(id);
            if (window.heldTableReply === undefined) {
              window.heldTableReply = reply;
              await tableReplyGate;
            }
            return reply;
          }
        }});
        const receiveTablePermission = darter.receive;
        window.observedTablePermissions = [];
        darter.receive = serialized => {
          const command = JSON.parse(serialized);
          receiveTablePermission(serialized);
          if (command.type === 'setBlockMathEditingAllowed') {
            observedTablePermissions.push(command.blockMathEditingAllowed);
          }
        };
        true
        """)
      let beforeSelection = try await web.evaluateJavaScript(selection) as? NSArray
      let beforeText = try await web.evaluateJavaScript(editorTextScript) as? String

      func openPanel() async throws {
        await refreshMenu(tableMenu, using: menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(table), mode)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: table), mode)
        _ = try await waitForJavaScriptValue(in: web, script: "!!\(dialog)") { $0 as? Bool == true }
        _ = try await web.evaluateJavaScript(
          "\(dialog).querySelector('button[type=submit]').click()")
      }

      try await openPanel()
      _ = try await waitForJavaScriptValue(in: web, script: "window.heldTableReply === true") {
        $0 as? Bool == true
      }
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
      XCTAssertEqual(document.fileState, .current, mode)
      XCTAssertFalse(document.canEditOriginalNow(), mode)
      if restoreBeforeReply {
        document.refreshFileState()
        XCTAssertEqual(document.fileState, .readOnly, mode)
        _ = try await waitForJavaScriptValue(
          in: web, script: "observedTablePermissions.at(-1) === false"
        ) { $0 as? Bool == true }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        document.refreshFileState()
        XCTAssertEqual(document.fileState, .current, mode)
        _ = try await waitForJavaScriptValue(
          in: web, script: "observedTablePermissions.slice(-2).join(',') === 'false,true'"
        ) { $0 as? Bool == true }
      }
      _ = try await web.evaluateJavaScript("window.releaseTableReply(); true")
      _ = try await waitForJavaScriptValue(in: web, script: "!\(dialog)") { $0 as? Bool == true }
      let afterText = try await web.evaluateJavaScript(editorTextScript) as? String
      let afterSelection = try await web.evaluateJavaScript(selection) as? NSArray
      XCTAssertEqual(afterText, beforeText, mode)
      XCTAssertEqual(afterSelection, beforeSelection, mode)
      XCTAssertEqual(document.bridgeRevision, 0, mode)
      XCTAssertFalse(document.isDocumentEdited, mode)
      XCTAssertEqual(try Data(contentsOf: url), bytes, mode)
      guard afterText == beforeText else { continue }

      if !restoreBeforeReply {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        document.refreshFileState()
      }
      if visual {
        let unchanged = try await requestSnapshot(from: controller)
        XCTAssertEqual(unchanged.text, raw)
        try await waitForEditorCommand(.undo, enabled: false, in: controller)
      } else {
        try await waitForEditorCommand(.undo, enabled: true, in: controller)
        controller.inkoraUndo(nil)
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == raw.replacingOccurrences(of: "\r\n", with: "\n")
        }
        try await waitForEditorCommand(.redo, enabled: true, in: controller)
        controller.inkoraRedo(nil)
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == draft
        }
      }
      try await openPanel()
      let inserted =
        visual
        ? "!!document.querySelector('#editor table')"
        : "document.querySelector('textarea#editor').value.includes('| --- | --- |')"
      _ = try await waitForJavaScriptValue(in: web, script: inserted) { $0 as? Bool == true }
      XCTAssertEqual(document.bridgeRevision, visual ? 1 : 0, mode)
      XCTAssertEqual(try Data(contentsOf: url), bytes, mode)
    }
  }

  @MainActor
  func testNativeVisualTableShortcutRejectsPanelAfterSwitchingWindows() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = false
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "本窗口\r\n\r\n第二段\r\n"
    let (first, controller, web) = try await loadedEditor(initialText: raw)
    let (other, otherController, _) = try await loadedEditor(initialText: "其他窗口\n")
    let window = DocumentWindow(contentViewController: controller)
    let otherWindow = DocumentWindow(contentViewController: otherController)
    window.isReleasedWhenClosed = false
    otherWindow.isReleasedWhenClosed = false
    defer {
      window.close()
      otherWindow.close()
      first.close()
      other.close()
    }
    window.editorIsKey = true
    XCTAssertTrue(window.makeFirstResponder(web))
    _ = try await web.evaluateJavaScript("document.querySelector('#editor').focus()")
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let tableMenu = try XCTUnwrap(
      menu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let table = try XCTUnwrap(tableMenu.item(withTitle: "插入表格…"))
    // AppKit matches the real key equivalent against the offscreen document responder.
    table.target = controller
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "†", charactersIgnoringModifiers: "t",
        isARepeat: false, keyCode: 17))
    await refreshMenu(tableMenu, using: menus, in: controller)
    XCTAssertTrue(menu.performKeyEquivalent(with: shortcut))
    let dialog = "document.querySelector('.inkora-table-size-dialog[open]')"
    _ = try await waitForJavaScriptValue(in: web, script: "!!\(dialog)") { $0 as? Bool == true }

    // Exercise the native window generation even if WebKit misses the blur.
    window.editorIsKey = false
    otherWindow.editorIsKey = true
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    otherWindow.editorIsKey = false
    window.editorIsKey = true
    _ = try await web.evaluateJavaScript("\(dialog).querySelector('button[type=submit]').click()")
    _ = try await waitForJavaScriptValue(in: web, script: "!\(dialog)") { $0 as? Bool == true }
    let firstSnapshot = try await requestSnapshot(from: controller)
    let otherSnapshot = try await requestSnapshot(from: otherController)
    XCTAssertEqual(firstSnapshot.text, raw)
    XCTAssertEqual(otherSnapshot.text, "其他窗口\n")
    XCTAssertEqual(firstSnapshot.revision, 0)
    XCTAssertEqual(otherSnapshot.revision, 0)

    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const text = editor.querySelectorAll('p')[1].firstChild;
        getSelection().collapse(text, text.length);
        return true;
      })()
      """)
    XCTAssertTrue(menu.performKeyEquivalent(with: shortcut))
    _ = try await waitForJavaScriptValue(in: web, script: "!!\(dialog)") { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript("\(dialog).querySelector('button[type=submit]').click()")
    _ = try await waitForJavaScriptValue(in: web, script: "!\(dialog)") { $0 as? Bool == true }
    let fresh = try await requestSnapshot(from: controller)
    XCTAssertTrue(fresh.text.hasPrefix("本窗口\r\n\r\n第二段\r\n\r\n|"))
    XCTAssertEqual(fresh.revision, 1)
    XCTAssertNil(first.fileURL)
    XCTAssertFalse(window.isVisible)
    XCTAssertFalse(otherWindow.isVisible)
  }

  @MainActor
  func testNativeSourceTableMenuKeepsDraftHistoryAndSavedBytes() async throws {
    try await exerciseSourceTableAcrossFence(useShortcut: false)
  }

  @MainActor
  func testNativeSourceTableShortcutKeepsDraftHistoryAndSavedBytes() async throws {
    try await exerciseSourceTableAcrossFence(useShortcut: true)
  }

  @MainActor
  func testNativeSourceTableMenuAcceptsSelectionEndingAtClosingFence() async throws {
    try await exerciseSourceTableAcrossFence(
      useShortcut: false, endAtFence: true, fence: "~~~", fenceEOL: "\n")
    try await exerciseSourceTableAcrossFence(
      useShortcut: false, endAtFence: true, fence: "```", fenceEOL: "\r\n")
  }

  @MainActor
  func testNativeSourceTableShortcutAcceptsSelectionEndingAtClosingFence() async throws {
    try await exerciseSourceTableAcrossFence(
      useShortcut: true, endAtFence: true, fence: "~~~", fenceEOL: "\n")
    try await exerciseSourceTableAcrossFence(
      useShortcut: true, endAtFence: true, fence: "```", fenceEOL: "\r\n")
  }

  @MainActor
  private func exerciseSourceTableAcrossFence(
    useShortcut: Bool, endAtFence: Bool = false, fence: String = "````", fenceEOL: String = "\r\n"
  ) async throws {
    let type = "net.daringfireball.markdown"
    let afterFence = fenceEOL + fenceEOL
    let raw = "甲段\n\n\(fence)swift\r\n原有代码  \n\(fence)\(afterFence)乙段\r\n\r\n__尾部__  \n"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let original = bom + Data(raw.utf8)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
    try original.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    defer { document.close() }
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let menus = EditorCommandMenus()
    let mainMenu = NSMenu()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insertMenu = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let tableMenu = try XCTUnwrap(insertMenu.item(withTitle: "表格")?.submenu)
    let table = try XCTUnwrap(tableMenu.item(withTitle: "插入表格…"))
    let action = try XCTUnwrap(table.action)
    let dialog = "document.querySelector('.inkora-table-size-dialog[open]')"
    let selectionEnd =
      endAtFence
      ? "area.value.lastIndexOf('\(fence)') + \(fence.utf16.count)" : "area.value.indexOf('乙') + 1"
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-\(useShortcut ? "source" : "split")').click();
      const area = document.querySelector('textarea#editor');
      area.focus();
      area.setSelectionRange(area.value.indexOf('甲'), \(selectionEnd),
        '\(useShortcut ? "forward" : "backward")');
      """)
    let selection = "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
    let before = try await web.evaluateJavaScript(selection)
    await refreshMenu(insertMenu, using: menus, in: controller)
    XCTAssertFalse(controller.canPerformEditorCommand(.insertCodeBlock))
    await refreshMenu(tableMenu, using: menus, in: controller)
    let tableEnabled = controller.validateUserInterfaceItem(table)
    XCTAssertTrue(tableEnabled, "闭合围栏的外侧选区应启用插入表格 \(fence) \(fenceEOL.debugDescription)")
    let alignment = try XCTUnwrap(tableMenu.item(withTitle: "整表对齐")?.submenu)
    for command in (Array(tableMenu.items.dropFirst()) + alignment.items)
    where !command.isSeparatorItem && command.submenu == nil {
      XCTAssertFalse(controller.validateUserInterfaceItem(command), command.title)
    }
    if useShortcut {
      let shortcut = try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
          windowNumber: 0, context: nil, characters: "†", charactersIgnoringModifiers: "t",
          isARepeat: false, keyCode: 17))
      XCTAssertTrue(web.performKeyEquivalent(with: shortcut))
    } else {
      guard tableEnabled else { return }
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: table))
    }
    let opened = try await waitForJavaScriptValue(in: web, script: "!!\(dialog)") {
      $0 as? Bool == true
    }
    guard opened as? Bool == true else { return }
    let size = try await web.evaluateJavaScript(
      "Array.from(\(dialog).querySelectorAll('input[type=number]'), field => field.value)")
    XCTAssertEqual(size as? [String], ["2", "2"])
    _ = try await web.evaluateJavaScript("\(dialog).querySelector('button[type=submit]').click()")
    let tableEOL = endAtFence ? fenceEOL : "\r\n"
    let block = ["|  |  |", "| --- | --- |", "|  |  |"].joined(separator: tableEOL)
    let inserted =
      endAtFence
      ? raw.replacingOccurrences(
        of: fence + afterFence + "乙段", with: fence + afterFence + block + afterFence + "乙段")
      : raw.replacingOccurrences(of: "乙段", with: "乙段\r\n\r\n" + block)
    let draft = inserted.replacingOccurrences(of: "\r\n", with: "\n")
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == draft
    }
    let firstCell = try await web.evaluateJavaScript(
      """
      document.activeElement === area && area.selectionStart === area.value.indexOf('|') + 2 &&
        area.selectionEnd === area.selectionStart
      """)
    XCTAssertEqual(firstCell as? Bool, true)
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertEqual(try document.data(ofType: type), original)
    XCTAssertEqual(try Data(contentsOf: url), original)
    do {
      _ = try await requestSnapshot(from: controller)
      XCTFail("未提交的表格进入保存快照")
    } catch EditorBridgeError.remote(.editorNotReady, .retry, _) {}

    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == raw.replacingOccurrences(of: "\r\n", with: "\n")
    }
    let restored = try await web.evaluateJavaScript(selection)
    XCTAssertEqual(restored as? NSArray, before as? NSArray)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.inkoraRedo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == draft
    }
    let typed = try await web.evaluateJavaScript(
      "document.activeElement === area && document.execCommand('insertText', false, '续写')")
    XCTAssertEqual(typed as? Bool, true)
    if useShortcut {
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-split').click()")
    }
    let expected = inserted.replacingOccurrences(
      of: block, with: ["| 续写 |  |", "| --- | --- |", "|  |  |"].joined(separator: tableEOL))
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.source-split-preview table th')?.textContent"
    ) { $0 as? String == "续写" }
    let dimensions = try await web.evaluateJavaScript(
      "Array.from(document.querySelector('.source-split-preview table').rows, row => row.cells.length)"
    )
    XCTAssertEqual(dimensions as? [Int], [2, 2])
    XCTAssertEqual(document.bridgeRevision, 0)
    try await applySourceDraft(in: web)
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(committed.revision, 1)
    XCTAssertEqual(committed.text, expected)
    XCTAssertEqual(try Data(contentsOf: url), original)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let expectedBytes = bom + Data(expected.utf8)
    XCTAssertEqual(try Data(contentsOf: url), expectedBytes)
    XCTAssertFalse(document.isDocumentEdited)
    document.close()
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), expectedBytes)
    reopened.close()
  }

  @MainActor
  func testNativeSourceTablePanelBlocksUndoFromStaleMenuState() async throws {
    try await exerciseSourceTableModalHistory(.undo)
  }

  @MainActor
  func testNativeSourceTablePanelBlocksRedoFromStaleMenuState() async throws {
    try await exerciseSourceTableModalHistory(.redo)
  }

  @MainActor
  private func exerciseSourceTableModalHistory(_ history: BridgeEditorCommand) async throws {
    let initial = "正文"
    let first = "新增正文"
    let second = "再次新增正文"
    let (document, controller, web) = try await loadedEditor(initialText: initial)
    defer { document.close() }
    try await enterSourceMode(in: web)
    let mainMenu = NSMenu()
    let editMenu = NSMenu(title: "编辑")
    let undo = editMenu.addItem(
      withTitle: "撤销", action: #selector(EditorViewController.inkoraUndo(_:)), keyEquivalent: "z")
    let redo = editMenu.addItem(
      withTitle: "重做", action: #selector(EditorViewController.inkoraRedo(_:)), keyEquivalent: "Z")
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: editMenu)
    let tableMenu = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let table = try XCTUnwrap(tableMenu.item(withTitle: "插入表格…"))
    let target = history == .undo ? undo : redo
    let targetAction = try XCTUnwrap(target.action)
    let dialog = "document.querySelector('.inkora-table-size-dialog[open]')"

    try await replaceSourceDraft(in: web, with: first)
    try await replaceSourceDraft(in: web, with: second)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == first
    }
    _ = try await web.evaluateJavaScript(
      """
      const area = document.querySelector('textarea#editor');
      area.focus();
      area.setSelectionRange(1, 3, 'backward');
      const receiveHistory = darter.receive;
      let heldHistory;
      darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (command.type === 'executeCommand' && command.command === '\(history.rawValue)') {
          heldHistory = serialized;
        } else receiveHistory(serialized);
      };
      true;
      """)
    let selection = "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
    let origin = try await web.evaluateJavaScript(selection)
    await refreshMenu(tableMenu, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(undo))
    XCTAssertTrue(controller.validateUserInterfaceItem(redo))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(table.action), to: controller, from: table))
    let panelOwnsFocus =
      "\(dialog)?.contains(document.activeElement) && document.activeElement.name === 'columns'"
    _ = try await waitForJavaScriptValue(in: web, script: panelOwnsFocus) { $0 as? Bool == true }
    await refreshMenu(tableMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(undo), "尺寸输入框持焦时撤销应禁用")
    XCTAssertFalse(controller.validateUserInterfaceItem(redo), "尺寸输入框持焦时重做应禁用")
    // Simulate an old availability observation arriving after the panel opened.
    // The native action sends a real command that is held at the production WK boundary.
    let staleState: [String: Any] = [
      "protocolVersion": 1, "type": "commandsChanged", "documentID": document.bridgeDocumentID,
      "revision": document.bridgeRevision, "availableCommands": ["undo", "redo"],
      "readingWidth": 900, "viewMode": "source",
    ]
    let event = try JSONSerialization.data(withJSONObject: staleState)
    let literal = try JSONEncoder().encode(String(decoding: event, as: UTF8.self))
    _ = try await web.evaluateJavaScript(
      """
      window.webkit.messageHandlers.darter.postMessage(\(String(decoding: literal, as: UTF8.self)));
      true;
      """)
    try await waitForEditorCommand(history, enabled: true, in: controller)
    XCTAssertTrue(NSApplication.shared.sendAction(targetAction, to: controller, from: target))
    _ = try await waitForJavaScriptValue(in: web, script: "typeof heldHistory === 'string'") {
      $0 as? Bool == true
    }
    _ = try await web.evaluateJavaScript(
      "darter.receive = receiveHistory; receiveHistory(heldHistory)")
    await refreshMenu(tableMenu, using: menus, in: controller)
    let unchanged = try await web.evaluateJavaScript(editorTextScript)
    XCTAssertEqual(unchanged as? String, first, "在途命令不得改动背景草稿")
    let unchangedSelection = try await web.evaluateJavaScript(selection)
    XCTAssertEqual(unchangedSelection as? NSArray, origin as? NSArray)
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertEqual(document.text, initial)
    let remainedFocused = try await web.evaluateJavaScript(panelOwnsFocus)
    guard remainedFocused as? Bool == true else { return XCTFail("拒绝后原尺寸面板应仍持焦") }

    _ = try await web.evaluateJavaScript("\(dialog).querySelector('button[type=button]').click()")
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(redo.action), to: controller, from: redo))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == second
    }
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(undo.action), to: controller, from: undo))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == first
    }
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(undo.action), to: controller, from: undo))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == initial
    }
    XCTAssertEqual(document.bridgeRevision, 0)
    try await waitForEditorCommand(.undo, enabled: false, in: controller)
  }

  @MainActor
  func testNativeSourceTableMenuRejectsUnprovedBlockTargets() async throws {
    let fenced = "甲段\n\n```swift\n原有代码\n```\n\n乙段"
    let protected = fenced.replacingOccurrences(of: "乙段", with: "<!-- 受保护 -->\n\n乙段")
    let cases = [
      (fenced, "area.value.indexOf('原有代码') + 1", "area.value.indexOf('乙段') + 1"),
      (fenced, "0", "area.value.indexOf('原有代码') + 1"),
      (fenced, "0", "area.value.lastIndexOf('```') + 2"),
      (protected, "0", "area.value.indexOf('乙段') + 1"),
      ("甲段\n\n```swift\n未闭合\n", "0", "area.value.length"),
    ]
    for (raw, from, to) in cases {
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      defer { document.close() }
      try await enterSourceMode(in: web)
      _ = try await web.evaluateJavaScript(
        """
        const area = document.querySelector('textarea#editor');
        area.focus();
        area.setSelectionRange(\(from), \(to), 'forward');
        """)
      await withCheckedContinuation { done in
        controller.refreshEditorCommands(verifySourceTable: true) { done.resume() }
      }
      XCTAssertFalse(controller.canPerformEditorCommand(.insertTable), "\(from) → \(to)")
      controller.performEditorCommand(.insertTable)
      let panel = try await web.evaluateJavaScript(
        "!!document.querySelector('.inkora-table-size-dialog[open]')")
      XCTAssertEqual(panel as? Bool, false)
      let draft = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(draft as? String, raw)
      XCTAssertEqual(document.bridgeRevision, 0)
    }
  }

  @MainActor
  func testNativeSourceTableShortcutChecksSizesAndRecoversAfterComposition() async throws {
    let (document, controller, web) = try await loadedEditor(initialText: "")
    defer { document.close() }
    web.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
    try await enterSourceMode(in: web)
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "†", charactersIgnoringModifiers: "t",
        isARepeat: false, keyCode: 17))
    let enter = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
        isARepeat: false, keyCode: 36))
    let dialog = "document.querySelector('.inkora-table-size-dialog[open]')"
    _ = try await web.evaluateJavaScript(
      """
      const area = document.querySelector('textarea#editor');
      area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      function setTableSize(columns, rows) {
        const dialog = \(dialog);
        for (const [name, value] of Object.entries({columns, rows})) {
          const field = dialog.querySelector('[name=' + name + ']');
          field.value = value;
          field.dispatchEvent(new Event('input', { bubbles: true }));
        }
        return dialog.querySelector('button[type=submit]').disabled;
      }
      """)
    await withCheckedContinuation { done in
      controller.refreshEditorCommands(verifySourceTable: true) { done.resume() }
    }
    XCTAssertFalse(controller.canPerformEditorCommand(.insertTable))
    _ = web.performKeyEquivalent(with: shortcut)
    let openedDuringComposition = try await web.evaluateJavaScript("!!\(dialog)")
    XCTAssertEqual(openedDuringComposition as? Bool, false)
    _ = try await web.evaluateJavaScript(
      "area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }))")
    try await Task.sleep(for: .milliseconds(220))

    for (columns, rows) in [(1, 1), (20, 100)] {
      await withCheckedContinuation { done in controller.refreshEditorCommands { done.resume() } }
      XCTAssertTrue(web.performKeyEquivalent(with: shortcut))
      _ = try await waitForJavaScriptValue(in: web, script: "!!\(dialog)") { $0 as? Bool == true }
      if columns == 1 {
        for (badColumns, badRows) in [
          ("0", "1"), ("21", "1"), ("1", "101"), ("1", "1.5"), ("", "2"),
        ] {
          let disabled = try await web.evaluateJavaScript(
            """
            setTableSize('\(badColumns)', '\(badRows)');
            \(dialog).querySelector('form').dispatchEvent(new Event('submit', { cancelable: true }));
            \(dialog).querySelector('button[type=submit]').disabled && area.value === '';
            """)
          XCTAssertEqual(disabled as? Bool, true)
        }
      }
      let disabled = try await web.evaluateJavaScript("setTableSize(\(columns), \(rows))")
      XCTAssertEqual(disabled as? Bool, false)
      _ = try await web.evaluateJavaScript(
        """
        window.tableEvents = [];
        for (const name of ['keydown', 'mousedown', 'click', 'submit']) {
          \(dialog).addEventListener(name, e => tableEvents.push([name, e.isTrusted]));
        }
        """)
      if columns == 1 {
        web.keyDown(with: enter)
      } else {
        let position = try await web.evaluateJavaScript(
          """
          (() => {
            const r = \(dialog).querySelector('button[type=submit]').getBoundingClientRect();
            return [r.x + r.width / 2, r.y + r.height / 2];
          })()
          """)
        let xy = try XCTUnwrap(position as? [Double])
        let location = web.convert(
          NSPoint(x: xy[0], y: web.isFlipped ? xy[1] : web.bounds.height - xy[1]), to: nil)
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
          let event = try XCTUnwrap(
            NSEvent.mouseEvent(
              with: kind, location: location, modifierFlags: [],
              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
              context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
          if kind == .leftMouseDown { web.mouseDown(with: event) } else { web.mouseUp(with: event) }
        }
      }

      let header = "|" + String(repeating: "  |", count: columns)
      let delimiter = "|" + String(repeating: " --- |", count: columns)
      let expected = ([header, delimiter] + Array(repeating: header, count: rows - 1))
        .joined(separator: "\n")
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == expected
      }
      let trusted = try await web.evaluateJavaScript(
        """
        \(columns == 1 ? "['keydown', 'submit']" : "['mousedown', 'click', 'submit']")
          .every(name => tableEvents.some(e => e[0] === name && e[1]))
        """)
      XCTAssertEqual(trusted as? Bool, true)
      let focused = try await web.evaluateJavaScript(
        "document.activeElement === area && area.selectionStart === 2 && area.selectionEnd === 2")
      XCTAssertEqual(focused as? Bool, true)
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-split').click()")
      let cells = try await web.evaluateJavaScript(
        "Array.from(document.querySelector('.source-split-preview table').rows, row => row.cells.length)"
      )
      XCTAssertEqual(cells as? [Int], Array(repeating: columns, count: rows))
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-source').click()")
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      controller.inkoraUndo(nil)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == ""
      }
    }
  }

  @MainActor
  func testNativeSourceTableRejectsStalePanelAndInactiveSurfaces() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let type = "net.daringfireball.markdown"
    let raw = "甲段\n\n```text\n已有代码\n```\n\n尾段"
    let original = Data(raw.utf8)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
    try original.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    defer { document.close() }
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    XCTAssertTrue(window.makeFirstResponder(web))
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let tableMenu = try XCTUnwrap(
      menu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let table = try XCTUnwrap(tableMenu.item(withTitle: "插入表格…"))
    let action = try XCTUnwrap(table.action)
    let dialog = "document.querySelector('.inkora-table-size-dialog[open]')"
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const area = document.querySelector('textarea#editor');
      let oldTableForm;
      """)
    let selection = "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
    let selectOrigin = "area.focus(); area.setSelectionRange(0, 2, 'backward')"
    func openTable() async throws {
      _ = try await web.evaluateJavaScript(selectOrigin)
      await refreshMenu(tableMenu, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(table))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: table))
      _ = try await waitForJavaScriptValue(in: web, script: "!!\(dialog)") { $0 as? Bool == true }
      _ = try await web.evaluateJavaScript("oldTableForm = \(dialog).querySelector('form'); true")
    }
    func assertDraft(_ expected: String) async throws {
      let draft = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(draft as? String, expected)
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
      XCTAssertEqual(try document.data(ofType: type), original)
      XCTAssertEqual(try Data(contentsOf: url), original)
    }
    func confirmStale(_ expected: String) async throws {
      let before = try await web.evaluateJavaScript(selection)
      _ = try await web.evaluateJavaScript(
        "oldTableForm.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }))")
      _ = try await waitForJavaScriptValue(in: web, script: "!\(dialog)") { $0 as? Bool == true }
      let after = try await web.evaluateJavaScript(selection)
      XCTAssertEqual(after as? NSArray, before as? NSArray)
      try await assertDraft(expected)
    }
    func assertUnavailable(after script: String) async throws {
      _ = try await web.evaluateJavaScript(script)
      await refreshMenu(tableMenu, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(table), script)
      controller.inkoraEditorAction(table)
      let open = try await web.evaluateJavaScript("!!\(dialog)")
      XCTAssertEqual(open as? Bool, false, script)
    }

    try await openTable()
    _ = try await web.evaluateJavaScript(
      "oldTableForm.querySelector('button[type=button]').click()")
    try await assertDraft(raw)
    let canceled = try await web.evaluateJavaScript(
      "document.activeElement === area && area.selectionStart === 0 && area.selectionEnd === 2 && area.selectionDirection === 'backward'"
    )
    XCTAssertEqual(canceled as? Bool, true)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    for change in [
      "area.setSelectionRange(0, 2, 'forward')",
      "area.setSelectionRange(1, 1)",
      """
      area.setSelectionRange(1, 1);
      area.dispatchEvent(new Event('select'));
      area.setSelectionRange(0, 2, 'backward');
      """,
      "window.dispatchEvent(new Event('blur')); window.dispatchEvent(new Event('focus'));",
    ] {
      try await openTable()
      _ = try await web.evaluateJavaScript(change)
      try await confirmStale(raw)
    }

    try await openTable()
    _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-source').click()")
    try await confirmStale(raw)
    _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-split').click()")

    try await openTable()
    window.editorIsKey = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    window.editorIsKey = true
    try await confirmStale(raw)
    try await openTable()
    XCTAssertTrue(window.makeFirstResponder(window))
    try await confirmStale(raw)
    XCTAssertTrue(window.makeFirstResponder(web))

    try await openTable()
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    document.refreshFileState()
    XCTAssertEqual(document.fileState, .readOnly)
    try await confirmStale(raw)
    try await assertUnavailable(after: selectOrigin)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    document.refreshFileState()

    try await assertUnavailable(after: "document.querySelector('.source-split-preview').focus()")
    try await assertUnavailable(
      after:
        "area.focus(); const code = area.value.indexOf('已有代码') + 1; area.setSelectionRange(code, code)"
    )
    try await assertUnavailable(after: "document.querySelector('.search-toggle').click()")
    _ = try await web.evaluateJavaScript("document.querySelector('.search-panel-close').click()")
    try await assertUnavailable(
      after:
        "document.querySelector('.analysis-panel-toggle').click(); document.querySelector('.sidebar-search-toggle').click()"
    )
    _ = try await web.evaluateJavaScript("document.querySelector('.analysis-panel-toggle').click()")
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))

    try await openTable()
    let updated = raw.replacingOccurrences(of: "尾段", with: "新尾段")
    _ = try await web.evaluateJavaScript(
      """
      area.value = area.value.replace('尾段', '新尾段');
      area.setSelectionRange(1, 1);
      area.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    try await confirmStale(updated)
    _ = try await web.evaluateJavaScript("area.focus()")
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) { $0 as? String == raw }
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
  }

  @MainActor
  func testNativeSourceCodeBlockMenuKeepsDraftHistoryAndSavedBytes() async throws {
    let type = "net.daringfireball.markdown"
    let raw = "  ````swift\r\n  let n = 1\r\n  ````\r\n\r\n甲段\r\n\r\n乙段\r\n\r\n尾段"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let original = bom + Data(raw.utf8)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
    try original.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    defer { document.close() }
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let loaded = try await waitForSnapshot(from: controller)
    XCTAssertEqual(loaded.text, raw)
    let menus = EditorCommandMenus()
    let mainMenu = NSMenu()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let code = try XCTUnwrap(insert.item(withTitle: "代码块"))
    let action = try XCTUnwrap(code.action)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      function selectCodeTarget() {
        const area = document.querySelector('textarea#editor');
        area.focus();
        area.setSelectionRange(area.value.indexOf('甲'), area.value.indexOf('乙') + 1, 'backward');
      }
      selectCodeTarget();
      """)
    let selection = """
      (() => {
        const area = document.querySelector('textarea#editor');
        return [area.selectionStart, area.selectionEnd, area.selectionDirection];
      })()
      """
    let before = try await web.evaluateJavaScript(selection)
    let inserted = raw.replacingOccurrences(of: "乙段", with: "乙段\r\n\r\n```\r\n\r\n```")
      .replacingOccurrences(of: "\r\n", with: "\n")
    await refreshMenu(insert, using: menus, in: controller)
    guard controller.validateUserInterfaceItem(code) else {
      return XCTFail("活动分栏源码的代码块菜单应启用")
    }
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: code))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == inserted
    }
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelectorAll('.source-split-preview pre code').length"
    ) { $0 as? Int == 2 }
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertEqual(try document.data(ofType: type), original)
    XCTAssertEqual(try Data(contentsOf: url), original)
    do {
      _ = try await requestSnapshot(from: controller)
      XCTFail("未提交代码块进入保存快照")
    } catch EditorBridgeError.remote(.editorNotReady, .retry, _) {}

    controller.inkoraUndo(nil)
    let unmodified = raw.replacingOccurrences(of: "\r\n", with: "\n")
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == unmodified
    }
    let restored = try await web.evaluateJavaScript(selection)
    XCTAssertEqual(restored as? NSArray, before as? NSArray)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.inkoraRedo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == inserted
    }
    let typed = try await web.evaluateJavaScript("document.execCommand('insertText', false, '续写')")
    XCTAssertEqual(typed as? Bool, true)
    let written = inserted.replacingOccurrences(of: "```\n\n```", with: "```\n续写\n```")
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == written
    }
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.source-split-preview p + pre code')?.textContent"
    ) { ($0 as? String)?.contains("续写") == true }
    XCTAssertEqual(document.bridgeRevision, 0)
    _ = try await web.evaluateJavaScript("document.querySelector('.source-draft-cancel').click()")
    let canceled = try await requestSnapshot(from: controller)
    XCTAssertEqual(canceled.revision, 0)
    XCTAssertEqual(canceled.text, raw)
    XCTAssertEqual(try Data(contentsOf: url), original)

    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript("selectCodeTarget()")
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(code))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: code))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == inserted
    }
    try await applySourceDraft(in: web)
    let committed = try await requestSnapshot(from: controller)
    let expected = inserted.replacingOccurrences(of: "\n", with: "\r\n")
    XCTAssertEqual(committed.revision, 1)
    XCTAssertEqual(committed.text, expected)
    XCTAssertEqual(try Data(contentsOf: url), original)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let expectedBytes = bom + Data(expected.utf8)
    XCTAssertEqual(try Data(contentsOf: url), expectedBytes)
    XCTAssertFalse(document.isDocumentEdited)
    document.close()
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), expectedBytes)
    reopened.close()
  }

  @MainActor
  func testNativeSourceCodeBlockMenuInsertsAfterClosedFence() async throws {
    try await assertNativeSourceCodeBlockAfterClosedFence(useShortcut: false)
  }

  @MainActor
  func testNativeSourceCodeBlockShortcutInsertsAfterClosedFence() async throws {
    try await assertNativeSourceCodeBlockAfterClosedFence(useShortcut: true)
  }

  @MainActor
  private func assertNativeSourceCodeBlockAfterClosedFence(useShortcut: Bool) async throws {
    let type = "net.daringfireball.markdown"
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let insert = try XCTUnwrap(menu.item(withTitle: "插入")?.submenu)
    let code = try XCTUnwrap(insert.item(withTitle: "代码块"))
    let action = try XCTUnwrap(code.action)
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "ç", charactersIgnoringModifiers: "c",
        isARepeat: false, keyCode: 8))
    let cases = [
      ("````", "\n", ""),
      ("~~~~", "\n", "\n"),
      ("~~~~", "\r\n", ""),
      ("````", "\r\n", "\r\n"),
    ]
    for (fence, eol, finalEOL) in cases {
      let throughClosing = ["正文", "", fence + "swift", "旧代码", fence].joined(separator: eol)
      let raw = throughClosing + finalEOL
      let original = Data(raw.utf8)
      let label = "\(fence) \(eol == "\n" ? "LF" : "CRLF"), 末尾换行 \(!finalEOL.isEmpty)"
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
      try original.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let document = InkoraDocument()
      try document.read(from: url, ofType: type)
      document.fileURL = url
      defer { document.close() }
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      document.attachSidebarEditor(controller)
      controller.loadViewIfNeeded()
      let web = try XCTUnwrap(controller.view as? WKWebView)
      let initial = try await waitForSnapshot(from: controller)
      XCTAssertEqual(Data(initial.text.utf8), original, label)
      try await enterSourceMode(in: web)
      let closingOffset = throughClosing.replacingOccurrences(of: "\r\n", with: "\n").utf16.count
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const area = document.querySelector('textarea#editor');
          area.focus();
          area.setSelectionRange(\(closingOffset), \(closingOffset), 'forward');
        })()
        """)
      let selection = """
        (() => {
          const area = document.querySelector('textarea#editor');
          return [area.selectionStart, area.selectionEnd, area.selectionDirection];
        })()
        """
      let before = try await web.evaluateJavaScript(selection) as? NSArray
      if useShortcut {
        await withCheckedContinuation { done in controller.refreshEditorCommands { done.resume() } }
        XCTAssertTrue(web.performKeyEquivalent(with: shortcut), label)
      } else {
        await refreshMenu(insert, using: menus, in: controller)
        guard controller.validateUserInterfaceItem(code) else {
          return XCTFail("闭合围栏外侧应启用原生代码块菜单 \(label)")
        }
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: code))
      }
      let inserted =
        (throughClosing + eol + eol + ["```", "", "```"].joined(separator: eol) + finalEOL)
        .replacingOccurrences(of: "\r\n", with: "\n")
      let draft = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == inserted
      }
      guard draft as? String == inserted else { return }
      let focusedBody = """
        document.activeElement.matches('textarea#editor') &&
          document.activeElement.selectionStart === \(closingOffset + 6) &&
          document.activeElement.selectionEnd === \(closingOffset + 6)
        """
      let insertedFocus = try await web.evaluateJavaScript(focusedBody)
      XCTAssertEqual(insertedFocus as? Bool, true, label)
      XCTAssertEqual(document.bridgeRevision, 0, label)
      XCTAssertEqual(try document.data(ofType: type), original, label)
      XCTAssertEqual(try Data(contentsOf: url), original, label)

      controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      let restoredText = try await web.evaluateJavaScript(editorTextScript)
      let restoredSelection = try await web.evaluateJavaScript(selection)
      XCTAssertEqual(
        restoredText as? String, raw.replacingOccurrences(of: "\r\n", with: "\n"), label)
      XCTAssertEqual(restoredSelection as? NSArray, before, label)
      controller.inkoraRedo(nil)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == inserted
      }
      let redoneFocus = try await web.evaluateJavaScript(focusedBody)
      XCTAssertEqual(redoneFocus as? Bool, true, label)
      let typed = try await web.evaluateJavaScript(
        "document.execCommand('insertText', false, '续写')")
      XCTAssertEqual(typed as? Bool, true, label)
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-split').click()")
      let projected = try await web.evaluateJavaScript(
        """
        Array.from(document.querySelectorAll('.source-split-preview > pre > code'),
          node => [node.dataset.language || '', node.textContent])
        """)
      XCTAssertEqual(projected as? [[String]], [["swift", "旧代码"], ["", "续写"]], label)
      XCTAssertEqual(document.bridgeRevision, 0, label)
      try await applySourceDraft(in: web)
      let committed = try await requestSnapshot(from: controller)
      let expected =
        throughClosing + eol + eol + ["```", "续写", "```"].joined(separator: eol) + finalEOL
      let expectedBytes = Data(expected.utf8)
      XCTAssertEqual(committed.revision, 1, label)
      XCTAssertEqual(Data(committed.text.utf8), expectedBytes, label)
      XCTAssertEqual(try Data(contentsOf: url), original, label)
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        document.save(to: url, ofType: type, for: .saveOperation) { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
      }
      XCTAssertEqual(try Data(contentsOf: url), expectedBytes, label)
      document.close()
      let reopened = InkoraDocument()
      try reopened.read(from: url, ofType: type)
      XCTAssertEqual(try reopened.data(ofType: type), expectedBytes, label)
      reopened.close()
    }
  }

  @MainActor
  func testNativeSourceCodeBlockShortcutWorksAfterCompositionSettles() async throws {
    let raw = "甲段\n\n尾段"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    try await enterSourceMode(in: web)
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "ç", charactersIgnoringModifiers: "c",
        isARepeat: false, keyCode: 8))
    let edits = [
      (false, raw, "甲段\n\n```\n\n```\n\n尾段"),
      (true, "甲段\n\n尾段中文", "甲段\n\n尾段中文\n\n```\n\n```"),
    ]
    for (split, settled, expected) in edits {
      if split {
        _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-split').click()")
      }
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const area = document.querySelector('textarea#editor');
          area.focus();
          if (\(split)) area.setSelectionRange(area.value.length, area.value.length);
          else area.setSelectionRange(0, 4, 'forward');
          area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
        })()
        """)
      await withCheckedContinuation { done in controller.refreshEditorCommands { done.resume() } }
      _ = web.performKeyEquivalent(with: shortcut)
      XCTAssertFalse(controller.canPerformEditorCommand(.insertCodeBlock))
      let composing = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(composing as? String, raw)
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const area = document.querySelector('textarea#editor');
          if (\(split)) {
            area.value += '中文';
            area.setSelectionRange(area.value.length, area.value.length);
          }
          area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true,
            data: \(split) ? '中文' : '' }));
        })()
        """)
      try await Task.sleep(for: .milliseconds(220))
      let afterComposition = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(afterComposition as? String, settled)
      XCTAssertTrue(web.performKeyEquivalent(with: shortcut))
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == expected
      }
      let focusedBody = try await web.evaluateJavaScript(
        """
        (() => {
          const area = document.activeElement;
          return area.matches('textarea#editor') && area.selectionStart === area.selectionEnd &&
            area.value.slice(area.selectionStart - 4, area.selectionStart + 4) === '```\\n\\n```';
        })()
        """)
      XCTAssertEqual(focusedBody as? Bool, true)
      XCTAssertEqual(document.bridgeRevision, 0)
      controller.inkoraUndo(nil)
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == settled
      }
    }
  }

  @MainActor
  func testNativeSourceCodeBlockMenuHandlesEmptyAndRejectsUnsafeBoundaries() async throws {
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let insert = try XCTUnwrap(menu.item(withTitle: "插入")?.submenu)
    let code = try XCTUnwrap(insert.item(withTitle: "代码块"))
    let action = try XCTUnwrap(code.action)
    let cases: [(String, String, String?)] = [
      ("", "0", "```\n\n```"),
      ("甲段", "area.value.length", "甲段\n\n```\n\n```"),
      ("甲段\n\n[ref]: /路径", "area.value.length", nil),
      ("甲段\n\n````swift\n未闭合\n", "area.value.length", nil),
      ("甲段\n\n````", "area.value.length", nil),
      ("甲段\n\n````swift\n旧代码\n```", "area.value.length", nil),
      ("甲段\n\n~~~~swift\n旧代码\n````", "area.value.length", nil),
      ("甲段\n\n````swift\n旧代码\n````", "area.value.length - 1", nil),
      ("甲段\n\n~~~rust\n内容\n~~~\n\n尾段", "area.value.indexOf('内容')", nil),
      ("甲段 `内容` 乙段", "area.value.indexOf('内容')", nil),
      ("甲段 [[内容]] 乙段", "area.value.indexOf('内容')", nil),
      ("> 引文\n>\n> ```\n> 内容\n> ```", "area.value.indexOf('内容')", nil),
      ("---\nname: 内容\n---\n\n尾段", "area.value.indexOf('内容')", nil),
    ]
    for (raw, offset, expected) in cases {
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      defer { document.close() }
      try await enterSourceMode(in: web)
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const area = document.querySelector('textarea#editor');
          area.focus();
          area.setSelectionRange(\(offset), \(offset));
        })()
        """)
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertEqual(controller.validateUserInterfaceItem(code), expected != nil, raw)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: code))
      if let expected {
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == expected
        }
      } else {
        let draft = try await web.evaluateJavaScript(editorTextScript)
        XCTAssertEqual(draft as? String, raw)
        XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      }
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
    }
  }

  @MainActor
  func testNativeSourceCodeBlockRejectsStaleShortcutAndInactiveSurfaces() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "甲正文\n\n尾段"
    let updated = "乙正文\n\n尾段"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
    try Data(raw.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let document = InkoraDocument()
    try document.read(from: url, ofType: "net.daringfireball.markdown")
    defer { document.close() }
    document.fileURL = url
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    XCTAssertTrue(window.makeFirstResponder(web))
    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const area = document.querySelector('textarea#editor');
      const receiveCode = window.darter.receive;
      let holdCode, heldCode, codeDispatches = 0;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        const execute = command.type === 'executeCommand' && command.command === 'insertCodeBlock';
        if (execute) codeDispatches++;
        if ((holdCode === 'query' && command.type === 'queryState' && command.verifySourceCodeBlock) ||
            (holdCode === 'execute' && execute)) {
          holdCode = undefined;
          heldCode = serialized;
        } else receiveCode(serialized);
      };
      function releaseCode() {
        const command = heldCode;
        heldCode = undefined;
        receiveCode(command);
      }
      true;
      """)
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "ç", charactersIgnoringModifiers: "c",
        isARepeat: false, keyCode: 8))
    func refreshState() async {
      await withCheckedContinuation { done in controller.refreshEditorCommands { done.resume() } }
    }
    func hold(_ phase: String) async throws {
      _ = try await web.evaluateJavaScript("area.focus(); area.setSelectionRange(0, 2, 'backward')")
      await refreshState()
      _ = try await web.evaluateJavaScript("holdCode = '\(phase)'")
      XCTAssertTrue(web.performKeyEquivalent(with: shortcut))
      _ = try await waitForJavaScriptValue(in: web, script: "typeof heldCode === 'string'") {
        $0 as? Bool == true
      }
    }
    for (phase, change, restore, expectedDraft) in [
      ("query", "area.setSelectionRange(0, 2, 'forward')", "", raw),
      (
        "query",
        "area.value = '乙正文\\n\\n尾段'; area.dispatchEvent(new InputEvent('input', { bubbles: true })); area.setSelectionRange(0, 2, 'backward')",
        "", updated
      ),
      ("query", "resignKey", "", updated),
      (
        "query", "document.querySelector('.editor-mode-source').click()",
        "document.querySelector('.editor-mode-split').click()", updated
      ),
      ("execute", "area.setSelectionRange(0, 2, 'forward')", "", updated),
      (
        "execute",
        "area.value = '甲正文\\n\\n尾段'; area.dispatchEvent(new InputEvent('input', { bubbles: true })); area.setSelectionRange(0, 2, 'backward')",
        "", raw
      ),
      ("execute", "document.querySelector('.source-split-preview').focus()", "", raw),
      (
        "execute", "document.querySelector('.search-toggle').click()",
        "document.querySelector('.search-panel-close').click()", raw
      ),
      (
        "execute",
        "document.querySelector('.analysis-panel-toggle').click(); document.querySelector('.sidebar-search-toggle').click()",
        "document.querySelector('.analysis-panel-toggle').click()", raw
      ),
      (
        "execute",
        "area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }))",
        "area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));", raw
      ),
      ("execute", "readOnly", "", raw),
    ] {
      try await hold(phase)
      if change == "resignKey" {
        window.editorIsKey = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        window.editorIsKey = true
      } else if change == "readOnly" {
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        document.refreshFileState()
        XCTAssertEqual(document.fileState, .readOnly)
        await refreshState()
        XCTAssertFalse(controller.canPerformEditorCommand(.insertCodeBlock))
      } else {
        _ = try await web.evaluateJavaScript(change)
      }
      _ = try await web.evaluateJavaScript("releaseCode()")
      await refreshState()
      let draft = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(draft as? String, expectedDraft, change)
      XCTAssertEqual(document.bridgeRevision, 0, change)
      if !restore.isEmpty { _ = try await web.evaluateJavaScript(restore) }
      if change.contains("compositionstart") { try await Task.sleep(for: .milliseconds(220)) }
    }
    let dispatches = try await web.evaluateJavaScript("codeDispatches")
    XCTAssertEqual(dispatches as? Int, 7, "过期快捷键应在 Native 验证查询阶段停止")
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))
  }

  @MainActor
  func testNativeSourceMathMenuKeepsDraftHistoryAndSavedBytes() async throws {
    let type = "net.daringfireball.markdown"
    let prefix = "前😀中文后  \r\n\r\n末段"
    let suffix = "\r\n\r\n__保留__  \n"
    let raw = prefix + suffix
    let bom = Data([0xEF, 0xBB, 0xBF])
    let original = bom + Data(raw.utf8)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
    try original.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let (document, controller, web) = try await loadedEditor(
      initialText: "\u{FEFF}" + raw, expectedSnapshotText: raw)
    document.fileURL = url
    document.attachSidebarEditor(controller)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let math = try XCTUnwrap(insert.item(withTitle: "数学公式块…"))
    let action = try XCTUnwrap(math.action)
    let selection = "[area.selectionStart, area.selectionEnd, area.selectionDirection]"
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const area = document.querySelector('textarea#editor');
      area.focus();
      area.setSelectionRange(3, area.value.indexOf('末段') + 1, 'backward');
      """)
    let before = try await web.evaluateJavaScript(selection) as? NSArray
    await refreshMenu(insert, using: menus, in: controller)
    guard controller.validateUserInterfaceItem(math) else {
      return XCTFail("活动分栏源码的数学公式块菜单应启用")
    }
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: math))

    func withFormula(_ latex: String) -> String {
      prefix + "\r\n\r\n$$\r\n" + latex + "\r\n$$" + suffix
    }
    func waitForDraft(_ text: String) async throws {
      let expected = text.replacingOccurrences(of: "\r\n", with: "\n")
      _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
        $0 as? String == expected
      }
    }
    func assertUncommitted() throws {
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
      XCTAssertEqual(try document.data(ofType: type), original)
      XCTAssertEqual(try Data(contentsOf: url), original)
    }
    try await waitForDraft(withFormula(""))
    _ = try await waitForJavaScriptValue(
      in: web,
      script: "document.querySelector('.source-split-preview .empty-math-block')?.textContent"
    ) { $0 as? String == "空公式" }
    let caret = (prefix.replacingOccurrences(of: "\r\n", with: "\n") + "\n\n$$\n").utf16.count
    let placed =
      try await web.evaluateJavaScript(
        "[area.selectionStart, area.selectionEnd, document.activeElement === area]") as? NSArray
    XCTAssertEqual(placed, [caret, caret, true])
    try assertUncommitted()
    do {
      _ = try await requestSnapshot(from: controller)
      XCTFail("未提交的公式草稿不能进入保存快照")
    } catch EditorBridgeError.remote(.editorNotReady, .retry, _) {}

    controller.inkoraUndo(nil)
    try await waitForDraft(raw)
    let restored = try await web.evaluateJavaScript(selection) as? NSArray
    XCTAssertEqual(restored, before)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.inkoraRedo(nil)
    try await waitForDraft(withFormula(""))
    let typed = try await web.evaluateJavaScript(
      #"document.execCommand('insertText', false, '\\frac{1}{2}')"#)
    XCTAssertEqual(typed as? Bool, true)
    try await waitForDraft(withFormula(#"\frac{1}{2}"#))
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('.source-split-preview .math-output math mfrac')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      area.setSelectionRange(\(caret), \(caret + #"\frac{1}{2}"#.utf16.count));
      document.execCommand('insertText', false, 'x^');
      """)
    try await waitForDraft(withFormula("x^"))
    _ = try await waitForJavaScriptValue(
      in: web,
      script: "document.querySelector('.source-split-preview .block-math-error')?.textContent"
    ) { ($0 as? String)?.contains("缺少上标或下标内容") == true }
    let errorRaw = try await web.evaluateJavaScript(
      "document.querySelector('.source-split-preview .math-preview pre')?.textContent")
    XCTAssertEqual(errorRaw as? String, "$$\r\nx^\r\n$$")
    try assertUncommitted()
    _ = try await web.evaluateJavaScript("document.querySelector('.source-draft-cancel').click()")
    let canceled = try await requestSnapshot(from: controller)
    XCTAssertEqual(canceled.revision, 0)
    XCTAssertEqual(canceled.text, raw)
    try assertUncommitted()

    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript(
      """
      const source = document.activeElement;
      const end = source.value.indexOf('末段') + 1;
      source.setSelectionRange(end, end);
      """)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(math))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: math))
    try await waitForDraft(withFormula(""))
    let invalid = try await web.evaluateJavaScript(
      "document.execCommand('insertText', false, 'x^')")
    XCTAssertEqual(invalid as? Bool, true)
    let expected = withFormula("x^")
    try await waitForDraft(expected)
    try assertUncommitted()
    try await applySourceDraft(in: web)
    let committed = try await requestSnapshot(from: controller)
    XCTAssertEqual(committed.revision, 1)
    XCTAssertEqual(Data(committed.text.utf8), Data(expected.utf8))
    XCTAssertEqual(try Data(contentsOf: url), original)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let savedBytes = bom + Data(expected.utf8)
    XCTAssertEqual(try Data(contentsOf: url), savedBytes)
    XCTAssertFalse(document.isDocumentEdited)
    document.close()
    let reopened = InkoraDocument()
    defer { reopened.close() }
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), savedBytes)
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopenedController.loadViewIfNeeded()
    let reopenedSnapshot = try await waitForSnapshot(from: reopenedController)
    XCTAssertEqual(Data(reopenedSnapshot.text.utf8), Data(expected.utf8))
  }

  @MainActor
  func testNativeSourceMathMenuProvesTopLevelBoundaries() async throws {
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let math = try XCTUnwrap(insert.item(withTitle: "数学公式块…"))
    let action = try XCTUnwrap(math.action)
    let formula = "$$\n\n$$"
    let code = "~~~~swift\n原代码  \n~~~~"
    let existingMath = "$$\nx^2\n$$"
    let nestedMath = "> $$\n> x\n> $$"
    let unclosedMath = "正文\n\n$$\n未闭合"
    let laterUnclosedMath = "首段\n\n中间段落\n\n$$\n未闭合"
    let mixed = "甲段\n\n" + code + "\r\n\r\n" + existingMath
    let cases: [(raw: String, from: Int, to: Int, expected: String?)] = [
      ("", 0, 0, formula),
      ("\u{FEFF}", 0, 0, formula),
      ("前段  \n\n后段", 1, 1, "前段  \n\n" + formula + "\n\n后段"),
      ("文末", 2, 2, "文末\n\n" + formula),
      (code, code.utf16.count, code.utf16.count, code + "\n\n" + formula),
      (
        existingMath, existingMath.utf16.count, existingMath.utf16.count,
        existingMath + "\n\n" + formula
      ),
      (
        mixed, 1, mixed.replacingOccurrences(of: "\r\n", with: "\n").utf16.count,
        mixed + "\n\n" + formula
      ),
      (code, code.utf16.count - 1, code.utf16.count - 1, nil),
      (existingMath, existingMath.utf16.count - 1, existingMath.utf16.count - 1, nil),
      (existingMath, 4, 4, nil),
      (existingMath, 4, existingMath.utf16.count, nil),
      (nestedMath, nestedMath.utf16.count, nestedMath.utf16.count, nil),
      ("正文 [[保护]]", 6, 6, nil),
      ("正文\n\n[ref]: /地址", 14, 14, nil),
      ("正文\n\n```swift\n未闭合", 15, 15, nil),
      (laterUnclosedMath, 1, 1, nil),
      (unclosedMath, unclosedMath.utf16.count, unclosedMath.utf16.count, nil),
    ]
    for (raw, from, to, expected) in cases {
      do {
        let body = raw == "\u{FEFF}" ? "" : raw
        let startsAsDraft = raw == unclosedMath || raw == laterUnclosedMath
        let (document, controller, web) = try await loadedEditor(
          initialText: startsAsDraft ? "" : raw, expectedSnapshotText: startsAsDraft ? "" : body)
        defer { document.close() }
        try await enterSourceMode(in: web)
        if startsAsDraft { try await replaceSourceDraft(in: web, with: raw) }
        _ = try await web.evaluateJavaScript(
          "document.activeElement.setSelectionRange(\(from), \(to), 'backward')")
        await refreshMenu(insert, using: menus, in: controller)
        XCTAssertEqual(controller.validateUserInterfaceItem(math), expected != nil, raw)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: math))
        if let expected {
          _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
            $0 as? String == expected.replacingOccurrences(of: "\r\n", with: "\n")
          }
          try await applySourceDraft(in: web)
          let snapshot = try await requestSnapshot(from: controller)
          XCTAssertEqual(snapshot.revision, 1, raw)
          XCTAssertEqual(Data(snapshot.text.utf8), Data(expected.utf8), raw)
        } else {
          let draft = try await web.evaluateJavaScript(editorTextScript)
          XCTAssertEqual(draft as? String, body, raw)
          XCTAssertEqual(controller.canPerformEditorCommand(.undo), startsAsDraft, raw)
          XCTAssertEqual(document.bridgeRevision, 0, raw)
        }
      } catch {
        XCTFail("\(raw.debugDescription) at \(from)..<\(to): \(error)")
        throw error
      }
    }
  }

  @MainActor
  func testNativeSourceMathMenuRejectsStaleBindingsAndRecoversAfterComposition() async throws {
    try await checkNativeSourceBlockMenuGuards(
      title: "数学公式块…", command: "insertMathBlock", verification: "verifyMathBlock",
      expected: "乙正文\n\n$$\n\n$$\n\n尾段")
  }

  @MainActor
  func testNativeSourceMermaidMenuRejectsStaleBindingsAndRecoversAfterComposition() async throws {
    try await checkNativeSourceBlockMenuGuards(
      title: "Mermaid 图表", command: "insertMermaid", verification: "verifyMermaid",
      expected: "乙正文\n\n```mermaid\nflowchart TD\nA --> B\n```\n\n尾段")
  }

  @MainActor
  func testNativeSourceBlockFormatRejectsStaleBindingsAndInactiveWindows() async throws {
    try await checkNativeSourceBlockMenuGuards(
      menuTitle: "格式", title: "二级标题", command: "formatHeading2", verification: "verifyFormats",
      expected: "## 乙正文\n\n尾段")
  }

  @MainActor
  private func checkNativeSourceBlockMenuGuards(
    menuTitle: String = "插入", title: String, command: String, verification: String, expected: String
  ) async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "甲正文\n\n尾段"
    let updated = "乙正文\n\n尾段"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
    try Data(raw.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    document.fileURL = url
    document.attachSidebarEditor(controller)
    let (otherDocument, otherController, otherWeb) = try await loadedEditor(initialText: "另一份正文")
    defer {
      document.close()
      otherDocument.close()
    }
    let window = DocumentWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    let otherWindow = DocumentWindow(contentViewController: otherController)
    otherWindow.isReleasedWhenClosed = false
    otherWindow.editorIsKey = false
    defer {
      window.close()
      otherWindow.close()
    }
    XCTAssertTrue(window.makeFirstResponder(web))
    XCTAssertTrue(otherWindow.makeFirstResponder(otherWeb))
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let commandMenu = try XCTUnwrap(mainMenu.item(withTitle: menuTitle)?.submenu)
    let item = try XCTUnwrap(commandMenu.item(withTitle: title))
    let action = try XCTUnwrap(item.action)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const area = document.querySelector('textarea#editor');
      const receiveBlock = window.darter.receive;
      let holdBlock, heldBlock, blockDispatches = 0;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        const execute = command.type === 'executeCommand' && command.command === '\(command)';
        if (execute) blockDispatches++;
        if (holdBlock === 'execute' && execute ||
            holdBlock === 'query' && command.type === 'queryState' && command.\(verification)) {
          holdBlock = undefined;
          heldBlock = serialized;
        } else receiveBlock(serialized);
      };
      function releaseBlock() {
        const command = heldBlock;
        heldBlock = undefined;
        receiveBlock(command);
      }
      true;
      """)

    func selectTarget() async throws {
      _ = try await web.evaluateJavaScript("area.focus(); area.setSelectionRange(0, 2, 'backward')")
      await refreshMenu(commandMenu, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
    }
    func dispatchAndHold(_ phase: String) async throws {
      try await selectTarget()
      _ = try await web.evaluateJavaScript("holdBlock = '\(phase)'")
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      _ = try await waitForJavaScriptValue(in: web, script: "typeof heldBlock === 'string'") {
        $0 as? Bool == true
      }
    }
    func assertDraft(_ expected: String) async throws {
      let value = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(value as? String, expected)
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
    }

    try await dispatchAndHold("execute")
    let binding = try await web.evaluateJavaScript(
      """
      (() => {
        const { revision, selectionAnchor, selectionHead, sourceDraftBinding } = JSON.parse(heldBlock);
        return [revision, selectionAnchor, selectionHead, sourceDraftBinding.viewMode,
          sourceDraftBinding.loadRequestID.length > 0, Number.isSafeInteger(sourceDraftBinding.draftVersion)];
      })()
      """)
    XCTAssertEqual(binding as? NSArray, [0, 2, 0, "split", true, true])
    _ = try await web.evaluateJavaScript(
      """
      area.value = '乙正文\\n\\n尾段';
      area.dispatchEvent(new InputEvent('input', { bubbles: true }));
      area.setSelectionRange(0, 2, 'backward');
      releaseBlock();
      """)
    try await assertDraft(updated)

    try await dispatchAndHold("query")
    window.editorIsKey = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    otherWindow.editorIsKey = true
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: otherWindow)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    let otherSnapshot = try await requestSnapshot(from: otherController)
    XCTAssertEqual(otherSnapshot.text, "另一份正文")
    XCTAssertEqual(otherSnapshot.revision, 0)
    otherWindow.editorIsKey = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: otherWindow)
    window.editorIsKey = true
    _ = try await web.evaluateJavaScript("releaseBlock()")
    await refreshMenu(commandMenu, using: menus, in: controller)
    let dispatches = try await web.evaluateJavaScript("blockDispatches")
    XCTAssertEqual(dispatches as? Int, 1, "原窗口失去 key 后，旧菜单请求不能恢复")
    try await assertDraft(updated)

    if menuTitle == "格式" {
      try await dispatchAndHold("execute")
      window.editorIsKey = false
      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
      otherWindow.editorIsKey = true
      NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: otherWindow)
      _ = try await web.evaluateJavaScript("releaseBlock()")
      try await assertDraft(updated)
      otherWindow.editorIsKey = false
      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: otherWindow)
      window.editorIsKey = true
    }

    for (change, restore) in [
      ("area.setSelectionRange(0, 2, 'forward')", ""),
      (
        "document.querySelector('.editor-mode-source').click()",
        "document.querySelector('.editor-mode-split').click()"
      ),
      ("document.querySelector('.source-split-preview').focus()", ""),
      (
        "document.querySelector('.search-toggle').click()",
        "document.querySelector('.search-panel-close').click()"
      ),
      (
        "document.querySelector('.analysis-panel-toggle').click(); document.querySelector('.sidebar-search-toggle').click()",
        "document.querySelector('.analysis-panel-toggle').click()"
      ),
    ] {
      try await dispatchAndHold("execute")
      _ = try await web.evaluateJavaScript("\(change); releaseBlock()")
      try await assertDraft(updated)
      if !restore.isEmpty { _ = try await web.evaluateJavaScript(restore) }
    }

    try await dispatchAndHold("execute")
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    document.refreshFileState()
    XCTAssertEqual(document.fileState, .readOnly)
    await refreshMenu(commandMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript("releaseBlock()")
    try await assertDraft(updated)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    document.refreshFileState()

    try await dispatchAndHold("execute")
    _ = try await web.evaluateJavaScript(
      "area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true })); releaseBlock()"
    )
    await refreshMenu(commandMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    try await assertDraft(updated)
    _ = try await web.evaluateJavaScript(
      "area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '' }))")
    for _ in 0..<40 {
      await refreshMenu(commandMenu, using: menus, in: controller)
      if controller.validateUserInterfaceItem(item) { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(controller.validateUserInterfaceItem(item), "组合输入结算后命令应恢复可用")
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == expected
    }
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))
  }

  @MainActor
  func testNativeSourceMathMenuPreservesSelectionAcrossInlineMath() async throws {
    let raw = "公式 $x^2$ 后文\n\n最后一段"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let tableMenu = try XCTUnwrap(insert.item(withTitle: "表格")?.submenu)
    let table = try XCTUnwrap(tableMenu.item(withTitle: "插入表格…"))
    let code = try XCTUnwrap(insert.item(withTitle: "代码块"))
    let math = try XCTUnwrap(insert.item(withTitle: "数学公式块…"))
    let action = try XCTUnwrap(math.action)
    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript("const area = document.activeElement; true;")
    for (from, to) in [(5, 5), (0, 5), (5, 16)] {
      _ = try await web.evaluateJavaScript("area.setSelectionRange(\(from), \(to), 'backward')")
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(math))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: math))
      let draft = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(draft as? String, raw)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    }
    _ = try await web.evaluateJavaScript("area.setSelectionRange(0, 16, 'backward')")
    await refreshMenu(tableMenu, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(table))
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(code))
    guard controller.validateUserInterfaceItem(math) else {
      return XCTFail("选区两端都在行内公式外，应允许在最后触及的段落后插入")
    }
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: math))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == raw + "\n\n$$\n\n$$"
    }
    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) { $0 as? String == raw }
    let restored = try await web.evaluateJavaScript(
      "[area.selectionStart, area.selectionEnd, area.selectionDirection]")
    XCTAssertEqual(restored as? NSArray, [0, 16, "backward"])
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    XCTAssertEqual(document.bridgeRevision, 0)
  }

  @MainActor
  func testColdNativeSourceInsertMenuEnablesMathHorizontalRuleAndMermaid() async throws {
    let count =
      ProcessInfo.processInfo.environment["INKORA_SOURCE_MATH_PROBE_BLOCKS"]
      .flatMap(Int.init) ?? 22_000
    let paragraphs = (1...count).map { "独立段落 \($0) text" }.joined(separator: "\n\n")
    let raw = "前文\n\n" + paragraphs
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let math = try XCTUnwrap(insert.item(withTitle: "数学公式块…"))
    let mermaid = try XCTUnwrap(insert.item(withTitle: "Mermaid 图表"))
    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript(
      """
      const proofArea = document.activeElement;
      const initialSource = proofArea.value;
      proofArea.setSelectionRange(1, 1);
      const receiveMenuProof = window.darter.receive;
      let menuProofMilliseconds;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (command.type !== 'queryState' || !command.verifyMathBlock ||
            !command.verifyHorizontalRule || !command.verifySourceCodeBlock || !command.verifyMermaid) {
          return receiveMenuProof(serialized);
        }
        const start = performance.now();
        try { return receiveMenuProof(serialized); }
        finally { menuProofMilliseconds = performance.now() - start; }
      };
      true;
      """)
    let start = ContinuousClock.now
    await refreshMenu(insert, using: menus, in: controller)
    let nativeTime = start.duration(to: .now)
    let ruleEnabled = controller.validateUserInterfaceItem(rule)
    let mathEnabled = controller.validateUserInterfaceItem(math)
    let mermaidEnabled = controller.validateUserInterfaceItem(mermaid)
    let webTime = try await web.evaluateJavaScript("menuProofMilliseconds") as? Double
    print(
      "SOURCE INSERT MENU PERF \(count) \(raw.utf8.count) bytes: native \(nativeTime), "
        + "WK \(webTime ?? -1) ms, rule \(ruleEnabled), math \(mathEnabled), Mermaid \(mermaidEnabled)"
    )
    XCTAssertTrue(ruleEnabled, "冷开插入菜单应在原生查询预算内启用水平分隔线")
    XCTAssertTrue(mathEnabled, "冷开插入菜单应在原生查询预算内启用数学公式块")
    XCTAssertTrue(mermaidEnabled, "冷开插入菜单应在原生查询预算内启用 Mermaid 图表")
    for (item, enabled, replacement) in [
      (rule, ruleEnabled, "前文\\n\\n---\\n\\n\\n\\n"),
      (math, mathEnabled, "前文\\n\\n$$\\n\\n$$\\n\\n"),
      (mermaid, mermaidEnabled, "前文\\n\\n```mermaid\\nflowchart TD\\nA --> B\\n```\\n\\n"),
    ] where enabled {
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      _ = try await waitForJavaScriptValue(
        in: web, script: "proofArea.value === '\(replacement)' + initialSource.slice(4)"
      ) { $0 as? Bool == true }
      controller.inkoraUndo(nil)
      _ = try await waitForJavaScriptValue(
        in: web, script: "proofArea.value === initialSource && proofArea.selectionStart === 1"
      ) { $0 as? Bool == true }
    }
    XCTAssertEqual(document.bridgeRevision, 0)
  }

  @MainActor
  func testNativeSourceHorizontalRuleMenuEditsDraftAndSplitPreview() async throws {
    let type = "net.daringfireball.markdown"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let raw = "---\r\nname: 中文\r\n---\r\n\r\n标题\r\n===\r\n\r\n正文"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "source-rule-\(UUID()).md")
    let original = bom + Data(raw.utf8)
    try original.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let document = InkoraDocument()
    try document.read(from: url, ofType: type)
    document.fileURL = url
    defer { document.close() }
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let loaded = try await waitForSnapshot(from: controller)
    XCTAssertEqual(loaded.text, raw)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      function selectRuleTarget() {
        const area = document.querySelector('textarea#editor');
        area.focus();
        area.setSelectionRange(area.value.indexOf('中文'), area.value.indexOf('标题') + 1, 'backward');
      }
      selectRuleTarget();
      """)
    let selection = """
      (() => {
        const area = document.querySelector('textarea#editor');
        return [area.selectionStart, area.selectionEnd, area.selectionDirection];
      })()
      """
    let before = try await web.evaluateJavaScript(
      selection)
    await refreshMenu(insert, using: menus, in: controller)
    guard controller.validateUserInterfaceItem(rule) else {
      return XCTFail("活动分栏源码的水平分隔线菜单应启用")
    }
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
    let inserted = "---\nname: 中文\n---\n\n标题\n===\n\n---\n\n\n\n正文"
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == inserted
    }
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.source-split-preview h1 + hr + p')?.textContent"
    ) { $0 as? String == "正文" }
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertEqual(try document.data(ofType: type), original)
    XCTAssertEqual(try Data(contentsOf: url), original)
    do {
      _ = try await requestSnapshot(from: controller)
      XCTFail("未提交的草稿不能进入保存快照")
    } catch EditorBridgeError.remote(.editorNotReady, .retry, _) {
      // 草稿仍只在源码编辑区。
    }
    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == raw.replacingOccurrences(of: "\r\n", with: "\n")
    }
    let restored = try await web.evaluateJavaScript(selection)
    XCTAssertEqual(restored as? NSArray, before as? NSArray)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.inkoraRedo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == inserted
    }
    let typed = try await web.evaluateJavaScript("document.execCommand('insertText', false, '续写')")
    XCTAssertEqual(typed as? Bool, true)
    let written = inserted.replacingOccurrences(of: "---\n\n\n\n正文", with: "---\n\n续写\n\n正文")
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == written
    }
    XCTAssertEqual(document.bridgeRevision, 0)
    _ = try await web.evaluateJavaScript("document.querySelector('.source-draft-cancel').click()")
    let canceled = try await requestSnapshot(from: controller)
    XCTAssertEqual(canceled.revision, 0)
    XCTAssertEqual(canceled.text, raw)
    XCTAssertEqual(try Data(contentsOf: url), original)

    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript("selectRuleTarget()")
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(rule))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == inserted
    }
    try await applySourceDraft(in: web)
    let committed = try await requestSnapshot(from: controller)
    let expected = inserted.replacingOccurrences(of: "\n", with: "\r\n")
    XCTAssertEqual(committed.revision, 1)
    XCTAssertEqual(committed.text, expected)
    XCTAssertEqual(try Data(contentsOf: url), original)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let expectedBytes = bom + Data(expected.utf8)
    XCTAssertEqual(try Data(contentsOf: url), expectedBytes)
    XCTAssertFalse(document.isDocumentEdited)
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), expectedBytes)
    reopened.close()
  }

  @MainActor
  func testNativeSourceHorizontalRuleMenuHandlesEmptyBOMAndUnsafeBoundaries() async throws {
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)
    for (raw, snapshotText, expected) in [
      ("", "", "***\n\n"),
      ("\u{FEFF}", "", "***\n\n"),
      ("---\nname: 中文\n---", "---\nname: 中文\n---", "---\nname: 中文\n---\n\n---\n\n"),
      ("甲段\n\n```swift\n还在围栏内", "甲段\n\n```swift\n还在围栏内", nil),
      ("---\nname: 未闭合", "---\nname: 未闭合", nil),
      ("甲段\n\n[ref]: /链接", "甲段\n\n[ref]: /链接", nil),
    ] {
      let document = InkoraDocument()
      try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
      defer { document.close() }
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      controller.loadViewIfNeeded()
      let web = try XCTUnwrap(controller.view as? WKWebView)
      _ = try await waitForJavaScriptValue(in: web, script: "!!document.querySelector('#editor')") {
        $0 as? Bool == true
      }
      try await enterSourceMode(in: web)
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const editor = document.querySelector('textarea#editor');
          editor.focus();
          editor.setSelectionRange(editor.value.length, editor.value.length);
          return editor === document.activeElement;
        })()
        """
      )
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertEqual(controller.validateUserInterfaceItem(rule), expected != nil, raw)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
      if let expected {
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == expected
        }
        let caret = try await web.evaluateJavaScript(
          "document.activeElement.selectionStart === document.activeElement.value.length")
        XCTAssertEqual(caret as? Bool, true, raw)
      } else {
        let draft = try await web.evaluateJavaScript(editorTextScript)
        XCTAssertEqual(draft as? String, snapshotText)
        XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      }
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
    }
  }

  @MainActor
  func testNativeSourceHorizontalRuleMenuRejectsStaleDraftAndInactiveSurfaces() async throws {
    let raw = "甲正文\n\n尾段"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    document.attachSidebarEditor(controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      const area = document.querySelector('textarea#editor');
      const receive = window.darter.receive;
      const dispatchedRules = [];
      let holdRule, heldRule;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        const isRule = command.type === 'executeCommand' && command.command === 'insertHorizontalRule';
        if (isRule) dispatchedRules.push(command);
        if (holdRule === 'execute' && isRule ||
            holdRule === 'query' && command.type === 'queryState' && command.verifyHorizontalRule) {
          holdRule = undefined;
          heldRule = serialized;
        } else receive(serialized);
      };
      function releaseRule() {
        const command = heldRule;
        heldRule = undefined;
        receive(command);
      }
      function setRuleDraft(text) {
        area.value = text;
        area.dispatchEvent(new InputEvent('input', { bubbles: true }));
        area.setSelectionRange(0, 2, 'backward');
      }
      true;
      """)

    func dispatchAndHold(_ phase: String) async throws {
      _ = try await web.evaluateJavaScript("area.focus(); area.setSelectionRange(0, 2, 'backward')")
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(rule))
      _ = try await web.evaluateJavaScript("holdRule = '\(phase)'")
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
      _ = try await waitForJavaScriptValue(in: web, script: "typeof heldRule === 'string'") {
        $0 as? Bool == true
      }
    }

    // The Web command must retain its original binding even after Native has
    // finished the menu query and handed the command to WebKit.
    try await dispatchAndHold("execute")
    let sent = try await web.evaluateJavaScript(
      """
      (() => {
        const { revision, selectionAnchor, selectionHead, sourceDraftBinding } = JSON.parse(heldRule);
        return [revision, selectionAnchor, selectionHead, sourceDraftBinding.viewMode,
          sourceDraftBinding.loadRequestID.length > 0, Number.isSafeInteger(sourceDraftBinding.draftVersion)];
      })()
      """)
    XCTAssertEqual(sent as? NSArray, [0, 2, 0, "split", true, true])
    _ = try await web.evaluateJavaScript("setRuleDraft('乙正文\\n\\n尾段'); releaseRule()")
    let edited = try await web.evaluateJavaScript(editorTextScript)
    XCTAssertEqual(edited as? String, "乙正文\n\n尾段")
    XCTAssertEqual(document.bridgeRevision, 0)

    for (hold, change, restore) in [
      ("query", "setRuleDraft('丙正文\\n\\n尾段')", "setRuleDraft('乙正文\\n\\n尾段')"),
      ("execute", "area.setSelectionRange(0, 2, 'forward')", ""),
      (
        "execute", "document.querySelector('.editor-mode-source').click()",
        "document.querySelector('.editor-mode-split').click()"
      ),
      ("execute", "document.querySelector('.source-split-preview').focus()", ""),
      (
        "execute", "document.querySelector('.search-toggle').click()",
        "document.querySelector('.search-panel-close').click()"
      ),
      (
        "execute",
        "document.querySelector('.analysis-panel-toggle').click(); document.querySelector('.sidebar-search-toggle').click()",
        "document.querySelector('.analysis-panel-toggle').click()"
      ),
      (
        "execute",
        "area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }))",
        "area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));"
      ),
    ] {
      try await dispatchAndHold(hold)
      _ = try await web.evaluateJavaScript("\(change); releaseRule();")
      let draft = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(draft as? String, hold == "query" ? "丙正文\n\n尾段" : "乙正文\n\n尾段", change)
      XCTAssertEqual(document.bridgeRevision, 0, change)
      if !restore.isEmpty { _ = try await web.evaluateJavaScript(restore) }
    }
    let dispatchCount = try await web.evaluateJavaScript("dispatchedRules.length") as? Int
    XCTAssertEqual(dispatchCount, 7, "草稿在验证查询返回前变化时，Native 应止于查询")

    try await Task.sleep(for: .milliseconds(60))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "source-rule-\(UUID()).md")
    try Data(raw.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    document.fileURL = url
    document.refreshFileState()
    try await dispatchAndHold("execute")
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    document.refreshFileState()
    XCTAssertEqual(document.fileState, .readOnly)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(rule))
    _ = try await web.evaluateJavaScript("releaseRule()")
    let readOnly = try await web.evaluateJavaScript(editorTextScript)
    XCTAssertEqual(readOnly as? String, "乙正文\n\n尾段")
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    document.refreshFileState()

    try await dispatchAndHold("query")
    let inactiveWindow = NSWindow(contentViewController: controller)
    defer { inactiveWindow.close() }
    XCTAssertFalse(inactiveWindow.isKeyWindow)
    XCTAssertFalse(controller.validateUserInterfaceItem(rule))
    _ = try await web.evaluateJavaScript("releaseRule()")
    await refreshMenu(insert, using: menus, in: controller)
    let finalCount = try await web.evaluateJavaScript("dispatchedRules.length") as? Int
    XCTAssertEqual(finalCount, 8)
    let inactive = try await web.evaluateJavaScript(editorTextScript)
    XCTAssertEqual(inactive as? String, "乙正文\n\n尾段")
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(document.isDocumentEdited)
  }

  @MainActor
  func testNativeSourceHorizontalRuleMenuCompositionCancellationKeepsWriting() async throws {
    let raw = "正文\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)
    try await enterSourceMode(in: web)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(rule))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
    let inserted = "正文\n\n---\n\n"
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == inserted
    }
    let armed = try await web.evaluateJavaScript(
      """
      const area = document.activeElement;
      area.setSelectionRange(0, 2, 'backward');
      area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      area.setRangeText("ni'hao", 0, 2, 'end');
      area.dispatchEvent(new InputEvent('input', { bubbles: true, isComposing: true }));
      window.darter.prepareMenuCompositionCancellation();
      """)
    XCTAssertEqual(armed as? Bool, true)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(rule))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
    let canceledPreedit = try await web.evaluateJavaScript(
      """
      area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '' }));
      [area.value, area.selectionStart, area.selectionEnd, area.selectionDirection, area === document.activeElement];
      """)
    XCTAssertEqual(canceledPreedit as? NSArray, [inserted, 0, 2, "backward", true])
    try await Task.sleep(for: .milliseconds(60))
    let typed = try await web.evaluateJavaScript(
      """
      area.setSelectionRange(area.value.length, area.value.length);
      document.execCommand('insertText', false, '继续')
      """)
    XCTAssertEqual(typed as? Bool, true)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == inserted + "继续"
    }
    _ = try await web.evaluateJavaScript("document.querySelector('.source-draft-cancel').click()")
    let canceled = try await requestSnapshot(from: controller)
    XCTAssertEqual(canceled.text, raw)
    XCTAssertEqual(canceled.revision, 0)

    try await enterSourceMode(in: web)
    _ = try await web.evaluateJavaScript(
      """
      const next = document.activeElement;
      next.setSelectionRange(next.value.length, next.value.length);
      next.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      document.execCommand('insertText', false, '你好');
      next.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '你好' }));
      """)
    _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
      $0 as? String == raw + "你好"
    }
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(document.isDocumentEdited)
  }

  @MainActor
  func testNativeHorizontalRuleMenuUsesWritableGapBeforeCodeOnlyList() async throws {
    let list = "- ```js\n  x\n  ```\n"
    let raw = "前文\n\n" + list
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    _ = try await web.evaluateJavaScript("document.querySelector('#editor').focus()")
    await refreshMenu(insert, using: menus, in: controller)
    guard controller.validateUserInterfaceItem(rule) else {
      return XCTFail("代码围栏列表前应有可写的分隔线落点")
    }
    let action = try XCTUnwrap(rule.action)
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let inserted = try await requestSnapshot(from: controller)
    XCTAssertEqual(inserted.revision, 1)
    XCTAssertEqual(inserted.text, "前文\n\n---\n\n\n\n" + list)
    let typed = try await web.evaluateJavaScript("document.execCommand('insertText', false, '续写')")
    XCTAssertEqual(typed as? Bool, true)
    let written = try await requestSnapshot(from: controller)
    XCTAssertEqual(written.revision, 2)
    XCTAssertEqual(written.text, "前文\n\n---\n\n续写\n\n" + list)
  }

  @MainActor
  func testNativeHorizontalRuleMenuWritesBeforeAdjacentSyntaxAndPreservesItOnReopen() async throws {
    let type = "net.daringfireball.markdown"
    let samples: [(adjacent: String, tags: [String], firstKey: String, reuse: Bool)] = [
      ("```\n```", ["CODE", "P"], "", false),
      ("-", ["UL", "P"], "", false),
      ("```js\nlet x = 1\n```", ["CODE", "P"], "", false),
      ("<!---->", ["SECTION", "P"], "", false),
      ("~~后文~~", ["P", "P"], " ", false),
      ("~~后文~~", ["P", "P"], "\u{3000}", false),
      ("后文\n---", ["H2", "P"], " ", false),
      ("后文\n---", ["H2", "P"], "\u{3000}", false),
      ("后文", ["P"], " ", true),
      ("后文", ["P"], "\u{3000}", true),
    ]
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)

    for (adjacent, tags, firstKey, reuse) in samples {
      let suffix = adjacent + "\n\n尾段"
      let raw = "前文\n\n" + suffix
      let keys = firstKey.isEmpty ? ["续写"] : [firstKey, "续写"]
      let prefix = "前文\n\n---\n"
      func writtenText(_ count: Int) -> String {
        let written = keys.prefix(count).joined()
        return reuse ? prefix + written + suffix : prefix + "\n" + written + "\n\n" + suffix
      }
      let saved = writtenText(keys.count)
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("rule-\(UUID()).md")
      defer { try? FileManager.default.removeItem(at: url) }
      try Data(raw.utf8).write(to: url)
      var snapshotController: EditorViewController?
      let document = InkoraDocument(snapshotRequester: { completion in
        snapshotController!.requestSnapshot(completion: completion)
      })
      try document.read(from: url, ofType: type)
      document.fileURL = url
      document.fileType = type
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      snapshotController = controller
      controller.loadViewIfNeeded()
      let web = try XCTUnwrap(controller.view as? WKWebView)
      _ = try await waitForSnapshot(from: controller)
      _ = try await web.evaluateJavaScript(
        """
        const editor = document.querySelector('#editor');
        editor.focus();
        const text = editor.querySelector('p').firstChild;
        getSelection().setBaseAndExtent(text, 1, text, 0);
        document.dispatchEvent(new Event('selectionchange'));
        """)

      func checkSnapshot(_ text: String, revision: Int) async throws {
        let snapshot = try await requestSnapshot(from: controller)
        XCTAssertEqual(snapshot.revision, revision, adjacent)
        XCTAssertEqual(Data(snapshot.text.utf8), Data(text.utf8), adjacent)
      }

      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(rule), adjacent)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      var revision = 1
      try await checkSnapshot(writtenText(0), revision: revision)
      for (index, key) in keys.enumerated() {
        let typed = try await web.evaluateJavaScript(
          "document.execCommand('insertText', false, '\(key)')")
        XCTAssertEqual(typed as? Bool, true, adjacent)
        revision += 1
        try await checkSnapshot(writtenText(index + 1), revision: revision)
      }

      for remaining in stride(from: keys.count - 1, through: 0, by: -1) {
        controller.inkoraUndo(nil)
        revision += 1
        try await waitForRevision(revision)
        try await checkSnapshot(writtenText(remaining), revision: revision)
      }
      controller.inkoraUndo(nil)
      revision += 1
      try await waitForEditorCommand(.undo, enabled: false, in: controller)
      try await checkSnapshot(raw, revision: revision)
      let selection = try await web.evaluateJavaScript(
        """
        (() => {
          const selection = getSelection();
          const range = selection.getRangeAt(0);
          return [selection.anchorNode === range.endContainer && selection.anchorOffset === range.endOffset,
            selection.focusNode === range.startContainer && selection.focusOffset === range.startOffset,
            range.cloneContents().textContent];
        })()
        """)
      XCTAssertEqual(selection as? NSArray, [true, true, "前"], adjacent)
      for count in 0...keys.count {
        controller.inkoraRedo(nil)
        revision += 1
        try await waitForRevision(revision)
        try await checkSnapshot(writtenText(count), revision: revision)
      }

      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        document.save(to: url, ofType: type, for: .saveOperation) { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
      }
      XCTAssertEqual(try Data(contentsOf: url), Data(saved.utf8), adjacent)
      document.close()
      let reopened = InkoraDocument()
      defer { reopened.close() }
      try reopened.read(from: url, ofType: type)
      let reopenedController = EditorViewController(
        document: reopened, resourceBundle: Bundle(for: Self.self))
      reopenedController.loadViewIfNeeded()
      let reopenedWeb = try XCTUnwrap(reopenedController.view as? WKWebView)
      XCTAssertEqual(try reopened.data(ofType: type), Data(saved.utf8), adjacent)
      let snapshot = try await waitForSnapshot(from: reopenedController)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(saved.utf8), adjacent)
      let blocks = try await reopenedWeb.evaluateJavaScript(
        """
        [...document.querySelector('#editor').children].map(node =>
          node.matches('pre') || node.querySelector('pre > code') ? 'CODE' : node.tagName)
        """)
      XCTAssertEqual(blocks as? [String], ["P", "HR", "P"] + tags, adjacent)

      func waitForRevision(_ expected: Int) async throws {
        for _ in 0..<50 where document.bridgeRevision < expected {
          try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(document.bridgeRevision, expected, adjacent)
      }
    }
  }

  @MainActor
  func testNativeHorizontalRuleMenuRepeatsAtWritableTailAndUndoesEachInsertion() async throws {
    try await checkRepeatedHorizontalRuleInsertion(
      raw: "", first: "***\n\n", second: "***\n---\n\n", saved: "***\n---\n\n续写")
  }

  @MainActor
  func testNativeHorizontalRuleMenuRepeatsAtWritableParagraphBeforeComment() async throws {
    let suffix = "<!-- 保留 -->\n\n后文"
    try await checkRepeatedHorizontalRuleInsertion(
      raw: "前文\n\n" + suffix, first: "前文\n\n---\n\n\n\n" + suffix,
      second: "前文\n\n---\n---\n\n\n\n" + suffix,
      saved: "前文\n\n---\n---\n\n续写\n\n" + suffix)
  }

  @MainActor
  private func checkRepeatedHorizontalRuleInsertion(
    raw: String, first: String, second: String, saved: String
  ) async throws {
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)
    _ = try await web.evaluateJavaScript("document.querySelector('#editor').focus()")
    for revision in 1...2 {
      await refreshMenu(insert, using: menus, in: controller)
      guard controller.validateUserInterfaceItem(rule) else {
        return XCTFail("已证明的可写落点应允许第 \(revision) 次插入")
      }
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelectorAll('#editor hr').length"
      ) { $0 as? Int == revision }
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.revision, revision)
      XCTAssertEqual(snapshot.text, revision == 1 ? first : second)
    }
    for remaining in [1, 0] {
      controller.inkoraUndo(nil)
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelectorAll('#editor hr').length"
      ) { $0 as? Int == remaining }
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.revision, 4 - remaining)
      XCTAssertEqual(snapshot.text, remaining == 1 ? first : raw)
    }
    for count in 1...2 {
      controller.inkoraRedo(nil)
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelectorAll('#editor hr').length"
      ) { $0 as? Int == count }
    }
    let typed = try await web.evaluateJavaScript("document.execCommand('insertText', false, '续写')")
    XCTAssertEqual(typed as? Bool, true)
    let written = try await requestSnapshot(from: controller)
    XCTAssertEqual(written.revision, 7)
    XCTAssertEqual(written.text, saved)
  }

  @MainActor
  func testNativeHorizontalRuleMenuAddsOnlyRequiredLineEnds() async throws {
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)
    let samples = [
      ("# Title\nBody", "# Title\n---\nBody", "# Title\n---\n续写Body"),
      ("正文\r\n\r\n后文", "正文\r\n\r\n---\r\n后文", "正文\r\n\r\n---\r\n续写后文"),
      ("前文\r\n \n# 下文\n", "前文\r\n \n---\n# 下文\n", "前文\r\n \n---\n# 续写下文\n"),
      ("前文\n \r\n# 下文\r\n", "前文\n \r\n---\r\n# 下文\r\n", "前文\n \r\n---\r\n# 续写下文\r\n"),
    ]
    for (raw, expected, written) in samples {
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      defer { document.close() }
      _ = try await web.evaluateJavaScript("document.querySelector('#editor').focus()")
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(rule))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      let inserted = try await requestSnapshot(from: controller)
      XCTAssertEqual(inserted.revision, 1)
      XCTAssertEqual(Data(inserted.text.utf8), Data(expected.utf8))
      let typed = try await web.evaluateJavaScript(
        "document.execCommand('insertText', false, '续写')")
      XCTAssertEqual(typed as? Bool, true)
      let continued = try await requestSnapshot(from: controller)
      XCTAssertEqual(continued.revision, 2)
      XCTAssertEqual(Data(continued.text.utf8), Data(written.utf8))
    }
  }

  @MainActor
  func testMeasureHorizontalRuleProofAcrossManyBlocks() async throws {
    guard ProcessInfo.processInfo.environment["INKORA_HORIZONTAL_RULE_PROBE"] == "1" else {
      throw XCTSkip("使用显式性能探测")
    }
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let rule = try XCTUnwrap(insert.item(withTitle: "水平分隔线"))
    let action = try XCTUnwrap(rule.action)
    for count in [6_000, 36_000] {
      let paragraphs = (1...count).map { "段落 \($0) text" }.joined(separator: "\n\n")
      let suffix = "```js\na\n```\n\n" + paragraphs
      let raw = "前文\n\n" + suffix
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      defer { document.close() }
      var durations: [Duration] = []
      var enabled = true
      for offset in [0, 1, 2] {
        _ = try await web.evaluateJavaScript(
          """
          document.querySelector('#editor').focus();
          getSelection().collapse(document.querySelector('#editor p').firstChild, \(offset));
          document.dispatchEvent(new Event('selectionchange'));
          """)
        let start = ContinuousClock.now
        await withCheckedContinuation { continuation in
          controller.refreshEditorCommands(verifyHorizontalRule: true) { continuation.resume() }
        }
        durations.append(start.duration(to: .now))
        enabled = controller.validateUserInterfaceItem(rule) && enabled
      }
      print("HORIZONTAL RULE BLOCK PERF \(count) \(raw.utf8.count) bytes: \(durations.sorted()[1])")
      let untouched = try await requestSnapshot(from: controller)
      XCTAssertTrue(Data(untouched.text.utf8) == Data(raw.utf8))
      XCTAssertEqual(untouched.revision, 0)
      guard enabled else { return XCTFail("插入命令未在查询预算内启用") }
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: rule))
      let start = ContinuousClock.now
      while document.bridgeRevision < 1 && start.duration(to: .now) < .seconds(8) {
        try await Task.sleep(for: .milliseconds(50))
      }
      let inserted = try await requestSnapshot(from: controller)
      XCTAssertEqual(inserted.revision, 1)
      XCTAssertTrue(Data(inserted.text.utf8) == Data(("前文\n\n---\n\n\n\n" + suffix).utf8))
    }
  }

  @MainActor
  func testMeasureHorizontalRuleProofAtFencedBlankLines() async throws {
    guard ProcessInfo.processInfo.environment["INKORA_HORIZONTAL_RULE_PROBE"] == "1" else {
      throw XCTSkip("使用显式性能探测")
    }
    try await measureHorizontalRuleProof("before-body", followingSource: "\n\n正文")
    try await measureHorizontalRuleProof("at-eof", followingSource: "")
  }

  @MainActor
  private func measureHorizontalRuleProof(_ label: String, followingSource: String) async throws {
    for lines in [100, 20_000, 60_000] {
      let raw = "```js\nabc\n" + String(repeating: "\n", count: lines) + "```" + followingSource
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      let before = try await requestSnapshot(from: controller)
      var durations: [Duration] = []
      for offset in [0, 1, 2, 3, 0] {
        _ = try await web.evaluateJavaScript(
          """
          document.querySelector('#editor').focus();
          getSelection().collapse(document.querySelector('#editor pre code').firstChild, \(offset));
          document.dispatchEvent(new Event('selectionchange'));
          """)
        let start = ContinuousClock.now
        await withCheckedContinuation { continuation in
          controller.refreshEditorCommands(verifyHorizontalRule: true) { continuation.resume() }
        }
        durations.append(start.duration(to: .now))
        XCTAssertTrue(controller.canPerformEditorCommand(.insertHorizontalRule))
      }
      let median = durations.sorted()[durations.count / 2]
      print("HORIZONTAL RULE PERF \(label) \(lines) blank lines: \(median)")
      let after = try await requestSnapshot(from: controller)
      XCTAssertEqual(after.revision, before.revision)
      XCTAssertTrue(Data(after.text.utf8) == Data(raw.utf8))
      document.close()
    }
  }

  @MainActor
  func testNativeMathMenuRejectsStaleSelectionAndInactiveEditor() async throws {
    try await checkBlockInsertMenuRejectsStaleSelectionAndInactiveEditor(
      title: "数学公式块…", queryFlag: "verifyMathBlock", selector: ".block-math-editor")
  }

  @MainActor
  func testNativeHorizontalRuleMenuRejectsStaleSelectionAndInactiveEditor() async throws {
    try await checkBlockInsertMenuRejectsStaleSelectionAndInactiveEditor(
      title: "水平分隔线", queryFlag: "verifyHorizontalRule", selector: "hr")
  }

  @MainActor
  func testNativeMermaidMenuRejectsStaleSelectionAndInactiveEditor() async throws {
    try await checkBlockInsertMenuRejectsStaleSelectionAndInactiveEditor(
      title: "Mermaid 图表", queryFlag: "verifyMermaid", selector: ".is-mermaid")
  }

  @MainActor
  private func checkBlockInsertMenuRejectsStaleSelectionAndInactiveEditor(
    title: String, queryFlag: String, selector: String
  ) async throws {
    let raw = "# 甲标题\r\n\r\n乙正文\r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    document.attachSidebarEditor(controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: title))
    let action = try XCTUnwrap(item.action)
    _ = try await web.evaluateJavaScript(
      """
      window.selectBeforeBlock = (selector, anchor, head) => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const text = editor.querySelector(selector).firstChild;
        getSelection().setBaseAndExtent(text, anchor, text, head);
        document.dispatchEvent(new Event('selectionchange'));
      };
      const receive = window.darter.receive;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (window.holdNextBlockQuery && command.type === 'queryState' && command.\(queryFlag)) {
          window.holdNextBlockQuery = false;
          window.heldBlockQuery = serialized;
        } else receive(serialized);
      };
      window.releaseBlockQuery = () => {
        const query = window.heldBlockQuery;
        delete window.heldBlockQuery;
        receive(query);
      };
      selectBeforeBlock('p', 2, 0);
      """)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    _ = try await web.evaluateJavaScript("window.holdNextBlockQuery = true")
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await waitForJavaScriptValue(
      in: web, script: "typeof window.heldBlockQuery === 'string'"
    ) {
      $0 as? Bool == true
    }
    _ = try await web.evaluateJavaScript("selectBeforeBlock('p', 0, 2); releaseBlockQuery()")
    await refreshMenu(insert, using: menus, in: controller)
    let closed = "!document.querySelector('\(selector)')"
    var unchanged = try await web.evaluateJavaScript(closed)
    XCTAssertEqual(unchanged as? Bool, true)

    _ = try await web.evaluateJavaScript("document.querySelector('.search-toggle').click()")
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.search-panel-close').click(); selectBeforeBlock('h1', 1, 0)")
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))

    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "block-insert-read-only-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(raw.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    document.fileURL = url
    document.refreshFileState()
    XCTAssertEqual(document.fileState, .readOnly)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    unchanged = try await web.evaluateJavaScript(closed)
    XCTAssertEqual(unchanged as? Bool, true)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    document.refreshFileState()
    XCTAssertEqual(document.fileState, .current)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))

    let window = NSWindow(contentViewController: controller)
    defer { window.close() }
    XCTAssertTrue(controller.view.window === window)
    XCTAssertFalse(window.isKeyWindow)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    unchanged = try await web.evaluateJavaScript(closed)
    XCTAssertEqual(unchanged as? Bool, true)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertFalse(document.isDocumentEdited)
  }

  @MainActor
  func testNativeMathDraftCannotCommitAfterFileBecomesReadOnly() async throws {
    let type = "net.daringfireball.markdown"
    let raw = "正文\r\n\r\n$$\r\nx\r\n$$\r\n"
    for action in ["删除", "完成"] {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "math-permissions-\(UUID()).md")
      defer { try? FileManager.default.removeItem(at: url) }
      try Data(raw.utf8).write(to: url)
      let document = InkoraDocument()
      try document.read(from: url, ofType: type)
      document.fileURL = url
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      document.attachSidebarEditor(controller)
      controller.loadViewIfNeeded()
      let web = try XCTUnwrap(controller.view as? WKWebView)
      _ = try await waitForSnapshot(from: controller)
      if action == "删除" {
        _ = try await web.evaluateJavaScript(
          "document.querySelector('button[aria-label=\"编辑块公式\"]').click()")
      } else {
        let mainMenu = NSMenu()
        let menus = EditorCommandMenus()
        menus.install(in: mainMenu, editMenu: NSMenu())
        let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
        let math = try XCTUnwrap(insert.item(withTitle: "数学公式块…"))
        await refreshMenu(insert, using: menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(math))
        controller.inkoraEditorAction(math)
      }
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.activeElement.matches('.block-math-editor textarea')"
      ) { $0 as? Bool == true }
      _ = try await web.evaluateJavaScript(
        """
        document.activeElement.value = 'x^2';
        document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
        """)
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
      document.refreshFileState()
      XCTAssertEqual(document.fileState, .readOnly)
      _ = try await web.evaluateJavaScript(
        """
        [...document.querySelectorAll('.block-math-editor button')]
          .find(button => button.textContent === '\(action)').click()
        """)
      _ = try await web.evaluateJavaScript(
        "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key:'Escape', bubbles:true }))"
      )
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.text, raw, action)
      XCTAssertEqual(snapshot.revision, 0, action)
      XCTAssertFalse(document.isDocumentEdited, action)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo), action)
      XCTAssertFalse(controller.canPerformEditorCommand(.redo), action)
      XCTAssertEqual(try Data(contentsOf: url), Data(raw.utf8))
      document.close()
    }
  }

  @MainActor
  func testNativeReadOnlyMathDraftCanSaveAsWithoutOverwritingOriginal() async throws {
    let raw = "正文\r\n\r\n$$\r\nx\r\n$$\r\n"
    let expected = "正文\r\n\r\n$$\r\nx^2\r\n$$\r\n"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let type = "net.daringfireball.markdown"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("原稿.md")
    let output = root.appendingPathComponent("副本.md")
    try (bom + Data(raw.utf8)).write(to: input)
    let document = InkoraDocument()
    try document.read(from: input, ofType: type)
    document.fileURL = input
    document.fileType = type
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    defer { document.close() }
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('button[aria-label="编辑块公式"]').click();
      document.activeElement.value = 'x^2';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: input.path)
    document.refreshFileState()
    XCTAssertEqual(document.fileState, .readOnly)
    let closeError: Error? = await withCheckedContinuation { continuation in
      document.prepareForClose { continuation.resume(returning: $0) }
    }
    XCTAssertNotNil(closeError)
    XCTAssertEqual(document.bridgeRevision, 0)
    let draft = try await web.evaluateJavaScript(
      "document.querySelector('.block-math-editor textarea').value")
    XCTAssertEqual(draft as? String, "x^2")

    func saveAs(_ url: URL) async -> Error? {
      await withCheckedContinuation { continuation in
        document.save(to: url, ofType: type, for: .saveAsOperation) {
          continuation.resume(returning: $0)
        }
      }
    }
    let originalError = await saveAs(input)
    XCTAssertNotNil(originalError)
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertEqual(try Data(contentsOf: input), bom + Data(raw.utf8))
    let copyError = await saveAs(output)
    XCTAssertNil(copyError)
    guard copyError == nil else { return }
    XCTAssertEqual(try Data(contentsOf: output), bom + Data(expected.utf8))
    XCTAssertEqual(try Data(contentsOf: input), bom + Data(raw.utf8))
    XCTAssertEqual(document.fileURL, output)
    XCTAssertEqual(document.fileState, .current)
    let persisted = try await requestSnapshot(from: controller)
    XCTAssertEqual(persisted.revision, 1)
    XCTAssertFalse(document.isDocumentEdited)
    XCTAssertEqual(document.bridgeRevision, 1)

    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('button[aria-label="编辑块公式"]').click();
      document.activeElement.value = 'x^3';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      document.querySelector('.block-math-editor button').click();
      """)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, "正文\r\n\r\n$$\r\nx^3\r\n$$\r\n")
    XCTAssertEqual(snapshot.revision, 2)
    XCTAssertTrue(document.isDocumentEdited)
  }

  @MainActor
  func testNativeMathSaveAsUsesDistinctDestinationAcrossDiskStates() async throws {
    let raw = "正文\r\n\r\n$$\r\nx\r\n$$\r\n"
    let expected = "正文\r\n\r\n$$\r\nx^2\r\n$$\r\n"
    let type = "net.daringfireball.markdown"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for scenario in ["writable", "without-notice", "external-change"] {
      let input = root.appendingPathComponent(scenario + ".md")
      let output = root.appendingPathComponent(scenario + "-copy.md")
      try Data(raw.utf8).write(to: input)
      let document = InkoraDocument()
      try document.read(from: input, ofType: type)
      document.fileURL = input
      document.fileType = type
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      document.attachSidebarEditor(controller)
      controller.loadViewIfNeeded()
      defer { document.close() }
      let web = try XCTUnwrap(controller.view as? WKWebView)
      _ = try await waitForSnapshot(from: controller)
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('button[aria-label="编辑块公式"]').click();
        document.activeElement.value = 'x^2';
        document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
        """)
      let diskText = scenario == "external-change" ? "外部修改\r\n" + raw : raw
      if scenario == "external-change" { try Data(diskText.utf8).write(to: input) }
      if scenario != "writable" {
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: input.path)
      }
      if scenario == "external-change" { document.refreshFileState() }
      XCTAssertEqual(document.fileState, scenario == "external-change" ? .externalChange : .current)
      let error: Error? = await withCheckedContinuation { continuation in
        document.save(to: output, ofType: type, for: .saveAsOperation) {
          continuation.resume(returning: $0)
        }
      }
      XCTAssertNil(error, scenario)
      XCTAssertEqual(try Data(contentsOf: input), Data(diskText.utf8), scenario)
      if error == nil {
        XCTAssertEqual(try Data(contentsOf: output), Data(expected.utf8), scenario)
        let snapshot = try await requestSnapshot(from: controller)
        XCTAssertEqual(snapshot.text, expected, scenario)
        XCTAssertEqual(snapshot.revision, 1, scenario)
      }
    }
  }

  @MainActor
  func testNativeMathSaveAsCancellationAndWriteFailureKeepLiveDraft() async throws {
    let raw = "正文\n\n$$\nx\n$$\n"
    let type = "net.daringfireball.markdown"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for cancelPreparation in [true, false] {
      let input = root.appendingPathComponent("original-\(cancelPreparation).md")
      let output = root.appendingPathComponent("copy-\(cancelPreparation).md")
      try Data(raw.utf8).write(to: input)
      let document = InkoraDocument(
        snapshotRequester: { $0(.failure(EditorBridgeError.editorUnavailable)) },
        dataWriter: MathSaveFailingWriter())
      try document.read(from: input, ofType: type)
      document.fileURL = input
      document.fileType = type
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      document.attachSidebarEditor(controller)
      controller.loadViewIfNeeded()
      defer { document.close() }
      let web = try XCTUnwrap(controller.view as? WKWebView)
      _ = try await waitForSnapshot(from: controller)
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('button[aria-label="编辑块公式"]').click();
        window.originalFormulaArea = document.activeElement;
        window.originalFormulaArea.value = 'x^2';
        window.originalFormulaArea.dispatchEvent(new InputEvent('input', { bubbles: true }));
        window.originalFormulaArea.setSelectionRange(1, 3, 'backward');
        """)
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: input.path)
      document.refreshFileState()
      XCTAssertEqual(document.fileState, .readOnly)
      var receivedCandidate = false
      document.configureImageSavePreparer { _, snapshot, completion in
        receivedCandidate = true
        XCTAssertEqual(snapshot.text, "正文\n\n$$\nx^2\n$$\n")
        XCTAssertEqual(snapshot.revision, 0)
        completion(cancelPreparation ? .failure(CocoaError(.userCancelled)) : .success(nil))
      }
      let error: Error? = await withCheckedContinuation { continuation in
        document.save(to: output, ofType: type, for: .saveAsOperation) {
          continuation.resume(returning: $0)
        }
      }
      XCTAssertNotNil(error)
      XCTAssertTrue(receivedCandidate)
      XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
      XCTAssertEqual(try Data(contentsOf: input), Data(raw.utf8))
      XCTAssertEqual(document.text, raw)
      XCTAssertEqual(document.bridgeRevision, 0)
      XCTAssertFalse(document.isDocumentEdited)
      let focus = try await web.evaluateJavaScript(
        """
        (() => {
          const area = window.originalFormulaArea;
          return document.activeElement === area && area.isConnected && area.value === 'x^2' &&
            area.selectionStart === 1 && area.selectionEnd === 3 && area.selectionDirection === 'backward';
        })()
        """)
      XCTAssertEqual(focus as? Bool, true)
      _ = try await web.evaluateJavaScript(
        "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', bubbles:true}))"
      )
      let unchanged = try await requestSnapshot(from: controller)
      XCTAssertEqual(unchanged.text, raw)
      XCTAssertEqual(unchanged.revision, 0)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      XCTAssertFalse(controller.canPerformEditorCommand(.redo))
    }
  }

  @MainActor
  func testNativeMathSaveAsRevalidatesDraftAfterPreparationAndCanRetry() async throws {
    let raw = "正文\n\n$$\nx\n$$\n"
    let type = "net.daringfireball.markdown"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("原稿.md")
    let output = root.appendingPathComponent("副本.md")
    try Data(raw.utf8).write(to: input)
    let document = InkoraDocument()
    try document.read(from: input, ofType: type)
    document.fileURL = input
    document.fileType = type
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    defer { document.close() }
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    _ = try await web.evaluateJavaScript(
      "document.querySelector('button[aria-label=\"编辑块公式\"]').click()")
    func change(_ formula: String) async throws {
      _ = try await web.evaluateJavaScript(
        """
        document.activeElement.value = '\(formula)';
        document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
        """)
    }
    try await change("x^2")
    var finishPreparation: ((Result<DocumentImageSavePreparation?, Error>) -> Void)?
    let prepared = expectation(description: "pause save preparation")
    document.configureImageSavePreparer { _, snapshot, completion in
      XCTAssertEqual(snapshot.text, "正文\n\n$$\nx^2\n$$\n")
      finishPreparation = completion
      prepared.fulfill()
    }
    var saveError: Error?
    let rejected = expectation(description: "reject stale formula candidate")
    document.save(to: output, ofType: type, for: .saveAsOperation) { error in
      saveError = error
      rejected.fulfill()
    }
    await fulfillment(of: [prepared], timeout: 5)
    let finish = try XCTUnwrap(finishPreparation)
    try await change("x^3")
    finish(.success(nil))
    await fulfillment(of: [rejected], timeout: 5)
    XCTAssertNotNil(saveError)
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    let draft = try await web.evaluateJavaScript(
      "document.querySelector('.block-math-editor textarea').value")
    XCTAssertEqual(draft as? String, "x^3")

    document.configureImageSavePreparer(nil)
    let retryError: Error? = await withCheckedContinuation { continuation in
      document.save(to: output, ofType: type, for: .saveAsOperation) {
        continuation.resume(returning: $0)
      }
    }
    XCTAssertNil(retryError)
    guard retryError == nil else { return }
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, "正文\n\n$$\nx^3\n$$\n")
    XCTAssertEqual(snapshot.revision, 1)
    XCTAssertEqual(try Data(contentsOf: output), Data(snapshot.text.utf8))
    XCTAssertEqual(try Data(contentsOf: input), Data(raw.utf8))
  }

  @MainActor
  func testNativeMathSaveAsStaleReceiptKeepsOriginalPathAndWrittenCopy() async throws {
    let raw = "正文\n\n$$\nx\n$$\n"
    let written = "正文\n\n$$\nx^2\n$$\n"
    let type = "net.daringfireball.markdown"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("Original.md")
    let output = root.appendingPathComponent("Copy.md")
    let retry = root.appendingPathComponent("Retry.md")
    try Data(raw.utf8).write(to: input)
    let document = InkoraDocument()
    try document.read(from: input, ofType: type)
    document.fileURL = input
    document.fileType = type
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self), requestTimeout: .seconds(1))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    defer { document.close() }
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    _ = try await web.evaluateJavaScript(
      """
      const receive = window.darter.receive;
      window.holdMathReceipt = true;
      window.darter.receive = serialized => {
        const message = JSON.parse(serialized);
        if (window.holdMathReceipt && message.type === 'markSaved' && message.blockMathSaveAsReceipt) {
          window.holdMathReceipt = false;
          window.heldMathReceipt = serialized;
        } else receive(serialized);
      };
      window.changeFormula = value => {
        document.activeElement.value = value;
        document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      };
      document.querySelector('button[aria-label="编辑块公式"]').click();
      changeFormula('x^2');
      """)
    var saveError: Error?
    let finished = expectation(description: "math copy receipt resolved")
    document.save(to: output, ofType: type, for: .saveAsOperation) { error in
      saveError = error
      finished.fulfill()
    }
    _ = try await waitForJavaScriptValue(in: web, script: "!!window.heldMathReceipt") {
      $0 as? Bool == true
    }
    XCTAssertEqual(try Data(contentsOf: output), Data(written.utf8))
    XCTAssertEqual(document.fileURL, input)
    _ = try await web.evaluateJavaScript(
      """
      changeFormula('x^3');
      window.staleMathReceipt = window.heldMathReceipt;
      window.darter.receive(window.heldMathReceipt);
      window.darter.receive(window.heldMathReceipt);
      """)
    await fulfillment(of: [finished], timeout: 5)
    XCTAssertNotNil(saveError)
    XCTAssertEqual(document.fileURL, input)
    XCTAssertEqual(document.bridgeRevision, 0)
    let draft = try await web.evaluateJavaScript(
      "document.querySelector('.block-math-editor textarea').value")
    XCTAssertEqual(draft as? String, "x^3")
    _ = try await web.evaluateJavaScript(
      "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', bubbles:true}))"
    )
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)

    func save(_ url: URL, _ operation: NSDocument.SaveOperationType) async -> Error? {
      await withCheckedContinuation { continuation in
        document.save(to: url, ofType: type, for: operation) { continuation.resume(returning: $0) }
      }
    }
    let regularError = await save(input, .saveOperation)
    XCTAssertNil(regularError)
    XCTAssertEqual(try Data(contentsOf: output), Data(written.utf8))
    _ = try await web.evaluateJavaScript(
      "document.querySelector('button[aria-label=\"编辑块公式\"]').click(); changeFormula('x^3')")
    _ = try await web.evaluateJavaScript(
      "window.holdMathReceipt = true; delete window.heldMathReceipt; true")
    let retried = expectation(description: "late valid retry receipt")
    var retryFinished = false
    var retryError: Error?
    document.save(to: retry, ofType: type, for: .saveAsOperation) { error in
      retryError = error
      retryFinished = true
      retried.fulfill()
    }
    _ = try await waitForJavaScriptValue(in: web, script: "!!window.heldMathReceipt") {
      $0 as? Bool == true
    }
    try await Task.sleep(for: .milliseconds(1200))
    XCTAssertFalse(retryFinished)
    XCTAssertEqual(document.fileURL, input)
    XCTAssertEqual(document.bridgeRevision, 0)
    _ = try await web.evaluateJavaScript("window.darter.receive(window.heldMathReceipt); true")
    await fulfillment(of: [retried], timeout: 5)
    XCTAssertNil(retryError)
    guard retryError == nil else { return }
    XCTAssertEqual(document.fileURL, retry)
    XCTAssertEqual(try Data(contentsOf: output), Data(written.utf8))
    XCTAssertEqual(try Data(contentsOf: input), Data(raw.utf8))
    _ = try await web.evaluateJavaScript(
      "window.darter.receive(window.staleMathReceipt); window.darter.receive(window.heldMathReceipt); true"
    )
    let retriedSnapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(retriedSnapshot.text, "正文\n\n$$\nx^3\n$$\n")
    XCTAssertEqual(retriedSnapshot.revision, 1)
    XCTAssertFalse(document.isDocumentEdited)
    let adoptedSaveError = await save(retry, .saveOperation)
    XCTAssertNil(adoptedSaveError)
    XCTAssertEqual(try Data(contentsOf: retry), Data(retriedSnapshot.text.utf8))
  }

  @MainActor
  func testNativeMathSaveAsRejectsChangedCopyBeforeAdopting() async throws {
    try await verifyMathSaveAsRejectsChangedCopy(duringVerification: true)
  }

  @MainActor
  func testNativeMathSaveAsRejectsChangedCopyDuringFinalCommit() async throws {
    try await verifyMathSaveAsRejectsChangedCopy(duringVerification: false)
  }

  @MainActor
  private func verifyMathSaveAsRejectsChangedCopy(duringVerification: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("Original.md")
    let raw = "正文\n\n$$\nx\n$$\n"
    let expected = "正文\n\n$$\nx^2\n$$\n"
    let type = "net.daringfireball.markdown"
    try Data(raw.utf8).write(to: input)
    let document = InkoraDocument()
    defer { document.close() }
    try document.read(from: input, ofType: type)
    document.fileURL = input
    document.fileType = type
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self), requestTimeout: .seconds(1))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    _ = try await web.evaluateJavaScript(
      """
      const receive = window.darter.receive;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (window.holdNextCopyReceipt && command.type === 'markSaved' && command.blockMathSaveAsReceipt &&
            (command.verifyBlockMathSaveAs === true) === \(duringVerification)) {
          window.heldCopyReceipt = serialized;
          window.holdNextCopyReceipt = false;
        } else receive(serialized);
      };
      document.querySelector('button[aria-label="编辑块公式"]').click();
      document.activeElement.value = 'x^2';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    let mutations: [(String, (URL) throws -> Data?)] = [
      (
        "deleted",
        { url in
          try FileManager.default.removeItem(at: url)
          return nil
        }
      ),
      (
        "edited",
        { url in
          let bytes = Data("外部内容".utf8)
          try bytes.write(to: url)
          return bytes
        }
      ),
      (
        "replaced",
        { url in
          let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
          let bytes = try Data(contentsOf: url)
          try bytes.write(to: url, options: .atomic)
          try FileManager.default.setAttributes(
            [.modificationDate: try XCTUnwrap(values.contentModificationDate)],
            ofItemAtPath: url.path)
          return bytes
        }
      ),
    ]
    for (name, mutate) in mutations {
      let output = directory.appendingPathComponent("\(name).md")
      _ = try await web.evaluateJavaScript(
        "window.holdNextCopyReceipt = true; delete window.heldCopyReceipt; true")
      let completed = expectation(description: "settled \(name) receipt")
      var saveError: Error?
      document.save(to: output, ofType: type, for: .saveAsOperation) { error in
        saveError = error
        completed.fulfill()
      }
      _ = try await waitForJavaScriptValue(in: web, script: "!!window.heldCopyReceipt") {
        $0 as? Bool == true
      }
      XCTAssertEqual(try Data(contentsOf: output), Data(expected.utf8))
      let remainingBytes = try mutate(output)
      _ = try await web.evaluateJavaScript("window.darter.receive(window.heldCopyReceipt); true")
      await fulfillment(of: [completed], timeout: 5)
      XCTAssertNotNil(saveError, name)
      XCTAssertEqual(document.fileURL, input, name)
      XCTAssertEqual(document.bridgeRevision, 0, name)
      let draft = try await web.evaluateJavaScript(
        "document.activeElement.matches('.block-math-editor textarea') && document.activeElement.value"
      )
      XCTAssertEqual(draft as? String, "x^2", name)
      XCTAssertEqual(try Data(contentsOf: input), Data(raw.utf8))
      XCTAssertEqual(try? Data(contentsOf: output), remainingBytes, name)
      guard saveError != nil, document.fileURL == input, draft as? String == "x^2" else { return }
      _ = try await web.evaluateJavaScript("window.darter.receive(window.heldCopyReceipt); true")
    }
    _ = try await web.evaluateJavaScript(
      "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', bubbles:true}))"
    )
    _ = try await waitForJavaScriptValue(
      in: web,
      script:
        "!document.querySelector('.block-math-editor') && document.activeElement.id === 'editor'"
    ) { $0 as? Bool == true }
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertFalse(document.isDocumentEdited)
    let ordinaryError: Error? = await withCheckedContinuation { continuation in
      document.save(to: input, ofType: type, for: .saveOperation) {
        continuation.resume(returning: $0)
      }
    }
    XCTAssertNil(ordinaryError)
    XCTAssertEqual(try Data(contentsOf: input), Data(raw.utf8))
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('button[aria-label="编辑块公式"]').click();
      document.activeElement.value = 'x^3';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    let retry = directory.appendingPathComponent("Retry.md")
    _ = try await web.evaluateJavaScript(
      "window.holdNextCopyReceipt = true; delete window.heldCopyReceipt; true")
    let completed = expectation(description: "settled valid retry")
    var retried: Error?
    var retryFinished = false
    document.save(to: retry, ofType: type, for: .saveAsOperation) { error in
      retried = error
      retryFinished = true
      completed.fulfill()
    }
    _ = try await waitForJavaScriptValue(in: web, script: "!!window.heldCopyReceipt") {
      $0 as? Bool == true
    }
    try await Task.sleep(for: .milliseconds(1200))
    XCTAssertFalse(retryFinished)
    XCTAssertEqual(document.fileURL, input)
    _ = try await web.evaluateJavaScript("window.darter.receive(window.heldCopyReceipt); true")
    await fulfillment(of: [completed], timeout: 5)
    XCTAssertNil(retried)
    XCTAssertEqual(document.fileURL, retry)
    XCTAssertEqual(document.bridgeRevision, 1)
    XCTAssertEqual(try Data(contentsOf: input), Data(raw.utf8))
    XCTAssertEqual(
      try Data(contentsOf: retry), Data(expected.replacingOccurrences(of: "x^2", with: "x^3").utf8))
  }

  @MainActor
  func testNativeMathSaveAsPreservesManagedAndRelativeImageOwnership() async throws {
    try await verifyMathSaveAsImages(collides: false)
  }

  @MainActor
  func testNativeMathSaveAsAllocatesAroundMigratedImage() async throws {
    try await verifyMathSaveAsImages(collides: true)
  }

  @MainActor
  func testNativeMathSaveAsAllocatesAroundMigratedImageDirectory() async throws {
    try await verifyMathSaveAsImages(collides: true, directoryCollision: true)
  }

  @MainActor
  func testNativeMathSaveAsReachesOlderUnauditableSourceHistory() async throws {
    try await verifyMathSaveAsImages(collides: false, olderSource: .separateSetext)
  }

  @MainActor
  func testNativeMathSaveAsRestoresSharedReferenceBesideDirectLink() async throws {
    try await verifyMathSaveAsImages(collides: false, olderSource: .sharedReference)
  }

  @MainActor
  func testNativeMathSaveAsRestoresImageInsideIndentedSetext() async throws {
    try await verifyMathSaveAsImages(collides: false, olderSource: .imageInSetext)
  }

  @MainActor
  func testNativeMathSaveAsRestoresImageInSetextWithTrailingTab() async throws {
    try await verifyMathSaveAsImages(collides: false, olderSource: .imageInSetextWithTab)
  }

  @MainActor
  func testNativeMathSaveAsRestoresImageInATXWithTrailingTab() async throws {
    try await verifyMathSaveAsImages(collides: false, olderSource: .imageInATXWithTab)
  }

  private enum OlderMathImageSource {
    case separateSetext, sharedReference, imageInSetext, imageInSetextWithTab, imageInATXWithTab

    func applying(to raw: String, assetURI: String, currentURI: String) -> String {
      let image = "![managed](\(currentURI))"
      switch self {
      case .separateSetext:
        return "  a\n===\n\n" + raw
      case .sharedReference:
        return raw.replacingOccurrences(
          of: image, with: "![图][asset] [下载][asset][直链](\(assetURI))\n\n[asset]: <\(currentURI)>")
      case .imageInSetext:
        return raw.replacingOccurrences(of: image, with: "  \(image)\n===")
      case .imageInSetextWithTab:
        return raw.replacingOccurrences(of: image, with: "  \(image)\t\n===")
      case .imageInATXWithTab:
        return raw.replacingOccurrences(of: image, with: "## \(image)\t")
      }
    }
  }

  @MainActor
  private func verifyMathSaveAsImages(
    collides: Bool, directoryCollision: Bool = false, olderSource: OlderMathImageSource? = nil
  ) async throws {
    let png = Data(
      base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )!
    let existingPNG = Data(
      base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAADUlEQVR4nGP4zwAE/wEHAAH/4iOeWQAAAABJRU5ErkJggg=="
    )!
    let type = "net.daringfireball.markdown"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = root.appendingPathComponent("Source")
    let target = root.appendingPathComponent("Dest")
    for dir in [source, target] {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: root) }
    let input = source.appendingPathComponent("Original.md")
    let output = target.appendingPathComponent("Copy.md")
    let existingURI =
      if directoryCollision { "Copy.assets/managed.png/nested.png" } else {
        collides ? "Copy.assets/managed.png" : "relative.png"
      }
    let managedURI = collides ? "Copy.assets/managed-2.png" : "Copy.assets/managed.png"
    let originalImage = source.appendingPathComponent(existingURI)
    let migratedImage = target.appendingPathComponent(existingURI)
    let savedManagedImage = target.appendingPathComponent(managedURI)
    try FileManager.default.createDirectory(
      at: originalImage.deletingLastPathComponent(), withIntermediateDirectories: true)
    try existingPNG.write(to: originalImage)
    let writer = RetryableMathSaveWriter()
    let document = InkoraDocument(
      snapshotRequester: { $0(.failure(EditorBridgeError.editorUnavailable)) }, dataWriter: writer)
    let recovery = RecoveryStore(directory: root.appendingPathComponent("Recovery"))
    document.configureRecovery(store: recovery)
    let asset = try document.importPastedPNG(
      png, preferredName: "managed.png", authorizedDirectory: nil)
    try document.localImages().markInsertionAccepted(assetID: asset.id)
    let body = "正文\n\n"
    let normalizedLinks =
      collides
      ? ""
      : """


      <https://example.com/Caf%C3%A9> <https://xn--fsqu00a.xn--0zwm56d/path>

      """
    let raw =
      body + "$$\nx\n$$\n\n![managed](\(asset.markdownURI))\n\n![relative](\(existingURI))\n"
      + normalizedLinks
    let diskRaw = body + "$$\nx\n$$\n\n![relative](\(existingURI))\n" + normalizedLinks
    try Data(diskRaw.utf8).write(to: input)
    try document.read(from: input, ofType: type)
    try document.read(from: Data(raw.utf8), ofType: type)
    document.fileURL = input
    document.fileType = type
    var cancelAuthorization = true
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self),
      imageSaveDirectoryAuthorizer: { url, role, access, completion in
        guard !cancelAuthorization else {
          completion(nil)
          return
        }
        let directory = url.deletingLastPathComponent()
        do {
          try document.rememberImageDirectory(directory, for: url, role: role, access: access)
          completion(directory)
        } catch {
          XCTFail("Could not retain fixture directory grant: \(error)")
          completion(nil)
        }
      })
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    defer { document.close() }
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let priorRevision = olderSource == nil ? 0 : 2
    if let olderSource {
      let olderText = olderSource.applying(
        to: raw, assetURI: asset.markdownURI, currentURI: asset.markdownURI)
      try await enterSourceMode(in: web)
      try await replaceSourceDraft(in: web, with: olderText)
      try await applySourceDraft(in: web)
      let older = try await requestSnapshot(from: controller)
      XCTAssertEqual(older.text, olderText)
      try await replaceSourceDraft(in: web, with: raw)
      try await applySourceDraft(in: web)
      let latest = try await requestSnapshot(from: controller)
      XCTAssertEqual(latest.revision, priorRevision)
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-visual').click()")
    }
    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const text = editor.querySelector('p').firstChild;
        getSelection().setBaseAndExtent(text, 2, text, 0);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('button[aria-label="编辑块公式"]').click();
      document.activeElement.value = 'x^2';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: input.path)
    document.refreshFileState()

    func saveCopy() async -> Error? {
      await withCheckedContinuation { continuation in
        document.save(to: output, ofType: type, for: .saveAsOperation) {
          continuation.resume(returning: $0)
        }
      }
    }
    let canceled = await saveCopy()
    XCTAssertNotNil(canceled)
    XCTAssertEqual(document.bridgeRevision, priorRevision)
    XCTAssertEqual(try Data(contentsOf: asset.storageURL), png)
    XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: savedManagedImage.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: migratedImage.path))

    cancelAuthorization = false
    let failedWrite = await saveCopy()
    XCTAssertNotNil(failedWrite)
    XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    XCTAssertEqual(document.bridgeRevision, priorRevision)
    XCTAssertEqual(try Data(contentsOf: asset.storageURL), png)
    XCTAssertEqual(try Data(contentsOf: input), Data(diskRaw.utf8))
    XCTAssertEqual(try Data(contentsOf: originalImage), existingPNG)
    XCTAssertEqual(try Data(contentsOf: savedManagedImage), png)
    XCTAssertEqual(try Data(contentsOf: migratedImage), existingPNG)
    let draftAfterFailure = try await web.evaluateJavaScript(
      "document.querySelector('.block-math-editor textarea').value")
    XCTAssertEqual(draftAfterFailure as? String, "x^2")
    writer.allowWrites()

    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: input.path)
    let externallyModified = "外部修改\n" + diskRaw
    try Data(externallyModified.utf8).write(to: input)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: input.path)
    document.refreshFileState()
    XCTAssertEqual(document.fileState, .externalChange)
    let saved = await saveCopy()
    XCTAssertNil(saved)
    guard saved == nil else { return }
    let expected =
      body + "$$\nx^2\n$$\n\n![managed](\(managedURI))\n\n![relative](\(existingURI))\n"
      + normalizedLinks
    XCTAssertEqual(try Data(contentsOf: output), Data(expected.utf8))
    XCTAssertEqual(try Data(contentsOf: input), Data(externallyModified.utf8))
    XCTAssertEqual(try Data(contentsOf: originalImage), existingPNG)
    XCTAssertEqual(try Data(contentsOf: migratedImage), existingPNG)
    XCTAssertEqual(try Data(contentsOf: savedManagedImage), png)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, expected)
    XCTAssertEqual(snapshot.revision, priorRevision + 1)
    XCTAssertEqual(
      try snapshot.requireImageOwnership().imageURIs, [managedURI, existingURI])
    func verifyImageRendering(in web: WKWebView) async throws {
      _ = try await waitForJavaScriptValue(
        in: web,
        script: """
          (() => {
            const imgs = [...document.querySelectorAll('#editor .image-node img')];
            return imgs.length === 2 && imgs[0].naturalWidth === 1 && imgs[1].naturalWidth === 2;
          })()
          """
      ) { $0 as? Bool == true }
    }
    try await verifyImageRendering(in: web)
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('button[aria-label="编辑块公式"]').click();
      document.activeElement.value = 'x^3';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      document.querySelector('.block-math-editor button').click();
      """)
    let continued = try await requestSnapshot(from: controller)
    XCTAssertEqual(continued.revision, priorRevision + 2)
    XCTAssertEqual(continued.text, expected.replacingOccurrences(of: "x^2", with: "x^3"))

    func saveCurrent() async -> Error? {
      await withCheckedContinuation { continuation in
        document.save(to: output, ofType: type, for: .saveOperation) {
          continuation.resume(returning: $0)
        }
      }
    }
    if collides {
      let savedAfterEdit = await saveCurrent()
      XCTAssertNil(savedAfterEdit)
      XCTAssertEqual(try Data(contentsOf: output), Data(continued.text.utf8))
      XCTAssertEqual(try Data(contentsOf: savedManagedImage), png)
      XCTAssertEqual(try Data(contentsOf: migratedImage), existingPNG)
      return
    }

    func waitForHistoryRevision(_ revision: Int) async throws {
      for _ in 0..<40 {
        if document.bridgeRevision >= revision { return }
        try await Task.sleep(for: .milliseconds(50))
      }
      throw EditorBridgeError.requestTimedOut
    }

    controller.inkoraUndo(nil)
    try await waitForHistoryRevision(priorRevision + 3)
    let firstUndo = try await requestSnapshot(from: controller)
    XCTAssertEqual(firstUndo.text, expected)
    controller.inkoraUndo(nil)
    try await waitForHistoryRevision(priorRevision + 4)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(undone.revision, priorRevision + 4)
    let beforeFormula = expected.replacingOccurrences(of: "x^2", with: "x")
    XCTAssertEqual(undone.text, beforeFormula)
    let restoredDirection = try await web.evaluateJavaScript(
      "[getSelection().anchorOffset, getSelection().focusOffset]"
    )
    XCTAssertEqual(restoredDirection as? [Int], [2, 0])
    XCTAssertFalse(FileManager.default.fileExists(atPath: asset.storageURL.path))
    try await verifyImageRendering(in: web)

    let reopenExpected: String
    if let olderSource {
      controller.inkoraUndo(nil)
      try await waitForHistoryRevision(priorRevision + 5)
      let older = try await requestSnapshot(from: controller)
      reopenExpected = olderSource.applying(
        to: beforeFormula, assetURI: asset.markdownURI, currentURI: managedURI)
      XCTAssertEqual(older.text, reopenExpected)
      let oldSave = await saveCurrent()
      XCTAssertNil(oldSave)
      XCTAssertEqual(try Data(contentsOf: output), Data(reopenExpected.utf8))
      controller.inkoraUndo(nil)
      try await waitForHistoryRevision(priorRevision + 6)
      let earliest = try await requestSnapshot(from: controller)
      XCTAssertEqual(earliest.text, beforeFormula)
      controller.inkoraRedo(nil)
      try await waitForHistoryRevision(priorRevision + 7)
      let restored = try await requestSnapshot(from: controller)
      XCTAssertEqual(restored.text, reopenExpected)
      controller.inkoraRedo(nil)
      try await waitForHistoryRevision(priorRevision + 8)
      let redo = try await requestSnapshot(from: controller)
      XCTAssertEqual(redo.text, beforeFormula)
    } else {
      let saveAfterUndo = await saveCurrent()
      XCTAssertNil(saveAfterUndo)
      XCTAssertEqual(try Data(contentsOf: output), Data(beforeFormula.utf8))
      controller.inkoraRedo(nil)
      try await waitForHistoryRevision(priorRevision + 5)
      let redone = try await requestSnapshot(from: controller)
      XCTAssertEqual(redone.text, expected)
      XCTAssertEqual(redone.revision, priorRevision + 5)
      let saveAfterRedo = await saveCurrent()
      XCTAssertNil(saveAfterRedo)
      reopenExpected = expected
      XCTAssertEqual(try Data(contentsOf: output), Data(reopenExpected.utf8))
    }
    document.close()
    let reopened = InkoraDocument()
    defer { reopened.close() }
    try reopened.read(from: output, ofType: type)
    reopened.fileURL = output
    reopened.fileType = type
    reopened.configureRecovery(store: recovery)
    XCTAssertEqual(try reopened.data(ofType: type), Data(reopenExpected.utf8))
    XCTAssertEqual(try Data(contentsOf: savedManagedImage), png)
    XCTAssertEqual(try Data(contentsOf: migratedImage), existingPNG)
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopened.attachSidebarEditor(reopenedController)
    reopenedController.loadViewIfNeeded()
    if olderSource == nil {
      let reopenedSnapshot = try await waitForSnapshot(from: reopenedController)
      XCTAssertEqual(reopenedSnapshot.text, reopenExpected)
    }
    try await verifyImageRendering(in: XCTUnwrap(reopenedController.view as? WKWebView))
  }

  @MainActor
  func testNativeMathDeletePreservesBOMAndTerminalCRLFAfterSaveAndReopen() async throws {
    let type = "net.daringfireball.markdown"
    let bom = Data([0xEF, 0xBB, 0xBF])
    let raw = "\r\n"
    let document = InkoraDocument()
    try document.read(from: bom + Data(raw.utf8), ofType: type)
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let math = try XCTUnwrap(insert.item(withTitle: "数学公式块…"))
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(math))
    controller.inkoraEditorAction(math)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.block-math-editor textarea')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.block-math-editor button').click()")
    let created = try await requestSnapshot(from: controller)
    XCTAssertEqual(created.text, "$$\r\n\r\n$$\r\n")
    XCTAssertEqual(created.revision, 1)

    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('button[aria-label="编辑块公式"]').click();
      [...document.querySelectorAll('.block-math-editor button')]
        .find(button => button.textContent === '删除').click();
      """)
    let deleted = try await requestSnapshot(from: controller)
    XCTAssertEqual(deleted.text, raw)
    XCTAssertEqual(deleted.revision, 2)
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let restored = try await requestSnapshot(from: controller)
    XCTAssertEqual(Data(restored.text.utf8), Data(created.text.utf8))
    XCTAssertEqual(restored.revision, 3)
    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.redo, enabled: false, in: controller)
    let redone = try await requestSnapshot(from: controller)
    XCTAssertEqual(redone.text, raw)
    XCTAssertEqual(redone.revision, 4)

    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "math-tail-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveAsOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    XCTAssertEqual(try Data(contentsOf: url), bom + Data(raw.utf8))
    document.close()

    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), bom + Data(raw.utf8))
    let reopenedController = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: Self.self))
    reopenedController.loadViewIfNeeded()
    let reopenedWeb = try XCTUnwrap(reopenedController.view as? WKWebView)
    _ = try await waitForSnapshot(from: reopenedController)
    let inserted = try await reopenedWeb.evaluateJavaScript(
      """
      document.querySelector('#editor').focus();
      document.execCommand('insertText', false, '续写');
      """)
    XCTAssertEqual(inserted as? Bool, true)
    let continued = try await requestSnapshot(from: reopenedController)
    XCTAssertEqual(continued.text, "续写\r\n")
    reopened.close()
  }

  @MainActor
  func testNativeClipboardLinkMenuPrefillsAndPreservesBytesAcrossModes() async throws {
    let raw = "前😀中文尾\r\n\r\n__保留__  \n"
    let address = "https://example.test/中文?q=1"
    let updated = "https://example.test/确认"
    let type = "net.daringfireball.markdown"
    for mode in ["visual", "source", "split"] {
      let fixture = try ClipboardImageFixture(named: true, raw: raw)
      defer { fixture.close() }
      let controller = fixture.controller
      let web = fixture.web
      _ = try await waitForSnapshot(from: controller)
      let item = try XCTUnwrap(fixture.insert.item(withTitle: "从剪贴板插入链接…"))
      XCTAssertTrue(item.keyEquivalent.isEmpty)
      let clipboardText = NSPasteboardItem()
      XCTAssertTrue(clipboardText.setString(" \t\(address) \r\n", forType: .string))
      try fixture.writePasteboard([clipboardText])

      if mode == "visual" {
        _ = try await web.evaluateJavaScript(
          """
          (() => {
            const editor = document.querySelector('#editor');
            editor.focus();
            const text = editor.querySelector('p').firstChild;
            getSelection().setBaseAndExtent(text, 5, text, 3);
            document.dispatchEvent(new Event('selectionchange'));
          })()
          """)
      } else {
        _ = try await web.evaluateJavaScript(
          """
          document.querySelector('.editor-mode-\(mode)').click();
          const clipArea = document.querySelector('textarea#editor');
          clipArea.focus(); clipArea.setSelectionRange(
            3, \(mode == "source" ? "5, 'backward'" : "3, 'forward'"));
          """)
      }

      let sourceSelection =
        "[clipArea.value, clipArea.selectionStart, clipArea.selectionEnd, clipArea.selectionDirection]"
      let beforeDraft = mode == "visual" ? nil : try await web.evaluateJavaScript(sourceSelection)
      await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
      XCTAssertEqual(fixture.clipboardReads, 0)
      XCTAssertTrue(controller.validateUserInterfaceItem(item), mode)
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      let field = "document.querySelector('.link-editor-href')"
      _ = try await waitForJavaScriptValue(in: web, script: "\(field)?.value") {
        $0 as? String == address
      }
      XCTAssertEqual(fixture.clipboardReads, 1)
      let replacement = NSPasteboardItem()
      XCTAssertTrue(replacement.setString("https://other.test/stale", forType: .URL))
      try fixture.writePasteboard([replacement])
      let displayed = try await web.evaluateJavaScript("\(field).value")
      XCTAssertEqual(displayed as? String, address)
      XCTAssertEqual(try fixture.document.data(ofType: type), fixture.bom + Data(raw.utf8))
      XCTAssertEqual(fixture.document.bridgeRevision, 0)
      XCTAssertFalse(fixture.document.isDocumentEdited)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      _ = try await web.evaluateJavaScript(
        "\(field).value = '\(updated)'; document.querySelector('.link-editor-save').click()")

      let label = mode == "split" ? updated : "中文"
      let labelSource = mode == "split" ? #"https\:\/\/example\.test\/确认"# : label
      let tail = mode == "split" ? "中文尾" : "尾"
      let expected = "前😀[\(labelSource)](\(updated))\(tail)\r\n\r\n__保留__  \n"
      let projected = expected.replacingOccurrences(of: "\r\n", with: "\n")
      if mode == "visual" {
        let result = try await waitForJavaScriptValue(
          in: web,
          script:
            "document.querySelector('.link-editor-status')?.textContent || document.querySelector('#editor a')?.textContent"
        ) {
          ($0 as? String)?.isEmpty == false
        }
        guard result as? String == label else { return XCTFail("链接未生效 \(result ?? "")") }
      } else {
        let result = try await waitForJavaScriptValue(
          in: web,
          script: "document.querySelector('.link-editor-status')?.textContent || clipArea.value"
        ) {
          $0 as? String != raw.replacingOccurrences(of: "\r\n", with: "\n")
        }
        guard result as? String == projected else {
          return XCTFail("\(mode) 草稿链接未生效 \(result ?? "")")
        }
        XCTAssertEqual(fixture.document.bridgeRevision, 0)
        XCTAssertFalse(fixture.document.isDocumentEdited)
        if mode == "split" {
          let preview = "document.querySelector('.source-split-preview a')?.textContent"
          _ = try await waitForJavaScriptValue(in: web, script: preview) { $0 as? String == label }
        }
      }
      XCTAssertEqual(fixture.clipboardReads, 1)
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      if mode == "visual" {
        let undone = try await requestSnapshot(from: controller)
        XCTAssertEqual(undone.text, raw)
        XCTAssertEqual(undone.revision, 2)
        let selection = try await web.evaluateJavaScript(
          "[getSelection().anchorOffset, getSelection().focusOffset]")
        XCTAssertEqual(selection as? [Int], [5, 3])
      } else {
        let selection = try await web.evaluateJavaScript(sourceSelection)
        XCTAssertEqual(selection as? NSArray, beforeDraft as? NSArray)
      }
      controller.inkoraRedo(nil)
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      XCTAssertFalse(controller.canPerformEditorCommand(.redo))
      if mode != "visual" {
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == projected
        }
        try await applySourceDraft(in: web)
      }
      let committed = try await requestSnapshot(from: controller)
      XCTAssertEqual(committed.text, expected)
      XCTAssertEqual(committed.revision, mode == "visual" ? 3 : 1)
      XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(raw.utf8))
      try await fixture.save(to: fixture.url, operation: .saveOperation)
      fixture.document.close()
      let expectedBytes = fixture.bom + Data(expected.utf8)
      XCTAssertEqual(try Data(contentsOf: fixture.url), expectedBytes)
      let (reopened, reopenedController) = try fixture.reopen()
      defer { reopened.close() }
      XCTAssertEqual(try reopened.data(ofType: type), expectedBytes)
      let snapshot = try await waitForSnapshot(from: reopenedController)
      XCTAssertEqual(snapshot.text, expected)
    }
  }

  @MainActor
  func testNativeClipboardLinkFallsBackAndKeepsOrdinaryEntryPointsIndependent() async throws {
    let fixture = try ClipboardImageFixture(named: true, raw: "正文尾\n")
    defer { fixture.close() }
    let web = fixture.web
    let controller = fixture.controller
    let original = try await waitForSnapshot(from: controller)
    let ordinary = try XCTUnwrap(fixture.insert.item(withTitle: "链接…"))
    let clipboard = try XCTUnwrap(fixture.insert.item(withTitle: "从剪贴板插入链接…"))
    let field = "document.querySelector('.link-editor-href')"
    let cancel = "document.querySelector('.link-editor-cancel').click()"

    func pasteboardItem(_ value: String, type: NSPasteboard.PasteboardType = .string)
      -> NSPasteboardItem
    {
      let item = NSPasteboardItem()
      XCTAssertTrue(item.setString(value, forType: type))
      return item
    }

    func open(_ item: NSMenuItem, expecting href: String) async throws {
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      _ = try await waitForJavaScriptValue(in: web, script: "\(field)?.value") {
        $0 as? String == href
      }
    }

    let valid = "HTTPS://[::1]/中文?q=%20"
    try fixture.writePasteboard([pasteboardItem(valid, type: .URL)])
    await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
    fixture.menus.menuWillOpen(fixture.insert)
    fixture.menus.menuDidClose(fixture.insert)
    XCTAssertEqual(fixture.clipboardReads, 0)
    try await open(ordinary, expecting: "")
    _ = try await web.evaluateJavaScript(cancel)
    try await waitForEditorCommand(.insertLink, enabled: true, in: controller)
    ordinary.target = controller
    defer { ordinary.target = nil }
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
        windowNumber: 0, context: nil, characters: "k", charactersIgnoringModifiers: "k",
        isARepeat: false, keyCode: 40))
    XCTAssertTrue(fixture.insert.performKeyEquivalent(with: shortcut))
    _ = try await waitForJavaScriptValue(in: web, script: "\(field)?.value") { $0 as? String == "" }
    _ = try await web.evaluateJavaScript(cancel)
    XCTAssertEqual(fixture.clipboardReads, 0)

    let invalid = [
      " \t\r\n", "https://example.test/一\nhttps://example.test/二", "https://example.test/\n一",
      "https://example.test/一 https://example.test/二", "https://a.test,https://b.test",
      "https://", "http:///missing", "https://example.test:65536", "https://[::broken]/",
      "https://example.test/%gg", "https://example.test\\other", "https://a..test",
      "ftp://example.test/path", "file:///tmp/file", "javascript:alert(1)",
    ]
    let items =
      [[], [pasteboardItem("https://a.test"), pasteboardItem("https://b.test")]]
      + invalid.map { [pasteboardItem($0)] }
    for (index, sample) in items.enumerated() {
      try fixture.writePasteboard(sample)
      try await waitForEditorCommand(.insertClipboardLink, enabled: true, in: controller)
      try await open(clipboard, expecting: "")
      XCTAssertEqual(fixture.clipboardReads, index + 1)
      _ = try await web.evaluateJavaScript(cancel)
    }
    let cancelled = try await requestSnapshot(from: controller)
    XCTAssertEqual(cancelled, original)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))

    try fixture.writePasteboard([pasteboardItem(valid, type: .URL)])
    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const text = editor.querySelector('p').firstChild;
        getSelection().setBaseAndExtent(text, 2, text, 2);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
    try await open(clipboard, expecting: valid)
    _ = try await web.evaluateJavaScript(
      "\(field).value = 'https://example.test/确认'; document.querySelector('.link-editor-save').click()"
    )
    let result = try await waitForJavaScriptValue(
      in: web,
      script:
        "document.querySelector('.link-editor-status')?.textContent || document.querySelector('#editor a')?.textContent"
    ) { ($0 as? String)?.isEmpty == false }
    guard result as? String == "https://example.test/确认" else {
      return XCTFail("光标链接未生效 \(result ?? "")")
    }
    let inserted = try await requestSnapshot(from: controller)
    XCTAssertEqual(
      inserted.text, #"正文[https\:\/\/example\.test\/确认](https://example.test/确认)尾"# + "\n")
    XCTAssertEqual(inserted.revision, original.revision + 1)
    XCTAssertEqual(fixture.clipboardReads, items.count + 1)
  }

  @MainActor
  func testNativeClipboardLinkCreatesAtVisualParagraphBoundaries() async throws {
    let prefilled = "https://example.test/copied"
    let confirmed = "https://example.test/confirmed"
    let urlLabel = #"https\:\/\/example\.test\/confirmed"#
    let field = "document.querySelector('.link-editor-href')"
    for (raw, anchor, head, label, expected) in [
      ("", 0, 0, confirmed, "[\(urlLabel)](\(confirmed))"),
      ("abc\n", 3, 3, confirmed, "abc[\(urlLabel)](\(confirmed))\n"),
      ("abc\n", 3, 0, "abc", "[abc](\(confirmed))\n"),
    ] {
      let fixture = try ClipboardImageFixture(named: true, raw: raw)
      defer { fixture.close() }
      let web = fixture.web
      let controller = fixture.controller
      let initial = try await waitForSnapshot(from: controller)
      let item = try XCTUnwrap(fixture.insert.item(withTitle: "从剪贴板插入链接…"))
      let url = NSPasteboardItem()
      XCTAssertTrue(url.setString(prefilled, forType: .string))
      try fixture.writePasteboard([url])
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const editor = document.querySelector('#editor');
          editor.focus();
          const paragraph = editor.querySelector('p');
          const text = paragraph.firstChild instanceof Text ? paragraph.firstChild : paragraph;
          getSelection().setBaseAndExtent(text, \(anchor), text, \(head));
          document.dispatchEvent(new Event('selectionchange'));
        })()
        """)
      await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      _ = try await waitForJavaScriptValue(in: web, script: "\(field)?.value") {
        $0 as? String == prefilled
      }
      _ = try await web.evaluateJavaScript(
        "\(field).value = '\(confirmed)'; document.querySelector('.link-editor-save').click()")
      let result = try await waitForJavaScriptValue(
        in: web,
        script:
          "document.querySelector('.link-editor-status')?.textContent || document.querySelector('#editor a')?.textContent"
      ) { ($0 as? String)?.isEmpty == false }
      guard result as? String == label else {
        XCTFail("可视链接未提交 \(raw.debugDescription) [\(anchor), \(head)] \(result ?? "")")
        continue
      }
      let inserted = try await requestSnapshot(from: controller)
      XCTAssertEqual(inserted.text, expected)
      XCTAssertEqual(inserted.revision, initial.revision + 1)
      XCTAssertEqual(fixture.clipboardReads, 1)
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      let undone = try await requestSnapshot(from: controller)
      XCTAssertEqual(undone.text, raw)
      let selection = try await web.evaluateJavaScript(
        "[getSelection().anchorOffset, getSelection().focusOffset]")
      XCTAssertEqual(selection as? [Int], [anchor, head])
      controller.inkoraRedo(nil)
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      try await fixture.save(to: fixture.url, operation: .saveOperation)
      XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(expected.utf8))
    }
  }

  @MainActor
  func testNativeClipboardLinkAcceptsOuterURLWithNestedQueryURLs() async throws {
    let addresses = [
      "https://example.test/compare?targets=https://a.test,https://b.test",
      "https://example.test/redirect?tag=a;https://b.test",
    ]
    for mode in ["visual", "source", "split"] {
      let fixture = try ClipboardImageFixture(named: true, raw: "正文\n")
      defer { fixture.close() }
      let web = fixture.web
      let controller = fixture.controller
      let initial = try await waitForSnapshot(from: controller)
      let item = try XCTUnwrap(fixture.insert.item(withTitle: "从剪贴板插入链接…"))
      if mode != "visual" {
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.editor-mode-\(mode)').click()")
      }
      for (index, address) in addresses.enumerated() {
        let url = NSPasteboardItem()
        XCTAssertTrue(url.setString(address, forType: .string))
        try fixture.writePasteboard([url])
        await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(item), mode)
        XCTAssertTrue(
          NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
        let displayed = try await waitForJavaScriptValue(
          in: web, script: "document.querySelector('.link-editor-href')?.value"
        ) { $0 is String }
        XCTAssertEqual(displayed as? String, address, mode)
        XCTAssertEqual(fixture.clipboardReads, index + 1, mode)
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.link-editor-cancel').click()")
      }
      let cancelled = try await requestSnapshot(from: controller)
      XCTAssertEqual(cancelled, initial)
    }
  }

  @MainActor
  func testNativeClipboardLinkDistinguishesTypedURLPathFromTextLists() async throws {
    let typedURL = "https://example.test/archive;a,https:///pending"
    let queryURL = "https://example.test/lookup?target=https://a.test,https://b.test"
    let fragmentURL = "https://example.test/doc#anchor;https://b.test"
    let field = "document.querySelector('.link-editor-href')"

    func clipboardItem(_ value: String, type: NSPasteboard.PasteboardType = .string)
      -> NSPasteboardItem
    {
      let item = NSPasteboardItem()
      XCTAssertTrue(item.setString(value, forType: type))
      return item
    }

    for mode in ["visual", "source", "split"] {
      let fixture = try ClipboardImageFixture(named: true, raw: "正文尾\n")
      defer { fixture.close() }
      let web = fixture.web
      let controller = fixture.controller
      let initial = try await waitForSnapshot(from: controller)
      let item = try XCTUnwrap(fixture.insert.item(withTitle: "从剪贴板插入链接…"))
      let action = try XCTUnwrap(item.action)
      if mode == "visual" {
        _ = try await web.evaluateJavaScript(
          """
          const paragraph = document.querySelector('#editor p');
          const text = paragraph.firstChild;
          getSelection().setBaseAndExtent(text, 2, text, 0);
          document.dispatchEvent(new Event('selectionchange'));
          """)
      } else {
        _ = try await web.evaluateJavaScript(
          """
          document.querySelector('.editor-mode-\(mode)').click();
          document.querySelector('textarea#editor').setSelectionRange(0, 2, 'backward');
          """)
      }

      func open(_ items: [NSPasteboardItem]) async throws -> String? {
        try fixture.writePasteboard(items)
        let before = fixture.clipboardReads
        await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
        XCTAssertEqual(fixture.clipboardReads, before)
        XCTAssertTrue(controller.validateUserInterfaceItem(item), mode)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
        let displayed = try await waitForJavaScriptValue(in: web, script: "\(field)?.value") {
          $0 is String
        }
        XCTAssertEqual(fixture.clipboardReads, before + 1)
        return displayed as? String
      }

      let typed = clipboardItem(typedURL, type: .URL)
      XCTAssertTrue(typed.setString("https://a.test https://b.test", forType: .string))
      for (items, expected) in [
        ([clipboardItem(typedURL, type: .URL)], typedURL),
        ([typed], typedURL),
        ([clipboardItem(typedURL)], ""),
        ([clipboardItem("https://a.test/path;https://b.test")], ""),
        ([clipboardItem("https://a.test\nhttps://b.test", type: .URL)], ""),
        (
          [
            clipboardItem("https://a.test", type: .URL),
            clipboardItem("https://b.test", type: .URL),
          ], ""
        ),
        ([clipboardItem(queryURL)], queryURL),
        ([clipboardItem(fragmentURL)], fragmentURL),
      ] {
        let displayed = try await open(items)
        XCTAssertEqual(displayed, expected, mode)
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.link-editor-cancel').click()")
      }
      let cancelled = try await requestSnapshot(from: controller)
      XCTAssertEqual(cancelled, initial)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))

      let displayed = try await open([clipboardItem(typedURL, type: .URL)])
      guard displayed == typedURL else {
        XCTFail("\(mode) 未预填单条 public.url")
        continue
      }
      _ = try await web.evaluateJavaScript("document.querySelector('.link-editor-save').click()")
      let expected = "[正文](\(typedURL))尾\n"
      if mode == "visual" {
        _ = try await waitForJavaScriptValue(
          in: web, script: "document.querySelector('#editor a')?.getAttribute('href')"
        ) { $0 as? String == typedURL }
      } else {
        _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
          $0 as? String == expected
        }
        XCTAssertEqual(fixture.document.bridgeRevision, initial.revision)
        try await applySourceDraft(in: web)
      }
      let committed = try await requestSnapshot(from: controller)
      XCTAssertEqual(committed.text, expected, mode)
      XCTAssertEqual(committed.revision, initial.revision + 1, mode)
      XCTAssertEqual(fixture.clipboardReads, 9, mode)
    }
  }

  @MainActor
  func testNativeClipboardLinkRejectsStaleTargetsAndComposition() async throws {
    let raw = "前😀中文尾\n"
    let fixture = try ClipboardImageFixture(named: true, raw: raw)
    defer { fixture.close() }
    let web = fixture.web
    let controller = fixture.controller
    let initial = try await waitForSnapshot(from: controller)
    let item = try XCTUnwrap(fixture.insert.item(withTitle: "从剪贴板插入链接…"))
    let action = try XCTUnwrap(item.action)
    let clipboardText = NSPasteboardItem()
    let href = "https://example.test/中文"
    XCTAssertTrue(clipboardText.setString(href, forType: .string))
    try fixture.writePasteboard([clipboardText])
    let field = "document.querySelector('.link-editor-href')"
    let confirm = "document.querySelector('.link-editor-save').click()"
    let cancel = "document.querySelector('.link-editor-cancel').click()"
    let focus = "area.focus(); area.setSelectionRange(3, 5, 'backward');"
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.editor-mode-split').click();
      let area = document.querySelector('textarea#editor');
      \(focus)
      area.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      """)
    await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    XCTAssertEqual(fixture.clipboardReads, 0)
    _ = try await web.evaluateJavaScript(
      "area.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));")
    try await Task.sleep(for: .milliseconds(220))

    func open() async throws {
      let before = fixture.clipboardReads
      _ = try await web.evaluateJavaScript(focus)
      await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      _ = try await waitForJavaScriptValue(in: web, script: "\(field)?.value") {
        $0 as? String == href
      }
      XCTAssertEqual(fixture.clipboardReads, before + 1)
    }

    func assertDraft(_ expected: String) async throws {
      let draft = try await web.evaluateJavaScript(editorTextScript)
      XCTAssertEqual(draft as? String, expected)
      XCTAssertFalse(fixture.document.isDocumentEdited)
      XCTAssertEqual(fixture.document.bridgeRevision, initial.revision)
      XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(raw.utf8))
    }

    func rejectConfirmation(_ expected: String) async throws {
      let before = fixture.clipboardReads
      _ = try await web.evaluateJavaScript(confirm)
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelector('.link-editor-status')?.textContent"
      ) { ($0 as? String)?.contains("过期") == true }
      try await assertDraft(expected)
      _ = try await web.evaluateJavaScript(cancel)
      XCTAssertEqual(fixture.clipboardReads, before)
    }

    try await open()
    _ = try await web.evaluateJavaScript("area.setSelectionRange(3, 5, 'forward');")
    try await rejectConfirmation(raw)

    try await open()
    _ = try await web.evaluateJavaScript(
      """
      area.setSelectionRange(5, 5);
      area.dispatchEvent(new Event('select', { bubbles: true }));
      area.setSelectionRange(3, 5, 'backward');
      """)
    try await rejectConfirmation(raw)

    try await open()
    let edited = raw.replacingOccurrences(of: "尾", with: "改")
    _ = try await web.evaluateJavaScript(
      """
      area.value = area.value.replace('尾', '改');
      area.dispatchEvent(new InputEvent('input', { bubbles: true }));
      area.setSelectionRange(3, 5, 'backward');
      """)
    try await rejectConfirmation(edited)

    try await open()
    _ = try await web.evaluateJavaScript(
      "window.dispatchEvent(new Event('blur')); window.dispatchEvent(new Event('focus'));")
    try await rejectConfirmation(edited)

    try await open()
    _ = try await web.evaluateJavaScript(
      """
      \(field).dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      \(confirm);
      """)
    try await assertDraft(edited)
    _ = try await web.evaluateJavaScript(
      "\(field).dispatchEvent(new CompositionEvent('compositionend', { bubbles: true })); \(cancel)"
    )

    try await open()
    _ = try await web.evaluateJavaScript(
      """
      const replacedForm = document.querySelector('.link-editor');
      document.querySelector('.editor-mode-source').click();
      replacedForm.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
      """)
    try await assertDraft(edited)

    try await open()
    let inactiveWindow = NSWindow(contentViewController: controller)
    defer { inactiveWindow.close() }
    XCTAssertFalse(inactiveWindow.isKeyWindow)
    try await rejectConfirmation(edited)
  }

  @MainActor
  func testNativeInsertMenuPreservesSelectionAndSavedMarkdownBytes() async throws {
    let type = "net.daringfireball.markdown"
    let suffix = "\r\n\r\n__保留__  \n"
    let raw = "前😀中文后\r\n\r\n代码" + suffix
    let linked = "前😀[中文](./target)后\r\n\r\n"
    let bom = Data([0xEF, 0xBB, 0xBF])
    var snapshotController: EditorViewController?
    let document = InkoraDocument(snapshotRequester: { completion in
      snapshotController!.requestSnapshot(completion: completion)
    })
    try document.read(from: bom + Data(raw.utf8), ofType: type)
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    snapshotController = controller
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    let code = try XCTUnwrap(insert.item(withTitle: "代码块"))
    let table = try XCTUnwrap(insert.item(withTitle: "表格")?.submenu?.items.first)
    let image = try XCTUnwrap(insert.item(withTitle: "图片…"))
    XCTAssertFalse(controller.validateUserInterfaceItem(link))
    XCTAssertFalse(controller.validateUserInterfaceItem(code))

    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let initial = try await waitForSnapshot(from: controller)
    try await waitForEditorCommand(.insertTable, enabled: true, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(image))
    let tableShortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "†", charactersIgnoringModifiers: "t",
        isARepeat: false, keyCode: 17))
    table.target = controller
    XCTAssertTrue(insert.performKeyEquivalent(with: tableShortcut))
    table.target = nil
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('.inkora-table-size-dialog[open]')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.table-size-actions button[type=button]').click()")

    _ = try await web.evaluateJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      const text = editor.querySelector('p').firstChild;
      getSelection().setBaseAndExtent(text, 5, text, 3);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    let linkFocused = "document.activeElement?.classList.contains('link-editor-href')"
    try await waitForEditorCommand(.insertLink, enabled: true, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(link))
    controller.inkoraEditorAction(link)
    _ = try await waitForJavaScriptValue(in: web, script: linkFocused) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript("document.querySelector('.link-editor-cancel').click()")
    let restored = try await web.evaluateJavaScript(
      """
      (() => {
        const selection = getSelection();
        return document.activeElement.id === 'editor' && selection.anchorOffset === 5 &&
          selection.focusOffset === 3 && selection.getRangeAt(0).cloneContents().textContent === '中文';
      })()
      """)
    XCTAssertEqual(restored as? Bool, true)
    let cancelled = try await requestSnapshot(from: controller)
    XCTAssertEqual(cancelled.text, raw)
    XCTAssertEqual(cancelled.revision, initial.revision)

    controller.inkoraEditorAction(link)
    _ = try await waitForJavaScriptValue(in: web, script: linkFocused) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.link-editor-href').value = './target';
      document.querySelector('.link-editor-save').click();
      """)
    _ = try await waitForJavaScriptValue(in: web, script: "!!document.querySelector('#editor a')") {
      $0 as? Bool == true
    }
    let created = try await requestSnapshot(from: controller)
    XCTAssertEqual(created.text, linked + "代码" + suffix)
    XCTAssertEqual(created.revision, initial.revision + 1)

    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const text = document.querySelectorAll('#editor p')[1].firstChild;
        getSelection().setBaseAndExtent(text, 2, text, 0);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    try await waitForEditorCommand(.insertCodeBlock, enabled: true, in: controller)
    code.target = controller
    let codeShortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "ç", charactersIgnoringModifiers: "c",
        isARepeat: false, keyCode: 8))
    XCTAssertTrue(insert.performKeyEquivalent(with: codeShortcut))
    let fenceVisible = "document.querySelector('#editor pre code')?.textContent === '代码'"
    _ = try await waitForJavaScriptValue(in: web, script: fenceVisible) { $0 as? Bool == true }
    let fenced = try await requestSnapshot(from: controller)
    XCTAssertEqual(fenced.text, linked + "```\r\n代码\r\n```" + suffix)
    XCTAssertEqual(fenced.revision, initial.revision + 2)
    try await waitForEditorCommand(.insertLink, enabled: false, in: controller)
    try await waitForEditorCommand(.insertCodeBlock, enabled: false, in: controller)

    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(undone.text, created.text)
    controller.inkoraRedo(nil)
    _ = try await waitForJavaScriptValue(in: web, script: fenceVisible) { $0 as? Bool == true }
    let redone = try await requestSnapshot(from: controller)
    XCTAssertEqual(redone.text, fenced.text)
    XCTAssertEqual(redone.revision, initial.revision + 4)
    let inserted = try await web.evaluateJavaScript(
      """
      (() => {
        const selection = getSelection();
        selection.collapse(selection.anchorNode, selection.anchorOffset);
        return document.execCommand('insertText', false, '新');
      })()
      """)
    XCTAssertEqual(inserted as? Bool, true)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor pre code')?.textContent === '代码新'"
    ) { $0 as? Bool == true }

    let url = FileManager.default.temporaryDirectory.appendingPathComponent("insert-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveAsOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let saved = try Data(contentsOf: url)
    XCTAssertEqual(saved, bom + Data((linked + "```\r\n代码新\r\n```" + suffix).utf8))
    document.close()
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), saved)
    reopened.close()
  }

  @MainActor
  func testNativeRemoveLinkMenuAndShortcutPreserveBytesAndDirectedHistory() async throws {
    let type = "net.daringfireball.markdown"
    let suffix = "\r\n\r\n__保留__  \n"
    for (link, reverse, usesShortcut) in [
      ("[中文](./目标)", false, false),
      ("[中文](<./目标> '标)题')", true, true),
    ] {
      let raw = "前 " + link + " 后" + suffix
      let removed = "前 中文 后" + suffix
      let fixture = try ClipboardImageFixture(named: true, raw: raw)
      defer { fixture.close() }
      let web = fixture.web
      let controller = fixture.controller
      let initial = try await waitForSnapshot(from: controller)
      let item = try XCTUnwrap(fixture.insert.item(withTitle: "移除链接"))
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          const editor = document.querySelector('#editor');
          editor.focus();
          const anchor = editor.querySelector('a').firstChild;
          getSelection().setBaseAndExtent(anchor, \(reverse ? 2 : 0), anchor, \(reverse ? 0 : 2));
          document.dispatchEvent(new Event('selectionchange'));
        })()
        """)
      await refreshMenu(fixture.insert, using: fixture.menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(item))

      if usesShortcut {
        item.target = controller
        defer { item.target = nil }
        let event = try XCTUnwrap(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
            windowNumber: 0, context: nil, characters: "K", charactersIgnoringModifiers: "K",
            isARepeat: false, keyCode: 40))
        XCTAssertTrue(fixture.insert.performKeyEquivalent(with: event))
      } else {
        XCTAssertTrue(
          NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
      }

      func assertSelection() async throws {
        let directed = try await web.evaluateJavaScript(
          """
          (() => {
            const selection = getSelection();
            const range = document.createRange();
            range.setStart(selection.anchorNode, selection.anchorOffset);
            range.setEnd(selection.focusNode, selection.focusOffset);
            return [selection.getRangeAt(0).cloneContents().textContent, range.collapsed];
          })()
          """)
        XCTAssertEqual(directed as? NSArray, ["中文", reverse] as NSArray)
      }

      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      try await waitForEditorCommand(.removeLink, enabled: false, in: controller)
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(removed.utf8))
      XCTAssertEqual(snapshot.revision, initial.revision + 1)
      try await assertSelection()
      controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      XCTAssertFalse(controller.canPerformEditorCommand(.undo))
      let undone = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(undone.text.utf8), Data(raw.utf8))
      XCTAssertEqual(undone.revision, initial.revision + 2)
      try await assertSelection()
      controller.inkoraRedo(nil)
      try await waitForEditorCommand(.redo, enabled: false, in: controller)
      let redone = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(redone.text.utf8), Data(removed.utf8))
      XCTAssertEqual(redone.revision, initial.revision + 3)
      try await assertSelection()

      try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        fixture.document.save(to: fixture.url, ofType: type, for: .saveOperation) { error in
          if let error { done.resume(throwing: error) } else { done.resume() }
        }
      }
      XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(removed.utf8))
    }
  }

  @MainActor
  func testNativeRemoveLinkClearsPendingMarkWithoutWritingOrAddingHistory() async throws {
    let raw = "正文\r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let main = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: main, editMenu: NSMenu())
    let insert = try XCTUnwrap(main.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "移除链接"))
    try await selectFirstParagraph(in: web, anchor: 1, head: 1)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    controller.performEditorCommand(.insertLink)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.link-editor-href')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.link-editor-href').value = './pending';
      document.querySelector('.link-editor-save').click();
      """)
    try await waitForEditorCommand(.removeLink, enabled: true, in: controller)
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
    try await waitForEditorCommand(.removeLink, enabled: false, in: controller)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    let inserted = try await web.evaluateJavaScript(
      "document.execCommand('insertText', false, '中')")
    XCTAssertEqual(inserted as? Bool, true)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let typed = try await requestSnapshot(from: controller)
    XCTAssertEqual(typed.text, "正中文\r\n")
    XCTAssertEqual(typed.revision, 1)
  }

  @MainActor
  func testNativeRemoveLinkRejectsInactiveSurfacesAndStaleWindow() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = false
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "[链接](./目标) 尾\r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let (otherDocument, otherController, otherWeb) = try await loadedEditor(initialText: raw)
    let (readOnly, readOnlyController, _) = try await loadedEditor(initialText: raw + "\r正文")
    defer {
      document.close()
      otherDocument.close()
      readOnly.close()
    }
    let window = DocumentWindow(contentViewController: controller)
    let otherWindow = DocumentWindow(contentViewController: otherController)
    for window in [window, otherWindow] { window.isReleasedWhenClosed = false }
    defer {
      window.close()
      otherWindow.close()
    }
    window.editorIsKey = true
    XCTAssertTrue(window.makeFirstResponder(web))
    XCTAssertTrue(otherWindow.makeFirstResponder(otherWeb))

    let main = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: main, editMenu: NSMenu())
    let insert = try XCTUnwrap(main.item(withTitle: "插入")?.submenu)
    let item = try XCTUnwrap(insert.item(withTitle: "移除链接"))
    let action = try XCTUnwrap(item.action)
    let select = """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        getSelection().collapse(editor.querySelector('a').firstChild, 1);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """
    _ = try await web.evaluateJavaScript(select)
    _ = try await otherWeb.evaluateJavaScript(select)
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertFalse(otherController.validateUserInterfaceItem(item))
    XCTAssertFalse(readOnlyController.validateUserInterfaceItem(item))

    func assertRejected() async throws {
      await refreshMenu(insert, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(item))
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.text, raw)
      XCTAssertEqual(snapshot.revision, 0)
    }

    controller.performEditorCommand(.find)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.search-panel-query')"
    ) { $0 as? Bool == true }
    try await assertRejected()
    _ = try await web.evaluateJavaScript(select)
    controller.performEditorCommand(.insertLink)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.link-editor-href')"
    ) { $0 as? Bool == true }
    try await assertRejected()
    _ = try await web.evaluateJavaScript(
      "document.querySelector('.link-editor-cancel').click(); " + select)

    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.analysis-panel-toggle').click();
      document.querySelector('.sidebar-search-toggle').click();
      """)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.sidebar-outline-query')"
    ) { $0 as? Bool == true }
    try await assertRejected()
    _ = try await web.evaluateJavaScript(select)

    _ = try await web.evaluateJavaScript(
      "document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));"
    )
    await refreshMenu(insert, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await web.evaluateJavaScript(
      "document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));"
    )
    try await waitForEditorCommand(.removeLink, enabled: true, in: controller)

    _ = try await web.evaluateJavaScript(
      """
      const receiveRemoveLink = window.darter.receive;
      let holdRemovalQuery = true, pendingRemovalQuery, removeLinkDispatches = 0;
      window.darter.receive = serialized => {
        const command = JSON.parse(serialized);
        if (command.type === 'queryState' && holdRemovalQuery) {
          holdRemovalQuery = false;
          pendingRemovalQuery = serialized;
        } else {
          if (command.type === 'executeCommand' && command.command === 'removeLink') ++removeLinkDispatches;
          receiveRemoveLink(serialized);
        }
      };
      true;
      """)
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await waitForJavaScriptValue(in: web, script: "typeof pendingRemovalQuery === 'string'")
    {
      $0 as? Bool == true
    }
    window.editorIsKey = false
    otherWindow.editorIsKey = true
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    XCTAssertFalse(controller.validateUserInterfaceItem(item))
    await refreshMenu(insert, using: menus, in: otherController)
    XCTAssertTrue(otherController.validateUserInterfaceItem(item))
    otherWindow.editorIsKey = false
    window.editorIsKey = true
    _ = try await web.evaluateJavaScript("receiveRemoveLink(pendingRemovalQuery);")
    await refreshMenu(insert, using: menus, in: controller)
    let dispatches = try await web.evaluateJavaScript("removeLinkDispatches")
    XCTAssertEqual(dispatches as? Int, 0)
    for editor in [controller, otherController] {
      let snapshot = try await requestSnapshot(from: editor)
      XCTAssertEqual(snapshot.text, raw)
      XCTAssertEqual(snapshot.revision, 0)
    }
    for mode in ["source", "split"] {
      _ = try await web.evaluateJavaScript(
        """
        (() => {
          document.querySelector('.editor-mode-\(mode)').click();
          const draft = document.querySelector('textarea#editor');
          const outsideLink = draft.value.indexOf('尾');
          draft.setSelectionRange(outsideLink, outsideLink);
        })()
        """)
      try await assertRejected()
    }
  }

  @MainActor
  func testNativeInsertMenuEditsImageLinkAndReopensExactMarkdown() async throws {
    let type = "net.daringfireball.markdown"
    let suffix = "\r\n\r\n~~~~~swift\r\nlet x = 1\r\n~~~~~\r\n\r\n__保留__  \n"
    let raw = "[![pic](./picture.png)](./old)" + suffix
    let expected = "[![pic](./picture.png)](./new)" + suffix
    let bom = Data([0xEF, 0xBB, 0xBF])
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let url = scratch.appendingPathComponent("image-link.md")
    try (bom + Data(raw.utf8)).write(to: url)
    var snapshotController: EditorViewController?
    let document = InkoraDocument(snapshotRequester: { completion in
      snapshotController!.requestSnapshot(completion: completion)
    })
    document.configureRecovery(
      store: RecoveryStore(directory: scratch.appendingPathComponent("Recovery")))
    try document.read(from: url, ofType: type)
    document.fileURL = url
    document.fileType = type
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    snapshotController = controller
    controller.loadViewIfNeeded()
    let web = try XCTUnwrap(controller.view as? WKWebView)
    let initial = try await waitForSnapshot(from: controller)

    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let link = try XCTUnwrap(insert.item(withTitle: "链接…"))
    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        const paragraph = editor.querySelector('p');
        editor.focus();
        getSelection().setBaseAndExtent(paragraph, 1, paragraph, 0);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    let linkFocused =
      "document.activeElement?.matches('.link-editor-href') && document.activeElement.value === './old'"
    try await waitForEditorCommand(.insertLink, enabled: true, in: controller)
    controller.inkoraEditorAction(link)
    _ = try await waitForJavaScriptValue(in: web, script: linkFocused) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript("document.querySelector('.link-editor-cancel').click()")
    let restored = try await web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        const selection = getSelection();
        const direction = document.createRange();
        direction.setStart(selection.anchorNode, selection.anchorOffset);
        direction.setEnd(selection.focusNode, selection.focusOffset);
        return document.activeElement === editor && direction.collapsed &&
          !!selection.getRangeAt(0).cloneContents().querySelector('.image-node');
      })()
      """)
    XCTAssertEqual(restored as? Bool, true)
    let cancelled = try await requestSnapshot(from: controller)
    XCTAssertEqual(cancelled.text, raw)
    XCTAssertEqual(cancelled.revision, initial.revision)

    controller.inkoraEditorAction(link)
    _ = try await waitForJavaScriptValue(in: web, script: linkFocused) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      document.querySelector('.link-editor-href').value = './new';
      document.querySelector('.link-editor-save').click();
      """)
    let edited = try await requestSnapshot(from: controller)
    XCTAssertEqual(edited.text, expected)
    XCTAssertEqual(edited.revision, initial.revision + 1)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(undone.text, raw)
    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let redone = try await requestSnapshot(from: controller)
    XCTAssertEqual(redone.text, expected)

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let saved = try Data(contentsOf: url)
    XCTAssertEqual(saved, bom + Data(expected.utf8))
    document.close()
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), saved)
    reopened.close()
  }

  @MainActor
  func testNativeFormatMenuPreservesReverseSelectionHistoryAndSavedBytes() async throws {
    let type = "net.daringfireball.markdown"
    let suffix = "\r\n__保留__  \n"
    let original = "中文正文\r\n" + suffix
    let boldText = "**中文**正文\r\n" + suffix
    let expected = "## **中文新**正文\r\n" + suffix
    let bom = Data([0xEF, 0xBB, 0xBF])
    var snapshotController: EditorViewController?
    let document = InkoraDocument(snapshotRequester: { completion in
      snapshotController!.requestSnapshot(completion: completion)
    })
    try document.read(from: bom + Data(original.utf8), ofType: type)
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    snapshotController = controller
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForSnapshot(from: controller)
    let (otherDocument, otherController, _) = try await loadedEditor(initialText: "其他文档\n")
    let before = document.bridgeRevision
    let otherRevision = otherDocument.bridgeRevision

    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let format = try XCTUnwrap(mainMenu.item(withTitle: "格式")?.submenu)
    XCTAssertEqual(
      format.items.filter { !$0.isSeparatorItem }.map(\.title),
      [
        "粗体", "斜体", "删除线", "行内代码", "清除行内格式", "正文", "一级标题", "二级标题", "三级标题",
        "四级标题", "五级标题", "六级标题", "提升标题级别", "降低标题级别", "有序列表", "无序列表", "任务列表",
        "增加列表缩进", "减少列表缩进", "引用",
      ])
    let bold = try XCTUnwrap(format.item(withTitle: "粗体"))
    let heading = try XCTUnwrap(format.item(withTitle: "二级标题"))
    XCTAssertNil(bold.target)
    XCTAssertNil(heading.target)
    XCTAssertEqual(bold.keyEquivalent, "b")
    XCTAssertEqual(bold.keyEquivalentModifierMask, [.command])
    XCTAssertEqual(heading.keyEquivalent, "2")
    XCTAssertEqual(heading.keyEquivalentModifierMask, [.command, .option])

    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const view = document.querySelector('#editor');
        view.focus();
        const text = view.querySelector('p').firstChild;
        getSelection().setBaseAndExtent(text, 2, text, 0);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(bold))
    controller.inkoraEditorAction(bold)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('#editor strong')"
    ) {
      $0 as? Bool == true
    }
    let formatted = try await requestSnapshot(from: controller)
    XCTAssertEqual(formatted.text, boldText)
    XCTAssertEqual(formatted.revision, before + 1)
    let reverseSelection = """
      (() => {
        const selection = getSelection();
        const range = document.createRange();
        range.setStart(selection.anchorNode, selection.anchorOffset);
        range.setEnd(selection.focusNode, selection.focusOffset);
        return range.collapsed && selection.getRangeAt(0).cloneContents().textContent === '中文';
      })()
      """
    let reverse = try await webView.evaluateJavaScript(reverseSelection)
    XCTAssertEqual(reverse as? Bool, true)

    controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    let undone = try await requestSnapshot(from: controller)
    XCTAssertEqual(undone.text, original)
    XCTAssertEqual(undone.revision, before + 2)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    controller.inkoraRedo(nil)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let redone = try await requestSnapshot(from: controller)
    XCTAssertEqual(redone.text, boldText)
    XCTAssertEqual(redone.revision, before + 3)

    let restoredSelection = try await webView.evaluateJavaScript(reverseSelection)
    XCTAssertEqual(restoredSelection as? Bool, true)
    let inserted = try await webView.evaluateJavaScript(
      """
      (() => {
        const selection = getSelection();
        selection.collapse(selection.anchorNode, selection.anchorOffset);
        return document.execCommand('insertText', false, '新');
      })()
      """)
    XCTAssertEqual(inserted as? Bool, true)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "document.querySelector('#editor p')?.textContent === '中文新正文'"
    ) { $0 as? Bool == true }
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(heading))
    controller.inkoraEditorAction(heading)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "document.querySelector('#editor h2')?.textContent === '中文新正文'"
    ) { $0 as? Bool == true }
    let final = try await requestSnapshot(from: controller)
    XCTAssertEqual(final.text, expected)
    XCTAssertEqual(final.revision, before + 5)
    let other = try await requestSnapshot(from: otherController)
    XCTAssertEqual(other.text, "其他文档\n")
    XCTAssertEqual(other.revision, otherRevision)

    let url = FileManager.default.temporaryDirectory.appendingPathComponent("formats-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: .saveAsOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let saved = try Data(contentsOf: url)
    XCTAssertEqual(saved, bom + Data(expected.utf8))
    document.close()
    let reopened = InkoraDocument()
    try reopened.read(from: url, ofType: type)
    XCTAssertEqual(try reopened.data(ofType: type), saved)
    reopened.close()
  }

  @MainActor
  func testNativeHeadingStepsTraverseAndRestoreHistoryInThreeModes() async throws {
    let raw = "__中文__ 正文  \r\n\n末段  \r\n"
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let format = try XCTUnwrap(menu.item(withTitle: "格式")?.submenu)
    let increase = try XCTUnwrap(format.item(withTitle: "提升标题级别"))
    let decrease = try XCTUnwrap(format.item(withTitle: "降低标题级别"))
    let levelSixIndex = format.indexOfItem(withTitle: "六级标题")
    XCTAssertEqual(
      format.items.dropFirst(levelSixIndex + 1).prefix(2).map(\.title),
      [
        "提升标题级别", "降低标题级别",
      ])
    let shortcuts = try [(increase, "]", "‘", UInt16(30)), (decrease, "[", "“", UInt16(33))].map {
      item, key, character, code in
      XCTAssertEqual(item.keyEquivalent, key)
      XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .option])
      return try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [.command, .option],
          timestamp: 0, windowNumber: 0, context: nil, characters: character,
          charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
    }
    for mode in ["visual", "source", "split"] {
      let (document, controller, wkWeb) = try await loadedEditor(initialText: raw)
      defer { document.close() }
      let web = try XCTUnwrap(wkWeb as? InkoraWebView)
      let visual = mode == "visual"
      if visual {
        _ = try await web.evaluateJavaScript(
          """
          const view = document.querySelector('#editor'); view.focus();
          const text = view.querySelector('strong').firstChild;
          getSelection().setBaseAndExtent(text, 2, text, 0);
          document.dispatchEvent(new Event('selectionchange'));
          """)
      } else {
        _ = try await web.evaluateJavaScript(
          """
          document.querySelector('.editor-mode-\(mode)').click();
          const area = document.querySelector('textarea#editor'); area.focus();
          area.setSelectionRange(2, 4, 'backward'); true;
          """)
      }
      let direction =
        visual
        ? """
        (() => {
          const selection = getSelection();
          const range = document.createRange();
          range.setStart(selection.anchorNode, selection.anchorOffset);
          range.setEnd(selection.focusNode, selection.focusOffset);
          return range.collapsed && selection.getRangeAt(0).cloneContents().textContent === '中文';
        })()
        """
        : """
        (() => {
          const area = document.querySelector('textarea#editor');
          return area.selectionDirection === 'backward' &&
            area.value.slice(area.selectionStart, area.selectionEnd) === '中文';
        })()
        """
      func assertLevel(_ level: Int) async throws {
        let tag = level == 0 ? "p" : "h\(level)"
        let expected = (level == 0 ? "" : String(repeating: "#", count: level) + " ") + raw
        if visual {
          let target = "!!document.querySelector('#editor > \(tag) strong')"
          _ = try await waitForJavaScriptValue(in: web, script: target) {
            $0 as? Bool == true
          }
          let snapshot = try await requestSnapshot(from: controller)
          XCTAssertEqual(snapshot.text, expected)
        } else {
          _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
            $0 as? String == expected.replacingOccurrences(of: "\r\n", with: "\n")
          }
          XCTAssertEqual(document.bridgeRevision, 0)
          if mode == "split" {
            let preview = try await web.evaluateJavaScript(
              "!!document.querySelector('.source-split-preview > \(tag) strong')")
            XCTAssertEqual(preview as? Bool, true)
            if level > 0 {
              _ = try await waitForJavaScriptValue(
                in: web,
                script: """
                  !!document.querySelector('.analysis-panel-heading.analysis-panel-level-\(level)')
                  """
              ) { $0 as? Bool == true }
            }
          }
        }
        let backward = try await web.evaluateJavaScript(direction)
        XCTAssertEqual(backward as? Bool, true, "\(mode) \(tag)")
      }
      let levels = [6, 5, 4, 3, 2, 1, 2, 3, 4, 5, 6, 0]
      for (step, level) in levels.enumerated() {
        let raising = step < 6
        let item = raising ? increase : decrease
        await refreshMenu(format, using: menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(item), "\(mode) step \(step)")
        if step == 0 || step == 6 {
          XCTAssertFalse(controller.validateUserInterfaceItem(raising ? decrease : increase))
        }
        if step.isMultiple(of: 2) {
          let action = try XCTUnwrap(item.action)
          XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
        } else {
          XCTAssertTrue(web.performKeyEquivalent(with: shortcuts[raising ? 0 : 1]))
        }
        try await assertLevel(level)
        if step == 0 || step == 6 {
          try await waitForEditorCommand(.undo, enabled: true, in: controller)
          controller.inkoraUndo(nil)
          try await assertLevel(step == 0 ? 0 : 1)
          try await waitForEditorCommand(.redo, enabled: true, in: controller)
          controller.inkoraRedo(nil)
          try await assertLevel(level)
        }
      }
      await refreshMenu(format, using: menus, in: controller)
      XCTAssertTrue(controller.validateUserInterfaceItem(increase))
      XCTAssertFalse(controller.validateUserInterfaceItem(decrease))
    }
  }

  @MainActor
  func testNativeHeadingStepRejectsStaleDraftBindingsAndInactiveWindows() async throws {
    try await checkNativeSourceBlockMenuGuards(
      menuTitle: "格式", title: "提升标题级别", command: "formatIncreaseHeading",
      verification: "verifyFormats",
      expected: "###### 乙正文\n\n尾段")
  }

  @MainActor
  func testNativeVisualHeadingStepRejectsActionSentBeforeWindowLosesKey() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = true
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "正文  \r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let (otherDocument, otherController, otherWeb) = try await loadedEditor(initialText: "另一份正文")
    let window = DocumentWindow(contentViewController: controller)
    let otherWindow = DocumentWindow(contentViewController: otherController)
    window.isReleasedWhenClosed = false
    otherWindow.isReleasedWhenClosed = false
    otherWindow.editorIsKey = false
    defer {
      window.close()
      otherWindow.close()
      document.close()
      otherDocument.close()
    }
    XCTAssertTrue(window.makeFirstResponder(web))
    XCTAssertTrue(otherWindow.makeFirstResponder(otherWeb))
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let format = try XCTUnwrap(menu.item(withTitle: "格式")?.submenu)
    let increase = try XCTUnwrap(format.item(withTitle: "提升标题级别"))
    try await selectFirstParagraph(in: web, anchor: 2, head: 0)
    _ = try await web.evaluateJavaScript(
      """
      const receiveHeading = window.darter.receive;
      let heldHeading, heldPermission;
      window.darter.receive = serialized => {
        const message = JSON.parse(serialized);
        if (message.command === 'formatIncreaseHeading') heldHeading = serialized;
        else if (message.type === 'setBlockMathEditingAllowed') heldPermission = serialized;
        else receiveHeading(serialized);
      };
      true;
      """)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(increase))
    controller.inkoraEditorAction(increase)
    _ = try await waitForJavaScriptValue(in: web, script: "typeof heldHeading === 'string'") {
      $0 as? Bool == true
    }
    window.editorIsKey = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    otherWindow.editorIsKey = true
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: otherWindow)
    XCTAssertFalse(controller.validateUserInterfaceItem(increase))
    _ = try await waitForJavaScriptValue(in: web, script: "typeof heldPermission === 'string'") {
      $0 as? Bool == true
    }
    _ = try await web.evaluateJavaScript(
      """
      window.darter.receive = receiveHeading;
      receiveHeading(heldHeading);
      receiveHeading(heldPermission);
      true;
      """)
    let original = try await requestSnapshot(from: controller)
    let other = try await requestSnapshot(from: otherController)
    XCTAssertEqual(original.text, raw)
    XCTAssertEqual(original.revision, 0)
    XCTAssertEqual(other.text, "另一份正文")
    XCTAssertEqual(other.revision, 0)
  }

  @MainActor
  func testNativeSourceBlockFormatMenuAndShortcutsInBothDraftModes() async throws {
    let raw = "正文  \r\n\n## 标题\r\n\r\n* 父项\r\n* 子项  \n  * 孙项\r\n\r\n尾段  \n"
    let (document, controller, wkWeb) = try await loadedEditor(initialText: raw)
    defer { document.close() }
    let web = try XCTUnwrap(wkWeb as? InkoraWebView)
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let format = try XCTUnwrap(menu.item(withTitle: "格式")?.submenu)
    let task = try XCTUnwrap(format.item(withTitle: "任务列表"))
    let indent = try XCTUnwrap(format.item(withTitle: "增加列表缩进"))
    let outdent = try XCTUnwrap(format.item(withTitle: "减少列表缩进"))
    let shortcuts: [(String, String, UInt16, String, String, String)] = [
      ("正文", "0", 29, "标题", "## 标题", "标题"),
      ("一级标题", "1", 18, "正文", "正文", "# 正文"),
      ("二级标题", "2", 19, "正文", "正文", "## 正文"),
      ("三级标题", "3", 20, "正文", "正文", "### 正文"),
      ("四级标题", "4", 21, "正文", "正文", "#### 正文"),
      ("五级标题", "5", 23, "正文", "正文", "##### 正文"),
      ("六级标题", "6", 22, "正文", "正文", "###### 正文"),
      ("有序列表", "&", 26, "正文", "正文", "1. 正文"),
      ("无序列表", "*", 28, "正文", "正文", "- 正文"),
      ("任务列表", "x", 7, "子项", "* 子项", "* [ ] 子项"),
      ("增加列表缩进", "]", 30, "子项", "* 子项  \n  * 孙项", "  * 子项  \n    * 孙项"),
      ("减少列表缩进", "[", 33, "孙项", "  * 孙项", "* 孙项"),
      ("引用", ">", 47, "正文", "正文", "> 正文"),
    ]
    let selectionScript = """
      (() => {
        const area = document.querySelector('textarea#editor');
        return [area.selectionStart, area.selectionEnd, area.selectionDirection];
      })()
      """
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
    for mode in ["source", "split"] {
      _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-\(mode)').click()")
      for (title, key, code, selected, original, changed) in shortcuts {
        let item = try XCTUnwrap(format.item(withTitle: title))
        XCTAssertEqual(item.keyEquivalent, key)
        let result = normalized.replacingOccurrences(of: original, with: changed)
        let character = key == "x" ? "≈" : key
        let event = try XCTUnwrap(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: item.keyEquivalentModifierMask,
            timestamp: 0, windowNumber: 0, context: nil, characters: character,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        for keyboard in [false, true] {
          _ = try await web.evaluateJavaScript(
            """
            (() => {
              const area = document.querySelector('textarea#editor');
              const start = area.value.indexOf('\(selected)');
              area.focus(); area.setSelectionRange(start, start + 2, 'backward');
            })()
            """)
          let before = try await web.evaluateJavaScript(selectionScript)
          await refreshMenu(format, using: menus, in: controller)
          guard controller.validateUserInterfaceItem(item) else {
            return XCTFail("\(mode) \(title) 应启用")
          }
          if selected == "正文" {
            XCTAssertFalse(controller.validateUserInterfaceItem(indent))
            XCTAssertFalse(controller.validateUserInterfaceItem(outdent))
          }
          if keyboard {
            guard web.performKeyEquivalent(with: event) else {
              return XCTFail("\(mode) \(title) 快捷键应交给源码命令")
            }
          } else {
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
          }
          _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
            $0 as? String == result
          }
          let after = try await web.evaluateJavaScript(selectionScript)
          let afterStart = (result as NSString).range(of: selected).location
          XCTAssertEqual(after as? NSArray, [afterStart, afterStart + 2, "backward"])
          if item === task {
            await refreshMenu(format, using: menus, in: controller)
            XCTAssertTrue(controller.validateUserInterfaceItem(task))
            XCTAssertEqual(task.state, .on)
            if mode == "split" {
              let preview = try await web.evaluateJavaScript(
                "document.querySelector('.source-split-preview li[data-task-state]')?.textContent.trim()"
              )
              XCTAssertTrue((preview as? String)?.hasPrefix("子项") == true)
            }
          }
          if let matchedHeading = EditorCommandMenus.textStyleShortcuts.first(where: {
            $0.0 == title
          }) {
            await refreshMenu(format, using: menus, in: controller)
            XCTAssertFalse(controller.validateUserInterfaceItem(item))
            XCTAssertEqual(item.state, .on, matchedHeading.0)
          }
          XCTAssertEqual(document.bridgeRevision, 0)
          XCTAssertFalse(document.isDocumentEdited)
          try await waitForEditorCommand(.undo, enabled: true, in: controller)
          controller.inkoraUndo(nil)
          _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
            $0 as? String == normalized
          }
          let restored = try await web.evaluateJavaScript(selectionScript)
          XCTAssertEqual(restored as? NSArray, before as? NSArray)
          if item === task {
            try await waitForEditorCommand(.redo, enabled: true, in: controller)
            if mode == "split" {
              _ = try await waitForJavaScriptValue(
                in: web,
                script: "!document.querySelector('.source-split-preview li[data-task-state]')"
              ) { $0 as? Bool == true }
            }
            controller.inkoraRedo(nil)
            _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
              $0 as? String == result
            }
            let redone = try await web.evaluateJavaScript(selectionScript)
            XCTAssertEqual(redone as? NSArray, after as? NSArray)
            if mode == "split" {
              _ = try await waitForJavaScriptValue(
                in: web,
                script: "!!document.querySelector('.source-split-preview li[data-task-state]')"
              ) { $0 as? Bool == true }
            }
            controller.inkoraUndo(nil)
            _ = try await waitForJavaScriptValue(in: web, script: editorTextScript) {
              $0 as? String == normalized
            }
          }
        }
      }
      _ = try await web.evaluateJavaScript("document.querySelector('.source-draft-cancel').click()")
      let canceled = try await requestSnapshot(from: controller)
      XCTAssertEqual(canceled.text, raw)
      XCTAssertEqual(canceled.revision, 0)
    }
  }

  @MainActor
  func testParagraphTaskShortcutCreatesCheckboxAndExactSnapshot() async throws {
    for (keys, checked) in [("[ ] sd", false), ("[x] sd", true)] {
      let (document, controller, web) = try await loadedEditor(initialText: "")
      defer { _ = document }
      let literal = try XCTUnwrap(String(data: JSONEncoder().encode(keys), encoding: .utf8))
      _ = try await web.evaluateJavaScript("document.querySelector('#editor').focus()")
      // Each keydown runs the real auto-pair handler. WebKit inserts the
      // uncanceled keys and gives ProseMirror its normal text input events.
      _ = try await web.callAsyncJavaScript(
        """
        const editor = document.querySelector('#editor');
        for (const key of \(literal)) {
          const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true });
          if (editor.dispatchEvent(event)) document.execCommand('insertText', false, key);
          await new Promise(resolve => setTimeout(resolve, 0));
        }
        """,
        arguments: [:], in: nil, contentWorld: .page
      )
      let result = try await web.evaluateJavaScript(
        """
        (() => {
          const box = document.querySelector('#editor .inkora-task-checkbox');
          const label = document.querySelector('#editor .inkora-task-content p');
          return box && label ? { checked: box.checked, text: label.textContent } : null;
        })()
        """)
      let task = try XCTUnwrap(result as? [String: Any], keys)
      XCTAssertEqual(task["checked"] as? Bool, checked)
      XCTAssertEqual(task["text"] as? String, "sd")
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.text, "- " + keys)
    }
  }

  @MainActor
  func testConsecutiveListEntersExitBeforeChineseInput() async throws {
    for (raw, marker) in [
      ("- dsf", "- "),
      ("- [x] dsf", "- [ ] "),
      ("[ ] sd\n\n- \n- \n\n- dsf", "- "),
    ] {
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      defer { _ = document }
      _ = try await web.callAsyncJavaScript(
        """
        const editor = document.querySelector('#editor');
        editor.focus();
        const text = Array.from(editor.querySelectorAll('li p')).at(-1).lastChild;
        getSelection().collapse(text, text.length);
        document.dispatchEvent(new Event('selectionchange'));
        await new Promise(resolve => setTimeout(resolve, 0));
        """,
        arguments: [:], in: nil, contentWorld: .page
      )
      for expected in [raw + "\n" + marker, raw + "\n\n"] {
        let handled = try await web.evaluateJavaScript(
          """
          !document.querySelector('#editor').dispatchEvent(new KeyboardEvent('keydown', {
            key: 'Enter', keyCode: 13, bubbles: true, cancelable: true
          }))
          """)
        XCTAssertEqual(handled as? Bool, true, raw)
        let snapshot = try await requestSnapshot(from: controller)
        XCTAssertEqual(snapshot.text, expected, raw)
      }
      let inserted = try await web.evaluateJavaScript(
        "document.execCommand('insertText', false, '后续')")
      XCTAssertEqual(inserted as? Bool, true, raw)
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelector('#editor > p:last-child')?.textContent ?? ''"
      ) { $0 as? String == "后续" }
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(snapshot.text, raw + "\n\n后续", raw)
      let blocked = try await web.evaluateJavaScript(
        "document.body.textContent.includes('当前原文需要源码修复，保存已阻断')")
      XCTAssertEqual(blocked as? Bool, false, raw)
    }
  }

  @MainActor
  func testTaskCheckboxTrustedMouseTogglesFromParagraphCaret() async throws {
    let raw = "[ ] sadf\n\n- [ ] dsf"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let window = taskCheckboxWindow(controller, web)
    defer {
      window.close()
      document.close()
    }
    try await placeTaskTestCaret(in: web, paragraph: "#editor > p")
    let selection = "[getSelection().anchorNode?.textContent, getSelection().anchorOffset]"
    let caret = try await web.evaluateJavaScript(selection) as? NSArray
    XCTAssertEqual(caret, ["[ ] sadf", 8])

    try await clickTaskCheckbox(in: web, index: 0)
    try await assertTaskCheckbox(in: web, index: 0, checked: true)
    let checked = try await requestSnapshot(from: controller)
    XCTAssertEqual(checked.text, "[ ] sadf\n\n- [x] dsf")
    XCTAssertEqual(checked.revision, 1)

    try await clickTaskCheckbox(in: web, index: 0)
    try await assertTaskCheckbox(in: web, index: 0, checked: false)
    let unchecked = try await requestSnapshot(from: controller)
    XCTAssertEqual(unchecked.text, raw)
    XCTAssertEqual(unchecked.revision, 2)
    let finalCaret = try await web.evaluateJavaScript(selection) as? NSArray
    XCTAssertEqual(finalCaret, caret)
  }

  private final class TaskCheckboxWindow: NSWindow {
    override var isKeyWindow: Bool { true }
  }

  @MainActor
  func testTaskCheckboxTrustedMouseTogglesEmptyItems() async throws {
    for suffix in ["", "\n- [ ] dsf", "\r\n- [ ] dsf"] {
      let (document, controller, web) = try await loadedEditor(initialText: "- [ ] " + suffix)
      let window = taskCheckboxWindow(controller, web)
      defer {
        window.close()
        document.close()
      }
      try await clickTaskCheckbox(in: web, index: 0)
      try await assertTaskCheckbox(in: web, index: 0, checked: true)
      let snapshot = try await requestSnapshot(from: controller)
      XCTAssertEqual(Data(snapshot.text.utf8), Data(("- [x] " + suffix).utf8))
      XCTAssertEqual(snapshot.revision, 1)
    }
  }

  @MainActor
  func testTaskCheckboxTrustedMousePreservesCompositionAndSupportsSpace() async throws {
    let (document, controller, web) = try await loadedEditor(initialText: "before\n\n- [ ] dsf")
    let window = taskCheckboxWindow(controller, web)
    defer {
      window.close()
      document.close()
    }
    let box = "document.querySelector('#editor .inkora-task-checkbox')"
    try await beginSyntheticVisualComposition(in: web, text: "中文")

    try await clickTaskCheckbox(in: web, index: 0)
    _ = try await waitForJavaScriptValue(
      in: web, script: "taskMouseEvents.some(e => e[0] === 'click' && e[1])"
    ) {
      $0 as? Bool == true
    }
    let duringComposition = try await web.evaluateJavaScript(
      "document.querySelector('#editor > p').textContent === '中文' && !\(box).checked && document.activeElement.id === 'editor'"
    )
    XCTAssertEqual(duringComposition as? Bool, true)
    XCTAssertEqual(document.bridgeRevision, 0)

    try await endSyntheticVisualComposition(in: web)
    let composed = try await requestSnapshot(from: controller)
    XCTAssertEqual(composed.text, "中文\n\n- [ ] dsf")
    XCTAssertEqual(composed.revision, 1)

    _ = try await web.evaluateJavaScript("\(box).click(); \(box).focus()")
    let checked = try await requestSnapshot(from: controller)
    XCTAssertEqual(checked.text, "中文\n\n- [x] dsf")
    XCTAssertEqual(checked.revision, 2)
    let focused = try await web.evaluateJavaScript("document.activeElement === \(box)")
    XCTAssertEqual(focused as? Bool, true)

    for kind in [NSEvent.EventType.keyDown, .keyUp] {
      let space = try XCTUnwrap(
        NSEvent.keyEvent(
          with: kind, location: .zero, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false,
          keyCode: 49))
      if kind == .keyDown { web.keyDown(with: space) } else { web.keyUp(with: space) }
    }
    _ = try await waitForJavaScriptValue(in: web, script: "!\(box).checked") { $0 as? Bool == true }
    let unchecked = try await requestSnapshot(from: controller)
    XCTAssertEqual(unchecked.text, "中文\n\n- [ ] dsf")
    XCTAssertEqual(unchecked.revision, 3)
  }

  @MainActor
  func testTaskCheckboxPreviewAlignsEnglishAndChineseFirstLines() async throws {
    let raw = "[ ] sadf\n\n- [ ] dsf\n- [x] dsf\n- [ ] 中文任务对齐\n- [x] 已勾选中文任务"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let window = taskCheckboxWindow(controller, web)
    defer {
      window.close()
      document.close()
    }
    let result = try await web.evaluateJavaScript(
      """
      Array.from(document.querySelectorAll('#editor .inkora-task-checkbox'), box => {
        const label = box.closest('li').querySelector('p');
        const range = document.createRange();
        range.selectNodeContents(label);
        const text = range.getClientRects()[0], rect = box.getBoundingClientRect();
        const tick = getComputedStyle(box, '::after'), style = getComputedStyle(label);
        return { width: rect.width, height: rect.height,
                 delta: rect.top + rect.height / 2 - (text.top + text.height / 2),
                 font: style.fontSize, line: parseFloat(style.lineHeight),
                 tick: tick.borderBottomWidth === '2px' && tick.borderBottomColor === 'rgb(255, 255, 255)' };
      })
      """)
    let rows = try XCTUnwrap(result as? [[String: Any]])
    XCTAssertEqual(rows.count, 4)
    for (index, row) in rows.enumerated() {
      XCTAssertEqual(row["width"] as? Double, 15)
      XCTAssertEqual(row["height"] as? Double, 15)
      XCTAssertLessThanOrEqual(abs(try XCTUnwrap(row["delta"] as? Double)), 2)
      XCTAssertEqual(row["font"] as? String, "17px")
      XCTAssertEqual(try XCTUnwrap(row["line"] as? Double), 30.6, accuracy: 0.1)
      XCTAssertEqual(row["tick"] as? Bool, index % 2 == 1)
    }

    if let path = ProcessInfo.processInfo.environment["INKORA_TASK_PREVIEW_PATH"] {
      let image = try await web.takeSnapshot(configuration: WKSnapshotConfiguration())
      let tiff = try XCTUnwrap(image.tiffRepresentation)
      let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
      let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
      try png.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
  }

  @MainActor
  private func taskCheckboxWindow(_ controller: EditorViewController, _ web: WKWebView) -> NSWindow
  {
    let window = TaskCheckboxWindow(contentViewController: controller)
    window.setContentSize(NSSize(width: 800, height: 430))
    window.contentView?.layoutSubtreeIfNeeded()
    XCTAssertTrue(window.makeFirstResponder(web))
    return window
  }

  @MainActor
  private func placeTaskTestCaret(in web: WKWebView, paragraph: String) async throws {
    _ = try await web.callAsyncJavaScript(
      """
      document.querySelector('#editor').focus();
      const text = document.querySelector(paragraph).firstChild;
      getSelection().collapse(text, text.length);
      document.dispatchEvent(new Event('selectionchange'));
      await new Promise(resolve => setTimeout(resolve, 0));
      """, arguments: ["paragraph": paragraph], in: nil, contentWorld: .page)
  }

  @MainActor
  private func clickTaskCheckbox(in web: WKWebView, index: Int) async throws {
    let result = try await waitForJavaScriptValue(
      in: web,
      script:
        """
        (() => {
          const boxes = document.querySelectorAll('#editor .inkora-task-checkbox');
          const box = boxes[\(index)];
          if (!box) return { error: `No checkbox at index \(index); found ${boxes.length}` };
          const r = box.getBoundingClientRect();
          const x = r.left + r.width / 2, y = r.top + r.height / 2;
          const hit = document.elementFromPoint(x, y);
          if (hit !== box) return { error: `Checkbox at (${x}, ${y}) hit ${hit?.outerHTML.slice(0, 200)}` };
          window.taskMouseEvents = [];
          for (const name of ['mousedown', 'mouseup', 'click']) {
            box.addEventListener(name, e => taskMouseEvents.push([name, e.isTrusted]), { once: true });
          }
          return [x, y];
        })()
        """
    ) { $0 is [Double] }
    let point = try XCTUnwrap(result as? [Double], "\(String(describing: result))")
    let window = try XCTUnwrap(web.window)
    let location = web.convert(
      NSPoint(x: point[0], y: web.isFlipped ? point[1] : web.bounds.height - point[1]), to: nil)
    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try XCTUnwrap(
        NSEvent.mouseEvent(
          with: kind, location: location, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0))
      if kind == .leftMouseDown { web.mouseDown(with: event) } else { web.mouseUp(with: event) }
    }
  }

  @MainActor
  private func assertTaskCheckbox(in web: WKWebView, index: Int, checked: Bool) async throws {
    _ = try await waitForJavaScriptValue(
      in: web, script: "taskMouseEvents.some(e => e[0] === 'click')"
    ) {
      $0 as? Bool == true
    }
    let result = try await web.evaluateJavaScript(
      """
      (() => {
        const box = document.querySelectorAll('#editor .inkora-task-checkbox')[\(index)];
        const tick = getComputedStyle(box, '::after');
        return { checked: box.checked, tick: tick.borderBottomWidth === '2px',
                 editable: box.isContentEditable,
                 events: JSON.stringify(window.taskMouseEvents) };
      })()
      """)
    let state = try XCTUnwrap(result as? [String: Any])
    let events = state["events"] as? String ?? ""
    XCTAssertEqual(state["checked"] as? Bool, checked, events)
    XCTAssertEqual(state["tick"] as? Bool, checked, events)
    XCTAssertEqual(
      state["editable"] as? Bool, false, "Checkbox must be outside the editable projection")
    XCTAssertEqual(events, "[[\"mousedown\",true],[\"mouseup\",true],[\"click\",true]]")
  }

  @MainActor
  func testTaskCheckboxGeometryInVisualEditorAndSplitPreview() async throws {
    let raw = """
      - 普通项
      - [ ] 啊阿萨
      - [x] \(String(repeating: "中文长段需要自动折行", count: 10))

        后续段落

        - 普通子项
        - [X] 嵌套任务

      1. 普通有序项
      2. [ ] 有序任务
      """
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    web.frame = NSRect(x: 0, y: 0, width: 640, height: 700)

    for (mode, root) in [("visual", "div#editor"), ("split", ".source-split-preview")] {
      if mode == "split" {
        _ = try await web.evaluateJavaScript("document.querySelector('.editor-mode-split').click()")
      }
      _ = try await waitForJavaScriptValue(
        in: web, script: "document.querySelectorAll('\(root) li[data-task-state]').length"
      ) { $0 as? Int == 4 }
      let result = try await web.evaluateJavaScript(
        """
        (() => {
          const textRects = paragraph => {
            const range = document.createRange();
            range.selectNodeContents(paragraph);
            return range.getClientRects();
          };
          const midY = rect => (rect.top + rect.bottom) / 2;
          return Array.from(document.querySelectorAll('\(root) li[data-task-state]'), item => {
            const checkbox = item.querySelector(':scope > .inkora-task-control > .inkora-task-checkbox');
            const content = item.querySelector(':scope > .inkora-task-content');
            const paragraph = content.firstElementChild;
            const text = textRects(paragraph);
            const box = checkbox.getBoundingClientRect();
            const row = {
              width: box.width,
              height: box.height,
              firstLineDelta: Math.abs(midY(box) - midY(text[0])),
              lines: text.length,
              leftInset: box.left - item.parentElement.getBoundingClientRect().left,
              checked: checkbox.checked,
              disabled: checkbox.disabled,
              firstMargin: parseFloat(getComputedStyle(paragraph).marginTop),
              lastMargin: parseFloat(getComputedStyle(content.lastElementChild).marginBottom)
            };
            const plainParagraph = item.previousElementSibling?.querySelector(':scope > p');
            if (plainParagraph) {
              row.bodyDelta = Math.abs(content.getBoundingClientRect().left - textRects(plainParagraph)[0].left);
            }
            const nested = content.querySelector(':scope > ul');
            if (nested) {
              row.nestedGap = nested.getBoundingClientRect().top - paragraph.getBoundingClientRect().bottom;
              row.paragraphMargin = parseFloat(getComputedStyle(paragraph.nextElementSibling).marginTop);
            }
            return row;
          });
        })()
        """)
      let rows = try XCTUnwrap(result as? [[String: NSNumber]])
      guard rows.count == 4 else { return XCTFail("\(mode) 应渲染四个任务项") }
      for (index, row) in rows.enumerated() {
        let label = "\(mode) 任务 \(index + 1) \(row)"
        let width = try XCTUnwrap(row["width"]?.doubleValue)
        let height = try XCTUnwrap(row["height"]?.doubleValue)
        XCTAssertTrue((14...17).contains(width), label)
        XCTAssertLessThan(abs(width - height), 0.5, label)
        XCTAssertLessThanOrEqual(try XCTUnwrap(row["firstLineDelta"]?.doubleValue), 2, label)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(row["leftInset"]?.doubleValue), 0, label)
        XCTAssertEqual(row["checked"]?.boolValue, index == 1 || index == 2, label)
        XCTAssertEqual(row["disabled"]?.boolValue, mode == "split", label)
        XCTAssertEqual(row["firstMargin"]?.doubleValue, 0, label)
        XCTAssertEqual(row["lastMargin"]?.doubleValue, 0, label)
        if index == 1 {
          XCTAssertGreaterThan(try XCTUnwrap(row["lines"]?.intValue), 1, label)
          XCTAssertGreaterThanOrEqual(try XCTUnwrap(row["nestedGap"]?.doubleValue), -1, label)
          XCTAssertGreaterThan(try XCTUnwrap(row["paragraphMargin"]?.doubleValue), 0, label)
        } else {
          XCTAssertEqual(row["lines"]?.intValue, 1, label)
          XCTAssertLessThanOrEqual(try XCTUnwrap(row["bodyDelta"]?.doubleValue), 1.5, label)
        }
      }
    }
    XCTAssertEqual(document.bridgeRevision, 0)
    XCTAssertEqual(try document.data(ofType: "net.daringfireball.markdown"), Data(raw.utf8))
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
  }

  @MainActor
  func testNativeListFormatMenuActionsAndShortcutsPreserveBytesAndState() async throws {
    let raw = "* 父项\r\n* 中文正文  \r\n\r\n保留   \n"
    let task = "* 父项\r\n* [ ] 中文正文  \r\n\r\n保留   \n"
    let nested = "* 父项\r\n  * [ ] 中文正文  \r\n\r\n保留   \n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let revision = document.bridgeRevision
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: menu, editMenu: NSMenu())
    let format = try XCTUnwrap(menu.item(withTitle: "格式")?.submenu)
    let toggle = try XCTUnwrap(format.item(withTitle: "任务列表"))
    let indent = try XCTUnwrap(format.item(withTitle: "增加列表缩进"))
    let outdent = try XCTUnwrap(format.item(withTitle: "减少列表缩进"))
    XCTAssertEqual(toggle.keyEquivalent, "x")
    XCTAssertEqual(toggle.keyEquivalentModifierMask, [.command, .option])
    XCTAssertEqual(indent.keyEquivalent, "]")
    XCTAssertEqual(outdent.keyEquivalent, "[")
    for item in [toggle, indent, outdent] { item.target = controller }
    _ = try await web.evaluateJavaScript(
      """
      (() => {
        const view = document.querySelector('#editor'); view.focus();
        const text = view.querySelector('li:nth-child(2) p').firstChild;
        getSelection().setBaseAndExtent(text, 2, text, 0);
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(toggle))
    XCTAssertEqual(toggle.state, .off)
    XCTAssertTrue(controller.validateUserInterfaceItem(indent))
    XCTAssertFalse(controller.validateUserInterfaceItem(outdent))

    func shortcut(_ key: String, characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags)
      throws -> NSEvent
    {
      try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers,
          timestamp: 0, windowNumber: 0, context: nil, characters: characters,
          charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
    }
    controller.inkoraEditorAction(toggle)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('li[data-task-state]')"
    ) {
      $0 as? Bool == true
    }
    var snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, task)
    XCTAssertEqual(snapshot.revision, revision + 1)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(toggle))
    XCTAssertEqual(toggle.state, .on)

    XCTAssertTrue(
      format.performKeyEquivalent(
        with: try shortcut("]", characters: "]", code: 30, modifiers: [.command])))
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('li li[data-task-state]')"
    ) {
      $0 as? Bool == true
    }
    snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, nested)
    XCTAssertEqual(snapshot.revision, revision + 2)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(outdent))
    XCTAssertFalse(controller.validateUserInterfaceItem(indent))
    XCTAssertTrue(
      format.performKeyEquivalent(
        with: try shortcut("[", characters: "[", code: 33, modifiers: [.command])))
    _ = try await waitForJavaScriptValue(in: web, script: "!document.querySelector('li li')") {
      $0 as? Bool == true
    }
    snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, task)
    XCTAssertEqual(snapshot.revision, revision + 3)

    // A shortcut still goes through the native bridge before reopening the menu.
    XCTAssertTrue(
      web.performKeyEquivalent(
        with: try shortcut("x", characters: "≈", code: 7, modifiers: [.command, .option])))
    _ = try await waitForJavaScriptValue(
      in: web, script: "!document.querySelector('li[data-task-state]')"
    ) {
      $0 as? Bool == true
    }
    snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, revision + 4)
    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('li[data-task-state]')"
    ) {
      $0 as? Bool == true
    }
    snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, task)
    let reverse = try await web.evaluateJavaScript(
      """
      (() => {
        const selection = getSelection();
        const range = document.createRange();
        range.setStart(selection.anchorNode, selection.anchorOffset);
        range.setEnd(selection.focusNode, selection.focusOffset);
        return range.collapsed && selection.getRangeAt(0).cloneContents().textContent === '中文';
      })()
      """)
    XCTAssertEqual(reverse as? Bool, true)
  }

  @MainActor
  func testFormatMenuClearsProofAfterMovingToAnUnsupportedSelection() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "a\nb\n")
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let format = try XCTUnwrap(mainMenu.item(withTitle: "格式")?.submenu)
    let code = try XCTUnwrap(format.item(withTitle: "行内代码"))

    try await selectFirstParagraph(in: webView, anchor: 1, head: 0)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(code))
    try await selectFirstParagraph(in: webView, anchor: 2, head: 1)
    try await waitForEditorCommand(.formatInlineCode, enabled: false, in: controller)
    await refreshMenu(format, using: menus, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(code))
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, document.text)
  }

  @MainActor
  func testNativeTableMenuDisablesCommandsThatCannotCommitInTheDocument() async throws {
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let table = try XCTUnwrap(
      mainMenu.item(withTitle: "插入")?.submenu?.item(withTitle: "表格")?.submenu)
    let raw = "| A | B |\n| --- | --- |\n| 一 | 二 |\n"
    let cases = [
      ("删除当前列", "- upper\n\nA |  B\n--- |  ---\n一 |  二\n", false, 0, table),
      ("右对齐", "[^bad label]: /target\n\n" + raw, true, 1, table),
      (
        "右对齐", "[^bad label]: /target\n\n" + raw, true, 1,
        try XCTUnwrap(table.item(withTitle: "整表对齐")?.submenu)
      ),
    ]
    for (title, input, sourceCommit, column, menu) in cases {
      let (document, controller, web) = try await loadedEditor(
        initialText: sourceCommit ? raw : input)
      if sourceCommit {
        controller.performEditorCommand(.sourceMode)
        _ = try await waitForJavaScriptValue(
          in: web, script: "!!document.querySelector('textarea#editor')"
        ) {
          $0 as? Bool == true
        }
        try await replaceSourceDraft(in: web, with: input)
        try await applySourceDraft(in: web)
        _ = try await web.evaluateJavaScript(
          "document.querySelector('.editor-mode-visual').click()")
        _ = try await waitForJavaScriptValue(
          in: web, script: "!!document.querySelector('#editor.ProseMirror')"
        ) { $0 as? Bool == true }
      }
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('#editor.ProseMirror').focus();
        const cell = document.querySelectorAll('#editor td')[\(column)].firstChild;
        getSelection().setBaseAndExtent(cell, 1, cell, 0);
        document.dispatchEvent(new Event('selectionchange'));
        """)
      let before = try await requestSnapshot(from: controller)
      XCTAssertEqual(before.text, input)
      let canUndo = controller.canPerformEditorCommand(.undo)
      let item = try XCTUnwrap(menu.item(withTitle: title))
      await refreshMenu(menu, using: menus, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(item), title)
      _ = NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item)
      await refreshMenu(menu, using: menus, in: controller)
      let after = try await requestSnapshot(from: controller)
      XCTAssertEqual(after.text, before.text)
      XCTAssertEqual(after.revision, before.revision)
      XCTAssertEqual(document.bridgeRevision, before.revision)
      XCTAssertEqual(controller.canPerformEditorCommand(.undo), canUndo)
      let direction = try await web.evaluateJavaScript(
        "getSelection().anchorOffset === 1 && getSelection().focusOffset === 0")
      XCTAssertEqual(direction as? Bool, true)
    }
  }

  @MainActor
  func testMeasureTableSubmenuOnProductionSamples() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let path = environment["INKORA_TABLE_MENU_PROBE_DIR"] else {
      throw XCTSkip("需要仓库生成的性能样本")
    }
    let sample = try String(
      contentsOf: URL(fileURLWithPath: path).appendingPathComponent("large.md"), encoding: .utf8)
    let paragraph = String(repeating: "中文原文编辑格式", count: 4) + "\r\n\r\n"
    let regular = "\n\n| 列甲 | 列乙 |\n| --- | --- |\n| 中文 | 二 |\n"
    let brackets = regular.replacingOccurrences(of: "中文", with: "`[一]`")
    let reference = regular.replacingOccurrences(of: "中文", with: "[一][review-target]")
    let definition = "[review-target]: /review-only\n\n"
    let large = String(repeating: sample + "\n", count: 3)
    let samples = [
      ("regular", String(repeating: paragraph, count: 3700), regular),
      ("regular", sample, regular), ("regular", large, regular),
      ("brackets", sample, brackets), ("brackets", large, brackets),
      ("reference", definition + sample, reference), ("reference", definition + large, reference),
    ]
    let mainMenu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: NSMenu())
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let table = try XCTUnwrap(insert.item(withTitle: "表格")?.submenu)
    let align = try XCTUnwrap(table.item(withTitle: "右对齐"))
    let action = try XCTUnwrap(align.action)
    let filter = environment["INKORA_TABLE_MENU_PROBE_CASE"]
    let selected = samples.filter { filter == nil || filter == $0.0 }
    XCTAssertFalse(selected.isEmpty)
    let referenceHref =
      "Array.from(document.querySelectorAll('#editor table')).at(-1).querySelector('td a').getAttribute('href')"
    for (variant, body, suffix) in selected {
      let raw = body + suffix
      let (document, controller, web) = try await loadedEditor(initialText: raw)
      if variant == "reference" {
        let href = try await web.evaluateJavaScript(referenceHref)
        XCTAssertEqual(href as? String, "/review-only")
      }
      func select(_ column: String) async throws {
        _ = try await web.evaluateJavaScript(
          """
          (() => {
            document.querySelector('#editor').focus();
            const table = Array.from(document.querySelectorAll('#editor table')).at(-1);
            const cell = table.querySelector('td:\(column)');
            getSelection().collapse((cell.querySelector('code, a') ?? cell).firstChild, 1);
            document.dispatchEvent(new Event('selectionchange'));
          })()
          """)
      }
      func measure(_ label: String, in menu: NSMenu) async -> Bool {
        let start = ContinuousClock.now
        await refreshMenu(menu, using: menus, in: controller)
        let elapsed = start.duration(to: .now)
        let enabled = controller.validateUserInterfaceItem(align)
        print("TABLE MENU PERF \(variant) \(raw.utf8.count) \(label) \(elapsed) enabled=\(enabled)")
        return enabled
      }
      try await select("last-child")
      _ = await measure("ordinary", in: insert)
      let cold = await measure("cold", in: table)
      XCTAssertTrue(cold, "cold \(raw.utf8.count)")
      let hot = await measure("hot", in: table)
      XCTAssertTrue(hot, "hot \(raw.utf8.count)")
      try await select("first-child")
      let moved = await measure("moved", in: table)
      XCTAssertTrue(moved, "moved \(raw.utf8.count)")
      if moved {
        let start = ContinuousClock.now
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: align))
        while document.bridgeRevision == 0 && start.duration(to: .now) < .seconds(5) {
          try await Task.sleep(for: .milliseconds(10))
        }
        let submitted = start.duration(to: .now)
        XCTAssertEqual(document.bridgeRevision, 1)
        if variant == "reference" {
          let href = try await web.evaluateJavaScript(referenceHref)
          XCTAssertEqual(href as? String, "/review-only")
        }
        let column =
          "Array.from(document.querySelectorAll('#editor table')).at(-1).querySelector('th').style.textAlign"
        _ = try await waitForJavaScriptValue(in: web, script: column) { $0 as? String == "right" }
        let delta = try await requestSnapshot(from: controller)
        let elapsed = start.duration(to: .now)
        print(
          "TABLE MENU PERF \(variant) \(raw.utf8.count) commit \(submitted) revision=\(delta.revision)"
        )
        print(
          "TABLE MENU PERF \(variant) \(raw.utf8.count) action \(elapsed) revision=\(delta.revision)"
        )
        XCTAssertEqual(delta.revision, 1)
        XCTAssertTrue(
          delta.text == body
            + suffix.replacingOccurrences(of: "| --- | --- |", with: "| ---: | --- |"))
        XCTAssertEqual(document.bridgeRevision, 1)
      }
    }
  }

  @MainActor
  func testScopedMenuQueriesAndActionsOnLargeChineseDocuments() async throws {
    let mainMenu = NSMenu()
    let edit = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: mainMenu, editMenu: edit)
    let insert = try XCTUnwrap(mainMenu.item(withTitle: "插入")?.submenu)
    let format = try XCTUnwrap(mainMenu.item(withTitle: "格式")?.submenu)
    let find = try XCTUnwrap(edit.item(withTitle: "查找…"))
    let tableSubmenu = try XCTUnwrap(insert.item(withTitle: "表格")?.submenu)
    let table = try XCTUnwrap(tableSubmenu.items.first)
    let bold = try XCTUnwrap(format.item(withTitle: "粗体"))
    for bytes in [251_600, 370_000] {
      let paragraph = String(repeating: "中文原文编辑格式", count: 4) + "\r\n\r\n"
      let body = String(repeating: paragraph, count: bytes / 100)
      XCTAssertEqual(body.utf8.count, bytes)
      let raw = body + (bytes == 370_000 ? "| 列甲 | 列乙 |\r\n| --- | --- |\r\n| 一 | 二 |\r\n" : "")
      let (document, controller, webView) = try await loadedEditor(initialText: raw)
      XCTAssertNil(webView.window)
      let revision = document.bridgeRevision

      @MainActor
      func timed(_ name: String, _ action: () async throws -> Void) async rethrows {
        let start = ContinuousClock.now
        try await action()
        let elapsed = start.duration(to: .now)
        print("Format query \(bytes) B \(name) \(elapsed)")
        XCTAssertLessThan(elapsed, .seconds(5), "\(name) \(bytes) B")
      }

      try await selectFirstParagraph(in: webView, anchor: 6, head: 2)
      try await timed("find") {
        await refreshMenu(edit, using: menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(find))
        XCTAssertFalse(controller.validateUserInterfaceItem(bold))
        controller.inkoraEditorAction(find)
        _ = try await waitForJavaScriptValue(
          in: webView, script: "document.activeElement.matches('.search-panel-query')"
        ) { $0 as? Bool == true }
      }
      _ = try await webView.evaluateJavaScript(
        "document.querySelector('.search-panel-close').click()")

      try await selectFirstParagraph(in: webView, anchor: 9, head: 5)
      try await timed("insert table dialog") {
        await refreshMenu(insert, using: menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(table))
        XCTAssertFalse(controller.validateUserInterfaceItem(bold))
        controller.inkoraEditorAction(table)
        _ = try await waitForJavaScriptValue(
          in: webView, script: "!!document.querySelector('.inkora-table-size-dialog')"
        ) { $0 as? Bool == true }
      }
      _ = try await webView.evaluateJavaScript(
        "document.querySelector('.inkora-table-size-dialog').dispatchEvent(new Event('cancel', {cancelable: true}))"
      )
      XCTAssertEqual(document.bridgeRevision, revision)

      try await selectFirstParagraph(in: webView, anchor: 6, head: 2)
      await timed("format menu") {
        await refreshMenu(format, using: menus, in: controller)
        XCTAssertTrue(controller.validateUserInterfaceItem(bold))
      }
      try await timed("bold") {
        controller.inkoraEditorAction(bold)
        _ = try await waitForJavaScriptValue(
          in: webView, script: "document.querySelector('#editor strong')?.textContent === '原文编辑'"
        ) { $0 as? Bool == true }
      }
      let committed = try await requestSnapshot(from: controller)
      XCTAssertEqual(committed.revision, revision + 1)
      XCTAssertEqual(committed.text, String(raw.prefix(2)) + "**原文编辑**" + String(raw.dropFirst(6)))

      if bytes == 370_000 {
        _ = try await webView.evaluateJavaScript(
          """
          document.querySelector('#editor').focus();
          getSelection().collapse(document.querySelector('#editor td:last-child').firstChild, 1);
          document.dispatchEvent(new Event('selectionchange'));
          """)
        let alignment = try XCTUnwrap(tableSubmenu.item(withTitle: "整表对齐")?.submenu)
        let align = try XCTUnwrap(alignment.item(withTitle: "右对齐"))
        await timed("ordinary insert menu in a table") {
          await refreshMenu(insert, using: menus, in: controller)
          XCTAssertFalse(controller.validateUserInterfaceItem(align))
        }
        await timed("table submenu") {
          await refreshMenu(tableSubmenu, using: menus, in: controller)
          XCTAssertTrue(controller.validateUserInterfaceItem(align))
        }
        try await timed("table alignment") {
          controller.inkoraEditorAction(align)
          _ = try await waitForJavaScriptValue(
            in: webView, script: "document.querySelector('#editor td:last-child').style.textAlign"
          ) { $0 as? String == "right" }
        }
        let aligned = try await requestSnapshot(from: controller)
        XCTAssertEqual(
          aligned.text,
          committed.text.replacingOccurrences(of: "--- | --- |", with: "---: | ---: |")
        )
        XCTAssertEqual(aligned.revision, revision + 2)
      }
    }
  }

  @MainActor
  private func refreshMenu(
    _ menu: NSMenu, using menus: EditorCommandMenus, in controller: EditorViewController
  ) async {
    await withCheckedContinuation { continuation in
      menus.refreshCommands(in: menu, using: controller) { continuation.resume() }
    }
  }

  @MainActor
  private func selectFirstParagraph(in webView: WKWebView, anchor: Int, head: Int) async throws {
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const view = document.querySelector('#editor'); view.focus();
        const text = view.querySelector('p').firstChild;
        getSelection().setBaseAndExtent(text, \(anchor), text, \(head));
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
  }

  @MainActor
  func testNativeSidebarViewMenuTracksTheActiveWindowAndPreservesSelection() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = false
      override var isKeyWindow: Bool { editorIsKey }
    }
    let raw = "标题\r\n\r\n正文  \r\n"
    let (document, editor, web) = try await loadedEditor(initialText: raw)
    let (otherDocument, otherEditor, otherWeb) = try await loadedEditor(initialText: "第二份\n")
    let window = DocumentWindow(contentViewController: editor)
    let otherWindow = DocumentWindow(contentViewController: otherEditor)
    for window in [window, otherWindow] { window.isReleasedWhenClosed = false }
    defer {
      window.close()
      otherWindow.close()
      document.close()
      otherDocument.close()
    }
    window.editorIsKey = true
    editor.performEditorCommand(.sourceMode)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('textarea#editor')"
    ) {
      $0 as? Bool == true
    }
    _ = try await web.evaluateJavaScript(
      "document.querySelector('textarea#editor').setSelectionRange(1, 5, 'backward')")
    let revision = document.bridgeRevision
    let main = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: main, editMenu: NSMenu())
    let menu = try XCTUnwrap(main.item(withTitle: "显示")?.submenu)
    let toggle = try XCTUnwrap(menu.item(withTitle: "显示/隐藏侧栏"))
    let outline = try XCTUnwrap(menu.item(withTitle: "大纲视图"))
    let files = try XCTUnwrap(menu.item(withTitle: "文件夹视图"))
    XCTAssertNil(toggle.target)
    XCTAssertNil(outline.target)
    XCTAssertNil(files.target)

    func expectChecks(
      _ outlineState: NSControl.StateValue, _ filesState: NSControl.StateValue,
      on editor: EditorViewController
    ) {
      _ = editor.validateUserInterfaceItem(outline)
      _ = editor.validateUserInterfaceItem(files)
      XCTAssertEqual(outline.state, outlineState)
      XCTAssertEqual(files.state, filesState)
    }
    func send(_ item: NSMenuItem, to editor: EditorViewController) throws {
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: editor, from: item))
    }
    func waitForSidebar(_ web: WKWebView, _ condition: String) async throws {
      _ = try await waitForJavaScriptValue(in: web, script: condition) { $0 as? Bool == true }
    }

    expectChecks(.off, .off, on: editor)
    try send(outline, to: editor)
    try await waitForSidebar(web, "!document.querySelector('.analysis-panel-collapsed')")
    expectChecks(.on, .off, on: editor)
    _ = try await web.evaluateJavaScript("document.querySelector('.sidebar-view-toggle').click()")
    try await waitForSidebar(web, "!document.querySelector('.sidebar-library').hidden")
    expectChecks(.off, .on, on: editor)

    window.editorIsKey = false
    otherWindow.editorIsKey = true
    expectChecks(.off, .off, on: otherEditor)
    expectChecks(.off, .off, on: editor)
    try send(outline, to: otherEditor)
    try await waitForSidebar(otherWeb, "!document.querySelector('.analysis-panel-collapsed')")
    expectChecks(.on, .off, on: otherEditor)
    try send(outline, to: editor)
    try await waitForSidebar(web, "!document.querySelector('.sidebar-library').hidden")

    otherWindow.editorIsKey = false
    window.editorIsKey = true
    expectChecks(.off, .on, on: editor)
    toggle.target = editor
    defer { toggle.target = nil }
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
        windowNumber: 0, context: nil, characters: "O", charactersIgnoringModifiers: "O",
        isARepeat: false, keyCode: 31))
    XCTAssertTrue(menu.performKeyEquivalent(with: event))
    try await waitForSidebar(web, "!!document.querySelector('.analysis-panel-collapsed')")
    expectChecks(.off, .off, on: editor)
    try send(files, to: editor)
    try await waitForSidebar(
      web,
      "!document.querySelector('.analysis-panel-collapsed') && !document.querySelector('.sidebar-library').hidden"
    )
    expectChecks(.off, .on, on: editor)
    let selection =
      try await web.evaluateJavaScript(
        """
        (() => {
          const source = document.querySelector('textarea#editor');
          return [source.selectionStart, source.selectionEnd, source.selectionDirection];
        })()
        """) as? [Any]
    XCTAssertEqual(selection?[0] as? Int, 1)
    XCTAssertEqual(selection?[1] as? Int, 5)
    XCTAssertEqual(selection?[2] as? String, "backward")
    let snapshot = try await requestSnapshot(from: editor)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, revision)
    XCTAssertFalse(editor.canPerformEditorCommand(.undo))
    XCTAssertFalse(document.isDocumentEdited)
  }

  @MainActor
  func testNativePresentationMenusReachOnlyTheirDocumentAndPreserveSnapshot() async throws {
    let raw = "\u{FEFF}# 标题\r\n\r\n正文。\r\n"
    let first = InkoraDocument()
    try first.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    let second = InkoraDocument()
    try second.read(from: Data("其他文档\n".utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(document: first, resourceBundle: Bundle(for: Self.self))
    let other = EditorViewController(document: second, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    other.loadViewIfNeeded()
    let webView = try XCTUnwrap(controller.view as? WKWebView)
    let otherView = try XCTUnwrap(other.view as? WKWebView)
    webView.setFrameSize(NSSize(width: 1400, height: 900))
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "!!document.querySelector('#editor')"
    ) { $0 as? Bool == true }
    _ = try await waitForJavaScriptValue(
      in: otherView,
      script: "!!document.querySelector('#editor')"
    ) { $0 as? Bool == true }
    _ = try await requestText(from: controller)
    _ = try await requestText(from: other)
    let revision = first.bridgeRevision
    let menu = NSMenu()
    let editMenu = NSMenu()
    let commandMenus = EditorCommandMenus()
    commandMenus.install(in: menu, editMenu: editMenu)
    let items = editMenu.items + menu.items.flatMap { $0.submenu?.items ?? [] }
    let findItem = try XCTUnwrap(items.first { $0.representedObject as? String == "find" })
    XCTAssertNil(findItem.target, "Find must use the active window responder chain")
    XCTAssertEqual(findItem.keyEquivalent, "f")
    XCTAssertEqual(findItem.keyEquivalentModifierMask, [.command])
    controller.inkoraEditorAction(findItem)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script:
        "!document.querySelector('#search-panel-body').hidden && document.activeElement === document.querySelector('.search-panel-query')"
    ) { $0 as? Bool == true }
    let findChrome =
      try await webView.evaluateJavaScript(
        """
        [document.querySelector('.search-panel-mode').value,
         document.querySelector('.search-panel-replacement-controls').hidden]
        """
      ) as! [Any]
    XCTAssertEqual(findChrome[0] as? String, "find")
    XCTAssertEqual(findChrome[1] as? Bool, true)
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.search-panel-close').click()")
    let sourceItem = try XCTUnwrap(items.first { $0.representedObject as? String == "sourceMode" })
    XCTAssertNil(sourceItem.target, "Commands must use the active window responder chain")
    XCTAssertEqual(sourceItem.keyEquivalent, "2")
    XCTAssertEqual(sourceItem.keyEquivalentModifierMask, [.command, .option, .shift])
    controller.inkoraEditorAction(sourceItem)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('textarea#editor')"
    ) {
      $0 as? Bool == true
    }
    let otherMode = try await otherView.evaluateJavaScript(
      "!!document.querySelector('textarea#editor')")
    XCTAssertEqual(otherMode as? Bool, false)
    let sourceFocused = try await webView.evaluateJavaScript(
      "document.activeElement === document.querySelector('textarea#editor')")
    XCTAssertEqual(sourceFocused as? Bool, true)
    let cornerTools = try await webView.evaluateJavaScript(
      """
      (() => {
        const tools = document.querySelector('.editor-corner-tools');
        return tools.querySelectorAll(':scope > button').length === 2 &&
          !tools.querySelector('.corner-mode-toggle, .corner-icon-outline') &&
          !!tools.querySelector('.analysis-panel-toggle .corner-icon-sidebar');
      })()
      """)
    XCTAssertEqual(cornerTools as? Bool, true)
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const area = document.querySelector('textarea#editor');
        area.value = '未提交草稿\\n';
        area.dispatchEvent(new InputEvent('input', {bubbles:true, inputType:'insertText', data:'草稿'}));
      })()
      """)
    try await waitForEditorCommand(.applySource, enabled: true, in: controller)
    let applyItem = try XCTUnwrap(items.first { $0.representedObject as? String == "applySource" })
    XCTAssertTrue(
      controller.validateUserInterfaceItem(applyItem),
      "Shortcut eligibility must not require opening a menu")
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.source-draft-cancel').click()")
    try await waitForEditorCommand(.sourceMode, enabled: true, in: controller)
    controller.performEditorCommand(.sourceMode)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('textarea#editor')"
    ) {
      $0 as? Bool == true
    }
    controller.performEditorCommand(.readingWidth900)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script:
        "document.querySelector('.editor-workspace').style.getPropertyValue('--writing-width')"
    ) {
      $0 as? String == "900px"
    }
    let contentWidthScript = """
      (() => {
        const editor = document.querySelector('#editor');
        const style = getComputedStyle(editor);
        return editor.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
      })()
      """
    let wide = try await webView.evaluateJavaScript(contentWidthScript)
    XCTAssertEqual(wide as? Int, 900)
    controller.performEditorCommand(.visualMode)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('#editor[contenteditable]')"
    ) {
      $0 as? Bool == true
    }
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionstart',{bubbles:true}))"
    )
    try await waitForEditorCommand(.sourceMode, enabled: false, in: controller)
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionend',{bubbles:true}))"
    )
    try await waitForEditorCommand(.sourceMode, enabled: true, in: controller)
    let chrome =
      try await webView.evaluateJavaScript(
        """
        (() => ({
          mode: getComputedStyle(document.querySelector('.editor-mode-source')).display,
          insert: getComputedStyle(document.querySelector('.insert-table')).display,
          bar: getComputedStyle(document.querySelector('.editor-topbar')).position,
          applyHidden: document.querySelector('.source-draft-apply').hidden,
        }))()
        """) as! [String: Any]
    XCTAssertEqual(chrome["mode"] as? String, "none")
    XCTAssertEqual(chrome["insert"] as? String, "none")
    XCTAssertEqual(chrome["bar"] as? String, "absolute")
    XCTAssertEqual(chrome["applyHidden"] as? Bool, true)
    controller.performEditorCommand(.readingWidth760)
    _ = try await waitForJavaScriptValue(in: webView, script: contentWidthScript) {
      $0 as? Int == 760
    }
    let snapshot = try await requestText(from: controller)
    let otherSnapshot = try await requestText(from: other)
    XCTAssertEqual(snapshot, "# 标题\r\n\r\n正文。\r\n")
    XCTAssertEqual(try first.data(ofType: "net.daringfireball.markdown"), Data(raw.utf8))
    XCTAssertEqual(otherSnapshot, "其他文档\n")
    XCTAssertEqual(first.bridgeRevision, revision)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
  }

  @MainActor
  func testEditMenuOpensAndRefocusesReplaceInTheTargetDocument() async throws {
    let raw = "# 保留标题\r\n\r\n正文\n"
    let (document, controller, webView) = try await loadedEditor(initialText: raw)
    let (otherDocument, otherController, otherView) = try await loadedEditor(initialText: "另一个文档\n")
    let app = NSApplication.shared
    let mainMenu = NSMenu()
    let editMenu = NSMenu(title: "Edit")
    let editItem = mainMenu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "")
    editItem.submenu = editMenu
    let commandMenus = EditorCommandMenus()
    commandMenus.install(in: mainMenu, editMenu: editMenu)

    defer {
      otherDocument.close()
      document.close()
    }
    webView.setFrameSize(NSSize(width: 900, height: 650))
    otherView.setFrameSize(NSSize(width: 900, height: 650))

    let findItem = try XCTUnwrap(editMenu.item(withTitle: "查找…"))
    XCTAssertNil(findItem.target)
    try await waitForEditorCommand(.find, enabled: true, in: controller)
    // Supply the document responder in the hostless test and let AppKit match ⌘F.
    findItem.target = controller
    let commandF = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: 0, context: nil, characters: "f",
        charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
    XCTAssertTrue(mainMenu.performKeyEquivalent(with: commandF))
    let focusedMode = """
      (() => {
        const panels = document.querySelectorAll('.search-panel:not([hidden])');
        if (panels.length !== 1 || document.activeElement !== panels[0].querySelector('.search-panel-query')) {
          return null;
        }
        return panels[0].querySelector('.search-panel-mode').value;
      })()
      """
    _ = try await waitForJavaScriptValue(in: webView, script: focusedMode) {
      $0 as? String == "find"
    }

    let replaceItem = try XCTUnwrap(editMenu.item(withTitle: "替换…"))
    let replaceAction = try XCTUnwrap(replaceItem.action)
    XCTAssertNil(replaceItem.target)
    XCTAssertEqual(replaceItem.keyEquivalent, "f")
    XCTAssertEqual(replaceItem.keyEquivalentModifierMask, [.command, .option])
    editMenu.update()
    XCTAssertFalse(replaceItem.isEnabled)
    XCTAssertTrue(controller.validateUserInterfaceItem(replaceItem))
    let revision = document.bridgeRevision
    replaceItem.target = controller
    let optionCommandF = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
        windowNumber: 0, context: nil, characters: "ƒ",
        charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
    XCTAssertTrue(mainMenu.performKeyEquivalent(with: optionCommandF))
    _ = try await waitForJavaScriptValue(in: webView, script: focusedMode) {
      $0 as? String == "replace"
    }

    // Repeat from Replace with focus on the other input and retain the same panel and values.
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const replacement = document.querySelector('.search-panel-replacement');
        replacement.value = 'beta';
        replacement.dispatchEvent(new Event('input', {bubbles:true}));
        replacement.focus();
      })()
      """)
    XCTAssertTrue(app.sendAction(replaceAction, to: controller, from: replaceItem))
    _ = try await waitForJavaScriptValue(in: webView, script: focusedMode) {
      $0 as? String == "replace"
    }
    let replacement = try await webView.evaluateJavaScript(
      "document.querySelector('.search-panel-replacement').value")
    XCTAssertEqual(replacement as? String, "beta")
    XCTAssertTrue(mainMenu.performKeyEquivalent(with: commandF))
    _ = try await waitForJavaScriptValue(in: webView, script: focusedMode) {
      $0 as? String == "find"
    }
    let closePanel = "document.querySelector('.search-panel-close').click()"
    let panelHidden = "document.querySelector('.search-panel').hidden"
    _ = try await webView.evaluateJavaScript(closePanel)
    let firstPanelHidden = try await webView.evaluateJavaScript(panelHidden)
    XCTAssertEqual(firstPanelHidden as? Bool, true)

    try await waitForEditorCommand(.sourceMode, enabled: true, in: controller)
    controller.performEditorCommand(.sourceMode)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('textarea#editor')"
    ) {
      $0 as? Bool == true
    }
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('textarea#editor').setSelectionRange(2, 6, 'backward')")
    XCTAssertTrue(app.sendAction(replaceAction, to: controller, from: replaceItem))
    _ = try await waitForJavaScriptValue(in: webView, script: focusedMode) {
      $0 as? String == "replace"
    }
    _ = try await webView.evaluateJavaScript(closePanel)
    let selection = try await webView.evaluateJavaScript(
      """
      (() => {
        const area = document.querySelector('textarea#editor');
        return area.selectionStart === 2 && area.selectionEnd === 6 && area.selectionDirection === 'backward';
      })()
      """)
    XCTAssertEqual(selection as? Bool, true)
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, revision)
    try await waitForEditorCommand(.undo, enabled: false, in: controller)

    XCTAssertTrue(otherController.validateUserInterfaceItem(replaceItem))
    XCTAssertTrue(app.sendAction(replaceAction, to: otherController, from: replaceItem))
    _ = try await waitForJavaScriptValue(in: otherView, script: focusedMode) {
      $0 as? String == "replace"
    }
    let inactivePanelHidden = try await webView.evaluateJavaScript(panelHidden)
    XCTAssertEqual(inactivePanelHidden as? Bool, true)
  }

  @MainActor
  func testEditMenuFolderSearchFocusIsIndependentAndRequiresAnActiveIdleEditor() async throws {
    final class DocumentWindow: NSWindow {
      var editorIsKey = false
      override var isKeyWindow: Bool { editorIsKey }
    }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("跨文件关键词\n".utf8).write(to: folder.appendingPathComponent("笔记.md"))
    let raw = "正文词\r\n\r\n正文词\r\n"
    let document = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    document.sidebarFolderAccess = SidebarWorkspaceBridge.FolderAccess(folder)
    let editor = EditorViewController(document: document, resourceBundle: Bundle(for: Self.self))
    let window = DocumentWindow(contentViewController: editor)
    let (otherDocument, otherEditor, otherWeb) = try await loadedEditor(initialText: "未授权\n")
    let otherWindow = DocumentWindow(contentViewController: otherEditor)
    for window in [window, otherWindow] { window.isReleasedWhenClosed = false }
    defer {
      window.close()
      otherWindow.close()
      document.close()
      otherDocument.close()
    }
    let web = try XCTUnwrap(editor.view as? WKWebView)
    let revision = try await waitForSnapshot(from: editor).revision
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: NSMenu(), editMenu: menu)
    let find = try XCTUnwrap(menu.item(withTitle: "查找…"))
    let folderFind = try XCTUnwrap(menu.item(withTitle: "在文件夹中查找…"))
    XCTAssertNil(folderFind.target)
    XCTAssertFalse(editor.validateUserInterfaceItem(folderFind))
    XCTAssertFalse(otherEditor.validateUserInterfaceItem(folderFind))

    func send(_ item: NSMenuItem, to target: EditorViewController) throws {
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: target, from: item))
    }
    otherWindow.editorIsKey = true
    XCTAssertTrue(otherEditor.validateUserInterfaceItem(folderFind))
    try send(folderFind, to: otherEditor)
    _ = try await waitForJavaScriptValue(
      in: otherWeb,
      script: """
        !document.querySelector('.analysis-panel-collapsed') &&
          !document.querySelector('.sidebar-library').hidden &&
          document.querySelector('.sidebar-file-search').hidden &&
          document.querySelector('.sidebar-folder-button').textContent === '打开文件夹…'
        """
    ) { $0 as? Bool == true }

    otherWindow.editorIsKey = false
    window.editorIsKey = true
    try send(find, to: editor)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.search-panel-query')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      document.activeElement.value = '正文词';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
        windowNumber: 0, context: nil, characters: "F", charactersIgnoringModifiers: "F",
        isARepeat: false, keyCode: 3))
    folderFind.target = editor
    defer { folderFind.target = nil }
    XCTAssertTrue(menu.performKeyEquivalent(with: event))
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.sidebar-file-search input')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      document.activeElement.value = '关键词';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    _ = try await waitForJavaScriptValue(
      in: web,
      script: """
        document.querySelector('.sidebar-file-list').textContent.includes('跨文件关键词') &&
          document.querySelector('.search-panel-query').value === '正文词' &&
          !document.querySelector('.search-panel').hidden
        """
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      "document.activeElement.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }))"
    )
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.sidebar-file-search input')"
    ) { $0 as? Bool == true }
    try await waitForEditorCommand(.toggleOutline, enabled: false, in: editor)
    XCTAssertFalse(editor.validateUserInterfaceItem(folderFind))
    try send(folderFind, to: editor)
    _ = try await web.evaluateJavaScript(
      "document.activeElement.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }))"
    )
    let snapshot = try await requestSnapshot(from: editor)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, revision)
    XCTAssertFalse(editor.canPerformEditorCommand(.undo))
  }

  @MainActor
  func testEditMenuFindNavigationWrapsWithFocusAndRoutesToTheTargetDocument() async throws {
    let raw = "hit A hit B hit\r\n"
    let (document, controller, web) = try await loadedEditor(initialText: raw)
    let (otherDocument, other, otherView) = try await loadedEditor(initialText: "另一个词 词\n")
    defer {
      document.close()
      otherDocument.close()
    }
    web.setFrameSize(NSSize(width: 900, height: 650))
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: NSMenu(), editMenu: menu)
    let find = try XCTUnwrap(menu.item(withTitle: "查找…"))
    let next = try XCTUnwrap(menu.item(withTitle: "查找下一个"))
    let previous = try XCTUnwrap(menu.item(withTitle: "查找上一个"))
    XCTAssertNil(next.target)
    XCTAssertNil(previous.target)
    XCTAssertEqual(next.keyEquivalent, "g")
    XCTAssertEqual(next.keyEquivalentModifierMask, .command)
    XCTAssertEqual(previous.keyEquivalent, "G")
    XCTAssertEqual(previous.keyEquivalentModifierMask, [.command, .shift])
    for item in [next, previous] {
      XCTAssertFalse(controller.validateUserInterfaceItem(item))
      XCTAssertFalse(other.validateUserInterfaceItem(item))
    }

    func send(_ item: NSMenuItem, to target: EditorViewController) throws {
      XCTAssertTrue(
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: target, from: item))
    }
    func enterQuery(_ term: String, in view: WKWebView) async throws {
      _ = try await waitForJavaScriptValue(
        in: view, script: "document.activeElement.matches('.search-panel-query')"
      ) { $0 as? Bool == true }
      _ = try await view.evaluateJavaScript(
        """
        document.activeElement.value = '\(term)';
        document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
        """)
    }
    func waitForStatus(_ text: String, in view: WKWebView, focus: String) async throws {
      _ = try await waitForJavaScriptValue(
        in: view,
        script: """
          document.activeElement.matches('\(focus)') &&
            document.querySelector('.search-panel-status').textContent === '\(text)'
          """
      ) { $0 as? Bool == true }
    }
    func press(_ item: NSMenuItem, key: String, modifiers: NSEvent.ModifierFlags) throws {
      item.target = controller
      defer { item.target = nil }
      let event = try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
          windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
          isARepeat: false, keyCode: 5))
      XCTAssertTrue(menu.performKeyEquivalent(with: event))
    }

    let revision = document.bridgeRevision
    try send(find, to: controller)
    try await enterQuery("hit", in: web)
    try await waitForEditorCommand(.findNext, enabled: true, in: controller)
    XCTAssertTrue(controller.validateUserInterfaceItem(previous))
    XCTAssertFalse(other.validateUserInterfaceItem(next))
    try press(previous, key: "G", modifiers: [.command, .shift])
    try await waitForStatus("当前第 3/3 处（已回绕）", in: web, focus: ".search-panel-query")
    try press(next, key: "g", modifiers: .command)
    try await waitForStatus("当前第 1/3 处（已回绕）", in: web, focus: ".search-panel-query")
    _ = try await web.evaluateJavaScript(
      """
      document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {
        key: 'Escape', bubbles: true, cancelable: true
      }));
      """)
    XCTAssertTrue(controller.validateUserInterfaceItem(next))
    try send(next, to: controller)
    try await waitForStatus("当前第 2/3 处", in: web, focus: "#editor")
    let revealed = try await web.evaluateJavaScript(
      "!document.querySelector('.search-panel').hidden && getSelection().anchorOffset === 6 && getSelection().focusOffset === 9"
    )
    XCTAssertEqual(revealed as? Bool, true)

    try send(find, to: other)
    try await enterQuery("词", in: otherView)
    try await waitForEditorCommand(.findNext, enabled: true, in: other)
    try send(next, to: other)
    try await waitForStatus("当前第 1/2 处", in: otherView, focus: ".search-panel-query")
    try await waitForStatus("当前第 2/3 处", in: web, focus: "#editor")

    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, revision)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))

    controller.reloadDocument()
    try await waitForEditorCommand(.find, enabled: true, in: controller)
    XCTAssertFalse(controller.validateUserInterfaceItem(next))
    XCTAssertFalse(controller.validateUserInterfaceItem(previous))
    XCTAssertTrue(other.validateUserInterfaceItem(next))
    try await enterQuery("", in: otherView)
    try await waitForEditorCommand(.findNext, enabled: false, in: other)
    XCTAssertFalse(other.validateUserInterfaceItem(previous))
  }

  @MainActor
  func testEditMenuFindNavigationRejectsCompositionInEveryInput() async throws {
    let (document, controller, web) = try await loadedEditor(initialText: "hit hit\n")
    defer { document.close() }
    let menu = NSMenu()
    let menus = EditorCommandMenus()
    menus.install(in: NSMenu(), editMenu: menu)
    let next = try XCTUnwrap(menu.item(withTitle: "查找下一个"))
    let previous = try XCTUnwrap(menu.item(withTitle: "查找上一个"))
    let action = try XCTUnwrap(next.action)
    controller.performEditorCommand(.showReplace)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.activeElement.matches('.search-panel-query')"
    ) { $0 as? Bool == true }
    _ = try await web.evaluateJavaScript(
      """
      document.activeElement.value = 'hit';
      document.activeElement.dispatchEvent(new InputEvent('input', { bubbles: true }));
      """)
    try await waitForEditorCommand(.findNext, enabled: true, in: controller)
    for selector in [
      "#editor", ".search-panel-query", ".search-panel-replacement", ".sidebar-outline-query",
    ] {
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('\(selector)').dispatchEvent(new CompositionEvent('compositionstart', {
          bubbles: true
        }));
        """)
      try await waitForEditorCommand(.findNext, enabled: false, in: controller)
      XCTAssertFalse(controller.validateUserInterfaceItem(previous), selector)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: next))
      let status = try await web.evaluateJavaScript(
        "document.querySelector('.search-panel-status').textContent")
      XCTAssertEqual(status as? String, "", selector)
      _ = try await web.evaluateJavaScript(
        """
        document.querySelector('\(selector)').dispatchEvent(new CompositionEvent('compositionend', {
          bubbles: true
        }));
        """)
      try await waitForEditorCommand(.findNext, enabled: true, in: controller)
    }
    let window = NSWindow(contentViewController: controller)
    defer { window.close() }
    XCTAssertFalse(window.isVisible)
    XCTAssertFalse(controller.validateUserInterfaceItem(next))
    XCTAssertFalse(controller.validateUserInterfaceItem(previous))
  }

  @MainActor
  func testEditMenuReplacementUsesDocumentHistoryAndSave() async throws {
    let markdownType = "net.daringfireball.markdown"
    let bom = "\u{FEFF}"
    let raw = "# 保留标题\r\n\r\nalpha alpha alpha\n"
    let afterOne = "# 保留标题\r\n\r\nalpha beta alpha\n"
    let afterAll = "# 保留标题\r\n\r\nbeta beta beta\n"
    var controller: EditorViewController!
    let document = InkoraDocument(snapshotRequester: { controller.requestSnapshot(completion: $0) })
    defer { document.close() }
    try document.read(from: Data((bom + raw).utf8), ofType: markdownType)
    controller = EditorViewController(document: document, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(controller.view as? WKWebView)
    let original = try await waitForSnapshot(from: controller)
    XCTAssertEqual(original.text, raw)

    let menu = NSMenu()
    let commandMenus = EditorCommandMenus()
    commandMenus.install(in: NSMenu(), editMenu: menu)
    let item = try XCTUnwrap(menu.item(withTitle: "替换…"))
    try await waitForEditorCommand(.showReplace, enabled: true, in: controller)
    let action = try XCTUnwrap(item.action)
    XCTAssertTrue(NSApplication.shared.sendAction(action, to: controller, from: item))
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!document.querySelector('.search-panel-replacement-controls').hidden"
    ) { $0 as? Bool == true }
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        for (const [selector, text] of [['query', 'alpha'], ['replacement', 'beta']]) {
          const input = document.querySelector(`.search-panel-${selector}`);
          input.value = text;
          input.dispatchEvent(new Event('input', {bubbles: true}));
        }
      })()
      """)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "document.querySelectorAll('.search-panel-match-button').length"
    ) { $0 as? Int == 3 }
    _ = try await webView.evaluateJavaScript(
      """
      document.querySelectorAll('.search-panel-match-button')[1].click();
      document.querySelector('.search-panel-replace-selected').click();
      """)
    let single = try await requestSnapshot(from: controller)
    XCTAssertEqual(single.text, afterOne)
    XCTAssertEqual(single.revision, original.revision + 1)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "document.querySelectorAll('.search-panel-match-button').length"
    ) { $0 as? Int == 2 }
    _ = try await webView.evaluateJavaScript(
      """
      document.querySelector('.search-panel-replace-all').click();
      document.querySelector('.search-panel-close').click();
      """)
    let all = try await requestSnapshot(from: controller)
    XCTAssertEqual(all.text, afterAll)
    XCTAssertEqual(all.revision, original.revision + 2)

    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.performEditorCommand(.undo)
    let undone = try await requestText(from: controller)
    XCTAssertEqual(undone, afterOne)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.performEditorCommand(.redo)
    let redone = try await requestText(from: controller)
    XCTAssertEqual(redone, afterAll)

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("替换.md")
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: markdownType, for: .saveAsOperation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
    let expectedBytes = Data((bom + afterAll).utf8)
    XCTAssertEqual(try Data(contentsOf: url), expectedBytes)
    let reopened = InkoraDocument()
    defer { reopened.close() }
    try reopened.read(from: url, ofType: markdownType)
    XCTAssertEqual(try reopened.data(ofType: markdownType), expectedBytes)
  }

  @MainActor
  func testTechnicalPreviewsRenderOfflineWithoutChangingSnapshot() async throws {
    let raw =
      "# 技术文档\n\n正文[^note]\n\n$$\nE = mc^2\n$$\n\n```mermaid\nflowchart LR\nA[想法] --> B[草稿]\n```\n\n[^note]: **脚注**内容\n\n> $$\n> E=mc^2\n> $$\n\n- $$\n  E=mc^2\n  $$\n"
    let document = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(controller.view as? WKWebView)
    webView.setFrameSize(NSSize(width: 900, height: 900))
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('.math-preview math msup')"
    ) { $0 as? Bool == true }
    let initial = try await requestText(from: controller)
    XCTAssertEqual(initial, raw)
    let revision = document.bridgeRevision
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.mermaid-preview button')?.click()")
    let state = try await waitForJavaScriptValue(
      in: webView,
      script: "document.querySelector('.mermaid-preview').dataset.state",
      attempts: 200
    ) { ["ready", "error"].contains($0 as? String ?? "") }
    let failure = try await webView.evaluateJavaScript(
      "document.querySelector('.mermaid-preview').dataset.failure || ''")
    XCTAssertEqual(
      state as? String, "ready", "Mermaid preview failed: \(String(describing: failure))")
    let preview =
      try await webView.evaluateJavaScript(
        """
        (() => ({
          diagram: document.querySelector('.mermaid-preview svg')?.textContent || '',
          footnote: document.querySelector('.footnote-definition strong')?.textContent || '',
        containerMath: document.querySelectorAll('#editor blockquote .math-preview math, #editor li .math-preview math').length,
          inert: !document.querySelector('#editor script, #editor foreignObject, #editor image'),
          local: [...document.scripts].every(script => !script.src || script.src.startsWith('darter-editor://app/')),
          policy: document.querySelector('meta[http-equiv="Content-Security-Policy"]').content,
        }))()
        """) as! [String: Any]
    XCTAssertTrue((preview["diagram"] as? String)?.contains("想法") == true)
    XCTAssertTrue((preview["diagram"] as? String)?.contains("草稿") == true)
    XCTAssertEqual(preview["footnote"] as? String, "脚注")
    XCTAssertEqual(preview["containerMath"] as? Int, 2)
    XCTAssertEqual(preview["inert"] as? Bool, true)
    XCTAssertEqual(preview["local"] as? Bool, true)
    XCTAssertTrue((preview["policy"] as? String)?.contains("connect-src 'none'") == true)
    let rendered = try await requestText(from: controller)
    XCTAssertEqual(rendered, raw)
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.mermaid-edit').click()")
    let editState =
      try await webView.evaluateJavaScript(
        """
        (() => ({
          display: getComputedStyle(document.querySelector('.is-mermaid pre')).display,
          selected: document.querySelector('.is-mermaid').classList.contains('inkora-context-active'),
          focused: document.querySelector('#editor').classList.contains('ProseMirror-focused'),
          activeElement: document.activeElement.id,
        }))()
        """) as! [String: Any]
    XCTAssertEqual(editState["display"] as? String, "block", String(describing: editState))
    let editing = try await requestText(from: controller)
    XCTAssertEqual(editing, raw)
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.editor-mode-source').click()")
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('textarea#editor')"
    ) { $0 as? Bool == true }
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.editor-mode-visual').click()")
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('.math-preview math')"
    ) { $0 as? Bool == true }
    let roundtrip = try await requestText(from: controller)
    XCTAssertEqual(roundtrip, raw)
    XCTAssertEqual(document.bridgeRevision, revision)
  }

  @MainActor
  func testWritingLayoutKeepsOutlineOptionalAndStatisticsVisible() async throws {
    let raw = "# 标题\n\n正文。\n\n```ts\nconst x = 1;\n```\n"
    let document = InkoraDocument()
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('.analysis-stats-summary')"
    ) { $0 as? Bool == true }
    for width in [900, 480] {
      webView.setFrameSize(NSSize(width: width, height: 700))
      _ = try await waitForJavaScriptValue(
        in: webView, script: "document.documentElement.clientWidth"
      ) { ($0 as? Int) == width }
      let metrics =
        try await webView.evaluateJavaScript(
          """
          (() => {
            const rect = selector => document.querySelector(selector).getBoundingClientRect();
            const root = document.scrollingElement;
            const stats = rect('.analysis-stats-toggle');
            const corner = rect('.editor-corner-tools');
            return [rect('.analysis-panel').width, stats.height, stats.top, corner.right,
                    root.scrollWidth, root.clientWidth, root.scrollHeight, root.clientHeight,
                    getComputedStyle(document.querySelector('.inkora-code-toolbar')).visibility];
          })()
          """) as! [Any]
      XCTAssertEqual(metrics[0] as? Int, 0, "Closed outline must release its entire width")
      XCTAssertGreaterThan((metrics[1] as! NSNumber).doubleValue, 0)
      XCTAssertGreaterThanOrEqual((metrics[2] as! NSNumber).doubleValue, 0)
      XCTAssertLessThanOrEqual((metrics[3] as! NSNumber).doubleValue, Double(width))
      XCTAssertLessThanOrEqual(metrics[4] as! Int, metrics[5] as! Int)
      XCTAssertLessThanOrEqual(metrics[6] as! Int, metrics[7] as! Int)
      XCTAssertEqual(metrics[8] as? String, "hidden")
    }
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.analysis-stats-toggle').click()")
    let statsText = try await webView.evaluateJavaScript(
      "document.querySelector('.analysis-stats-popover').textContent")
    XCTAssertTrue((statsText as? String)?.contains("行数") == true)
    XCTAssertTrue((statsText as? String)?.contains("字数") == true)
    XCTAssertTrue((statsText as? String)?.contains("字符数") == true)
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.analysis-panel-toggle').click()")
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "document.querySelector('.analysis-panel-body').hidden"
    ) { $0 as? Bool == false }
    let snapshot = try await requestText(from: controller)
    XCTAssertEqual(snapshot, raw)
  }

  @MainActor
  func testLongDocumentsHaveOneScrollOwner() async throws {
    for prefix in ["<custom>source</custom>\n\n", "# Structured\n\n"] {
      let text = prefix + String(repeating: "长正文内容\n\n", count: 200)
      let document = InkoraDocument()
      try document.read(from: Data(text.utf8), ofType: "net.daringfireball.markdown")
      let controller = EditorViewController(
        document: document, resourceBundle: Bundle(for: Self.self))
      controller.loadViewIfNeeded()
      let webView = try XCTUnwrap(controller.view as? WKWebView)
      _ = try await waitForJavaScriptValue(
        in: webView, script: "!!document.querySelector('#editor')"
      ) {
        $0 as? Bool == true
      }
      webView.setFrameSize(NSSize(width: 900, height: 700))
      let metrics =
        try await webView.evaluateJavaScript(
          """
          (() => {
            const root = document.scrollingElement;
            const editor = document.querySelector('#editor');
            editor.scrollTop = 100;
            return [root.scrollHeight, root.clientHeight,
                    editor.scrollHeight, editor.clientHeight, editor.scrollTop];
          })()
          """) as! [Int]
      XCTAssertLessThanOrEqual(metrics[0], metrics[1], "Page must not scroll")
      XCTAssertGreaterThan(metrics[2], metrics[3], "Editor owns overflow")
      XCTAssertGreaterThan(metrics[4], 0, "Content remains scrollable")
      _ = try await requestText(from: controller)
    }
  }

  @MainActor
  func testProtectedMarkdownRendersAndPreservesSnapshotAfterBodyEdit() async throws {
    let text =
      "---\ntitle: 原样\n---\n\n# 标题\n\n正文\n\n| A  | B |\n| :--- | ---: |\n| x | y |\n\n参见 [[目标|别名]]。\n"
    let document = InkoraDocument()
    try document.read(from: Data(text.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "!!document.querySelector('#editor table')"
    ) {
      $0 as? Bool == true
    }
    let original = try await requestText(from: controller)
    XCTAssertEqual(original, text)
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const p = document.querySelector('#editor > p');
        const range = document.createRange();
        range.setStart(p.firstChild, 0);
        range.collapse(true);
        const selection = window.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
        return document.execCommand('insertText', false, '修改');
      })()
      """)
    let edited = try await requestText(from: controller)
    XCTAssertEqual(edited, text.replacingOccurrences(of: "正文", with: "修改正文"))
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.performEditorCommand(.undo)
    _ = try await waitForJavaScriptValue(
      in: webView, script: "document.querySelector('#editor > p').textContent"
    ) {
      $0 as? String == "正文"
    }
    let undone = try await requestText(from: controller)
    XCTAssertEqual(undone, text)
  }

  @MainActor
  func testEditorViewControllerLoadsAndReceivesInitialText() async throws {
    let bundle = Bundle(for: Self.self)
    let initialText = "# 中文 🚀\n"
    let document = InkoraDocument()
    try document.read(
      from: Data(initialText.utf8),
      ofType: "net.daringfireball.markdown"
    )
    let controller = EditorViewController(document: document, resourceBundle: bundle)
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(
      (controller.view as? WKWebView)
        ?? controller.view.subviews.compactMap { $0 as? WKWebView }.first)

    let value = try await waitForJavaScriptValue(
      in: webView,
      script: editorTextScript
    ) { ($0 as? String)?.contains("中文 🚀") == true }

    XCTAssertTrue((value as? String)?.contains("中文 🚀") == true)
    XCTAssertEqual(webView.url?.scheme, "darter-editor")
  }

  @MainActor
  func testBridgeFailsSnapshotExplicitlyBeforeReady() throws {
    let delegate = SilentBridgeDelegate()
    let bridge = EditorBridge(delegate: delegate, requestTimeout: .milliseconds(50))
    let webView = WKWebView(frame: .zero)
    bridge.attach(webView: webView)
    bridge.loadDocument(documentID: "timeout-doc", revision: 0, text: "")

    var result: Result<String, Error>?
    bridge.requestSnapshot { snapshotResult in
      result = snapshotResult
    }

    guard case .failure(let error) = result else {
      return XCTFail("Expected a pre-ready snapshot to fail")
    }
    XCTAssertEqual(
      error.localizedDescription,
      EditorBridgeError.editorNotReady.localizedDescription
    )
  }

  @MainActor
  func testReloadReplaysTheQueuedDocumentAfterASecondReadyHandshake() async throws {
    let bundle = Bundle(for: Self.self)
    let initialText = "<custom-tag>Reloaded</custom-tag>\n"
    let document = InkoraDocument()
    try document.read(from: Data(initialText.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(document: document, resourceBundle: bundle)
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(
      (controller.view as? WKWebView)
        ?? controller.view.subviews.compactMap { $0 as? WKWebView }.first)

    let beforeReload: BridgeSnapshot
    do {
      beforeReload = try await waitForSnapshot(from: controller)
    } catch {
      XCTFail("Snapshot before reload failed: \(error)")
      return
    }
    XCTAssertEqual(beforeReload.text, initialText)
    do {
      _ = try await webView.evaluateJavaScript(
        "document.documentElement.dataset.inkoraTestPage = 'before-reload'"
      )
    } catch {
      XCTFail("Marking the old page failed: \(error)")
      return
    }

    webView.reload()
    do {
      try await waitForReloadedEditor(in: webView)
    } catch {
      XCTFail("Waiting for the reloaded page failed: \(error)")
      return
    }
    let reloaded: BridgeSnapshot
    do {
      reloaded = try await waitForSnapshot(from: controller)
    } catch {
      XCTFail("Snapshot after reload failed: \(error)")
      return
    }

    XCTAssertEqual(reloaded.documentID, beforeReload.documentID)
    XCTAssertEqual(reloaded.revision, beforeReload.revision)
    XCTAssertEqual(reloaded.text, initialText)
  }

  @MainActor
  func testFastInputAndConcurrentSnapshotsCaptureTheCurrentRevision() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "before")
    try await replaceEditorText(in: webView, with: "快速保存")

    let snapshots = try await requestTexts(count: 2, from: controller)

    XCTAssertEqual(snapshots, ["快速保存", "快速保存"])
    XCTAssertGreaterThanOrEqual(document.bridgeRevision, 1)
  }

  @MainActor
  func testEditingAfterSnapshotRequestDoesNotMutateCapturedText() async throws {
    let (_, controller, webView) = try await loadedEditor(initialText: "before")
    try await replaceEditorText(in: webView, with: "save point")

    let snapshotTask = Task { @MainActor in
      try await self.requestText(from: controller)
    }
    await Task.yield()
    try await replaceEditorText(in: webView, with: "later edit")
    let snapshot = try await snapshotTask.value

    XCTAssertEqual(snapshot, "save point")
    let later = try await requestText(from: controller)
    XCTAssertEqual(later, "later edit")
  }

  @MainActor
  func testUndoThenSnapshotReturnsTheSavedDocumentVersion() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "before")
    try await replaceEditorText(in: webView, with: "after")
    _ = try await requestText(from: controller)
    let revision = document.bridgeRevision
    XCTAssertGreaterThanOrEqual(revision, 1)

    let command = BridgeNativeCommand(
      protocolVersion: BridgeProtocolV1.version,
      type: .executeCommand,
      requestID: "undo-integration",
      documentID: document.bridgeDocumentID,
      revision: revision,
      text: nil,
      command: .undo
    )
    let commandData = try JSONEncoder().encode(command)
    let serialized = try XCTUnwrap(String(data: commandData, encoding: .utf8))
    let literalData = try JSONEncoder().encode(serialized)
    let literal = try XCTUnwrap(String(data: literalData, encoding: .utf8))
    _ = try await webView.evaluateJavaScript("window.darter.receive(\(literal))")
    _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
      $0 as? String == "before"
    }

    let snapshot = try await requestText(from: controller)
    XCTAssertEqual(snapshot, "before")
  }

  @MainActor
  func testReloadedDiskContentStartsWithCleanHistory() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "before")
    try await replaceEditorText(in: webView, with: "local")
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("reload-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("external".utf8).write(to: url)
    document.fileURL = url
    try document.reloadFromDisk()
    // loadedEditor owns a standalone controller instead of a document window.
    controller.reloadDocument()
    _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
      $0 as? String == "external"
    }
    try await waitForEditorCommand(.undo, enabled: false, in: controller)
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))
    XCTAssertFalse(document.isDocumentEdited)
    let snapshot = try await requestText(from: controller)
    XCTAssertEqual(snapshot, "external")
    document.close()
  }

  @MainActor
  func testCombiningInputPreservesRawCaretAndNativeHistory() async throws {
    // Ordinary DOM text insertion through real WK/PM/Bridge. This is not
    // physical keyboard or system input-method composition evidence.
    for prefix in ["", "\u{FEFF}"] {
      let original = "AeZ\r\n"
      let expected = "Ae\u{301}Z\r\n"
      // Native owns the file's BOM marker; Bridge text excludes that marker.
      let (document, controller, webView) = try await loadedEditor(
        initialText: prefix + original, expectedSnapshotText: original)
      defer { withExtendedLifetime(document) {} }
      XCTAssertEqual(
        try document.data(ofType: "net.daringfireball.markdown"), Data((prefix + original).utf8))
      _ = try await webView.evaluateJavaScript(
        """
        (() => {
          const editor = document.querySelector('#editor');
          editor.focus();
          const range = document.createRange();
          range.setStart(editor.querySelector('p').firstChild, 2);
          range.collapse(true);
          const selection = window.getSelection();
          selection.removeAllRanges();
          selection.addRange(range);
          document.dispatchEvent(new Event('selectionchange'));
        })()
        """)
      let before = try await requestText(from: controller)
      XCTAssertEqual(before, original)
      _ = try await webView.evaluateJavaScript(
        "document.execCommand('insertText', false, '\\u0301')")
      let edited: String
      do {
        edited = try await requestText(from: controller)
      } catch {
        XCTFail("Combining input must remain snapshot eligible: \(error)")
        return
      }
      XCTAssertEqual(Data(edited.utf8), Data(expected.utf8))
      let caret =
        try await webView.evaluateJavaScript(
          """
          (() => {
            const selection = window.getSelection();
            const range = document.createRange();
            range.selectNodeContents(document.querySelector('#editor p'));
            range.setEnd(selection.anchorNode, selection.anchorOffset);
            return range.toString().length;
          })()
          """) as? Int
      XCTAssertEqual(caret, 3)
      try await waitForEditorCommand(.undo, enabled: true, in: controller)
      controller.inkoraUndo(nil)
      _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
        $0 as? String == "AeZ"
      }
      let undone = try await requestText(from: controller)
      XCTAssertEqual(undone, original)
      try await waitForEditorCommand(.redo, enabled: true, in: controller)
      controller.inkoraRedo(nil)
      _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
        $0 as? String == "Ae\u{301}Z"
      }
      let redone = try await requestText(from: controller)
      XCTAssertEqual(Data(redone.utf8), Data(expected.utf8))
    }
  }

  @MainActor
  func testNativeUndoAndRedoFollowEditorState() async throws {
    let (_, controller, webView) = try await loadedEditor(initialText: "before")
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))

    try await replaceEditorText(in: webView, with: "after")
    try await waitForEditorCommand(.undo, enabled: true, in: controller)

    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
      $0 as? String == "before"
    }
    try await waitForEditorCommand(.redo, enabled: true, in: controller)

    controller.inkoraRedo(nil)
    _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
      $0 as? String == "after"
    }
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
  }

  @MainActor
  func testQueuedViewCommandIsDiscardedAfterLosingWindowOwnership() throws {
    var commands: [BridgeNativeCommand] = []
    let delegate = RecordingBridgeDelegate()
    let bridge = EditorBridge(
      delegate: delegate,
      evaluator: { script, completion in
        if let command = try? decodeBridgeCommand(from: script), command.type == .executeCommand {
          commands.append(command)
        }
        completion(nil)
      })
    bridge.loadDocument(documentID: "view", revision: 0, text: "正文")
    bridge.receiveEditorEvent(readyEvent())
    bridge.receiveEditorEvent(
      stateEvent(documentID: "view", revision: 0, canUndo: false, canRedo: false))
    var windowIsCurrent = true
    var staleCommandCompleted = false
    bridge.executeEditorCommand(.readingWidth760)
    bridge.executeEditorCommand(
      .sourceMode,
      completion: { error in
        guard case .staleRevision? = error as? EditorBridgeError else {
          XCTFail("Expected the stale display command to be discarded")
          return
        }
        staleCommandCompleted = true
      }, isCurrent: { windowIsCurrent })
    bridge.executeEditorCommand(.find)
    XCTAssertEqual(commands.map(\.command), [.readingWidth760])
    windowIsCurrent = false
    let requestID = try XCTUnwrap(commands.first?.requestID)
    bridge.receiveEditorEvent(
      stateEvent(
        requestID: requestID, documentID: "view", revision: 0, canUndo: false, canRedo: false))
    XCTAssertTrue(staleCommandCompleted)
    XCTAssertEqual(commands.map(\.command), [.readingWidth760, .find])
  }

  @MainActor
  func testNativeEditorCommandsAreSerializedAtCurrentRevision() throws {
    let delegate = RecordingBridgeDelegate()
    var scripts: [String] = []
    let bridge = EditorBridge(
      delegate: delegate,
      evaluator: { script, completion in
        scripts.append(script)
        completion(nil)
      }
    )
    bridge.loadDocument(documentID: "command-doc", revision: 0, text: "before")
    bridge.receiveEditorEvent(readyEvent())
    bridge.receiveEditorEvent(
      stateEvent(documentID: "command-doc", revision: 0, canUndo: true, canRedo: false)
    )
    var completions: [String] = []

    bridge.executeEditorCommand(.undo) { error in
      XCTAssertNil(error)
      completions.append("undo")
    }
    bridge.executeEditorCommand(.redo) { error in
      XCTAssertNil(error)
      completions.append("redo")
    }

    var commands = try scripts.compactMap(decodeBridgeCommand).filter {
      $0.type == .executeCommand
    }
    XCTAssertEqual(commands.count, 1)
    XCTAssertEqual(commands[0].command, .undo)
    let undoRequestID = commands[0].requestID

    bridge.receiveEditorEvent(
      stateEvent(
        requestID: undoRequestID,
        documentID: "command-doc",
        revision: 1,
        canUndo: false,
        canRedo: true
      )
    )

    commands = try scripts.compactMap(decodeBridgeCommand).filter {
      $0.type == .executeCommand
    }
    XCTAssertEqual(commands.count, 2)
    XCTAssertEqual(commands[1].command, .redo)
    XCTAssertEqual(commands[1].revision, 1)
    bridge.receiveEditorEvent(
      stateEvent(
        requestID: commands[1].requestID,
        documentID: "command-doc",
        revision: 2,
        canUndo: true,
        canRedo: false
      )
    )
    XCTAssertEqual(completions, ["undo", "redo"])
  }

  @MainActor
  func testQueuedFormatRejectsChangedRevisionOrFocusBeforeSending() throws {
    for revisionAfterUndo in [0, 1] {
      let delegate = RecordingBridgeDelegate()
      var scripts: [String] = []
      let bridge = EditorBridge(
        delegate: delegate,
        evaluator: { script, completion in
          scripts.append(script)
          completion(nil)
        })
      bridge.loadDocument(documentID: "format-doc", revision: 0, text: "中文")
      bridge.receiveEditorEvent(readyEvent())
      bridge.receiveEditorEvent(
        stateEvent(documentID: "format-doc", revision: 0, canUndo: true, canRedo: false))
      bridge.executeEditorCommand(.undo)
      let undo = try XCTUnwrap(
        try scripts.compactMap(decodeBridgeCommand).first {
          $0.type == .executeCommand
        })
      var hasFocus = true
      var formatError: Error?
      bridge.executeSelectionCommand(
        .formatBold,
        at: BridgeEditorState(
          documentID: "format-doc", revision: 0, dirty: false, canUndo: true, canRedo: false,
          selectionAnchor: 2, selectionHead: 0),
        isCurrent: { hasFocus }, completion: { formatError = $0 })
      // Reject loss of focus at the same revision and loss of revision with focus retained.
      hasFocus = revisionAfterUndo != 0
      bridge.receiveEditorEvent(
        stateEvent(
          requestID: undo.requestID, documentID: "format-doc", revision: revisionAfterUndo,
          canUndo: false, canRedo: true))
      guard case .staleRevision? = formatError as? EditorBridgeError else {
        XCTFail("Expected stale format request to be rejected")
        return
      }
      XCTAssertEqual(
        try scripts.compactMap(decodeBridgeCommand).filter { $0.type == .executeCommand }, [undo])
    }
  }

  @MainActor
  func testImageImportKeepsEnqueueRevisionAndDoesNotRetryAfterItBecomesStale() throws {
    let delegate = RecordingBridgeDelegate()
    var scripts: [String] = []
    let bridge = EditorBridge(
      delegate: delegate,
      evaluator: { script, completion in
        scripts.append(script)
        completion(nil)
      }
    )
    bridge.loadDocument(documentID: "image-doc", revision: 4, text: "before")
    bridge.receiveEditorEvent(readyEvent())
    bridge.receiveEditorEvent(
      stateEvent(documentID: "image-doc", revision: 4, canUndo: true, canRedo: false))
    bridge.executeEditorCommand(.undo)
    var imageError: Error?
    bridge.applyImageImport(
      documentEpoch: UUID(), assetID: UUID(), uri: "darter-draft://asset/test",
      alt: "", title: nil,
      displayURL: try XCTUnwrap(
        URL(string: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174000")),
      selectionAnchor: 1, selectionHead: 1
    ) { imageError = $0 }

    var commands = try scripts.compactMap(decodeBridgeCommand).filter {
      $0.type == .executeCommand || $0.type == .applyImageImport
    }
    XCTAssertEqual(commands.count, 1)
    bridge.receiveEditorEvent(
      stateEvent(
        requestID: commands[0].requestID, documentID: "image-doc", revision: 5,
        canUndo: false, canRedo: true))

    commands = try scripts.compactMap(decodeBridgeCommand).filter {
      $0.type == .executeCommand || $0.type == .applyImageImport
    }
    XCTAssertEqual(commands.count, 2)
    XCTAssertEqual(commands[1].type, .applyImageImport)
    XCTAssertEqual(commands[1].revision, 4, "Import must stay bound to its original raw revision")
    bridge.receiveEditorEvent(
      errorEvent(
        requestID: commands[1].requestID, code: .staleRevision, action: .retry))

    XCTAssertNotNil(imageError)
    commands = try scripts.compactMap(decodeBridgeCommand).filter {
      $0.type == .executeCommand || $0.type == .applyImageImport
    }
    XCTAssertEqual(commands.count, 2, "A stale import intent must not move to a newer selection")
  }

  @MainActor
  func testImageOwnerProofRejectsDescriptorAndRewriteAcrossRevision() throws {
    var scripts: [String] = []
    let bridge = EditorBridge(
      delegate: SilentBridgeDelegate(),
      evaluator: { script, completion in
        scripts.append(script)
        completion(nil)
      }
    )
    bridge.loadDocument(documentID: "image-doc", revision: 4, text: "current")
    bridge.receiveEditorEvent(readyEvent())
    bridge.receiveEditorEvent(
      stateEvent(documentID: "image-doc", revision: 4, canUndo: false, canRedo: false))
    let stale = BridgeImageOwnershipProof(
      documentID: "image-doc", revision: 3, raw: "old", imageURIs: ["Old.assets/a.png"])
    var descriptorError: Error?
    bridge.setImageDescriptors(
      documentEpoch: UUID(), ownership: stale, makeDescriptors: { [] },
      completion: { descriptorError = $0 })
    var rewriteError: Error?
    bridge.prepareImageSave(
      documentEpoch: UUID(), ownership: stale,
      rewrites: [
        BridgeImageRewrite(
          assetID: UUID().uuidString.lowercased(), from: "darter-draft://asset/a",
          to: "Note.assets/a.png")
      ]
    ) { rewriteError = $0 }

    XCTAssertEqual(
      descriptorError?.localizedDescription,
      EditorBridgeError.staleRevision.localizedDescription)
    XCTAssertEqual(
      rewriteError?.localizedDescription,
      EditorBridgeError.staleRevision.localizedDescription)
    XCTAssertFalse(
      try scripts.compactMap(decodeBridgeCommand).contains {
        $0.type == .setImageDescriptors || $0.type == .prepareImageSave
      },
      "A stale proof must not enqueue resource mutations")
  }

  @MainActor
  func testAcknowledgedImageDescriptorLoadsVerifiedPNGThroughRealSchemeHandler() async throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let png = Data(
      base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )!
    let document = InkoraDocument()
    document.configureRecovery(store: RecoveryStore(directory: scratch))
    let asset = try document.importPastedPNG(png, authorizedDirectory: nil)
    try document.localImages().markInsertionAccepted(assetID: asset.id)
    let raw = "![verified](\(asset.markdownURI))\n"
    try document.read(from: Data(raw.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: Bundle(for: Self.self))
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(controller.view as? WKWebView)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: """
        (() => {
          const image = document.querySelector('#editor .image-node img');
          return !!image && image.complete && image.naturalWidth === 1 && image.naturalHeight === 1;
        })()
        """
    ) { $0 as? Bool == true }
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(try snapshot.requireImageOwnership().imageURIs, [asset.markdownURI])
    XCTAssertEqual(try Data(contentsOf: asset.storageURL), png)
    withExtendedLifetime(document) {}
  }

  @MainActor
  func testClipboardImageMenuPrefersFirstValidFileAndReopensSavedBytes() async throws {
    let fixture = try ClipboardImageFixture(named: true)
    defer { fixture.close() }
    let corrupt = fixture.root.appendingPathComponent("corrupt.png")
    let source = fixture.root.appendingPathComponent("架构 图.png")
    let later = fixture.root.appendingPathComponent("later.png")
    try Data("bad PNG".utf8).write(to: corrupt)
    try fixture.widePNG.write(to: source)
    try fixture.png.write(to: later)
    try fixture.writePasteboard([
      fixture.clipboardItem(url: corrupt, bitmap: fixture.png),
      fixture.clipboardItem(url: source), fixture.clipboardItem(url: later),
    ])
    let existing = fixture.root.appendingPathComponent("Note.assets/架构 图.png")
    try FileManager.default.createDirectory(
      at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fixture.png.write(to: existing)
    let initial = try await prepareClipboardImageFixture(fixture, selection: (5, 3))
    try fixture.invoke()
    try await waitForClipboardImage { fixture.directoryReplies.count == 1 }
    XCTAssertEqual(fixture.clipboardReads, 1)
    XCTAssertEqual(fixture.fileReplies.count, 0)
    XCTAssertEqual(fixture.directoryRoles, ["document-directory"])
    try fixture.writePasteboard([fixture.clipboardItem(bitmap: fixture.png)])
    try fixture.png.write(to: source)
    fixture.directoryReplies[0](fixture.root)
    let uri = "Note.assets/%E6%9E%B6%E6%9E%84%20%E5%9B%BE-2.png"
    let expected = "前😀![](\(uri))尾\r\n\r\n__保留__  \n"
    let inserted = try await waitForClipboardImage(in: fixture.web, width: 2)
    XCTAssertEqual(inserted, true)
    let snapshot = try await requestSnapshot(from: fixture.controller)
    XCTAssertEqual(snapshot.text, expected)
    XCTAssertEqual(snapshot.revision, initial.revision + 1)
    XCTAssertEqual(try snapshot.requireImageOwnership().imageURIs, [uri])
    let asset = try XCTUnwrap(fixture.document.localImages().assets.first)
    XCTAssertEqual(asset.insertion, .accepted)
    XCTAssertEqual(try Data(contentsOf: asset.storageURL), fixture.widePNG)
    XCTAssertEqual(try Data(contentsOf: existing), fixture.png)

    fixture.directoryReplies[0](nil)
    fixture.controller.inkoraUndo(nil)
    try await waitForEditorCommand(.redo, enabled: true, in: fixture.controller)
    let undone = try await requestSnapshot(from: fixture.controller)
    XCTAssertEqual(undone.text, initial.text)
    XCTAssertEqual(undone.revision, initial.revision + 2)
    let offsets = try await fixture.web.evaluateJavaScript(
      "[getSelection().anchorOffset, getSelection().focusOffset]")
    XCTAssertEqual(offsets as? [Int], [5, 3])
    XCTAssertFalse(fixture.controller.canPerformEditorCommand(.undo))
    fixture.controller.inkoraRedo(nil)
    _ = try await waitForClipboardImage(in: fixture.web, width: 2)
    let redone = try await requestSnapshot(from: fixture.controller)
    XCTAssertEqual(redone.text, expected)
    XCTAssertEqual(redone.revision, initial.revision + 3)
    try await fixture.save(to: fixture.url, operation: .saveOperation)
    XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(expected.utf8))
    fixture.document.close()
    let (reopened, controller) = try fixture.reopen()
    defer { reopened.close() }
    _ = try await waitForClipboardImage(in: XCTUnwrap(controller.view as? WKWebView), width: 2)
    let reloaded = try await requestSnapshot(from: controller)
    XCTAssertEqual(reloaded.text, expected)
    XCTAssertEqual(try reloaded.requireImageOwnership().imageURIs, [uri])
    XCTAssertEqual(try Data(contentsOf: asset.storageURL), fixture.widePNG)
  }

  @MainActor
  func testClipboardImageMenuImportsBitmapIntoUntitledAndFirstSavePublishesIt() async throws {
    let fixture = try ClipboardImageFixture(named: false, raw: "正文\r\n")
    defer { fixture.close() }
    try fixture.writePasteboard([fixture.clipboardItem(bitmap: fixture.widePNG)])
    _ = try await prepareClipboardImageFixture(fixture, selection: (2, 2))
    try fixture.invoke()
    _ = try await waitForClipboardImage(in: fixture.web, width: 2)
    let asset = try XCTUnwrap(fixture.document.localImages().assets.first)
    let snapshot = try await requestSnapshot(from: fixture.controller)
    XCTAssertEqual(asset.insertion, .accepted)
    XCTAssertEqual(asset.state, .draft)
    XCTAssertEqual(snapshot.text, "正文![](\(asset.markdownURI))\r\n")
    XCTAssertEqual(fixture.clipboardReads, 1)
    XCTAssertTrue(fixture.fileReplies.isEmpty)
    XCTAssertTrue(fixture.directoryReplies.isEmpty)
    let bytes = try Data(contentsOf: asset.storageURL)
    let save = Task { try await fixture.save(to: fixture.url, operation: .saveAsOperation) }
    try await waitForClipboardImage { fixture.directoryReplies.count == 1 }
    try fixture.document.rememberImageDirectory(
      fixture.root, for: fixture.url, role: "document-directory", access: .readWrite)
    fixture.directoryReplies[0](fixture.root)
    try await save.value
    let uri = "Note.assets/Pasted%20Image.png"
    let expected = "正文![](\(uri))\r\n"
    XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(expected.utf8))
    let published = fixture.root.appendingPathComponent("Note.assets/Pasted Image.png")
    XCTAssertEqual(try Data(contentsOf: published), bytes)
    fixture.document.close()
    let (reopened, controller) = try fixture.reopen()
    defer { reopened.close() }
    _ = try await waitForClipboardImage(in: XCTUnwrap(controller.view as? WKWebView), width: 2)
    let reloaded = try await requestSnapshot(from: controller)
    XCTAssertEqual(reloaded.text, expected)
    XCTAssertEqual(try reloaded.requireImageOwnership().imageURIs, [uri])
  }

  @MainActor
  func testClipboardImageMenuFallsBackAndLeavesExistingPickerAndPasteAlone() async throws {
    let fixture = try ClipboardImageFixture(named: false, raw: "正文\n")
    defer { fixture.close() }
    let initial = try await prepareClipboardImageFixture(fixture, selection: (2, 2))
    let remote = URL(string: "https://127.0.0.1:1/image.png")!
    let remoteFile = URL(string: "file://example.invalid/path/image.png")!
    let broken = fixture.root.appendingPathComponent("broken.png")
    try Data("bad image".utf8).write(to: broken)
    let samples: [[NSPasteboardItem]] = [
      [], [fixture.clipboardItem(remoteURL: remote)],
      [fixture.clipboardItem(url: remoteFile)],
      [fixture.clipboardItem(url: broken, bitmap: Data("bad bitmap".utf8))],
    ]
    for (index, items) in samples.enumerated() {
      try fixture.writePasteboard(items)
      try fixture.invoke()
      try await waitForClipboardImage { fixture.fileReplies.count == index + 1 }
      fixture.fileReplies[index](nil)
      try await waitForEditorCommand(.insertClipboardImage, enabled: true, in: fixture.controller)
      let snapshot = try await requestSnapshot(from: fixture.controller)
      XCTAssertEqual(snapshot, initial)
      XCTAssertTrue(try fixture.document.localImages().assets.isEmpty)
    }
    let existing = try XCTUnwrap(fixture.insert.item(withTitle: "图片…"))
    existing.target = fixture.controller
    defer { existing.target = nil }
    let shortcut = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero,
        modifierFlags: [.shift, .command], timestamp: 0, windowNumber: 0, context: nil,
        characters: "I", charactersIgnoringModifiers: "I", isARepeat: false, keyCode: 34))
    XCTAssertTrue(fixture.insert.performKeyEquivalent(with: shortcut))
    try await waitForClipboardImage { fixture.fileReplies.count == samples.count + 1 }
    fixture.fileReplies.last?(nil)
    XCTAssertEqual(fixture.clipboardReads, samples.count)

    let web = try XCTUnwrap(fixture.web as? InkoraWebView)
    web.pastePayloadProvider = { .bitmapPNG(fixture.png) }
    defer { web.pastePayloadProvider = { .none } }
    let paste = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero,
        modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil,
        characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
    XCTAssertTrue(web.performKeyEquivalent(with: paste))
    _ = try await waitForClipboardImage(in: web, width: 1)
    let pasted = try await requestSnapshot(from: fixture.controller)
    let asset = try XCTUnwrap(fixture.document.localImages().assets.first)
    XCTAssertEqual(pasted.text, "正文![](\(asset.markdownURI))\n")
    XCTAssertEqual(try Data(contentsOf: asset.storageURL), fixture.png)
    XCTAssertEqual(fixture.clipboardReads, samples.count)
  }

  @MainActor
  func testClipboardImageMenuKeepsItsOriginalTargetAcrossAuthorization() async throws {
    enum Change: CaseIterable { case cancel, edit, selection, mode, window, load, readOnly }
    for change in Change.allCases {
      let fixture = try ClipboardImageFixture(named: true, raw: "正文尾\n")
      defer { fixture.close() }
      try fixture.writePasteboard([fixture.clipboardItem(bitmap: fixture.png)])
      let initial = try await prepareClipboardImageFixture(fixture, selection: (2, 1))
      try fixture.invoke()
      try await waitForClipboardImage { fixture.directoryReplies.count == 1 }
      var expected = initial.text
      var revision = initial.revision
      switch change {
      case .cancel: break
      case .edit:
        let inserted = try await fixture.web.evaluateJavaScript(
          "document.execCommand('insertText', false, '改')")
        XCTAssertEqual(inserted as? Bool, true)
        expected = "正改尾\n"
        revision += 1
      case .selection:
        _ = try await fixture.web.evaluateJavaScript(
          """
          const text = document.querySelector('#editor p').firstChild;
          getSelection().setBaseAndExtent(text, 1, text, 2);
          document.dispatchEvent(new Event('selectionchange'));
          """)
      case .mode:
        fixture.controller.performEditorCommand(.splitMode)
        _ = try await waitForJavaScriptValue(
          in: fixture.web, script: "!!document.querySelector('.source-split-preview')"
        ) { $0 as? Bool == true }
        fixture.controller.performEditorCommand(.cancelSource)
        _ = try await waitForJavaScriptValue(
          in: fixture.web, script: "!!document.querySelector('#editor.ProseMirror')"
        ) { $0 as? Bool == true }
      case .window:
        let other = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: other)
      case .load:
        fixture.controller.reloadDocument()
        _ = try await waitForSnapshot(from: fixture.controller)
      case .readOnly:
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o444], ofItemAtPath: fixture.url.path)
      }
      _ = try await waitForSnapshot(from: fixture.controller)
      fixture.directoryReplies[0](change == .cancel ? nil : fixture.root)
      fixture.directoryReplies[0](fixture.root)
      await refreshMenu(fixture.insert, using: fixture.menus, in: fixture.controller)
      let snapshot = try await requestSnapshot(from: fixture.controller)
      XCTAssertEqual(snapshot.text, expected, "\(change)")
      XCTAssertEqual(snapshot.revision, revision, "\(change)")
      XCTAssertTrue(try fixture.document.localImages().assets.isEmpty, "\(change)")
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: fixture.root.appendingPathComponent("Note.assets").path), "\(change)")
      XCTAssertNil(
        fixture.document.restoredImageDirectory(role: "document-directory", for: fixture.url),
        "\(change)")
    }
  }

  @MainActor
  func testClipboardImageMenuRollsBackAnInFlightImportAndIgnoresReplay() async throws {
    let fixture = try ClipboardImageFixture(named: true, raw: "正文\n")
    defer { fixture.close() }
    try fixture.writePasteboard([fixture.clipboardItem(bitmap: fixture.png)])
    let initial = try await prepareClipboardImageFixture(fixture, selection: (2, 2))
    _ = try await fixture.web.evaluateJavaScript(
      """
      window.receiveClipboardFixture = window.darter.receive;
      window.darter.receive = function(message) {
        const command = JSON.parse(message);
        if (command.type === 'applyImageImport') window.delayedClipboardFixture = message;
        else window.receiveClipboardFixture.call(this, message);
      };
      void 0;
      """)
    try fixture.invoke()
    try await waitForClipboardImage { fixture.directoryReplies.count == 1 }
    fixture.directoryReplies[0](fixture.root)
    _ = try await waitForJavaScriptValue(
      in: fixture.web, script: "!!window.delayedClipboardFixture"
    ) { $0 as? Bool == true }
    let asset = try XCTUnwrap(fixture.document.localImages().assets.first)
    XCTAssertEqual(asset.insertion, .pending)
    XCTAssertTrue(FileManager.default.fileExists(atPath: asset.storageURL.path))
    let other = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: other)
    _ = try await fixture.web.evaluateJavaScript(
      """
      window.darter.receive = window.receiveClipboardFixture;
      window.darter.receive(window.delayedClipboardFixture);
      window.darter.receive(window.delayedClipboardFixture);
      """)
    try await waitForClipboardImage {
      guard let session = try? fixture.document.localImages() else { return false }
      return session.assets.isEmpty || session.assets.first?.insertion == .accepted
    }
    _ = try await fixture.web.evaluateJavaScript(
      "window.darter.receive(window.delayedClipboardFixture)")
    let snapshot = try await requestSnapshot(from: fixture.controller)
    XCTAssertEqual(snapshot, initial)
    XCTAssertFalse(FileManager.default.fileExists(atPath: asset.storageURL.path))
    XCTAssertTrue(try fixture.document.localImages().assets.isEmpty)
  }

  @MainActor
  func testClipboardImageMenuSelectsFallbackOnceAndCancelsOnWriteFailure() async throws {
    let fixture = try ClipboardImageFixture(named: true, raw: "正文\n")
    defer { fixture.close() }
    let selected = fixture.root.appendingPathComponent("selected.png")
    let blocked = fixture.root.appendingPathComponent("Note.assets")
    try fixture.png.write(to: selected)
    try Data("existing blocker".utf8).write(to: blocked)
    let initial = try await prepareClipboardImageFixture(fixture, selection: (2, 2))
    try fixture.invoke()
    try await waitForClipboardImage { fixture.fileReplies.count == 1 }
    fixture.fileReplies[0](selected)
    fixture.fileReplies[0](nil)
    try await waitForClipboardImage { fixture.directoryReplies.count == 1 }
    fixture.directoryReplies[0](fixture.root)
    try await waitForEditorCommand(.insertClipboardImage, enabled: true, in: fixture.controller)
    let failed = try await requestSnapshot(from: fixture.controller)
    XCTAssertEqual(failed, initial)
    XCTAssertTrue(try fixture.document.localImages().assets.isEmpty)
    XCTAssertEqual(try Data(contentsOf: blocked), Data("existing blocker".utf8))
    try FileManager.default.removeItem(at: blocked)

    try fixture.invoke()
    try await waitForClipboardImage { fixture.fileReplies.count == 2 }
    fixture.fileReplies[1](selected)
    _ = try await waitForClipboardImage(in: fixture.web, width: 1)
    let accepted = try await requestSnapshot(from: fixture.controller)
    XCTAssertEqual(accepted.text, "正文![](Note.assets/selected.png)\n")
    XCTAssertEqual(accepted.revision, initial.revision + 1)
    XCTAssertEqual(fixture.clipboardReads, 2)
    XCTAssertEqual(fixture.directoryReplies.count, 1)
  }

  @MainActor
  func testClipboardImageMenuDoesNotReadDuringCompositionOrFromUnsafeSurfaces() async throws {
    let fixture = try ClipboardImageFixture(named: true, raw: "正文\n\n```\n代码\n```\n")
    defer { fixture.close() }
    let initial = try await prepareClipboardImageFixture(fixture, selection: (2, 2))
    try fixture.writePasteboard([fixture.clipboardItem(bitmap: fixture.png)])
    let action = try XCTUnwrap(fixture.item.action)
    func verifyDisabled() async throws {
      await refreshMenu(fixture.insert, using: fixture.menus, in: fixture.controller)
      XCTAssertFalse(fixture.controller.validateUserInterfaceItem(fixture.item))
      _ = NSApplication.shared.sendAction(action, to: fixture.controller, from: fixture.item)
      XCTAssertEqual(fixture.clipboardReads, 0)
    }
    _ = try await fixture.web.evaluateJavaScript(
      """
      document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      """)
    try await verifyDisabled()
    try await endSyntheticVisualComposition(in: fixture.web)
    try await waitForEditorCommand(.insertClipboardImage, enabled: true, in: fixture.controller)
    _ = try await fixture.web.evaluateJavaScript(
      """
      const code = document.querySelector('#editor pre code').firstChild;
      getSelection().setBaseAndExtent(code, 1, code, 1);
      document.dispatchEvent(new Event('selectionchange'));
      """)
    try await verifyDisabled()
    fixture.controller.performEditorCommand(.sourceMode)
    _ = try await waitForJavaScriptValue(
      in: fixture.web, script: "document.querySelector('#editor') instanceof HTMLTextAreaElement"
    ) { $0 as? Bool == true }
    try await verifyDisabled()
    fixture.controller.performEditorCommand(.splitMode)
    _ = try await waitForJavaScriptValue(
      in: fixture.web, script: "!!document.querySelector('.source-split-preview')"
    ) { $0 as? Bool == true }
    try await verifyDisabled()
    fixture.controller.performEditorCommand(.cancelSource)
    _ = try await prepareClipboardImageFixture(fixture, selection: (2, 2))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o444], ofItemAtPath: fixture.url.path)
    fixture.document.refreshFileState()
    try await verifyDisabled()
    let final = try await requestSnapshot(from: fixture.controller)
    XCTAssertEqual(final.text, initial.text)
    XCTAssertTrue(try fixture.document.localImages().assets.isEmpty)
  }

  @MainActor
  func testClipboardImageRollbackKeepsSiblingDocumentReuseAfterSaveAndClose() async throws {
    let a = try ClipboardImageFixture(named: true, raw: "原文\n")
    defer { a.close() }
    let sharedSource = a.root.appendingPathComponent("shared.png")
    try a.png.write(to: sharedSource)
    try a.writePasteboard([a.clipboardItem(url: sharedSource)])
    let bURL = a.root.appendingPathComponent("Note.markdown")
    let b = try ClipboardImageFixture(named: true, raw: "另页\n", sharedURL: bURL)
    defer { b.close() }
    let aInitial = try await prepareClipboardImageFixture(a, selection: (2, 2))
    _ = try await prepareClipboardImageFixture(b, selection: (2, 2))
    _ = try await a.web.evaluateJavaScript(
      """
      window.receiveClipboardFixture = window.darter.receive;
      window.darter.receive = function(message) {
        if (JSON.parse(message).type === 'applyImageImport') window.delayedClipboardFixture = message;
        else window.receiveClipboardFixture.call(this, message);
      };
      void 0;
      """)
    try a.invoke()
    try await waitForClipboardImage { a.directoryReplies.count == 1 }
    a.directoryReplies[0](a.root)
    _ = try await waitForJavaScriptValue(in: a.web, script: "!!window.delayedClipboardFixture") {
      $0 as? Bool == true
    }
    let file = a.root.appendingPathComponent("Note.assets/shared.png")
    XCTAssertEqual(try Data(contentsOf: file), a.png)
    let other = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: other)

    try b.document.rememberImageDirectory(
      a.root, for: bURL, role: "document-directory", access: .readWrite)
    let picker = try XCTUnwrap(b.insert.item(withTitle: "图片…"))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(picker.action), to: b.controller, from: picker))
    try await waitForClipboardImage { b.fileReplies.count == 1 }
    b.fileReplies[0](sharedSource)
    _ = try await waitForClipboardImage(in: b.web, width: 1)
    let reused = try XCTUnwrap(b.document.localImages().assets.first)
    XCTAssertEqual(reused.state, .reused)
    XCTAssertEqual(reused.insertion, .accepted)
    let expected = "另页![](Note.assets/shared.png)\n"
    try await b.save(to: bURL, operation: .saveOperation)
    b.document.close()
    XCTAssertEqual(try Data(contentsOf: bURL), b.bom + Data(expected.utf8))

    _ = try await a.web.evaluateJavaScript(
      "window.darter.receive = window.receiveClipboardFixture; window.darter.receive(window.delayedClipboardFixture)"
    )
    try await waitForClipboardImage { (try? a.document.localImages().assets.isEmpty) == true }
    let unchanged = try await requestSnapshot(from: a.controller)
    XCTAssertEqual(unchanged, aInitial)
    XCTAssertFalse(a.controller.canPerformEditorCommand(.undo))
    XCTAssertEqual(try Data(contentsOf: a.url), a.bom + Data(aInitial.text.utf8))
    XCTAssertEqual(try Data(contentsOf: file), a.png)
    let (reopened, controller) = try b.reopen()
    defer { reopened.close() }
    _ = try await waitForClipboardImage(in: XCTUnwrap(controller.view as? WKWebView), width: 1)
    let reloaded = try await requestSnapshot(from: controller)
    XCTAssertEqual(reloaded.text, expected)
  }

  @MainActor
  func testClipboardImagePersistsOnlyAfterSuccessfulNamedSaveWhenReceiptIsLost() async throws {
    try await verifyClipboardImageLostReceipt(write: .exact)
    try await verifyClipboardImageLostReceipt(write: .fail)
  }

  @MainActor
  func testClipboardImageOwnerSurvivesAnAnnotationWrittenDuringSave() async throws {
    try await verifyClipboardImageLostReceipt(write: .annotate)
  }

  @MainActor
  func testClipboardImageKeepsReservedBytesWhenReadbackCannotProveOwnership() async throws {
    try await verifyClipboardImageLostReceipt(write: .annotate, suppressReadback: true)
  }

  @MainActor
  func testClipboardImageDiscardsBytesWhenSavedMarkdownQuotesTheImageAsCode() async throws {
    try await verifyClipboardImageLostReceipt(write: .literalize)
  }

  @MainActor
  private func verifyClipboardImageLostReceipt(
    write: ClipboardImageWrite, suppressReadback: Bool = false
  ) async throws {
    let writer = ClipboardImageWriter(mode: write)
    let fixture = try ClipboardImageFixture(named: true, raw: "正文\n", dataWriter: writer)
    defer { fixture.close() }
    let initial = try await prepareClipboardImageFixture(fixture, selection: (2, 2))
    try fixture.writePasteboard([fixture.clipboardItem(bitmap: fixture.widePNG)])
    try await holdClipboardImageAcknowledgement(in: fixture.web)
    try fixture.invoke()
    try await waitForClipboardImage { fixture.directoryReplies.count == 1 }
    fixture.directoryReplies[0](fixture.root)
    _ = try await waitForClipboardImage(in: fixture.web, width: 2)
    _ = try await waitForJavaScriptValue(
      in: fixture.web, script: "!!window.delayedClipboardFixtureAck"
    ) { $0 as? Bool == true }
    let asset = try XCTUnwrap(fixture.document.localImages().assets.first)
    XCTAssertEqual(asset.insertion, .pending)
    let bytes = try Data(contentsOf: asset.storageURL)
    let inserted = "正文![](Note.assets/Pasted%20Image.png)\n"
    let expected =
      switch write {
      case .exact: inserted
      case .fail: initial.text
      case .annotate: inserted + "\n附注\n"
      case .literalize: "```\n" + inserted + "```\n"
      }
    let retainsImage = write == .exact || write == .annotate
    if suppressReadback {
      _ = try await fixture.web.evaluateJavaScript(
        """
        window.fixtureReadbackRequests = 0;
        window.darter.confirmedSavedImageOwners = () => { window.fixtureReadbackRequests++; return null; };
        void 0;
        """)
    }
    var saveError: Error?
    do { try await fixture.save(to: fixture.url, operation: .saveOperation) } catch {
      saveError = error
    }
    XCTAssertEqual(saveError == nil, write != .fail)
    XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(expected.utf8))
    if suppressReadback {
      let calls = try await fixture.web.evaluateJavaScript("window.fixtureReadbackRequests")
      XCTAssertEqual(calls as? Int, 1)
    }
    _ = try await fixture.web.evaluateJavaScript(
      "window.darter.finishClipboardImageTarget = () => false; void 0;")
    fixture.controller.webViewWebContentProcessDidTerminate(fixture.web)
    try await waitForClipboardImage {
      (try? fixture.document.localImages().assets.isEmpty) == true
    }
    XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(expected.utf8))
    if retainsImage {
      XCTAssertEqual(try Data(contentsOf: asset.storageURL), bytes)
    } else {
      XCTAssertFalse(FileManager.default.fileExists(atPath: asset.storageURL.path))
    }
    fixture.document.close()
    let (reopened, controller) = try fixture.reopen()
    defer { reopened.close() }
    let saved = try await waitForSnapshot(from: controller)
    XCTAssertEqual(saved.text, expected)
    if retainsImage {
      _ = try await waitForClipboardImage(in: XCTUnwrap(controller.view as? WKWebView), width: 2)
    } else {
      XCTAssertTrue(try saved.requireImageOwnership().imageURIs.isEmpty)
    }
  }

  @MainActor
  func testClipboardImageTemporaryPreviewDoesNotKeepAnOrphanAfterRejection() async throws {
    try await verifyClipboardImageManualReference(savedReference: false)
  }

  @MainActor
  func testClipboardImageManualReferenceSurvivesRollbackOnceItsDocumentIsSaved() async throws {
    try await verifyClipboardImageManualReference(savedReference: true)
  }

  @MainActor
  func testClipboardImageCrossDirectoryReferenceUsesTheSavingDocumentsGrant() async throws {
    try await verifyClipboardImageManualReference(savedReference: false, crossDirectory: true)
    try await verifyClipboardImageManualReference(savedReference: true, crossDirectory: true)
  }

  @MainActor
  private func verifyClipboardImageManualReference(
    savedReference: Bool, crossDirectory: Bool = false
  ) async throws {
    let shared = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: shared) }
    let aDirectory = crossDirectory ? shared.appendingPathComponent("A") : shared
    let bDirectory = crossDirectory ? shared.appendingPathComponent("B") : shared
    for folder in [aDirectory, bDirectory] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let a = try ClipboardImageFixture(
      named: true, raw: "原文\n", sharedURL: aDirectory.appendingPathComponent("Note.md"))
    defer { a.close() }
    let source = a.root.appendingPathComponent("shared.png")
    try a.png.write(to: source)
    try a.writePasteboard([a.clipboardItem(url: source)])
    let b = try ClipboardImageFixture(
      named: true, raw: "另页\n",
      sharedURL: bDirectory.appendingPathComponent(crossDirectory ? "Other.md" : "Note.markdown"))
    defer { b.close() }
    let initialA = try await prepareClipboardImageFixture(a, selection: (2, 2))
    let initialB = try await prepareClipboardImageFixture(b, selection: (2, 2))
    _ = try await a.web.evaluateJavaScript(
      """
      window.receiveClipboardFixture = window.darter.receive;
      window.darter.receive = function(message) {
        if (JSON.parse(message).type === 'applyImageImport') window.delayedClipboardFixture = message;
        else window.receiveClipboardFixture.call(this, message);
      };
      void 0;
      """)
    try a.invoke()
    try await waitForClipboardImage { a.directoryReplies.count == 1 }
    a.directoryReplies[0](aDirectory)
    _ = try await waitForJavaScriptValue(in: a.web, script: "!!window.delayedClipboardFixture") {
      $0 as? Bool == true
    }
    let asset = try XCTUnwrap(a.document.localImages().assets.first)
    let other = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: other)
    try b.document.rememberImageDirectory(
      shared, for: b.url, role: "document-directory", access: .readWrite)

    b.controller.performEditorCommand(.sourceMode)
    _ = try await waitForJavaScriptValue(
      in: b.web, script: "document.querySelector('#editor') instanceof HTMLTextAreaElement"
    ) { $0 as? Bool == true }
    let href = crossDirectory ? "../A/Note.assets/shared.png" : "Note.assets/shared.png"
    _ = try await b.web.evaluateJavaScript(
      """
      const source = document.querySelector('#editor');
      source.value = '另页![](\(href))\\n';
      source.dispatchEvent(new InputEvent('input', {bubbles:true}));
      """)
    try await waitForEditorCommand(.applySource, enabled: true, in: b.controller)
    b.controller.performEditorCommand(.applySource)
    try await waitForEditorCommand(.visualMode, enabled: true, in: b.controller)
    b.controller.performEditorCommand(.visualMode)
    let preview = try await waitForJavaScriptValue(
      in: b.web, script: "!!document.querySelector('#editor .image-node')"
    ) { $0 as? Bool == true }
    XCTAssertEqual(preview as? Bool, true)
    b.controller.refreshImageDescriptors()
    _ = try await waitForClipboardImage(in: b.web, width: 1)
    XCTAssertTrue(try b.document.localImages().assets.isEmpty)
    XCTAssertEqual(try Data(contentsOf: b.url), b.bom + Data(initialB.text.utf8))
    let expectedB: String
    if savedReference {
      let adopted = try await requestSnapshot(from: b.controller)
      expectedB = "另页![](\(href))\n"
      XCTAssertEqual(adopted.text, expectedB)
      XCTAssertEqual(try adopted.requireImageOwnership().imageURIs, [href])
    } else {
      b.controller.inkoraUndo(nil)
      try await waitForEditorCommand(.redo, enabled: true, in: b.controller)
      let removed = try await requestSnapshot(from: b.controller)
      expectedB = initialB.text
      XCTAssertEqual(removed.text, expectedB)
      XCTAssertTrue(try removed.requireImageOwnership().imageURIs.isEmpty)
    }
    try await b.save(to: b.url, operation: .saveOperation)
    b.document.close()

    _ = try await a.web.evaluateJavaScript(
      "window.darter.receive = window.receiveClipboardFixture; window.darter.receive(window.delayedClipboardFixture); void 0;"
    )
    try await waitForClipboardImage { (try? a.document.localImages().assets.isEmpty) == true }
    let finalA = try await requestSnapshot(from: a.controller)
    XCTAssertEqual(finalA, initialA)
    XCTAssertEqual(try Data(contentsOf: a.url), a.bom + Data(initialA.text.utf8))
    XCTAssertEqual(try Data(contentsOf: b.url), b.bom + Data(expectedB.utf8))
    if savedReference {
      XCTAssertEqual(try Data(contentsOf: asset.storageURL), a.png)
      let (reopened, controller) = try b.reopen()
      defer { reopened.close() }
      _ = try await waitForClipboardImage(in: XCTUnwrap(controller.view as? WKWebView), width: 1)
    } else {
      XCTAssertFalse(FileManager.default.fileExists(atPath: asset.storageURL.path))
    }
  }

  @MainActor
  func testClipboardImageFirstSaveRejectsUnacknowledgedDraftOwnerThenRetries() async throws {
    let fixture = try ClipboardImageFixture(named: false, raw: "正文\n")
    defer { fixture.close() }
    try fixture.writePasteboard([fixture.clipboardItem(bitmap: fixture.png)])
    _ = try await prepareClipboardImageFixture(fixture, selection: (2, 2))
    try await holdClipboardImageAcknowledgement(in: fixture.web)
    try fixture.invoke()
    _ = try await waitForClipboardImage(in: fixture.web, width: 1)
    _ = try await waitForJavaScriptValue(
      in: fixture.web, script: "!!window.delayedClipboardFixtureAck"
    ) { $0 as? Bool == true }
    let draft = try XCTUnwrap(fixture.document.localImages().assets.first)
    XCTAssertEqual(draft.insertion, .pending)
    let draftBytes = try Data(contentsOf: draft.storageURL)
    let beforeSave = try await requestSnapshot(from: fixture.controller)
    XCTAssertTrue(beforeSave.text.contains(draft.markdownURI))
    var earlySaveError: Error?
    do { try await fixture.save(to: fixture.url, operation: .saveAsOperation) } catch {
      earlySaveError = error
    }
    XCTAssertEqual(earlySaveError as? LocalImageError, .unresolvedMarkdownOwner)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.path))
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: fixture.root.appendingPathComponent("Note.assets").path))
    XCTAssertNil(fixture.document.fileURL)
    XCTAssertTrue(fixture.directoryReplies.isEmpty)
    let earlyBytes = try? Data(contentsOf: fixture.url)
    XCTAssertFalse(
      earlyBytes.map { String(decoding: $0, as: UTF8.self).contains("darter-draft:") } ?? false)
    XCTAssertEqual(try Data(contentsOf: draft.storageURL), draftBytes)
    guard earlySaveError != nil else { return }

    do {
      _ = try await fixture.web.evaluateJavaScript(
        "window.sendClipboardFixture(window.delayedClipboardFixtureAck); void 0;")
    } catch {
      XCTFail("Could not release the held WebKit acknowledgement: \(error)")
      return
    }
    try await waitForClipboardImage {
      (try? fixture.document.localImages().assets.first?.insertion) == .accepted
    }
    let save = Task { try await fixture.save(to: fixture.url, operation: .saveAsOperation) }
    try await waitForClipboardImage { fixture.directoryReplies.count == 1 }
    try fixture.document.rememberImageDirectory(
      fixture.root, for: fixture.url, role: "document-directory", access: .readWrite)
    fixture.directoryReplies[0](fixture.root)
    do { try await save.value } catch {
      XCTFail("First save still failed after accepting and authorizing the draft image: \(error)")
      return
    }
    let expected = "正文![](Note.assets/Pasted%20Image.png)\n"
    XCTAssertEqual(try Data(contentsOf: fixture.url), fixture.bom + Data(expected.utf8))
    let published = fixture.root.appendingPathComponent("Note.assets/Pasted Image.png")
    XCTAssertEqual(try Data(contentsOf: published), draftBytes)
    fixture.document.close()
    let (reopened, controller) = try fixture.reopen()
    defer { reopened.close() }
    _ = try await waitForClipboardImage(in: XCTUnwrap(controller.view as? WKWebView), width: 1)
    let reloaded = try await requestSnapshot(from: controller)
    XCTAssertEqual(reloaded.text, expected)
  }

  @MainActor
  func testClipboardImageAtClosingBoldBoundaryMatchesExistingPicker() async throws {
    for clipboard in [false, true] {
      let fixture = try ClipboardImageFixture(named: false, raw: "**bold** rest\r\n")
      defer { fixture.close() }
      let png = fixture.root.appendingPathComponent("source.png")
      try fixture.png.write(to: png)
      try fixture.writePasteboard([fixture.clipboardItem(url: png)])
      let initial = try await prepareClipboardImageFixture(fixture, selection: (4, 4))
      if clipboard {
        try fixture.invoke()
        try await waitForClipboardImage {
          fixture.clipboardReads == 1
            || fixture.controller.canPerformEditorCommand(.insertClipboardImage)
        }
        XCTAssertEqual(
          fixture.clipboardReads, 1,
          "The proven closing-mark boundary must reach the clipboard reader")
        guard fixture.clipboardReads == 1 else { return }
      } else {
        let picker = try XCTUnwrap(fixture.insert.item(withTitle: "图片…"))
        XCTAssertTrue(
          NSApplication.shared.sendAction(
            try XCTUnwrap(picker.action), to: fixture.controller, from: picker))
        try await waitForClipboardImage { fixture.fileReplies.count == 1 }
        fixture.fileReplies[0](png)
      }
      _ = try await waitForClipboardImage(in: fixture.web, width: 1)
      let asset = try XCTUnwrap(fixture.document.localImages().assets.first)
      let snapshot = try await requestSnapshot(from: fixture.controller)
      XCTAssertEqual(
        Data(snapshot.text.utf8), Data("**bold**![](\(asset.markdownURI)) rest\r\n".utf8))
      XCTAssertEqual(snapshot.revision, initial.revision + 1)
      XCTAssertEqual(try Data(contentsOf: asset.storageURL), fixture.png)
    }
  }

  @MainActor
  private func holdClipboardImageAcknowledgement(in web: WKWebView) async throws {
    _ = try await web.evaluateJavaScript(
      """
      const handler = window.webkit.messageHandlers.darter;
      window.sendClipboardFixture = handler.postMessage.bind(handler);
      const receive = window.darter.receive;
      window.darter.receive = function(message) {
        const command = JSON.parse(message);
        if (command.type === 'applyImageImport') window.clipboardFixtureRequest = command.requestID;
        receive.call(this, message);
      };
      Object.defineProperty(handler, 'postMessage', {value(message) {
        const event = JSON.parse(message);
        if (event.type === 'stateChanged' && event.requestID === window.clipboardFixtureRequest && window.clipboardFixtureRequest) {
          window.delayedClipboardFixtureAck = message;
        } else window.sendClipboardFixture(message);
      }});
      void 0;
      """)
  }

  @MainActor
  private func prepareClipboardImageFixture(
    _ fixture: ClipboardImageFixture, selection: (Int, Int)
  ) async throws -> BridgeSnapshot {
    let initial = try await waitForSnapshot(from: fixture.controller)
    _ = try await fixture.web.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const text = document.createTreeWalker(editor.querySelector('p'), NodeFilter.SHOW_TEXT).nextNode();
        getSelection().setBaseAndExtent(text, \(selection.0), text, \(selection.1));
        document.dispatchEvent(new Event('selectionchange'));
      })()
      """)
    await refreshMenu(fixture.insert, using: fixture.menus, in: fixture.controller)
    try await waitForEditorCommand(.insertClipboardImage, enabled: true, in: fixture.controller)
    return initial
  }

  @MainActor
  private func waitForClipboardImage(_ check: () -> Bool) async throws {
    for _ in 0..<80 {
      if check() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw CocoaError(.validationMissingMandatoryProperty)
  }

  @MainActor
  private func waitForClipboardImage(in web: WKWebView, width: Int) async throws -> Bool {
    let decoded = try await waitForJavaScriptValue(
      in: web,
      script: """
        [...document.querySelectorAll('#editor .image-node img')].some(image =>
          image.complete && image.naturalWidth === \(width) && image.naturalHeight === 1)
        """
    ) { $0 as? Bool == true }
    return decoded as? Bool == true
  }

  @MainActor
  func testStaleDescriptorProofIsRejectedBeforeBrokerProvisioning() throws {
    let bridge = EditorBridge(
      delegate: SilentBridgeDelegate(), evaluator: { _, completion in completion(nil) })
    bridge.loadDocument(documentID: "image-doc", revision: 4, text: "current")
    bridge.receiveEditorEvent(readyEvent())
    bridge.receiveEditorEvent(
      stateEvent(documentID: "image-doc", revision: 4, canUndo: false, canRedo: false))
    let broker = DocumentAssetBroker()
    let epoch = broker.beginDocument(documentID: "image-doc")
    let stale = BridgeImageOwnershipProof(
      documentID: "image-doc", revision: 3, raw: "old", imageURIs: ["a.png"])
    var providerRan = false
    var receivedError: Error?

    bridge.setImageDescriptors(
      documentEpoch: epoch, ownership: stale,
      makeDescriptors: {
        providerRan = true
        _ = try broker.provision(
          documentID: "image-doc", epoch: epoch,
          rootURL: FileManager.default.temporaryDirectory,
          percentEncodedRelativePath: "a.png", sha256: String(repeating: "0", count: 64),
          mimeType: "image/png")
        return []
      },
      completion: { receivedError = $0 })

    XCTAssertFalse(providerRan)
    XCTAssertEqual(broker.capabilityCounts.live, 0)
    XCTAssertEqual(broker.capabilityCounts.provisional, 0)
    XCTAssertEqual(
      receivedError?.localizedDescription,
      EditorBridgeError.staleRevision.localizedDescription)
  }

  @MainActor
  func testDescriptorAckAfterNewerStateRollsBackProvisionalCapability() throws {
    var scripts: [String] = []
    let bridge = EditorBridge(
      delegate: SilentBridgeDelegate(),
      evaluator: { script, completion in
        scripts.append(script)
        completion(nil)
      })
    bridge.loadDocument(documentID: "image-doc", revision: 4, text: "![a](a.png)")
    bridge.receiveEditorEvent(readyEvent())
    bridge.receiveEditorEvent(
      stateEvent(documentID: "image-doc", revision: 4, canUndo: false, canRedo: false))
    let broker = DocumentAssetBroker()
    let epoch = broker.beginDocument(documentID: "image-doc")
    let ownership = BridgeImageOwnershipProof(
      documentID: "image-doc", revision: 4, raw: "![a](a.png)", imageURIs: ["a.png"])
    var completionError: Error?
    var tokens: [UUID] = []

    bridge.setImageDescriptors(
      documentEpoch: epoch, ownership: ownership,
      makeDescriptors: {
        let capability = try broker.provision(
          documentID: "image-doc", epoch: epoch,
          rootURL: FileManager.default.temporaryDirectory,
          percentEncodedRelativePath: "a.png", sha256: String(repeating: "0", count: 64),
          mimeType: "image/png")
        tokens = [capability.token]
        return [
          BridgeImageDescriptor(
            href: "a.png", status: .ready, displayURL: capability.url.absoluteString,
            message: nil)
        ]
      },
      completion: { error in
        completionError = error
        if error == nil {
          try? broker.commitProvisional(tokens: tokens)
        } else {
          broker.discardProvisional(tokens: tokens)
        }
      })
    let command = try XCTUnwrap(
      scripts.compactMap(decodeBridgeCommand).last { $0.type == .setImageDescriptors })
    XCTAssertEqual(broker.capabilityCounts.provisional, 1)

    bridge.receiveEditorEvent(
      stateEvent(documentID: "image-doc", revision: 5, canUndo: true, canRedo: false))
    bridge.receiveEditorEvent(
      stateEvent(
        requestID: command.requestID, documentID: "image-doc", revision: 4,
        canUndo: false, canRedo: false))

    XCTAssertEqual(
      completionError?.localizedDescription,
      EditorBridgeError.staleRevision.localizedDescription)
    XCTAssertEqual(broker.capabilityCounts.live, 0)
    XCTAssertEqual(broker.capabilityCounts.provisional, 0)
    XCTAssertEqual(broker.read(token: try XCTUnwrap(tokens.first)).status, .stale)
  }

  @MainActor
  func testSnapshotBarrierTimesOutWhenTheEditorStopsReplying() async throws {
    let delegate = SilentBridgeDelegate()
    let bridge = EditorBridge(
      delegate: delegate,
      requestTimeout: .milliseconds(50),
      evaluator: { _, completion in completion(nil) }
    )
    bridge.loadDocument(documentID: "timeout-doc", revision: 0, text: "timeout")
    bridge.receiveEditorEvent(
      BridgeEditorEvent(
        protocolVersion: BridgeProtocolV1.version,
        type: .ready,
        requestID: nil,
        documentID: nil,
        revision: nil,
        state: nil,
        text: nil,
        code: nil,
        action: nil,
        message: nil
      )
    )

    let result = await withCheckedContinuation { continuation in
      bridge.requestSnapshot { snapshotResult in
        continuation.resume(returning: snapshotResult)
      }
    }

    guard case .failure(let error) = result else {
      return XCTFail("Expected snapshot timeout")
    }
    XCTAssertEqual(
      error.localizedDescription,
      EditorBridgeError.requestTimedOut.localizedDescription
    )
  }

  @MainActor
  func testMissingEditorResourcesProduceAnInitializationErrorView() throws {
    let bundleURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("MissingEditor-\(UUID().uuidString).bundle", isDirectory: true)
    let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
    let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
    try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: bundleURL) }
    let info: [String: Any] = [
      "CFBundleIdentifier": "com.huruizhi.InkoraTests.MissingEditor",
      "CFBundleName": "MissingEditor",
      "CFBundlePackageType": "BNDL",
      "CFBundleVersion": "1",
    ]
    let infoData = try PropertyListSerialization.data(
      fromPropertyList: info,
      format: .xml,
      options: 0
    )
    try infoData.write(to: contentsURL.appendingPathComponent("Info.plist"))
    let missingBundle = try XCTUnwrap(Bundle(url: bundleURL))

    let document = InkoraDocument()
    let controller = EditorViewController(document: document, resourceBundle: missingBundle)
    controller.loadViewIfNeeded()

    let recoveryView = try XCTUnwrap(controller.view as? EditorRecoveryView)
    XCTAssertTrue(recoveryView.messageLabel.stringValue.contains("resources are missing"))
    XCTAssertEqual(recoveryView.accessibilityIdentifier(), "EditorRecovery")
    XCTAssertEqual(recoveryView.retryButton.accessibilityIdentifier(), "ReloadEditorButton")
    XCTAssertEqual(recoveryView.retryButton.accessibilityRole(), .button)
    XCTAssertEqual(recoveryView.retryButton.title, "Reload Editor")
  }

  @MainActor
  func testTimeoutDiagnosticsContainRequestMetadataButNotDocumentText() async throws {
    let secretText = "private markdown body 机密"
    var events: [BridgeDiagnosticEvent] = []
    let diagnostics = BridgeDiagnostics { event in events.append(event) }
    let delegate = RecordingBridgeDelegate()
    let bridge = EditorBridge(
      delegate: delegate,
      requestTimeout: .milliseconds(25),
      evaluator: { _, completion in completion(nil) },
      diagnostics: diagnostics
    )
    bridge.loadDocument(documentID: "diagnostic-doc", revision: 7, text: secretText)
    bridge.receiveEditorEvent(readyEvent())

    let result = await withCheckedContinuation { continuation in
      bridge.requestSnapshot { continuation.resume(returning: $0) }
    }

    guard case .failure(let error) = result else {
      return XCTFail("Expected snapshot timeout")
    }
    XCTAssertEqual(
      error.localizedDescription, EditorBridgeError.requestTimedOut.localizedDescription)
    let timeoutEvent = try XCTUnwrap(
      events.last { $0.name == .snapshotFailed && $0.category == "timeout" }
    )
    XCTAssertNotNil(timeoutEvent.requestID)
    XCTAssertEqual(timeoutEvent.revision, 7)
    XCTAssertFalse(String(describing: events).contains(secretText))
  }

  @MainActor
  func testInvalidEditorMessageStopsSubsequentSnapshots() throws {
    var events: [BridgeDiagnosticEvent] = []
    let diagnostics = BridgeDiagnostics { event in events.append(event) }
    let delegate = RecordingBridgeDelegate()
    let bridge = EditorBridge(
      delegate: delegate,
      evaluator: { _, completion in completion(nil) },
      diagnostics: diagnostics
    )
    bridge.loadDocument(documentID: "invalid-message-doc", revision: 2, text: "safe")
    bridge.receiveEditorEvent(readyEvent())
    bridge.receiveEditorEvent(
      BridgeEditorEvent(
        protocolVersion: BridgeProtocolV1.version,
        type: .editorError,
        requestID: nil,
        documentID: nil,
        revision: nil,
        state: nil,
        text: nil,
        code: nil,
        action: nil,
        message: nil
      )
    )

    var result: Result<String, Error>?
    bridge.requestSnapshot { result = $0 }

    XCTAssertEqual(delegate.unavailableErrors.count, 1)
    guard case .failure(let error) = result else {
      return XCTFail("Expected invalid message to disable snapshots")
    }
    XCTAssertEqual(
      error.localizedDescription, EditorBridgeError.editorUnavailable.localizedDescription)
    XCTAssertTrue(events.contains { $0.name == .invalidMessage })
  }

  @MainActor
  func testProcessTerminationReloadsTheMostRecentConfirmedSnapshot() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "initial")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "web-recovery-\(UUID())")
    let store = RecoveryStore(directory: root)
    document.configureRecovery(store: store)
    defer {
      document.close()
      try? FileManager.default.removeItem(at: root)
    }
    try await replaceEditorText(in: webView, with: "confirmed")
    let confirmedSnapshot = try await requestText(from: controller)
    XCTAssertEqual(confirmedSnapshot, "confirmed")
    try document.writeRecovery(
      BridgeSnapshot(
        documentID: document.bridgeDocumentID,
        revision: document.bridgeRevision, text: confirmedSnapshot))
    try await replaceEditorText(in: webView, with: "not confirmed")

    controller.webViewWebContentProcessDidTerminate(webView)

    _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
      $0 as? String == "confirmed"
    }
    let recoveredSnapshot = try await requestText(from: controller)
    XCTAssertEqual(recoveredSnapshot, "confirmed")
    XCTAssertTrue(document.isDocumentEdited, "Replaying an unsaved snapshot cannot mark it saved")
    XCTAssertEqual(store.discover().drafts.first?.data, Data("confirmed".utf8))
  }

  @MainActor
  func testProcessReplayOfLatestUnsavedSnapshotKeepsDirtyAndDraft() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "initial")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "latest-recovery-\(UUID())")
    let store = RecoveryStore(directory: root)
    document.configureRecovery(store: store)
    defer {
      document.close()
      try? FileManager.default.removeItem(at: root)
    }
    try await replaceEditorText(in: webView, with: "unsaved")
    let text = try await requestText(from: controller)
    try document.writeRecovery(
      BridgeSnapshot(
        documentID: document.bridgeDocumentID,
        revision: document.bridgeRevision, text: text))
    _ = try await webView.evaluateJavaScript("window.darterRecoveryOldPage = true")
    controller.webViewWebContentProcessDidTerminate(webView)
    var reloaded = false
    for _ in 0..<100 {
      let ready = try? await webView.evaluateJavaScript(
        "window.darterRecoveryOldPage !== true && document.querySelector('#editor') !== null")
      if ready as? Bool == true {
        reloaded = true
        break
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(reloaded, "A new Web page must load before checking recovered dirty")
    _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
      $0 as? String == "unsaved"
    }
    _ = try await requestText(from: controller)
    XCTAssertTrue(document.isDocumentEdited)
    XCTAssertEqual(store.discover().drafts.first?.data, Data("unsaved".utf8))
  }

  @MainActor
  func testFailedRecoveryKeepsSavingDisabled() throws {
    var shouldFailRecovery = false
    var events: [BridgeDiagnosticEvent] = []
    let diagnostics = BridgeDiagnostics { event in events.append(event) }
    let delegate = RecordingBridgeDelegate()
    let bridge = EditorBridge(
      delegate: delegate,
      evaluator: { _, completion in
        completion(shouldFailRecovery ? InjectedBridgeFailure() : nil)
      },
      diagnostics: diagnostics
    )
    bridge.loadDocument(documentID: "recovery-doc", revision: 4, text: "confirmed")
    bridge.receiveEditorEvent(readyEvent())
    bridge.webContentProcessDidTerminate()
    shouldFailRecovery = true
    bridge.prepareForRecovery()
    bridge.receiveEditorEvent(readyEvent())

    var result: Result<String, Error>?
    bridge.requestSnapshot { result = $0 }

    XCTAssertEqual(delegate.unavailableErrors.count, 2)
    guard case .failure(let error) = result else {
      return XCTFail("Expected failed recovery to keep saving disabled")
    }
    XCTAssertEqual(
      error.localizedDescription, EditorBridgeError.editorUnavailable.localizedDescription)
    XCTAssertTrue(
      events.contains {
        $0.name == .bridgeUnavailable && $0.category == "javascript_evaluation"
      }
    )
  }

  @MainActor
  func testRemoteErrorActionsRetryNotifyAndStopSaving() throws {
    var events: [BridgeDiagnosticEvent] = []
    let diagnostics = BridgeDiagnostics { event in events.append(event) }
    let delegate = RecordingBridgeDelegate()
    let bridge = EditorBridge(
      delegate: delegate,
      evaluator: { _, completion in completion(nil) },
      diagnostics: diagnostics
    )
    bridge.loadDocument(documentID: "mapping-doc", revision: 9, text: "confirmed")
    bridge.receiveEditorEvent(readyEvent())

    bridge.requestSnapshot { _ in }
    let firstRequestID = try XCTUnwrap(
      events.last { $0.name == .snapshotRequested }?.requestID
    )
    bridge.receiveEditorEvent(
      errorEvent(
        requestID: firstRequestID,
        code: .staleRevision,
        action: .retry
      )
    )
    XCTAssertEqual(events.filter { $0.name == .snapshotRequested }.count, 2)

    let retryRequestID = try XCTUnwrap(
      events.last { $0.name == .snapshotRequested }?.requestID
    )
    bridge.receiveEditorEvent(
      errorEvent(
        requestID: retryRequestID,
        code: .commandRejected,
        action: .notify
      )
    )
    XCTAssertEqual(delegate.recoverableErrors.count, 1)

    bridge.receiveEditorEvent(
      errorEvent(
        requestID: nil,
        code: .internalError,
        action: .stopSaving
      )
    )
    var disabledResult: Result<String, Error>?
    bridge.requestSnapshot { disabledResult = $0 }

    guard case .failure(let error) = disabledResult else {
      return XCTFail("Expected stop_saving to disable snapshots")
    }
    XCTAssertEqual(
      error.localizedDescription, EditorBridgeError.editorUnavailable.localizedDescription)
    XCTAssertTrue(
      events.contains { $0.name == .remoteError && $0.category == "internal_error" }
    )
  }

  @MainActor
  func testOnlyTheBundledEditorOriginMayNavigateOrServeResources() throws {
    XCTAssertTrue(
      EditorNavigationPolicy.allows(
        try XCTUnwrap(URL(string: "darter-editor://app/index.html"))
      )
    )
    XCTAssertFalse(EditorNavigationPolicy.allows(try XCTUnwrap(URL(string: "about:blank"))))
    XCTAssertFalse(
      EditorNavigationPolicy.allows(
        try XCTUnwrap(URL(string: "darter-editor://other/index.html"))
      )
    )
    XCTAssertFalse(
      EditorNavigationPolicy.allows(try XCTUnwrap(URL(string: "https://example.com")))
    )
    XCTAssertFalse(EditorNavigationPolicy.allows(try XCTUnwrap(URL(string: "about:srcdoc"))))

    let handler = try XCTUnwrap(EditorResourceSchemeHandler(bundle: Bundle(for: Self.self)))
    XCTAssertNoThrow(
      try handler.resolve(URL(string: "darter-editor://app/index.html"))
    )
    XCTAssertThrowsError(
      try handler.resolve(URL(string: "darter-editor://other/index.html"))
    )
    XCTAssertThrowsError(
      try handler.resolve(URL(string: "darter-editor://app/../Info.plist"))
    )
    XCTAssertThrowsError(
      try handler.resolve(URL(string: "darter-editor://app/index.html?remote=1"))
    )
  }

  func testEditorCSPAllowsScriptsOnlyFromTheBundledOrigin() throws {
    let bundle = Bundle(for: Self.self)
    let indexURL = try XCTUnwrap(
      bundle.url(forResource: "index", withExtension: "html", subdirectory: "editor")
    )
    let html = try String(contentsOf: indexURL, encoding: .utf8)

    XCTAssertTrue(html.contains("script-src darter-editor://app"))
    XCTAssertTrue(html.contains("connect-src 'none'"))
    XCTAssertTrue(html.contains("frame-src 'none'"))
    XCTAssertFalse(html.contains("script-src http:"))
    XCTAssertFalse(html.contains("script-src https:"))
  }

  @MainActor
  func testUnmodifiedMarkdownSavesThroughBridgeByteForByte() async throws {
    let bundle = Bundle(for: Self.self)
    for fixture in ["crlf", "no-final-newline", "unicode", "utf8-bom", "mixed-eol"] {
      let fixtureURL = try XCTUnwrap(
        bundle.url(
          forResource: fixture,
          withExtension: "md",
          subdirectory: "fixtures"
        )
      )
      let original = try Data(contentsOf: fixtureURL)
      let document = InkoraDocument(editorResourceBundle: bundle)
      try document.read(from: original, ofType: "net.daringfireball.markdown")
      document.makeWindowControllers()

      let controller = try XCTUnwrap(
        document.windowControllers.first?.contentViewController
      )
      let webView = try XCTUnwrap(
        (controller.view as? WKWebView)
          ?? controller.view.subviews.compactMap { $0 as? WKWebView }.first)
      let ready = try await waitForJavaScriptValue(
        in: webView,
        script: "window.darter !== undefined && document.querySelector('#editor') !== null"
      ) { $0 as? Bool == true }
      XCTAssertEqual(ready as? Bool, true, "Editor did not load: \(fixture)")

      if fixture == "mixed-eol" {
        let snapshot = try await requestText(from: controller as! EditorViewController)
        XCTAssertEqual(Data(snapshot.utf8), original)
        XCTAssertThrowsError(try document.data(ofType: "net.daringfireball.markdown"))
        document.close()
        continue
      }

      let outputDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("InkoraTests-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: outputDirectory,
        withIntermediateDirectories: true
      )
      defer { try? FileManager.default.removeItem(at: outputDirectory) }
      let outputURL = outputDirectory.appendingPathComponent("\(fixture)-round-trip.md")

      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        document.save(
          to: outputURL,
          ofType: "net.daringfireball.markdown",
          for: .saveAsOperation
        ) { error in
          if let error {
            continuation.resume(throwing: error)
          } else {
            continuation.resume()
          }
        }
      }

      XCTAssertEqual(
        try Data(contentsOf: outputURL),
        original,
        "Fixture changed through Bridge save: \(fixture)"
      )
      document.close()
    }
  }

  @MainActor
  func testEditedSnapshotKeepsCRLFLineEndingsAndUnicode() async throws {
    let (_, controller, webView) = try await loadedEditor(
      initialText: "# 标题\r\n正文 e\u{0301} 👩‍💻\r\n"
    )

    let replacement = "第一行\n第二行 组合 e\u{0301}"
    try await enterSourceMode(in: webView)
    try await replaceSourceDraft(in: webView, with: replacement)
    try await applySourceDraft(in: webView)

    let snapshot = try await requestText(from: controller)

    XCTAssertEqual(snapshot, "第一行\r\n第二行 组合 e\u{0301}")
  }

  @MainActor
  func testCRLFStructuredGoldenSnapshotsAndBOMSaves() async throws {
    let bundle = Bundle(for: Self.self)
    for name in ["crlf-structured", "crlf-structured-final"] {
      for bom in [Data(), Data([0xEF, 0xBB, 0xBF])] {
        let inputURL = try XCTUnwrap(
          bundle.url(forResource: name + ".input", withExtension: "md", subdirectory: "fixtures"))
        let expectedURL = try XCTUnwrap(
          bundle.url(forResource: name + ".expected", withExtension: "md", subdirectory: "fixtures")
        )
        let input = try Data(contentsOf: inputURL)
        let expected = try Data(contentsOf: expectedURL)
        var snapshotController: EditorViewController?
        let document = InkoraDocument(snapshotRequester: { completion in
          snapshotController!.requestSnapshot(completion: completion)
        })
        try document.read(from: bom + input, ofType: "net.daringfireball.markdown")
        let controller = EditorViewController(document: document, resourceBundle: bundle)
        controller.loadViewIfNeeded()
        let webView = try XCTUnwrap(
          (controller.view as? WKWebView)
            ?? controller.view.subviews.compactMap { $0 as? WKWebView }.first)
        _ = try await waitForJavaScriptValue(
          in: webView,
          script: "document.querySelector('#editor.ProseMirror') !== null"
        ) { $0 as? Bool == true }
        let originalSnapshot = try await requestText(from: controller)
        XCTAssertEqual(Data(originalSnapshot.utf8), input)
        XCTAssertEqual(try document.data(ofType: "net.daringfireball.markdown"), bom + input)
        _ = try await webView.evaluateJavaScript(
          """
          (() => {
            const paragraph = document.querySelector('#editor p');
            const range = document.createRange();
            range.setStart(paragraph.firstChild, 0);
            range.collapse(true);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            return document.execCommand('insertText', false, '改后');
          })()
          """)
        let snapshot = try await requestText(from: controller)
        XCTAssertEqual(Data(snapshot.utf8), expected, "Snapshot: \(snapshot.debugDescription)")
        XCTAssertGreaterThan(document.bridgeRevision, 0)
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(
          "crlf-save-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        snapshotController = controller
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          document.save(to: outputURL, ofType: "net.daringfireball.markdown", for: .saveAsOperation)
          {
            error in
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
          }
        }
        XCTAssertEqual(try Data(contentsOf: outputURL), bom + expected)
        controller.confirmSaved(
          BridgeSnapshot(
            documentID: document.bridgeDocumentID,
            revision: document.bridgeRevision, text: snapshot))
        document.close()
      }
    }
  }

  @MainActor
  func testBareCRConversionButtonLoadsEditableSessionWithUndo() async throws {
    let document = InkoraDocument(editorResourceBundle: Bundle(for: Self.self))
    try document.read(
      from: Data("<x>中文</x>\r第二行\r\n".utf8),
      ofType: "net.daringfireball.markdown")
    document.makeWindowControllers()
    defer { document.close() }
    let controller = try XCTUnwrap(
      document.windowControllers.first?.contentViewController as? EditorViewController)
    let stack = try XCTUnwrap(controller.view as? NSStackView)
    let button = try XCTUnwrap(stack.views.compactMap { $0 as? NSButton }.first)
    XCTAssertEqual(button.accessibilityIdentifier(), "ConvertBareCRToLF")
    XCTAssertEqual(button.keyEquivalent, "l")
    XCTAssertEqual(button.keyEquivalentModifierMask, [.command, .option])
    let webView = try XCTUnwrap(stack.views.compactMap { $0 as? WKWebView }.first)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "document.querySelector('#editor')?.readOnly"
    ) { $0 as? Bool == true }
    button.performClick(nil)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "document.querySelector('#editor.ProseMirror') !== null"
    ) { $0 as? Bool == true }
    let converted = try await requestText(from: controller)
    XCTAssertEqual(converted, "<x>中文</x>\n第二行\n")
    XCTAssertTrue(document.isDocumentEdited)
    XCTAssertFalse(
      controller.canPerformEditorCommand(.undo), "Conversion is an explicit irreversible boundary")
    try await enterSourceMode(in: webView)
    try await replaceSourceDraft(in: webView, with: "<x>修改</x>\n第二行\n")
    try await applySourceDraft(in: webView)
    try await waitForEditorCommand(.undo, enabled: true, in: controller)
    controller.performEditorCommand(.undo)
    let undone = try await requestText(from: controller)
    XCTAssertEqual(undone, "<x>中文</x>\n第二行\n")
    XCTAssertTrue(document.isDocumentEdited)
    XCTAssertFalse(document.isBareCRReadOnly)
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.performEditorCommand(.redo)
    let redone = try await requestText(from: controller)
    XCTAssertEqual(redone, "<x>修改</x>\n第二行\n")
    XCTAssertTrue(document.isDocumentEdited)
  }

  @MainActor
  func testMixedAndBareCRRemainInSourceMode() async throws {
    for input in ["first\r\nsecond\nthird", "first\rsecond", "first\rsecond\r\nthird"] {
      let (document, controller, webView) = try await loadedEditor(initialText: input)
      let mode =
        try await webView.evaluateJavaScript(
          "document.querySelector('#editor') instanceof HTMLTextAreaElement ? 'read_only' : 'visual'"
        )
        as? String
      XCTAssertEqual(mode, document.isBareCRReadOnly ? "read_only" : "visual")
      if document.isBareCRReadOnly {
        let readOnly =
          try await webView.evaluateJavaScript("document.querySelector('#editor').readOnly")
          as? Bool
        XCTAssertEqual(readOnly, true)
      }
      let snapshot = try await requestText(from: controller)
      XCTAssertEqual(snapshot, input)
      document.close()
    }
  }

  @MainActor
  func testSnapshotRejectsUncommittedCompositionAndKeepsContent() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "before\n")
    try await beginSyntheticVisualComposition(in: webView, text: "中文")
    XCTAssertFalse(document.isDocumentEdited, "Composition intermediate state is not published")
    do {
      _ = try await requestText(from: controller)
      XCTFail("Uncommitted composition must not produce a snapshot")
    } catch EditorBridgeError.remote(.editorNotReady, .retry, _) {
      XCTAssertFalse(document.isDocumentEdited)
    } catch {
      XCTFail("Unexpected snapshot error: \(error)")
    }
    XCTAssertEqual(document.bridgeRevision, 0)
    let intermediateText =
      try await webView.evaluateJavaScript("document.querySelector('#editor').textContent")
      as? String
    XCTAssertEqual(intermediateText, "中文")
    try await endSyntheticVisualComposition(in: webView)
    let snapshot = try await requestText(from: controller)
    XCTAssertEqual(snapshot, "中文\n")
    XCTAssertEqual(document.bridgeRevision, 1)
    XCTAssertTrue(document.isDocumentEdited)
    XCTAssertTrue(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))
  }

  @MainActor
  func testDebouncedRecoveryPersistsThroughTheRealBridgeStateQuery() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "before")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "real-recovery-\(UUID())")
    let store = RecoveryStore(directory: root)
    document.configureRecovery(store: store, snapshotRequester: controller.requestRecoverySnapshot)
    defer {
      document.close()
      try? FileManager.default.removeItem(at: root)
    }
    try await replaceEditorText(in: webView, with: "durable real bridge")
    for _ in 0..<40 {
      if !store.discover().drafts.isEmpty { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(store.discover().drafts.first?.data, Data("durable real bridge".utf8))
    XCTAssertTrue(document.isDocumentEdited)
  }

  @MainActor
  func testBackgroundRecoveryRejectsCompositionWithoutBlurOrHistoryChanges() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "before\n")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "recovery-ime-\(UUID())")
    defer {
      document.close()
      try? FileManager.default.removeItem(at: root)
    }
    let store = RecoveryStore(directory: root)
    document.configureRecovery(store: store)
    try await replaceEditorText(in: webView, with: "committed")
    let revisionBeforeComposition = document.bridgeRevision
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor.ProseMirror');
        editor.focus();
        window.recoveryBlurCount = 0;
        editor.addEventListener('blur', () => window.recoveryBlurCount++);
        const text = editor.querySelector('p').firstChild;
        editor.dispatchEvent(new Event('compositionstart', { bubbles: true }));
        text.data = '中间态';
        editor.dispatchEvent(new Event('input', { bubbles: true }));
        const range = document.createRange();
        range.setStart(text, 2);
        range.collapse(true);
        const selection = window.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
      })()
      """)
    do {
      let snapshot: BridgeSnapshot = try await withCheckedThrowingContinuation { continuation in
        controller.requestRecoverySnapshot { continuation.resume(with: $0) }
      }
      try document.writeRecovery(snapshot)
      XCTFail("Composition must not yield a recovery snapshot")
    } catch EditorBridgeError.remote(.editorNotReady, .retry, _) {
      XCTAssertTrue(store.discover().drafts.isEmpty)
    } catch {
      XCTFail("Unexpected recovery snapshot error: \(error)")
    }
    XCTAssertEqual(document.bridgeRevision, revisionBeforeComposition)
    let blur = try await webView.evaluateJavaScript("window.recoveryBlurCount") as? Int
    XCTAssertEqual(blur, 0)
    let selection =
      try await webView.evaluateJavaScript("window.getSelection().anchorOffset")
      as? Int
    XCTAssertEqual(selection, 2)
    try await endSyntheticVisualComposition(in: webView)
    let snapshot: BridgeSnapshot = try await withCheckedThrowingContinuation { continuation in
      controller.requestRecoverySnapshot { continuation.resume(with: $0) }
    }
    try document.writeRecovery(snapshot)
    XCTAssertEqual(store.discover().drafts.first?.data, Data("中间态\n".utf8))
    XCTAssertEqual(document.bridgeRevision, revisionBeforeComposition + 1)
    XCTAssertTrue(controller.canPerformEditorCommand(.undo))
    XCTAssertFalse(controller.canPerformEditorCommand(.redo))
    controller.performEditorCommand(.undo)
    let undone = try await requestText(from: controller)
    XCTAssertEqual(undone, "committed\n")
    try await waitForEditorCommand(.redo, enabled: true, in: controller)
    controller.performEditorCommand(.redo)
    let redone = try await requestText(from: controller)
    XCTAssertEqual(redone, "中间态\n")
  }

  @MainActor
  private func waitForJavaScriptValue(
    in webView: WKWebView,
    script: String,
    attempts: Int = 40,
    interval: Duration = .milliseconds(50),
    until predicate: (Any?) -> Bool
  ) async throws -> Any? {
    var lastValue: Any?
    for _ in 0..<attempts {
      lastValue = try await webView.evaluateJavaScript(script)
      if predicate(lastValue) {
        return lastValue
      }
      try await Task.sleep(for: interval)
    }
    XCTFail("Timed out waiting for JavaScript value; last value: \(String(describing: lastValue))")
    return lastValue
  }

  @MainActor
  func testTerminationPreparationRejectsCompositionAndUnappliedSourceDraft() async throws {
    let (document, controller, webView) = try await loadedEditor(initialText: "before\n")
    document.attachSidebarEditor(controller)
    defer { document.close() }
    try await beginSyntheticVisualComposition(in: webView, text: "中文")
    let composition = expectation(description: "composition barrier")
    document.prepareForClose { error in
      XCTAssertNotNil(error)
      composition.fulfill()
    }
    await fulfillment(of: [composition], timeout: 5)
    XCTAssertEqual(document.bridgeRevision, 0)
    try await endSyntheticVisualComposition(in: webView)
    _ = try await requestText(from: controller)
    try await enterSourceMode(in: webView)
    try await replaceSourceDraft(in: webView, with: "unsaved source draft\n")
    let draft = expectation(description: "source draft barrier")
    document.prepareForClose { error in
      XCTAssertNotNil(error)
      draft.fulfill()
    }
    await fulfillment(of: [draft], timeout: 5)
    let content =
      try await webView.evaluateJavaScript("document.querySelector('textarea#editor').value")
      as? String
    XCTAssertEqual(content, "unsaved source draft\n")
  }

  @MainActor
  func testInlineLinkTrustedMouseAndKeyboardEditing() async throws {
    let raw =
      "前 [文字](https://example.test/paragraph) 后\r\n\r\n"
      + "| 链接 |\r\n| --- |\r\n| [详情](https://example.test/one) · [保留](https://example.test/two) |\r\n\r\n外部\r\n"
    var opened: [URL] = []
    let (document, controller, web) = try await loadedEditor(
      initialText: raw,
      linkOpenCoordinator: LinkOpenCoordinator(externalURLOpener: {
        opened.append($0)
        return true
      }))
    let window = taskCheckboxWindow(controller, web)
    defer {
      window.contentViewController = nil
      document.close()
    }
    _ = try await web.evaluateJavaScript(
      """
      window.linkEvents = [];
      for (const name of ['mousedown', 'click', 'keydown', 'input']) {
        document.addEventListener(name, e => window.linkEvents.push([name, e.isTrusted, e.key]), true);
      }
      """)

    func click(_ selector: String, after offset: Int, modifiers: NSEvent.ModifierFlags = [])
      async throws
    {
      let point = try await web.callAsyncJavaScript(
        """
        const element = document.querySelector(selector);
        const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
        let text = walker.nextNode(), remaining = offset;
        while (remaining > text.length) { remaining -= text.length; text = walker.nextNode(); }
        const range = document.createRange();
        range.setStart(text, remaining - 1);
        range.setEnd(text, remaining);
        const rect = range.getBoundingClientRect();
        return [rect.right - 0.25, rect.top + rect.height / 2];
        """, arguments: ["selector": selector, "offset": offset], contentWorld: .page)
      let xy = try XCTUnwrap(point as? [Double])
      let location = web.convert(
        NSPoint(x: xy[0], y: web.isFlipped ? xy[1] : web.bounds.height - xy[1]), to: nil)
      for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = try XCTUnwrap(
          NSEvent.mouseEvent(
            with: kind, location: location, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0))
        if kind == .leftMouseDown { web.mouseDown(with: event) } else { web.mouseUp(with: event) }
      }
    }

    func key(_ characters: String, code: UInt16) throws {
      for kind in [NSEvent.EventType.keyDown, .keyUp] {
        let event = try XCTUnwrap(
          NSEvent.keyEvent(
            with: kind, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        if kind == .keyDown { web.keyDown(with: event) } else { web.keyUp(with: event) }
      }
    }

    try await click("#editor > p a", after: 1)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor > p')?.textContent"
    ) {
      $0 as? String == "前 [文字](https://example.test/paragraph) 后"
    }
    let caret = try await web.evaluateJavaScript(
      """
      (() => {
        const r = document.createRange(), s = getSelection();
        r.setStart(document.querySelector('#editor > p'), 0);
        r.setEnd(s.anchorNode, s.anchorOffset);
        return r.toString();
      })()
      """)
    XCTAssertEqual(caret as? String, "前 [文")
    let clean = try await requestSnapshot(from: controller)
    XCTAssertEqual(clean.revision, 0)
    XCTAssertEqual(clean.text, raw)
    XCTAssertTrue(opened.isEmpty)
    try key("x", code: 7)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor > p')?.textContent"
    ) {
      ($0 as? String)?.contains("[文x字]") == true
    }
    try await click("#editor > p:last-child", after: 1)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor > p a')?.textContent"
    ) {
      $0 as? String == "文x字"
    }

    _ = try await web.callAsyncJavaScript(
      """
      const editor = document.querySelector('#editor');
      editor.focus();
      getSelection().collapse(editor.querySelector('p').firstChild, 1);
      document.dispatchEvent(new Event('selectionchange'));
      await new Promise(resolve => setTimeout(resolve, 0));
      """, arguments: [:], contentWorld: .page)
    try key(String(UnicodeScalar(NSRightArrowFunctionKey)!), code: 124)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor > p')?.textContent"
    ) {
      ($0 as? String)?.contains("[文x字](https://example.test/paragraph)") == true
    }

    try await click("#editor td a:first-of-type", after: 1)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor td')?.textContent"
    ) {
      $0 as? String == "[详情](https://example.test/one) · 保留"
    }
    try await click(
      "#editor td .inkora-inline-link-destination", after: "https://example.test/".count)
    try key("x", code: 7)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor td')?.textContent"
    ) {
      $0 as? String == "[详情](https://example.test/xone) · 保留"
    }
    try await click("#editor td .inkora-inline-link-destination", after: 7, modifiers: .command)
    for _ in 0..<40 where opened.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertEqual(opened.map(\.absoluteString), ["https://example.test/xone"])
    try await click("#editor td a", after: 1)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('#editor td')?.textContent"
    ) {
      $0 as? String == "详情 · [保留](https://example.test/two)"
    }
    try await click("#editor > p:last-child", after: 1)
    _ = try await waitForJavaScriptValue(
      in: web,
      script: "Array.from(document.querySelectorAll('#editor td a'), a => a.getAttribute('href'))"
    ) {
      $0 as? [String] == ["https://example.test/xone", "https://example.test/two"]
    }
    let edited = try await requestSnapshot(from: controller)
    let expected = raw.replacingOccurrences(of: "[文字]", with: "[文x字]")
      .replacingOccurrences(of: "/one)", with: "/xone)")
    XCTAssertEqual(
      Data(edited.text.utf8),
      Data(expected.utf8))
    XCTAssertEqual(edited.revision, 2)
    let trusted = try await web.evaluateJavaScript(
      """
      ['mousedown', 'click', 'input'].every(type => linkEvents.some(e => e[0] === type && e[1])) &&
        linkEvents.some(e => e[0] === 'keydown' && e[1] && e[2] === 'ArrowRight')
      """)
    XCTAssertEqual(trusted as? Bool, true)

    try await click("#editor > p a", after: 1)
    _ = try await waitForJavaScriptValue(
      in: web, script: "!!document.querySelector('.inkora-inline-link-label')"
    ) {
      $0 as? Bool == true
    }
    _ = try await web.evaluateJavaScript(
      """
      window.updateLinkComposition = (type, value) => {
        const editor = document.querySelector('#editor');
        const text = editor.querySelector('.inkora-inline-link-label').firstChild;
        if (type === 'start') editor.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
        text.data = value;
        getSelection().collapse(text, value.length);
        editor.dispatchEvent(new InputEvent('input', {
          bubbles: true, data: value, inputType: 'insertCompositionText', isComposing: true
        }));
        if (type === 'end') editor.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: value }));
      };
      updateLinkComposition('start', 'zhong');
      document.querySelector('#editor').dispatchEvent(new KeyboardEvent('keydown', {
        key: 'Escape', bubbles: true, isComposing: true
      }));
      """)
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.inkora-inline-link-label')?.textContent"
    ) {
      $0 as? String == "zhong"
    }
    XCTAssertEqual(document.bridgeRevision, 2)
    _ = try await web.evaluateJavaScript("updateLinkComposition('end', '中文')")
    _ = try await waitForJavaScriptValue(
      in: web, script: "document.querySelector('.inkora-inline-link-label')?.textContent"
    ) {
      $0 as? String == "中文"
    }
    let composed = try await requestSnapshot(from: controller)
    XCTAssertEqual(composed.text, expected.replacingOccurrences(of: "文x字", with: "中文"))
    XCTAssertEqual(composed.revision, 3)
    controller.inkoraUndo(nil)
    _ = try await waitForJavaScriptValue(
      in: web,
      script:
        "document.querySelector('#editor > p .inkora-inline-link-label, #editor > p a')?.textContent"
    ) {
      $0 as? String == "文x字"
    }
    let reverted = try await requestSnapshot(from: controller)
    XCTAssertEqual(reverted.revision, 4)
  }

  @MainActor
  func testCommandClickOpensTableLinkThroughBoundScriptMessage() async throws {
    let href = "https://example.test/table"
    let raw = "| 表格 |\n| --- |\n| [详情](\(href)) |\n"
    var opened: [URL] = []
    let (document, controller, web) = try await loadedEditor(
      initialText: raw,
      linkOpenCoordinator: LinkOpenCoordinator(externalURLOpener: {
        opened.append($0)
        return true
      }))
    let rejected = """
      const post = payload => window.webkit.messageHandlers.darterOpenLink.postMessage(JSON.stringify(payload));
      post({ documentID, loadRequestID: 'stale-load', href });
      post({ documentID: 'different-document', loadRequestID: 'stale-load', href });
      const link = document.querySelector('#editor td a');
      link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
      document.querySelector('#editor').dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
      return link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, metaKey: true }));
      """
    let compositionClick = try await web.callAsyncJavaScript(
      rejected, arguments: ["documentID": document.bridgeDocumentID, "href": href],
      contentWorld: .page)
    XCTAssertEqual(compositionClick as? Bool, false)
    XCTAssertTrue(opened.isEmpty)
    try await endSyntheticVisualComposition(in: web)
    // The snapshot barrier waits for the composition transaction to settle.
    let settled = try await requestSnapshot(from: controller)
    XCTAssertEqual(settled.text, raw)
    let handled = try await web.evaluateJavaScript(
      """
      (() => {
        const link = document.querySelector('#editor td a');
        const event = type => new MouseEvent(type, { bubbles: true, cancelable: true, metaKey: true });
        const press = link.dispatchEvent(event('mousedown'));
        return !link.dispatchEvent(event('click')) && !press;
      })()
      """)
    XCTAssertEqual(handled as? Bool, true)
    for _ in 0..<40 where opened.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertEqual(opened.map(\.absoluteString), [href])
    let snapshot = try await requestSnapshot(from: controller)
    XCTAssertEqual(snapshot.text, raw)
    XCTAssertEqual(snapshot.revision, 0)
    XCTAssertFalse(controller.canPerformEditorCommand(.undo))
  }

  @MainActor
  private func loadedEditor(
    initialText: String,
    expectedSnapshotText: String? = nil,
    linkOpenCoordinator: LinkOpenCoordinator = LinkOpenCoordinator()
  ) async throws -> (InkoraDocument, EditorViewController, WKWebView) {
    let bundle = Bundle(for: Self.self)
    let document = InkoraDocument()
    try document.read(from: Data(initialText.utf8), ofType: "net.daringfireball.markdown")
    let controller = EditorViewController(
      document: document, resourceBundle: bundle, linkOpenCoordinator: linkOpenCoordinator)
    controller.loadViewIfNeeded()
    let webView = try XCTUnwrap(
      (controller.view as? WKWebView)
        ?? controller.view.subviews.compactMap { $0 as? WKWebView }.first)
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "document.querySelector('#editor') !== null"
    ) { $0 as? Bool == true }
    let initialSnapshot = try await waitForSnapshot(from: controller)
    XCTAssertEqual(initialSnapshot.text, expectedSnapshotText ?? initialText)
    return (document, controller, webView)
  }

  @MainActor
  private func waitForReloadedEditor(in webView: WKWebView) async throws {
    var lastError: Error?
    for _ in 0..<40 {
      do {
        let ready =
          try await webView.evaluateJavaScript(
            "document.documentElement.dataset.inkoraTestPage !== 'before-reload' && document.querySelector('#editor') !== null"
          ) as? Bool
        if ready == true { return }
        lastError = nil
      } catch {
        // WKWebView rejects evaluation while the old page is being torn down.
        // A successful evaluation on the new page is still required below.
        lastError = error
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    if let lastError { throw lastError }
    XCTFail("Timed out waiting for the reloaded editor page")
  }

  @MainActor
  private func replaceEditorText(in webView: WKWebView, with text: String) async throws {
    let data = try JSONEncoder().encode(text)
    let literal = try XCTUnwrap(String(data: data, encoding: .utf8))
    let script = """
      (() => {
        const editor = document.querySelector('#editor');
        editor.focus();
        const selection = window.getSelection();
        const range = document.createRange();
        range.selectNodeContents(editor);
        selection.removeAllRanges();
        selection.addRange(range);
        return document.execCommand('insertText', false, \(literal));
      })()
      """
    _ = try await webView.evaluateJavaScript(script)
    _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
      $0 as? String == text
    }
  }

  @MainActor
  private func enterSourceMode(in webView: WKWebView) async throws {
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.editor-mode-source').click()"
    )
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "document.querySelector('textarea#editor') !== null"
    ) { $0 as? Bool == true }
  }

  @MainActor
  private func replaceSourceDraft(in webView: WKWebView, with text: String) async throws {
    let data = try JSONEncoder().encode(text)
    let literal = try XCTUnwrap(String(data: data, encoding: .utf8))
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('textarea#editor');
        editor.value = \(literal);
        editor.dispatchEvent(new Event('input', { bubbles: true }));
      })()
      """
    )
    _ = try await waitForJavaScriptValue(in: webView, script: editorTextScript) {
      $0 as? String == text
    }
  }

  @MainActor
  private func applySourceDraft(in webView: WKWebView) async throws {
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('.source-draft-apply').click()"
    )
    _ = try await waitForJavaScriptValue(
      in: webView,
      script: "document.querySelector('.source-draft-apply').disabled"
    ) { $0 as? Bool == true }
  }

  @MainActor
  private func beginSyntheticVisualComposition(
    in webView: WKWebView,
    text replacement: String
  ) async throws {
    let data = try JSONEncoder().encode(replacement)
    let literal = try XCTUnwrap(String(data: data, encoding: .utf8))
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const editor = document.querySelector('#editor.ProseMirror');
        const text = editor.querySelector('p').firstChild;
        editor.focus();
        editor.dispatchEvent(new Event('compositionstart', { bubbles: true }));
        text.data = \(literal);
        editor.dispatchEvent(new Event('input', { bubbles: true }));
      })()
      """
    )
  }

  @MainActor
  private func endSyntheticVisualComposition(in webView: WKWebView) async throws {
    _ = try await webView.evaluateJavaScript(
      "document.querySelector('#editor.ProseMirror').dispatchEvent(new Event('compositionend', { bubbles: true }))"
    )
  }

  @MainActor
  private func requestText(from controller: EditorViewController) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      controller.requestText { result in
        continuation.resume(with: result)
      }
    }
  }

  @MainActor
  private func requestSnapshot(from controller: EditorViewController) async throws
    -> BridgeSnapshot
  {
    try await withCheckedThrowingContinuation { continuation in
      controller.requestSnapshot { result in
        continuation.resume(with: result)
      }
    }
  }

  @MainActor
  private func waitForSnapshot(from controller: EditorViewController) async throws
    -> BridgeSnapshot
  {
    for _ in 0..<40 {
      do {
        return try await requestSnapshot(from: controller)
      } catch EditorBridgeError.editorNotReady {
        try await Task.sleep(for: .milliseconds(50))
      }
    }
    throw EditorBridgeError.editorNotReady
  }

  @MainActor
  private func requestTexts(
    count: Int,
    from controller: EditorViewController
  ) async throws -> [String] {
    try await withCheckedThrowingContinuation { continuation in
      var results: [String] = []
      var finished = false
      for _ in 0..<count {
        controller.requestText { result in
          guard !finished else { return }
          switch result {
          case .success(let text):
            results.append(text)
            if results.count == count {
              finished = true
              continuation.resume(returning: results)
            }
          case .failure(let error):
            finished = true
            continuation.resume(throwing: error)
          }
        }
      }
    }
  }

  @MainActor
  private func waitForEditorCommand(
    _ command: BridgeEditorCommand,
    enabled: Bool,
    in controller: EditorViewController
  ) async throws {
    for _ in 0..<40 {
      if controller.canPerformEditorCommand(command) == enabled {
        return
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTFail("Editor command state did not update: \(command)")
  }

  private var editorTextScript: String {
    """
    (() => {
      const editor = document.querySelector('#editor');
      if (!editor) return null;
      return editor instanceof HTMLTextAreaElement ? editor.value : editor.textContent;
    })()
    """
  }
}

@MainActor
private final class ClipboardImageFixture {
  private let type = "net.daringfireball.markdown"
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private let sharedURL: URL?
  private let pasteboard = NSPasteboard(name: .init("DarterImageTest-\(UUID().uuidString)"))
  let bom = Data([0xEF, 0xBB, 0xBF])
  let png = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  )!
  let widePNG = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAADUlEQVR4nGP4zwAE/wEHAAH/4iOeWQAAAABJRU5ErkJggg=="
  )!
  let document: InkoraDocument
  let menus = EditorCommandMenus()
  let insert: NSMenu
  let item: NSMenuItem
  let recovery: RecoveryStore
  var clipboardReads = 0
  var directoryRoles: [String] = []
  var directoryReplies: [(URL?) -> Void] = []
  var fileReplies: [(URL?) -> Void] = []
  var url: URL { sharedURL ?? root.appendingPathComponent("Note.md") }
  var web: WKWebView { controller.view as! WKWebView }

  lazy var controller = EditorViewController(
    document: document, resourceBundle: Bundle(for: EditorWebViewTests.self),
    imageSaveDirectoryAuthorizer: { [weak self] _, role, _, reply in
      self?.directoryRoles.append(role)
      self?.directoryReplies.append(reply)
    },
    clipboardPasteboard: { [weak self, pasteboard] in
      self?.clipboardReads += 1
      return pasteboard
    }, imageFilePicker: { [weak self] reply in self?.fileReplies.append(reply) })

  init(
    named: Bool, raw: String = "前😀中文尾\r\n\r\n__保留__  \n", sharedURL: URL? = nil,
    dataWriter: any DocumentDataWriting = AtomicDocumentDataWriter()
  ) throws {
    self.sharedURL = sharedURL
    let main = NSMenu()
    menus.install(in: main, editMenu: NSMenu())
    insert = try XCTUnwrap(main.item(withTitle: "插入")?.submenu)
    item = try XCTUnwrap(insert.item(withTitle: "从剪贴板插入图片…"))
    document = InkoraDocument(
      snapshotRequester: { $0(.failure(EditorBridgeError.editorNotReady)) }, dataWriter: dataWriter)
    recovery = RecoveryStore(directory: root.appendingPathComponent("recovery"))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    document.configureRecovery(store: recovery)
    if named {
      try (bom + Data(raw.utf8)).write(to: url)
      try document.read(from: url, ofType: type)
      document.fileURL = url
    } else {
      try document.read(from: bom + Data(raw.utf8), ofType: type)
    }
    document.fileType = type
    document.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
  }

  func close() {
    document.close()
    fileReplies.removeAll()
    directoryReplies.removeAll()
    pasteboard.releaseGlobally()
    try? FileManager.default.removeItem(at: root)
  }

  func clipboardItem(url: URL? = nil, bitmap: Data? = nil, remoteURL: URL? = nil)
    -> NSPasteboardItem
  {
    let item = NSPasteboardItem()
    if let url { item.setString(url.absoluteString, forType: .fileURL) }
    if let bitmap { item.setData(bitmap, forType: .png) }
    if let remoteURL {
      item.setString(remoteURL.absoluteString, forType: .URL)
      item.setString(remoteURL.absoluteString, forType: .string)
    }
    return item
  }

  func writePasteboard(_ items: [NSPasteboardItem]) throws {
    pasteboard.clearContents()
    if !items.isEmpty { XCTAssertTrue(pasteboard.writeObjects(items)) }
  }

  func invoke() throws {
    XCTAssertTrue(controller.validateUserInterfaceItem(item))
    XCTAssertTrue(
      NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: controller, from: item))
  }

  func save(to url: URL, operation: NSDocument.SaveOperationType) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      document.save(to: url, ofType: type, for: operation) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
  }

  func reopen() throws -> (InkoraDocument, EditorViewController) {
    let reopened = InkoraDocument()
    reopened.configureRecovery(store: recovery)
    try reopened.read(from: url, ofType: type)
    reopened.fileURL = url
    let controller = EditorViewController(
      document: reopened, resourceBundle: Bundle(for: EditorWebViewTests.self))
    reopened.attachSidebarEditor(controller)
    controller.loadViewIfNeeded()
    return (reopened, controller)
  }
}

private enum ClipboardImageWrite: Sendable { case exact, fail, annotate, literalize }

private struct ClipboardImageWriter: DocumentDataWriting {
  let mode: ClipboardImageWrite

  func write(_ data: Data, to url: URL) throws {
    if mode == .fail { throw CocoaError(.fileWriteNoPermission) }
    var output = data
    if mode == .annotate { output.append(Data("\n附注\n".utf8)) }
    if mode == .literalize {
      let bom = Data([0xEF, 0xBB, 0xBF])
      let prefix = data.starts(with: bom) ? bom : Data()
      output = prefix + Data("```\n".utf8) + data.dropFirst(prefix.count) + Data("```\n".utf8)
    }
    try AtomicDocumentDataWriter().write(output, to: url)
  }
}

private final class RetryableMathSaveWriter: DocumentDataWriting, @unchecked Sendable {
  private let lock = NSLock()
  private var writesAllowed = false

  func allowWrites() { lock.withLock { writesAllowed = true } }

  func write(_ data: Data, to url: URL) throws {
    guard lock.withLock({ writesAllowed }) else { throw CocoaError(.fileWriteNoPermission) }
    try AtomicDocumentDataWriter().write(data, to: url)
  }
}

private struct MathSaveFailingWriter: DocumentDataWriting {
  func write(_ data: Data, to url: URL) throws {
    throw CocoaError(.fileWriteNoPermission)
  }
}

private final class EditorMenuShortcutRecorder: NSObject {
  private(set) var commands: [String] = []

  @objc func record(_ item: NSMenuItem) {
    if let command = item.representedObject as? String { commands.append(command) }
  }
}

private func readyEvent() -> BridgeEditorEvent {
  BridgeEditorEvent(
    protocolVersion: BridgeProtocolV1.version,
    type: .ready,
    requestID: nil,
    documentID: nil,
    revision: nil,
    state: nil,
    text: nil,
    code: nil,
    action: nil,
    message: nil
  )
}

private func errorEvent(
  requestID: String?,
  code: BridgeErrorCode,
  action: BridgeRecoveryAction
) -> BridgeEditorEvent {
  BridgeEditorEvent(
    protocolVersion: BridgeProtocolV1.version,
    type: .editorError,
    requestID: requestID,
    documentID: "mapping-doc",
    revision: 9,
    state: nil,
    text: nil,
    code: code,
    action: action,
    message: "Fixed diagnostic message"
  )
}

private func stateEvent(
  requestID: String? = nil,
  documentID: String,
  revision: Int,
  canUndo: Bool,
  canRedo: Bool
) -> BridgeEditorEvent {
  BridgeEditorEvent(
    protocolVersion: BridgeProtocolV1.version,
    type: .stateChanged,
    requestID: requestID,
    documentID: nil,
    revision: nil,
    state: BridgeEditorState(
      documentID: documentID,
      revision: revision,
      dirty: canUndo,
      canUndo: canUndo,
      canRedo: canRedo
    ),
    text: nil,
    code: nil,
    action: nil,
    message: nil
  )
}

private func decodeBridgeCommand(from script: String) throws -> BridgeNativeCommand? {
  let prefix = "window.darter.receive("
  guard script.hasPrefix(prefix), script.hasSuffix(")") else { return nil }
  let literal = String(script.dropFirst(prefix.count).dropLast())
  let serialized = try JSONDecoder().decode(String.self, from: Data(literal.utf8))
  return try JSONDecoder().decode(BridgeNativeCommand.self, from: Data(serialized.utf8))
}

private struct InjectedBridgeFailure: LocalizedError {
  var errorDescription: String? { "Injected failure" }
}

@MainActor
private final class SilentBridgeDelegate: EditorBridgeDelegate {
  func editorBridgeDidBecomeReady(_ bridge: EditorBridge) {}
  func editorBridge(_ bridge: EditorBridge, didChangeState state: BridgeEditorState) {}
}

@MainActor
private final class RecordingBridgeDelegate: EditorBridgeDelegate {
  private(set) var unavailableErrors: [Error] = []
  private(set) var recoverableErrors: [Error] = []

  func editorBridgeDidBecomeReady(_ bridge: EditorBridge) {}
  func editorBridge(_ bridge: EditorBridge, didChangeState state: BridgeEditorState) {}
  func editorBridge(_ bridge: EditorBridge, didReceiveRecoverableError error: Error) {
    recoverableErrors.append(error)
  }
  func editorBridge(_ bridge: EditorBridge, didBecomeUnavailable error: Error) {
    unavailableErrors.append(error)
  }
}
