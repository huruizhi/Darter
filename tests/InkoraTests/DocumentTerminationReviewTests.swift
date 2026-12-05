import AppKit
import XCTest

@MainActor
final class DocumentTerminationReviewTests: XCTestCase {
  func testReturningToEditorAfterFailedQuitSnapshotPreservesDocumentAndRecovery() async throws {
    let fixture = try QuitDocumentFixture()
    defer { fixture.cleanUp() }
    let review = DocumentTerminationReview()
    review.unsavedDocumentsReviewer = { _, _ in XCTFail("退出已取消") }
    let presented = expectation(description: "quit discard confirmation presented")
    let completed = expectation(description: "quit cancelled")
    var choose: ((Bool) -> Void)?
    fixture.document.snapshotFailurePresenter = { action, completion in
      XCTAssertEqual(action, .quit)
      choose = completion
      presented.fulfill()
    }

    review.begin(documents: [fixture.document]) { allowed in
      XCTAssertFalse(allowed)
      completed.fulfill()
    }
    await fulfillment(of: [presented], timeout: 2)
    XCTAssertTrue(review.inProgress)
    try XCTUnwrap(choose)(false)
    await fulfillment(of: [completed], timeout: 2)

    XCTAssertFalse(review.inProgress)
    XCTAssertTrue(fixture.document.isDocumentEdited)
    XCTAssertEqual(fixture.store.discover().drafts.map(\.data), [fixture.draft])
    XCTAssertEqual(fixture.document.text, String(decoding: fixture.original, as: UTF8.self))
    XCTAssertEqual(try Data(contentsOf: fixture.source), fixture.original)
  }

  func testDiscardAfterFailedQuitSnapshotContinuesReviewWithoutWritingMarkdown() async throws {
    try await assertQuitReviewAfterDiscard(allowSecondDiscard: true)
  }

  func testReturningFromLaterQuitConfirmationPreservesThatDocument() async throws {
    try await assertQuitReviewAfterDiscard(allowSecondDiscard: false)
  }

  private func assertQuitReviewAfterDiscard(allowSecondDiscard: Bool) async throws {
    let first = try QuitDocumentFixture()
    defer { first.cleanUp() }
    let second = try QuitDocumentFixture(store: first.store, draftText: "另一份文档的草稿\n")
    defer { second.cleanUp() }
    let review = DocumentTerminationReview()
    let completed = expectation(description: "quit review finished")
    var confirmed = [InkoraDocument.SnapshotFailureAction]()
    var reachedAppKitReview = false

    XCTAssertEqual(Set(first.store.discover().drafts.map(\.data)), [first.draft, second.draft])
    first.document.snapshotFailurePresenter = { action, complete in
      confirmed.append(action)
      complete(true)
    }
    second.document.snapshotFailurePresenter = { action, complete in
      confirmed.append(action)
      XCTAssertFalse(first.document.isDocumentEdited)
      XCTAssertTrue(second.document.isDocumentEdited)
      XCTAssertEqual(first.store.discover().drafts.map(\.data), [second.draft])
      complete(allowSecondDiscard)
    }
    review.unsavedDocumentsReviewer = { title, complete in
      reachedAppKitReview = true
      XCTAssertEqual(title, "退出 Darter？")
      // AppKit may call canClose again while reviewing its documents.
      let closeReview = CloseReview()
      first.document.canClose(
        withDelegate: closeReview,
        shouldClose: #selector(CloseReview.document(_:shouldClose:contextInfo:)),
        contextInfo: nil)
      XCTAssertEqual(closeReview.decisions, [true])
      complete(true)
    }

    review.begin(documents: [first.document, second.document]) { allowed in
      XCTAssertEqual(allowed, allowSecondDiscard)
      completed.fulfill()
    }
    await fulfillment(of: [completed], timeout: 2)

    XCTAssertEqual(confirmed, [.quit, .quit])
    XCTAssertEqual(reachedAppKitReview, allowSecondDiscard)
    XCTAssertFalse(review.inProgress)
    XCTAssertFalse(first.document.isDocumentEdited)
    XCTAssertEqual(second.document.isDocumentEdited, !allowSecondDiscard)
    XCTAssertEqual(
      first.store.discover().drafts.map(\.data), allowSecondDiscard ? [] : [second.draft])
    XCTAssertEqual(try Data(contentsOf: first.source), first.original)
    XCTAssertEqual(try Data(contentsOf: second.source), second.original)
  }
}

@MainActor
private struct QuitDocumentFixture {
  let directory: URL
  let source: URL
  let store: RecoveryStore
  let document: InkoraDocument
  let original = Data("磁盘原文\r\n".utf8)
  let draft: Data

  init(store: RecoveryStore? = nil, draftText: String = "已接受的编辑\r\n") throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("DocumentTerminationReviewTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    source = directory.appendingPathComponent("source.md")
    self.store = store ?? RecoveryStore(directory: directory.appendingPathComponent("Recovery"))
    draft = Data(draftText.utf8)
    try original.write(to: source)
    document = InkoraDocument(
      snapshotRequester: { completion in
        completion(.failure(EditorBridgeError.remote(.commandRejected, .notify, "编辑意图未解决")))
      }, dataWriter: UnexpectedQuitDocumentWrite())
    try document.read(from: source, ofType: "net.daringfireball.markdown")
    document.fileURL = source
    document.configureRecovery(store: self.store)
    document.updateChangeCount(.changeDone)
    try document.writeRecovery(
      BridgeSnapshot(
        documentID: document.bridgeDocumentID, revision: 1, text: draftText))
  }

  func cleanUp() {
    document.close()
    try? FileManager.default.removeItem(at: directory)
  }
}

private struct UnexpectedQuitDocumentWrite: DocumentDataWriting {
  func write(_ data: Data, to url: URL) throws {
    XCTFail("退出放弃确认不应写入 Markdown")
    throw CocoaError(.fileWriteUnknown)
  }
}
