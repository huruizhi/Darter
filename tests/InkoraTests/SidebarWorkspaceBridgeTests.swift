import AppKit
import XCTest

@MainActor
final class SidebarWorkspaceBridgeTests: XCTestCase {
  private func request(_ action: String, context: String? = nil, extra: [String: Any] = [:])
    -> String
  {
    var body: [String: Any] = [
      "action": action, "requestID": UUID().uuidString,
      "documentID": "document", "revision": 0,
    ]
    body["contextID"] = context
    body.merge(extra) { _, new in new }
    return String(data: try! JSONSerialization.data(withJSONObject: body), encoding: .utf8)!
  }

  private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private func parse(_ json: String) -> [String: Any] {
    try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
  }

  func testContextMenuOffersCreationInEmptyAuthorizedFolder() async throws {
    let root = try folder()
    var menus: [NSMenu] = []
    var replies: [[String: Any]] = []
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: 0) },
      chooseFolder: { _ in XCTFail("unexpected chooser") }, mayOpen: { _, done in done(true) },
      openFile: { _, _, _ in XCTFail("unexpected open") },
      replySink: { replies.append(self.parse($0)) },
      menuPresenter: { menu, point, _ in
        menus.append(menu)
        XCTAssertEqual(point, NSPoint(x: 23, y: 41))
      })
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.last?["contextID"] as? String)
    let menuRequest = request(
      "contextMenu", context: context,
      extra: ["targetKind": "root", "clientX": 23, "clientY": 41])
    bridge.receive(menuRequest, trustedMainFrame: true)
    XCTAssertTrue(menus.isEmpty)
    bridge.useFolder(.init(root))
    bridge.receive(menuRequest, trustedMainFrame: false)
    XCTAssertTrue(menus.isEmpty)
    bridge.receive(menuRequest, trustedMainFrame: true)
    XCTAssertEqual(
      menus.last?.items.map { $0.isSeparatorItem ? "|" : $0.title },
      [
        "新建 Markdown 文件…", "新建文件夹…", "|", "在访达中显示",
      ])
  }

  @MainActor
  private final class MenuFixture {
    let root: URL
    var replies: [[String: Any]] = []
    var menu: NSMenu?
    var prompts: [SidebarContextMenu.Prompt] = []
    var opened: [SidebarCatalog.OpenedFile] = []
    var revealed: [URL] = []
    var copied: [String] = []
    var documents: [InkoraDocument] = []
    var answer: SidebarContextMenu.Answer = .cancelled
    var reviewAllowed = true
    var mayOpen: (@escaping (Bool) -> Void) -> Void = { $0(true) }
    var beforeAnswer: (() throws -> Void)?
    var trash: (URL) throws -> Void = { _ in XCTFail("unexpected trash") }

    lazy var bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: 0) },
      chooseFolder: { _ in XCTFail("unexpected chooser") },
      mayOpen: { [unowned self] _, done in mayOpen(done) },
      openFile: { _, _, _ in XCTFail("must use verified file") },
      openVerifiedFile: { [unowned self] file, _, done in
        do {
          opened.append(try file.revalidatedForNavigation())
          done(nil)
        } catch {
          XCTFail("open verification failed: \(error)")
          done(error)
        }
      },
      replySink: { [unowned self] json in
        let value = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        replies.append(value)
      },
      menuPresenter: { [unowned self] menu, _, _ in self.menu = menu },
      promptPresenter: { [unowned self] prompt, _, done in
        prompts.append(prompt)
        if case .error = prompt { return }
        do {
          try beforeAnswer?()
          done(answer)
        } catch {
          XCTFail("prompt fixture failed: \(error)")
          done(.cancelled)
        }
      },
      workspaceRevealer: { [unowned self] in revealed.append($0) },
      copyRelativePath: { [unowned self] in copied.append($0) },
      openDocuments: { [unowned self] in documents },
      reviewDocument: { [unowned self] _, done in done(reviewAllowed) },
      trashItem: { [unowned self] url in try trash(url) })

    init(_ root: URL) { self.root = root }

    var catalog: [String: Any] {
      replies.compactMap { $0["catalog"] as? [String: Any] }.last ?? [:]
    }
    var catalogID: String? { catalog["id"] as? String }
    var filePaths: [String] {
      ((catalog["files"] as? [[String: Any]]) ?? []).compactMap { $0["relativePath"] as? String }
    }
    var errors: [String] {
      prompts.compactMap { if case .error(let message) = $0 { message } else { nil } }
    }

    func waitForCatalog(after id: String? = nil) async throws {
      for _ in 0..<100 {
        if let catalogID, id != catalogID { return }
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTFail("catalog was not refreshed")
    }

    func connect() async throws {
      bridge.useFolder(.init(root))
      send("ready")
      try await waitForCatalog()
    }

    func showMenu(_ targetKind: String, path: String? = nil, override fields: [String: Any] = [:]) {
      menu = nil
      var request: [String: Any] = ["targetKind": targetKind, "clientX": 23, "clientY": 41]
      request["catalogID"] = catalogID
      if targetKind == "file" {
        request["fileID"] =
          (catalog["files"] as? [[String: Any]])?
          .first { $0["relativePath"] as? String == path }?["id"]
      } else if targetKind == "folder" {
        request["folderRelativePath"] = path
      }
      request.merge(fields) { _, new in new }
      send("contextMenu", extra: request)
    }

    func invoke(_ title: String) throws {
      let item = try XCTUnwrap(menu?.item(withTitle: title))
      let target = try XCTUnwrap(item.target as? NSObject)
      let action = try XCTUnwrap(item.action)
      _ = target.perform(action, with: item)
    }

    func search() {
      send(
        "search",
        extra: [
          "catalogID": catalogID!, "query": "word",
          "options": ["caseSensitive": false, "wholeWord": false, "regularExpression": false],
        ])
    }

    private func send(_ action: String, extra: [String: Any] = [:]) {
      var payload: [String: Any] = [
        "action": action, "requestID": UUID().uuidString, "documentID": "document", "revision": 0,
      ]
      payload["contextID"] = replies.first?["contextID"]
      payload.merge(extra) { _, new in new }
      let data = try! JSONSerialization.data(withJSONObject: payload)
      bridge.receive(String(decoding: data, as: UTF8.self), trustedMainFrame: true)
    }
  }

  private final class CloseTrackingController: NSWindowController {
    private(set) var didClose = false

    override func close() {
      didClose = true
      super.close()
    }
  }

  func testMenuActionsUseTheSelectedDirectoryAndRefreshBeforeOpening() async throws {
    let root = try folder()
    let fixture = MenuFixture(root)
    try await fixture.connect()
    fixture.showMenu("root")
    try fixture.invoke("在访达中显示")
    XCTAssertEqual(
      fixture.revealed.last?.resolvingSymlinksInPath().path, root.resolvingSymlinksInPath().path)

    let empty = fixture.catalogID
    fixture.showMenu("root")
    fixture.answer = .name("首页")
    try fixture.invoke("新建 Markdown 文件…")
    try await fixture.waitForCatalog(after: empty)
    XCTAssertEqual(fixture.filePaths, ["首页.md"])
    XCTAssertEqual(fixture.opened.last?.url.lastPathComponent, "首页.md")
    XCTAssertEqual(fixture.opened.last?.data, Data())

    let beforeFolder = fixture.catalogID
    fixture.showMenu("file", path: "首页.md")
    XCTAssertEqual(
      fixture.menu?.items.map { $0.isSeparatorItem ? "|" : $0.title },
      [
        "打开", "|", "新建 Markdown 文件…", "新建文件夹…", "|", "重命名…", "移到废纸篓", "|", "复制相对路径", "在访达中显示",
      ])
    fixture.answer = .name("资料")
    try fixture.invoke("新建文件夹…")
    try await fixture.waitForCatalog(after: beforeFolder)
    XCTAssertEqual(fixture.catalog["folders"] as? [String], ["资料"])

    fixture.showMenu("folder", path: "资料")
    XCTAssertEqual(
      fixture.menu?.items.map { $0.isSeparatorItem ? "|" : $0.title },
      [
        "新建 Markdown 文件…", "新建文件夹…", "|", "重命名…", "移到废纸篓", "|", "复制相对路径", "在访达中显示",
      ])
    let beforeNote = fixture.catalogID
    fixture.answer = .name("记录.MARKDOWN")
    try fixture.invoke("新建 Markdown 文件…")
    try await fixture.waitForCatalog(after: beforeNote)
    XCTAssertTrue(fixture.filePaths.contains("资料/记录.MARKDOWN"))
    XCTAssertEqual(fixture.opened.last?.url.lastPathComponent, "记录.MARKDOWN")

    fixture.showMenu("file", path: "资料/记录.MARKDOWN")
    try fixture.invoke("打开")
    XCTAssertEqual(fixture.opened.count, 3)
    fixture.showMenu("file", path: "资料/记录.MARKDOWN")
    try fixture.invoke("复制相对路径")
    XCTAssertEqual(fixture.copied, ["资料/记录.MARKDOWN"])
    fixture.showMenu("folder", path: "资料")
    try fixture.invoke("在访达中显示")
    XCTAssertEqual(fixture.revealed.last?.lastPathComponent, "资料")

    let beforeSibling = fixture.catalogID
    fixture.showMenu("file", path: "资料/记录.MARKDOWN")
    fixture.answer = .name("旁边")
    try fixture.invoke("新建文件夹…")
    try await fixture.waitForCatalog(after: beforeSibling)
    XCTAssertEqual(fixture.catalog["folders"] as? [String], ["资料", "资料/旁边"])

    let beforeRename = fixture.catalogID
    fixture.showMenu("file", path: "资料/记录.MARKDOWN")
    fixture.answer = .name("改名.md")
    try fixture.invoke("重命名…")
    try await fixture.waitForCatalog(after: beforeRename)
    XCTAssertTrue(fixture.filePaths.contains("资料/改名.md"))
    XCTAssertFalse(fixture.filePaths.contains("资料/记录.MARKDOWN"))
  }

  func testMenuRejectsInvalidNamesAndNeverOverwritesAnExistingItem() async throws {
    let root = try folder()
    let file = root.appendingPathComponent("Keep.md")
    let source = root.appendingPathComponent("source.md")
    let original = Data("# keep\r\n".utf8)
    try original.write(to: file)
    try Data().write(to: source)
    let fixture = MenuFixture(root)
    try await fixture.connect()
    for name in ["", "   ", ".", "..", "x/y", "x:\u{0301}y", "bad\0name"] {
      fixture.showMenu("root")
      fixture.answer = .name(name)
      try fixture.invoke("新建文件夹…")
      XCTAssertEqual(fixture.errors.last, SidebarCatalogError.invalidName.localizedDescription)
    }
    fixture.showMenu("root")
    fixture.answer = .name("Keep")
    try fixture.invoke("新建 Markdown 文件…")
    XCTAssertEqual(fixture.errors.last, SidebarCatalogError.nameConflict.localizedDescription)
    fixture.showMenu("file", path: "source.md")
    let caseSensitive = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
      .volumeSupportsCaseSensitiveNames
    fixture.answer = .name(caseSensitive == false ? "keep.md" : "Keep.md")
    try fixture.invoke("重命名…")
    XCTAssertEqual(fixture.errors.last, SidebarCatalogError.nameConflict.localizedDescription)
    XCTAssertEqual(try Data(contentsOf: file), original)
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(),
      ["Keep.md", "source.md"])
  }

  func testSearchFollowingCatalogRefreshDoesNotCancelOpeningNewMarkdown() async throws {
    let fixture = MenuFixture(try folder())
    try await fixture.connect()
    let initial = fixture.catalogID
    var permitOpen: ((Bool) -> Void)?
    fixture.mayOpen = { permitOpen = $0 }
    fixture.showMenu("root")
    fixture.answer = .name("new")
    try fixture.invoke("新建 Markdown 文件…")
    try await fixture.waitForCatalog(after: initial)
    fixture.search()
    try XCTUnwrap(permitOpen)(true)
    XCTAssertEqual(fixture.opened.last?.url.lastPathComponent, "new.md")
  }

  func testStaleCatalogAndSymlinkSwappedDuringPromptCannotEscapeGrant() async throws {
    let root = try folder()
    let outside = try folder()
    let manager = FileManager.default
    let nested = root.appendingPathComponent("notes")
    let parked = root.appendingPathComponent("parked")
    try manager.createDirectory(at: nested, withIntermediateDirectories: false)
    try Data("inside".utf8).write(to: nested.appendingPathComponent("entry.md"))
    let externalFile = outside.appendingPathComponent("entry.md")
    try Data("outside".utf8).write(to: externalFile)
    let fixture = MenuFixture(root)
    try await fixture.connect()
    fixture.showMenu("file", path: "notes/entry.md", override: ["catalogID": "stale"])
    XCTAssertNil(fixture.menu)
    fixture.showMenu("folder", path: "notes/../notes")
    XCTAssertNil(fixture.menu)
    fixture.showMenu("folder", path: "notes", override: ["documentID": "other"])
    XCTAssertNil(fixture.menu)
    fixture.showMenu("folder", path: "notes", override: ["contextID": "stale"])
    XCTAssertNil(fixture.menu)

    fixture.showMenu("file", path: "notes/entry.md")
    fixture.answer = .name("escaped.md")
    fixture.beforeAnswer = {
      try manager.moveItem(at: nested, to: parked)
      try manager.createSymbolicLink(at: nested, withDestinationURL: outside)
    }
    try fixture.invoke("重命名…")
    XCTAssertEqual(fixture.errors.last, SidebarCatalogError.unsafeFile.localizedDescription)
    XCTAssertEqual(try Data(contentsOf: externalFile), Data("outside".utf8))
    XCTAssertEqual(
      try Data(contentsOf: parked.appendingPathComponent("entry.md")), Data("inside".utf8))
    XCTAssertFalse(manager.fileExists(atPath: outside.appendingPathComponent("escaped.md").path))
    fixture.showMenu("folder", path: "notes")
    XCTAssertNil(fixture.menu)

    try manager.removeItem(at: nested)
    try manager.moveItem(at: parked, to: nested)
    fixture.showMenu("file", path: "notes/entry.md")
    let original = nested.appendingPathComponent("entry.md")
    fixture.beforeAnswer = {
      try manager.moveItem(at: original, to: nested.appendingPathComponent("original.md"))
      try manager.createSymbolicLink(at: original, withDestinationURL: externalFile)
    }
    fixture.answer = .confirmed
    try fixture.invoke("移到废纸篓")
    XCTAssertEqual(fixture.errors.last, SidebarCatalogError.staleFile.localizedDescription)
    XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: original.path), externalFile.path)
  }

  func testDirectoryRenameProtectsEditedDocumentsAndUpdatesCleanDescendantURLs() async throws {
    let root = try folder()
    let nested = root.appendingPathComponent("notes/child", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let url = nested.appendingPathComponent("entry.md")
    let original = Data("# 文档\r\n".utf8)
    try original.write(to: url)
    let document = InkoraDocument()
    try document.read(from: original, ofType: "net.daringfireball.markdown")
    document.fileURL = url
    document.updateChangeCount(.changeDone)
    let fixture = MenuFixture(root)
    fixture.documents = [document]
    try await fixture.connect()
    let initial = fixture.catalogID
    fixture.answer = .name("归档")
    fixture.showMenu("folder", path: "notes")
    try fixture.invoke("重命名…")
    let message = "请先保存或关闭正在编辑的文档后再执行此操作。"
    XCTAssertEqual(fixture.errors, [message])
    XCTAssertEqual(document.fileURL, url)

    document.updateChangeCount(.changeCleared)
    fixture.reviewAllowed = false
    fixture.showMenu("folder", path: "notes")
    try fixture.invoke("重命名…")
    XCTAssertEqual(fixture.errors, [message, message])
    XCTAssertEqual(try Data(contentsOf: url), original)

    fixture.reviewAllowed = true
    fixture.showMenu("folder", path: "notes")
    try fixture.invoke("重命名…")
    try await fixture.waitForCatalog(after: initial)
    XCTAssertEqual(fixture.filePaths, ["归档/child/entry.md"])
    let renamed = root.appendingPathComponent("归档/child/entry.md")
    XCTAssertEqual(
      document.fileURL?.resolvingSymlinksInPath().path, renamed.resolvingSymlinksInPath().path)
    XCTAssertEqual(document.fileState, .current)
    XCTAssertEqual(try Data(contentsOf: renamed), original)
  }

  func testTrashRequiresConfirmationAndClosesCleanOpenDocument() async throws {
    let root = try folder()
    let url = root.appendingPathComponent("entry.md")
    let original = Data("# 文档\r\n".utf8)
    try original.write(to: url)
    let document = InkoraDocument()
    try document.read(from: original, ofType: "net.daringfireball.markdown")
    document.fileURL = url
    let controller = CloseTrackingController(window: nil)
    document.addWindowController(controller)
    let fixture = MenuFixture(root)
    fixture.documents = [document]
    try await fixture.connect()
    let initial = fixture.catalogID
    fixture.showMenu("file", path: "entry.md")
    try fixture.invoke("移到废纸篓")
    guard case .confirmTrash(let name) = fixture.prompts.last else {
      return XCTFail("expected confirmation")
    }
    XCTAssertEqual(name, "entry.md")
    XCTAssertEqual(try Data(contentsOf: url), original)

    let trashURL = try folder().appendingPathComponent("entry.md")
    fixture.trash = { try FileManager.default.moveItem(at: $0, to: trashURL) }
    fixture.answer = .confirmed
    fixture.showMenu("file", path: "entry.md")
    try fixture.invoke("移到废纸篓")
    try await fixture.waitForCatalog(after: initial)
    XCTAssertTrue(fixture.filePaths.isEmpty)
    XCTAssertTrue(controller.didClose)
    XCTAssertEqual(try Data(contentsOf: trashURL), original)
  }

  func testUntrustedAndStaleContextsCannotChooseOrOpen() async throws {
    var replies: [[String: Any]] = []
    var choices = 0
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: 0) },
      chooseFolder: { _ in choices += 1 }, mayOpen: { _, done in done(true) },
      openFile: { _, _, _ in XCTFail("unexpected open") },
      replySink: { replies.append(self.parse($0)) })
    bridge.receive(request("ready"), trustedMainFrame: false)
    XCTAssertTrue(replies.isEmpty)
    bridge.receive(request("ready"), trustedMainFrame: true)
    let oldContext = try XCTUnwrap(replies.last?["contextID"] as? String)
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.last?["contextID"] as? String)
    XCTAssertNotEqual(oldContext, context)
    bridge.receive(request("chooseFolder", context: oldContext), trustedMainFrame: true)
    bridge.receive(
      request("chooseFolder", context: context, extra: ["revision": 1]), trustedMainFrame: true)
    XCTAssertEqual(choices, 0)
    bridge.receive(request("chooseFolder", context: context), trustedMainFrame: true)
    XCTAssertEqual(choices, 1)
  }

  func testDelayedFolderSelectionCannotReplaceNewContext() async throws {
    var replies: [[String: Any]] = []
    var pending: ((URL?) -> Void)?
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: 0) },
      chooseFolder: { pending = $0 }, mayOpen: { _, done in done(true) },
      openFile: { _, _, _ in XCTFail("unexpected open") },
      replySink: { replies.append(self.parse($0)) })
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.last?["contextID"] as? String)
    bridge.receive(request("chooseFolder", context: context), trustedMainFrame: true)
    bridge.receive(request("ready"), trustedMainFrame: true)
    pending?(try folder())
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(replies.map { $0["kind"] as? String }, ["ready", "ready"])
  }

  func testRefreshSearchVerifiedOpenAndExternalChangeInvalidation() async throws {
    let root = try folder()
    let raw = Data("\u{FEFF}# 标题\r\nalpha\r\n".utf8)
    let url = root.appendingPathComponent("a.md")
    try raw.write(to: url)
    var replies: [[String: Any]] = []
    var opened: SidebarCatalog.OpenedFile?
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: 0, fileURL: url) },
      chooseFolder: { _ in XCTFail("unexpected chooser") }, mayOpen: { _, done in done(true) },
      openFile: { _, _, _ in XCTFail("must consume verified bytes") },
      openVerifiedFile: { file, _, done in
        opened = file
        done(nil)
      },
      replySink: { replies.append(self.parse($0)) })
    bridge.useFolder(.init(root))
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.first?["contextID"] as? String)
    for _ in 0..<100 {
      if replies.contains(where: { $0["kind"] as? String == "catalog" }) { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let catalog = try XCTUnwrap(replies.last?["catalog"] as? [String: Any])
    XCTAssertEqual((catalog["files"] as? [[String: Any]])?.first?["isCurrent"] as? Bool, true)
    let catalogID = try XCTUnwrap(catalog["id"] as? String)
    bridge.receive(
      request(
        "search", context: context,
        extra: [
          "catalogID": catalogID,
          "query": "alpha",
          "options": ["caseSensitive": false, "wholeWord": false, "regularExpression": false],
        ]), trustedMainFrame: true)
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "search" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let result = try XCTUnwrap(replies.last?["result"] as? [String: Any])
    let hit = try XCTUnwrap((result["hits"] as? [[String: Any]])?.first)
    let fileID = try XCTUnwrap(hit["fileID"] as? String)
    let hitID = try XCTUnwrap(hit["hitID"] as? String)
    bridge.receive(
      request(
        "open", context: context,
        extra: [
          "catalogID": catalogID,
          "fileID": fileID, "hitID": "invented",
        ]), trustedMainFrame: true)
    XCTAssertNil(opened)
    XCTAssertEqual(replies.last?["kind"] as? String, "error")
    bridge.receive(
      request(
        "open", context: context,
        extra: [
          "catalogID": catalogID,
          "fileID": fileID, "hitID": hitID,
        ]), trustedMainFrame: true)
    XCTAssertEqual(opened?.data, raw)
    XCTAssertEqual(opened?.location?.utf16Location, 7)
    try Data("changed".utf8).write(to: url)
    bridge.pollChanges()
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "invalidated" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(replies.last?["kind"] as? String, "invalidated")
    XCTAssertEqual(replies.last?["catalogID"] as? String, catalogID)
    bridge.receive(
      request(
        "open", context: context,
        extra: [
          "catalogID": catalogID,
          "fileID": fileID, "hitID": hitID,
        ]), trustedMainFrame: true)
    XCTAssertEqual(replies.last?["kind"] as? String, "error")
  }

  func testFolderLeaseBalancesReplacementAndDestroyDuringScan() async throws {
    final class Scope: @unchecked Sendable {
      let lock = NSLock()
      var count = 0
      func change(_ amount: Int) {
        lock.lock()
        defer { lock.unlock() }
        count += amount
      }
      func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
      }
    }
    let scope = Scope()
    let root = try folder()
    try Data(String(repeating: "alpha", count: 100_000).utf8).write(
      to: root.appendingPathComponent("a.md"))
    var bridge: SidebarWorkspaceBridge? = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: 0) }, chooseFolder: { _ in },
      mayOpen: { _, done in done(true) }, openFile: { _, _, _ in })
    weak var weakBridge = bridge
    bridge?.useFolder(
      .init(
        root,
        startAccess: { _ in
          scope.change(1)
          return true
        },
        stopAccess: { _ in scope.change(-1) }))
    XCTAssertEqual(scope.value(), 1)
    bridge?.receive(request("ready"), trustedMainFrame: true)
    bridge = nil
    XCTAssertNil(weakBridge)
    for _ in 0..<100 {
      if scope.value() == 0 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(scope.value(), 0)
  }
  func testLateOpenErrorAndSupersededSearchCannotReplyIntoNewContext() async throws {
    let root = try folder()
    try Data("alpha".utf8).write(to: root.appendingPathComponent("a.md"))
    var replies: [[String: Any]] = []
    var pendingOpen: ((Error?) -> Void)?
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: 0) },
      chooseFolder: { _ in }, mayOpen: { _, done in done(true) }, openFile: { _, _, _ in },
      openVerifiedFile: { _, _, done in pendingOpen = done },
      replySink: { replies.append(self.parse($0)) })
    bridge.useFolder(.init(root))
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.first?["contextID"] as? String)
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "catalog" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let catalog = try XCTUnwrap(replies.last?["catalog"] as? [String: Any])
    let catalogID = try XCTUnwrap(catalog["id"] as? String)
    let fileID = try XCTUnwrap((catalog["files"] as? [[String: Any]])?.first?["id"] as? String)
    bridge.receive(
      request("open", context: context, extra: ["catalogID": catalogID, "fileID": fileID]),
      trustedMainFrame: true)
    XCTAssertNotNil(pendingOpen)
    bridge.receive(
      request(
        "search", context: context,
        extra: [
          "catalogID": catalogID,
          "query": "alpha",
          "options": ["caseSensitive": false, "wholeWord": false, "regularExpression": false],
        ]), trustedMainFrame: true)
    bridge.receive(request("ready"), trustedMainFrame: true)
    let count = replies.count
    pendingOpen?(SidebarCatalogError.staleFile)
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(replies.count, count)
    XCTAssertEqual(replies.last?["kind"] as? String, "catalog")
  }

  func testTimerReleasedOffMainInvalidatesOnInstallationThread() async throws {
    // Ownership transfers to the background task; all accesses are ordered by
    // task completion. This box is only needed to force the last release there.
    final class Owner: @unchecked Sendable {
      var timer: SidebarWorkspaceBridge.WatchTimer?
      init(_ timer: SidebarWorkspaceBridge.WatchTimer) { self.timer = timer }
    }
    XCTAssertTrue(Thread.isMainThread)
    var invalidations = 0
    let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
      XCTFail("invalidated timer must not fire")
    }
    let owner = Owner(
      SidebarWorkspaceBridge.WatchTimer(
        timer,
        onInvalidated: {
          XCTAssertTrue(Thread.isMainThread)
          XCTAssertFalse(timer.isValid)
          invalidations += 1
        }))
    weak var weakOwner = owner.timer
    await Task.detached {
      XCTAssertFalse(Thread.isMainThread)
      // Exercise explicit cancellation and the last release in a worker thread.
      // Both paths must hand only the registration back to its installation queue.
      owner.timer?.invalidate()
      owner.timer = nil
    }.value
    XCTAssertNil(weakOwner)
    for _ in 0..<100 {
      if invalidations == 1 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(invalidations, 1)
    XCTAssertFalse(timer.isValid)
    try await Task.sleep(for: .milliseconds(30))
    XCTAssertEqual(invalidations, 1)
  }

  func testSameDocumentTypingDoesNotLoseScanCompletionOrWatcher() async throws {
    let root = try folder()
    let url = root.appendingPathComponent("a.md")
    try Data("alpha".utf8).write(to: url)
    var revision = 0
    var replies: [[String: Any]] = []
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: revision) },
      chooseFolder: { _ in }, mayOpen: { _, done in done(true) }, openFile: { _, _, _ in },
      replySink: { replies.append(self.parse($0)) })
    bridge.useFolder(.init(root))
    bridge.receive(request("ready"), trustedMainFrame: true)
    // Completion cannot run until this main-actor turn yields.
    revision = 1
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "catalog" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(replies.last?["kind"] as? String, "catalog")
    try Data("changed".utf8).write(to: url)
    bridge.pollChanges()
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "invalidated" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(replies.last?["kind"] as? String, "invalidated")
    let context = try XCTUnwrap(replies.first?["contextID"] as? String)
    // A directory request already queued at revision 0 remains valid at revision 1.
    bridge.receive(request("refresh", context: context), trustedMainFrame: true)
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "catalog" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(replies.last?["kind"] as? String, "catalog")
  }

  func testSameDocumentTypingDoesNotLoseSearchCompletion() async throws {
    let root = try folder()
    try Data("alpha".utf8).write(to: root.appendingPathComponent("a.md"))
    var revision = 0
    var replies: [[String: Any]] = []
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: revision) },
      chooseFolder: { _ in }, mayOpen: { _, done in done(true) }, openFile: { _, _, _ in },
      replySink: { replies.append(self.parse($0)) })
    bridge.useFolder(.init(root))
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.first?["contextID"] as? String)
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "catalog" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let catalog = try XCTUnwrap(replies.last?["catalog"] as? [String: Any])
    bridge.receive(
      request(
        "search", context: context,
        extra: [
          "catalogID": catalog["id"]!,
          "query": "alpha",
          "options": ["caseSensitive": false, "wholeWord": false, "regularExpression": false],
        ]), trustedMainFrame: true)
    revision = 1
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "search" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(replies.last?["kind"] as? String, "search")
    XCTAssertEqual(
      ((replies.last?["result"] as? [String: Any])?["hits"] as? [[String: Any]])?.count, 1)
  }

  func testCrossDocumentScanCompletionCannotReply() async throws {
    let root = try folder()
    try Data("alpha".utf8).write(to: root.appendingPathComponent("a.md"))
    var documentID = "document"
    var replies: [[String: Any]] = []
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: documentID, revision: 0) },
      chooseFolder: { _ in }, mayOpen: { _, done in done(true) }, openFile: { _, _, _ in },
      replySink: { replies.append(self.parse($0)) })
    bridge.useFolder(.init(root))
    bridge.receive(request("ready"), trustedMainFrame: true)
    documentID = "other-document"
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(replies.map { $0["kind"] as? String }, ["ready"])
  }

  func testNavigationTicketRechecksBytesAndEveryRequestBoundary() async throws {
    let root = try folder()
    let url = root.appendingPathComponent("a.md")
    let bytes = Data("alpha".utf8)
    try bytes.write(to: url)
    var revision = 0
    var documentID = "document"
    var replies: [[String: Any]] = []
    var opened: SidebarCatalog.OpenedFile?
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: documentID, revision: revision) },
      chooseFolder: { _ in }, mayOpen: { _, done in done(true) },
      openFile: { _, _, _ in XCTFail("unverified fallback") },
      openVerifiedFile: { file, _, done in
        opened = file
        done(nil)
      },
      replySink: { replies.append(self.parse($0)) })
    bridge.useFolder(.init(root))
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.first?["contextID"] as? String)
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "catalog" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let catalog = try XCTUnwrap(replies.last?["catalog"] as? [String: Any])
    let catalogID = try XCTUnwrap(catalog["id"] as? String)
    let fileID = try XCTUnwrap((catalog["files"] as? [[String: Any]])?.first?["id"] as? String)
    func openTicket() throws -> SidebarCatalog.OpenedFile {
      opened = nil
      bridge.receive(
        request(
          "open", context: context,
          extra: ["revision": revision, "catalogID": catalogID, "fileID": fileID]),
        trustedMainFrame: true)
      return try XCTUnwrap(opened)
    }
    let first = try openTicket()
    let fresh = try first.revalidatedForNavigation()
    XCTAssertEqual(fresh.data, bytes)
    // Preserve the original mtime: exact content/version must still detect changes.
    let modified = try XCTUnwrap(first.modified)
    try Data("other".utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    XCTAssertThrowsError(try fresh.revalidatedForNavigation())
    try bytes.write(to: url)
    let second = try openTicket()
    let refreshed = try second.revalidatedForNavigation()
    revision = 1
    XCTAssertThrowsError(try refreshed.revalidatedForNavigation())
    let third = try openTicket()
    let fourth = try openTicket()
    XCTAssertThrowsError(try third.revalidatedForNavigation())
    XCTAssertNoThrow(try fourth.revalidatedForNavigation())
    documentID = "other"
    XCTAssertThrowsError(try fourth.revalidatedForNavigation())
    documentID = "document"
    let beforeRefresh = try openTicket()
    bridge.receive(
      request("refresh", context: context, extra: ["revision": revision]), trustedMainFrame: true)
    XCTAssertThrowsError(try beforeRefresh.revalidatedForNavigation())
    for _ in 0..<100 {
      if (replies.last?["catalog"] as? [String: Any])?["id"] as? String != catalogID { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    // A load/ready rotates context even if the document identity stays the same.
    bridge.receive(request("ready", extra: ["revision": revision]), trustedMainFrame: true)
    XCTAssertThrowsError(try fourth.revalidatedForNavigation())
  }

  func testCrossDocumentSearchCompletionCannotReply() async throws {
    let root = try folder()
    try Data("alpha".utf8).write(to: root.appendingPathComponent("a.md"))
    var documentID = "document"
    var replies: [[String: Any]] = []
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: documentID, revision: 0) },
      chooseFolder: { _ in }, mayOpen: { _, done in done(true) }, openFile: { _, _, _ in },
      replySink: { replies.append(self.parse($0)) })
    bridge.useFolder(.init(root))
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.first?["contextID"] as? String)
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "catalog" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let catalog = try XCTUnwrap(replies.last?["catalog"] as? [String: Any])
    let count = replies.count
    bridge.receive(
      request(
        "search", context: context,
        extra: [
          "catalogID": catalog["id"]!,
          "query": "alpha",
          "options": ["caseSensitive": false, "wholeWord": false, "regularExpression": false],
        ]), trustedMainFrame: true)
    documentID = "other"
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(replies.count, count)
  }

  func testTargetedCancellationRevokesPendingOpenAndTicketsWithoutHurtingNewIntent() async throws {
    let root = try folder()
    let url = root.appendingPathComponent("a.md")
    try Data("alpha".utf8).write(to: url)
    var replies: [[String: Any]] = []
    var pending: [(Bool) -> Void] = []
    var opened: [SidebarCatalog.OpenedFile] = []
    let bridge = SidebarWorkspaceBridge(
      current: { .init(documentID: "document", revision: 0) },
      chooseFolder: { _ in }, mayOpen: { _, done in pending.append(done) },
      openFile: { _, _, _ in XCTFail("verified only") },
      openVerifiedFile: { file, _, done in
        opened.append(file)
        done(nil)
      },
      replySink: { replies.append(self.parse($0)) })
    bridge.useFolder(.init(root))
    bridge.receive(request("ready"), trustedMainFrame: true)
    let context = try XCTUnwrap(replies.first?["contextID"] as? String)
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "catalog" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let catalog = try XCTUnwrap(replies.last?["catalog"] as? [String: Any])
    let catalogID = try XCTUnwrap(catalog["id"] as? String)
    let fileID = try XCTUnwrap((catalog["files"] as? [[String: Any]])?.first?["id"] as? String)
    func open(_ id: String, hit: String? = nil) {
      var fields: [String: Any] = ["requestID": id, "catalogID": catalogID, "fileID": fileID]
      fields["hitID"] = hit
      bridge.receive(request("open", context: context, extra: fields), trustedMainFrame: true)
    }
    func cancel(
      _ openID: String?, searchID: String? = nil, inContext: String? = nil, inCatalog: String? = nil
    ) {
      var fields: [String: Any] = ["catalogID": inCatalog ?? catalogID]
      fields["targetOpenRequestID"] = openID
      fields["targetSearchRequestID"] = searchID
      bridge.receive(
        request("cancelSearch", context: inContext ?? context, extra: fields),
        trustedMainFrame: true)
    }
    open("first")
    cancel("first")
    XCTAssertEqual(replies.last?["cancelledOpen"] as? Bool, true)
    pending[0](true)
    XCTAssertTrue(opened.isEmpty)
    open("second")
    pending[1](true)
    let second = try XCTUnwrap(opened.last)
    XCTAssertNoThrow(try second.revalidatedForNavigation())
    cancel("second")
    XCTAssertThrowsError(try second.revalidatedForNavigation())
    open("third")
    open("fourth")
    cancel("third")
    XCTAssertEqual(replies.last?["cancelledOpen"] as? Bool, false)
    pending[2](true)
    XCTAssertEqual(opened.count, 1)
    pending[3](true)
    let fourth = try XCTUnwrap(opened.last)
    XCTAssertEqual(opened.count, 2)
    XCTAssertNoThrow(try fourth.revalidatedForNavigation())
    let count = replies.count
    cancel("fourth", inContext: "old-context")
    cancel("fourth", inCatalog: "old-catalog")
    XCTAssertEqual(replies.count, count)
    XCTAssertNoThrow(try fourth.revalidatedForNavigation())
    cancel("second")
    XCTAssertEqual(replies.last?["cancelledOpen"] as? Bool, false)
    XCTAssertNoThrow(try fourth.revalidatedForNavigation())
    bridge.receive(
      request(
        "search", context: context,
        extra: [
          "requestID": "search-intent", "catalogID": catalogID,
          "query": "alpha",
          "options": ["caseSensitive": false, "wholeWord": false, "regularExpression": false],
        ]), trustedMainFrame: true)
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "search" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let hit = try XCTUnwrap(
      ((replies.last?["result"] as? [String: Any])?["hits"] as? [[String: Any]])?.first?["hitID"]
        as? String)
    bridge.receive(
      request(
        "search", context: context,
        extra: [
          "requestID": "new-search", "catalogID": catalogID,
          "query": "alpha",
          "options": ["caseSensitive": false, "wholeWord": false, "regularExpression": false],
        ]), trustedMainFrame: true)
    cancel(nil, searchID: "search-intent")
    XCTAssertEqual(replies.last?["cancelledSearch"] as? Bool, false)
    for _ in 0..<100 {
      if replies.last?["requestID"] as? String == "new-search" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(replies.last?["kind"] as? String, "search")
    let newHit = try XCTUnwrap(
      ((replies.last?["result"] as? [String: Any])?["hits"] as? [[String: Any]])?.first?["hitID"]
        as? String)
    XCTAssertNotEqual(hit, newHit)
    cancel(nil, searchID: "new-search")
    XCTAssertEqual(replies.last?["cancelledSearch"] as? Bool, true)
    open("stale-hit", hit: newHit)
    XCTAssertEqual(replies.last?["kind"] as? String, "error")
    XCTAssertEqual(pending.count, 4)
    // Cancelling search/open leaves the catalog and change watcher operational.
    try Data("changed".utf8).write(to: url)
    bridge.pollChanges()
    for _ in 0..<100 {
      if replies.last?["kind"] as? String == "invalidated" { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(replies.last?["kind"] as? String, "invalidated")
  }

}
