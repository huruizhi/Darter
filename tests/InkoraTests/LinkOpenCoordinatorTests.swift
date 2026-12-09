import AppKit
import XCTest

@MainActor
final class LinkOpenCoordinatorTests: XCTestCase {
  @MainActor
  private final class Calls {
    var external: [URL] = []
    var opened: [URL] = []
    var activated: [NSDocument] = []
    var fragments: [String?] = []
    var prompts: [URL] = []
    var messages: [String] = []
    let target = NSDocument()

    func coordinator(existing: [NSDocument] = [], confirmedURL: URL? = nil) -> LinkOpenCoordinator {
      LinkOpenCoordinator(
        externalURLOpener: {
          self.external.append($0)
          return true
        },
        documentOpener: {
          self.opened.append($0)
          $1(.success(self.target))
        },
        openDocuments: { existing },
        activateDocument: {
          self.activated.append($0)
          self.fragments.append($1)
        },
        authorizeFile: {
          self.prompts.append($0)
          $2(confirmedURL)
        },
        report: { message, _ in self.messages.append(message) })
    }
  }

  func testOnlySupportedWellFormedExternalLinksReachTheSystemOpener() {
    let calls = Calls()
    let coordinator = calls.coordinator()
    let allowed = [
      "HTTPS://example.test/中文?q=汉字", "http://example.test/path", "mailto:user@example.test",
      "mailto:?subject=你好",
    ]
    for href in allowed { coordinator.open(href, relativeTo: nil) }
    XCTAssertEqual(
      calls.external.map { $0.scheme?.lowercased() }, ["https", "http", "mailto", "mailto"])
    XCTAssertEqual(calls.external.first?.path, "/中文")
    XCTAssertEqual(
      calls.external.first.flatMap {
        URLComponents(url: $0, resolvingAgainstBaseURL: false)?.query
      },
      "q=汉字")

    for href in [
      "javascript:alert(1)", "data:text/plain,example", "file:///tmp/a.md", "vbscript:msgbox(1)",
      "blob:https://example.test/x", "about:blank", "darter-editor://app", "darter-asset://app/x",
      "custom://app/notes.md", "//example.test/a.md", "/tmp/a.md", "./script.sh",
      "https:///no-host", "https://", "mailto:", "mailto:?", "mailto:%20", "mailto://example.test",
      "https://example.test/\npath", " https://example.test", "https:\\example.test/a",
    ] { coordinator.open(href, relativeTo: nil) }
    XCTAssertEqual(calls.external.count, 4)
    XCTAssertTrue(calls.opened.isEmpty)
    XCTAssertTrue(calls.prompts.isEmpty)
  }

  func testRelativeLinksOpenSameDirectoryAndMarkdownSubdirectoriesWithoutLosingFragment() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("docs", isDirectory: true)
    let source = folder.appendingPathComponent("source.md")
    let neighbor = folder.appendingPathComponent("我的 笔记.MD")
    let nested = folder.appendingPathComponent("nested/spec.markdown")
    try write(neighbor)
    try write(nested)
    let calls = Calls()
    let coordinator = calls.coordinator()

    coordinator.open("./我的%20笔记.MD?key=1#安装", relativeTo: source)
    coordinator.open("nested/spec.markdown", relativeTo: source)
    XCTAssertEqual(calls.opened, [neighbor, nested].map { $0.resolvingSymlinksInPath() })
    XCTAssertEqual(calls.fragments, ["#安装", nil])
    XCTAssertTrue(calls.prompts.isEmpty)
    XCTAssertTrue(calls.external.isEmpty)
  }

  func testRelativeLinksRequireSavedSourceAndReuseAnOpenDocument() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("docs/source.md")
    let target = root.appendingPathComponent("README.md")
    let document = NSDocument()
    document.fileURL = target
    let calls = Calls()
    let coordinator = calls.coordinator(existing: [document])
    coordinator.open("../README.md#标题", relativeTo: nil)
    XCTAssertEqual(calls.messages, ["请先保存当前文档，再打开相对路径链接"])
    coordinator.open("../README.md#标题", relativeTo: source)
    XCTAssertEqual(calls.activated, [document])
    XCTAssertEqual(calls.fragments, ["#标题"])
    XCTAssertTrue(calls.opened.isEmpty)
    XCTAssertTrue(calls.prompts.isEmpty)
  }

  func testCrossDirectoryLinksRequireTheExactFileOrAnExistingDirectoryGrant() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("docs", isDirectory: true)
    let source = folder.appendingPathComponent("source.md")
    let target = root.appendingPathComponent("other/doc.mkd")
    let other = root.appendingPathComponent("other/different.md")
    try write(source)
    try write(target)
    try write(other)

    let granted = Calls()
    granted.coordinator().open(
      "../other/doc.mkd", relativeTo: source, authorizedDirectories: [root])
    XCTAssertEqual(granted.opened, [target.resolvingSymlinksInPath()])
    XCTAssertTrue(granted.prompts.isEmpty)

    let wrong = Calls()
    wrong.coordinator(confirmedURL: other).open("../other/doc.mkd", relativeTo: source)
    XCTAssertEqual(wrong.prompts, [target.resolvingSymlinksInPath()])
    XCTAssertTrue(wrong.opened.isEmpty)

    let confirmed = Calls()
    confirmed.coordinator(confirmedURL: target).open("../other/doc.mkd#anchor", relativeTo: source)
    XCTAssertEqual(confirmed.prompts, [target.resolvingSymlinksInPath()])
    XCTAssertEqual(confirmed.opened, [target.resolvingSymlinksInPath()])
    XCTAssertEqual(confirmed.fragments, ["#anchor"])
  }

  func testMissingFilesDirectoriesAndSymlinkEscapesDoNotOpenDirectly() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("docs/source.md")
    let target = root.appendingPathComponent("docs-other/real.md")
    let alias = root.appendingPathComponent("docs/alias.md")
    let directory = root.appendingPathComponent("docs/folder.md", isDirectory: true)
    try write(source)
    try write(target)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

    let calls = Calls()
    let coordinator = calls.coordinator()
    coordinator.open("./missing.md", relativeTo: source)
    coordinator.open("./folder.md", relativeTo: source)
    coordinator.open("./alias.md", relativeTo: source)
    XCTAssertTrue(calls.messages.contains("找不到链接指向的文档：missing.md"))
    XCTAssertEqual(calls.prompts, [target.resolvingSymlinksInPath()])
    XCTAssertTrue(calls.opened.isEmpty)
    XCTAssertTrue(calls.external.isEmpty)
  }

  private func fixture() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  private func write(_ url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("# 文档".utf8).write(to: url)
  }
}
