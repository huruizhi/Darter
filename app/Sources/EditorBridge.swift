import Foundation
import WebKit

@MainActor
protocol EditorBridgeDelegate: AnyObject {
  func editorBridge(
    _ bridge: EditorBridge, didChangeCommands commands: [BridgeEditorCommand], readingWidth: Int,
    viewMode: BridgeEditorViewMode?, sidebar: BridgeSidebarState?, sourceState: BridgeEditorState?)
  func editorBridgeAllowsSourceLinkConfirmation(_ bridge: EditorBridge) -> Bool
  func editorBridgeAllowsTableInsertion(_ bridge: EditorBridge) -> Bool
  func editorBridgeReadClipboardLink(_ bridge: EditorBridge) -> String?
  func editorBridgeDidBecomeReady(_ bridge: EditorBridge)
  func editorBridge(_ bridge: EditorBridge, didChangeState state: BridgeEditorState)
  func editorBridge(_ bridge: EditorBridge, didReceiveRecoverableError error: Error)
  func editorBridge(_ bridge: EditorBridge, didBecomeUnavailable error: Error)
  func editorBridge(_ bridge: EditorBridge, didRequestLinkOpen href: String)
  func editorBridge(
    _ bridge: EditorBridge,
    didRequestImageAccess href: String,
    ownership: BridgeImageOwnershipProof
  )
}

extension EditorBridgeDelegate {
  func editorBridge(
    _ bridge: EditorBridge, didChangeCommands commands: [BridgeEditorCommand], readingWidth: Int,
    viewMode: BridgeEditorViewMode?, sidebar: BridgeSidebarState?, sourceState: BridgeEditorState?
  ) {}
  func editorBridgeAllowsSourceLinkConfirmation(_ bridge: EditorBridge) -> Bool { false }
  func editorBridgeAllowsTableInsertion(_ bridge: EditorBridge) -> Bool { false }
  func editorBridgeReadClipboardLink(_ bridge: EditorBridge) -> String? { nil }
  func editorBridge(_ bridge: EditorBridge, didReceiveRecoverableError error: Error) {}
  func editorBridge(_ bridge: EditorBridge, didBecomeUnavailable error: Error) {}
  func editorBridge(_ bridge: EditorBridge, didRequestLinkOpen href: String) {}
  func editorBridge(
    _ bridge: EditorBridge,
    didRequestImageAccess href: String,
    ownership: BridgeImageOwnershipProof
  ) {}
}

enum EditorBridgeError: LocalizedError {
  case editorUnavailable
  case editorNotReady
  case invalidMessage
  case javaScriptEvaluation(String)
  case protocolMismatch
  case remote(BridgeErrorCode, BridgeRecoveryAction, String)
  case requestTimedOut
  case staleRevision

  var errorDescription: String? {
    switch self {
    case .editorUnavailable:
      "编辑器当前不可用，无法保存此文档。"
    case .editorNotReady:
      "编辑器仍在加载，请稍后重试。"
    case .invalidMessage:
      "收到无效的编辑器桥接消息。"
    case .javaScriptEvaluation(let message):
      "执行编辑器命令失败：\(message)"
    case .protocolMismatch:
      "编辑器的桥接协议版本不兼容。"
    case .remote(_, _, let message):
      "编辑器操作未完成：\(message)"
    case .requestTimedOut:
      "等待编辑器响应超时，请重试。"
    case .staleRevision:
      "编辑器返回的文档版本与预期不符，请重试。"
    }
  }
}

struct BridgeSnapshot: Equatable {
  let documentID: String
  let revision: Int
  let text: String
  let imageOwnership: BridgeImageOwnershipProof?
  let acceptedImageOwnership: BridgeImageOwnershipProof?
  let imageRewrites: [BridgeImageRewrite]?
  let blockMathSaveAsReceipt: BridgeBlockMathSaveAsReceipt?

  init(
    documentID: String,
    revision: Int,
    text: String,
    imageOwnership: BridgeImageOwnershipProof? = nil,
    blockMathSaveAsReceipt: BridgeBlockMathSaveAsReceipt? = nil,
    acceptedImageOwnership: BridgeImageOwnershipProof? = nil,
    imageRewrites: [BridgeImageRewrite]? = nil
  ) {
    self.documentID = documentID
    self.revision = revision
    self.text = text
    self.imageOwnership = imageOwnership
    self.blockMathSaveAsReceipt = blockMathSaveAsReceipt
    self.acceptedImageOwnership = acceptedImageOwnership
    self.imageRewrites = imageRewrites
  }

  func requireAcceptedImageOwnership() throws -> BridgeImageOwnershipProof {
    guard blockMathSaveAsReceipt != nil else { return try requireImageOwnership() }
    guard let acceptedImageOwnership else {
      throw BridgeProtocolValidationError.missingField("acceptedImageOwnership")
    }
    try acceptedImageOwnership.validate(
      documentID: documentID, revision: revision, raw: acceptedImageOwnership.raw)
    return acceptedImageOwnership
  }

  func requireImageOwnership() throws -> BridgeImageOwnershipProof {
    guard let imageOwnership else {
      throw BridgeProtocolValidationError.missingField("imageOwnership")
    }
    try imageOwnership.validate(documentID: documentID, revision: revision, raw: text)
    return imageOwnership
  }
}

@MainActor
final class EditorBridge: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
  typealias JavaScriptEvaluator = (
    _ script: String,
    _ completion: @escaping (Error?) -> Void
  ) -> Void

  private enum Lifecycle: Equatable {
    case loading
    case ready
    case unavailable
  }

  private struct LoadedDocument {
    let documentID: String
    let revision: Int
    let text: String
  }

  private enum SnapshotPhase {
    case snapshot(documentID: String, minimumRevision: Int)
  }

  private struct SnapshotRequest {
    let phase: SnapshotPhase
    let saveAsLoadRequestID: String?
    let imageDescriptorsOnly: Bool
    let imageOwnership: BridgeImageOwnershipProof?
    let imageRewrites: [BridgeImageRewrite]?
    let attempt: Int
    let completion: (Result<BridgeSnapshot, Error>) -> Void

    var minimumRevision: Int {
      switch phase {
      case .snapshot(_, let minimumRevision):
        minimumRevision
      }
    }
  }

  private struct EditorCommandRequest {
    let payload: MutationPayload
    let binding: (documentID: String, revision: Int)?
    let attempt: Int
    let isCurrent: (() -> Bool)?
    let completion: (Error?) -> Void
  }

  private enum MutationPayload {
    case editorCommand(BridgeEditorCommand)
    case selectionCommand(
      BridgeEditorCommand, anchor: Int, head: Int,
      sourceDraftBinding: BridgeSourceDraftCommandBinding?, tableCommandBinding: String?,
      isCurrent: () -> Bool)
    case imageImport(
      documentEpoch: String, assetID: String, uri: String, alt: String,
      title: String?, displayURL: String, selectionAnchor: Int, selectionHead: Int,
      clipboardImage: (token: String, didApprove: () -> Void)?)
    case imageDescriptors(
      documentEpoch: String, ownership: BridgeImageOwnershipProof,
      descriptors: [BridgeImageDescriptor])
    case imageSave(
      documentEpoch: String, ownership: BridgeImageOwnershipProof,
      rewrites: [BridgeImageRewrite])

    var requiresStrictBinding: Bool {
      switch self {
      case .imageImport, .imageDescriptors, .imageSave, .selectionCommand: true
      case .editorCommand(let command): !command.isHistory
      }
    }

    var requiresExactAcknowledgementBinding: Bool {
      if case .imageDescriptors = self { return true }
      return false
    }

    var clipboardImageApproval: (() -> Void)? {
      if case .imageImport(_, _, _, _, _, _, _, _, let target) = self { return target?.didApprove }
      return nil
    }

    func command(
      requestID: String,
      documentID: String,
      revision: Int,
      loadRequestID: String?
    ) -> BridgeNativeCommand {
      switch self {
      case .editorCommand(let command):
        .execute(
          requestID: requestID, documentID: documentID, revision: revision,
          command: command)
      case .selectionCommand(
        let command, let anchor, let head, let sourceDraftBinding, let tableCommandBinding, _):
        .execute(
          requestID: requestID, documentID: documentID, revision: revision,
          command: command, selectionAnchor: anchor, selectionHead: head,
          sourceDraftBinding: sourceDraftBinding, tableCommandBinding: tableCommandBinding,
          loadRequestID: command == .insertFootnote ? loadRequestID : nil)
      case .imageImport(
        let documentEpoch, let assetID, let uri, let alt, let title, let displayURL,
        let selectionAnchor, let selectionHead, let clipboardImage):
        .applyImageImport(
          requestID: requestID, documentID: documentID, revision: revision,
          documentEpoch: documentEpoch, assetID: assetID, uri: uri, alt: alt,
          title: title, displayURL: displayURL,
          selectionAnchor: selectionAnchor, selectionHead: selectionHead,
          clipboardImageToken: clipboardImage?.token)
      case .imageDescriptors(let documentEpoch, let ownership, let descriptors):
        .setImageDescriptors(
          requestID: requestID, documentID: documentID, revision: revision,
          documentEpoch: documentEpoch, ownership: ownership, descriptors: descriptors)
      case .imageSave(let documentEpoch, let ownership, let rewrites):
        .prepareImageSave(
          requestID: requestID, documentID: documentID, revision: revision,
          documentEpoch: documentEpoch, ownership: ownership, rewrites: rewrites)
      }
    }
  }

  private struct ActiveEditorCommand {
    let requestID: String
    let request: EditorCommandRequest
    let editingPermissionGeneration: Int
    var selectionAuthorizationConsumed = false
    var clipboardLinkRead = false
  }

  private struct TableInsertionConfirmation {
    let requestID: String
    let permissionGeneration: Int
    let isCurrent: () -> Bool
    var prepared = false
  }

  weak var delegate: EditorBridgeDelegate?
  private let requestTimeout: Duration
  private let evaluator: JavaScriptEvaluator?
  private let diagnostics: BridgeDiagnostics
  private weak var webView: WKWebView?
  private var lifecycle = Lifecycle.loading
  private var currentDocument: LoadedDocument?
  private var revisionTracker = BridgeRevisionTracker()
  private var snapshotRequests: [String: SnapshotRequest] = [:]
  private struct PresentationRequest {
    let documentID: String
    let revision: Int
    let loadRequestID: String
    let completion: (Error?) -> Void
  }
  private var pendingLoadRequestID: String?
  private var acceptedLoadRequestID: String?
  private var blockMathEditingAllowed: Bool?
  private var sentBlockMathEditingAllowed: Bool?
  private(set) var documentEditingPermissionGeneration = 0
  private var presentationRequests: [String: PresentationRequest] = [:]
  private var stateRequests: [String: (Result<BridgeEditorState, Error>) -> Void] = [:]
  private var pendingFormulaSaveConfirmationID: String?
  private var authorizeFormulaCopy: (() -> Bool)?
  private var editorCommandQueue: [EditorCommandRequest] = []
  private var activeEditorCommand: ActiveEditorCommand?
  private var tableInsertionConfirmation: TableInsertionConfirmation?
  private var inlineMathConfirmation: (requestID: String, isCurrent: () -> Bool)?
  private var clipboardLinkConfirmation: (requestID: String, isCurrent: () -> Bool)?
  private var approvedClipboardImageRequestID: String?
  private let maximumSnapshotAttempts = 3
  private let maximumEditorCommandAttempts = 3

  init(
    delegate: EditorBridgeDelegate,
    requestTimeout: Duration = .seconds(5),
    evaluator: JavaScriptEvaluator? = nil,
    diagnostics: BridgeDiagnostics = BridgeDiagnostics()
  ) {
    self.delegate = delegate
    self.requestTimeout = requestTimeout
    self.evaluator = evaluator
    self.diagnostics = diagnostics
  }

  func attach(webView: WKWebView) {
    self.webView = webView
    lifecycle = .loading
  }

  func prepareForNavigation() {
    (webView as? InkoraWebView)?.titlebarDragSurface.clear()
    lifecycle = .loading
    failPendingRequests(EditorBridgeError.editorNotReady)
  }

  func prepareForRecovery() {
    lifecycle = .loading
    failPendingRequests(EditorBridgeError.editorUnavailable)
    diagnostics.record(
      BridgeDiagnosticEvent(
        name: .recoveryAttempted,
        requestID: nil,
        revision: currentDocument?.revision,
        category: "lifecycle"
      )
    )
  }

  func webContentProcessDidTerminate() {
    diagnostics.record(
      BridgeDiagnosticEvent(
        name: .processTerminated,
        requestID: nil,
        revision: currentDocument?.revision,
        category: "web_process"
      )
    )
    becomeUnavailable(EditorBridgeError.editorUnavailable, recordsDiagnostic: false)
  }

  func loadDocument(
    documentID: String, revision: Int, text: String, blockMathEditingAllowed: Bool? = nil
  ) {
    self.blockMathEditingAllowed = blockMathEditingAllowed
    failPresentationRequests(EditorBridgeError.staleRevision)
    acceptedLoadRequestID = nil
    pendingLoadRequestID = nil
    // A queued command belongs to its original load, even when raw/revision match.
    if currentDocument != nil { failEditorCommands(EditorBridgeError.staleRevision) }
    revisionTracker.beginDocument(documentID: documentID, revision: revision)
    currentDocument = LoadedDocument(documentID: documentID, revision: revision, text: text)
    if let requestID = pendingFormulaSaveConfirmationID {
      stateRequests.removeValue(forKey: requestID)?(.failure(EditorBridgeError.staleRevision))
    }
    if lifecycle == .ready {
      sendCurrentDocument { [weak self] error in
        guard let self, let error else { return }
        self.becomeUnavailable(error)
      }
    }
  }

  func requestSnapshot(completion: @escaping (Result<String, Error>) -> Void) {
    requestVersionedSnapshot { result in
      completion(result.map(\.text))
    }
  }

  func requestVersionedSnapshot(
    forSaveAs: Bool = false, imageOwnership: BridgeImageOwnershipProof? = nil,
    imageRewrites: [BridgeImageRewrite]? = nil,
    imageDescriptorsOnly: Bool = false,
    completion: @escaping (Result<BridgeSnapshot, Error>) -> Void
  ) {
    guard lifecycle == .ready else {
      completion(
        .failure(
          lifecycle == .loading
            ? EditorBridgeError.editorNotReady : EditorBridgeError.editorUnavailable
        )
      )
      return
    }
    guard revisionTracker.documentID != nil else {
      completion(.failure(EditorBridgeError.editorUnavailable))
      return
    }
    if forSaveAs, acceptedLoadRequestID == nil {
      completion(.failure(EditorBridgeError.editorNotReady))
      return
    }
    beginSnapshotBarrier(
      completion: completion, attempt: 1,
      saveAsLoadRequestID: forSaveAs ? acceptedLoadRequestID : nil,
      imageOwnership: imageOwnership, imageRewrites: imageRewrites,
      imageDescriptorsOnly: imageDescriptorsOnly)
  }

  func confirmSaved(_ snapshot: BridgeSnapshot) {
    sendImmediately(
      .markSaved(
        requestID: UUID().uuidString, documentID: snapshot.documentID,
        revision: snapshot.revision, text: snapshot.text)
    ) { [weak self] error in
      if let error { self?.becomeUnavailable(error) }
    }
  }

  func confirmFormulaCopy(
    _ snapshot: BridgeSnapshot, adoptWrittenCopy: @escaping () -> Bool,
    completion: @escaping (Bool) -> Void
  ) {
    sendFormulaSaveConfirmation(snapshot, verifyOnly: true) { [weak self] verified in
      guard let self, verified else {
        completion(false)
        return
      }
      self.sendFormulaSaveConfirmation(
        snapshot, verifyOnly: false, adoptWrittenCopy: adoptWrittenCopy, completion: completion)
    }
  }

  private func sendFormulaSaveConfirmation(
    _ snapshot: BridgeSnapshot, verifyOnly: Bool, adoptWrittenCopy: (() -> Bool)? = nil,
    completion: @escaping (Bool) -> Void
  ) {
    guard let receipt = snapshot.blockMathSaveAsReceipt,
      receipt.loadRequestID == acceptedLoadRequestID,
      snapshot.documentID == revisionTracker.documentID,
      snapshot.revision == revisionTracker.latestRevision,
      pendingFormulaSaveConfirmationID == nil
    else {
      completion(false)
      return
    }
    let requestID = UUID().uuidString
    pendingFormulaSaveConfirmationID = requestID
    var authorized = false
    if let adoptWrittenCopy {
      authorizeFormulaCopy = { [weak self] in
        guard let self, receipt.loadRequestID == self.acceptedLoadRequestID,
          snapshot.documentID == self.revisionTracker.documentID,
          snapshot.revision == self.revisionTracker.latestRevision
        else { return false }
        authorized = adoptWrittenCopy()
        return authorized
      }
    }
    // A delayed WebKit command can still execute. The response or a load
    // lifecycle failure ends this confirmation.
    stateRequests[requestID] = { [weak self] result in
      self?.pendingFormulaSaveConfirmationID = nil
      self?.authorizeFormulaCopy = nil
      guard let self, case .success(let state) = result,
        receipt.loadRequestID == self.acceptedLoadRequestID,
        state.documentID == snapshot.documentID,
        self.revisionTracker.documentID == state.documentID,
        state.revision == snapshot.revision + (verifyOnly ? 0 : 1),
        self.revisionTracker.latestRevision == state.revision,
        verifyOnly || authorized
      else {
        completion(false)
        return
      }
      if !verifyOnly {
        self.currentDocument = LoadedDocument(
          documentID: state.documentID, revision: state.revision, text: snapshot.text)
      }
      completion(true)
    }
    sendImmediately(
      .markSaved(
        requestID: requestID, documentID: snapshot.documentID, revision: snapshot.revision,
        text: snapshot.text, blockMathSaveAsReceipt: receipt, rewrites: snapshot.imageRewrites,
        verifyBlockMathSaveAs: verifyOnly ? true : nil,
        authorizeBlockMathSaveAs: verifyOnly ? nil : true)
    ) { [weak self] error in
      if let error {
        self?.stateRequests.removeValue(forKey: requestID)?(.failure(error))
      }
    }
  }

  func requestState(
    verifyFormats: Bool = false,
    verifyTables: Bool = false,
    verifyInlineMath: Bool = false,
    verifyMathBlock: Bool = false,
    verifyHorizontalRule: Bool = false,
    verifySourceLink: Bool = false,
    verifySourceCodeBlock: Bool = false,
    verifySourceTable: Bool = false,
    verifyMermaid: Bool = false, verifyFootnote: Bool = false,
    completion: @escaping (Result<BridgeEditorState, Error>) -> Void
  ) {
    guard lifecycle == .ready else {
      completion(.failure(EditorBridgeError.editorNotReady))
      return
    }
    let requestID = UUID().uuidString
    stateRequests[requestID] = completion
    sendImmediately(
      .queryState(
        requestID: requestID, observeCommands: true, verifyFormats: verifyFormats,
        verifyTables: verifyTables, verifyInlineMath: verifyInlineMath,
        verifyMathBlock: verifyMathBlock,
        verifyHorizontalRule: verifyHorizontalRule, verifySourceLink: verifySourceLink,
        verifySourceCodeBlock: verifySourceCodeBlock, verifySourceTable: verifySourceTable,
        verifyMermaid: verifyMermaid, verifyFootnote: verifyFootnote)
    ) { [weak self] error in
      guard let self, let error, let callback = self.stateRequests.removeValue(forKey: requestID)
      else { return }
      callback(.failure(error))
    }
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: self?.requestTimeout ?? .seconds(2))
      guard let callback = self?.stateRequests.removeValue(forKey: requestID) else { return }
      callback(.failure(EditorBridgeError.requestTimedOut))
    }
  }

  var canPresentDocument: Bool { lifecycle == .ready && acceptedLoadRequestID != nil }

  private struct LinkOpenRequest: Decodable {
    let documentID: String
    let loadRequestID: String
    let href: String
  }

  private func matchesDocumentLoad(documentID: String, loadRequestID: String) -> Bool {
    lifecycle == .ready && loadRequestID == acceptedLoadRequestID
      && loadRequestID == pendingLoadRequestID && documentID == revisionTracker.documentID
  }

  @discardableResult
  func navigateLinkFragment(_ href: String, documentID: String, fromPreview: Bool) -> Bool {
    guard href.hasPrefix("#"), let webView, let loadRequestID = acceptedLoadRequestID,
      matchesDocumentLoad(documentID: documentID, loadRequestID: loadRequestID)
    else { return false }
    webView.callAsyncJavaScript(
      "window.darter.navigateLinkFragment(documentID, loadRequestID, href, fromPreview)",
      arguments: [
        "documentID": documentID, "loadRequestID": loadRequestID, "href": href,
        "fromPreview": fromPreview,
      ], in: nil, in: .page, completionHandler: nil)
    return true
  }

  func matchesContextMenuLoad(_ snapshot: EditorContextMenuSnapshot) -> Bool {
    matchesDocumentLoad(documentID: snapshot.documentID, loadRequestID: snapshot.loadRequestID)
      && revisionTracker.latestRevision == snapshot.revision
  }

  func updateDocumentEditingAllowed(_ allowed: Bool, invalidatingTableCommands: Bool = false) {
    if blockMathEditingAllowed != allowed {
      documentEditingPermissionGeneration += 1
    }
    blockMathEditingAllowed = allowed
    guard canPresentDocument, let documentID = revisionTracker.documentID,
      let loadRequestID = acceptedLoadRequestID,
      invalidatingTableCommands || sentBlockMathEditingAllowed != allowed
    else { return }
    // The accepted load owns writability and the window's table proof.
    // Republish on key loss to invalidate requests already delivered to WebKit.
    sentBlockMathEditingAllowed = allowed
    sendImmediately(
      BridgeNativeCommand(
        protocolVersion: 1, type: .setBlockMathEditingAllowed, requestID: UUID().uuidString,
        documentID: documentID, revision: nil, text: nil, command: nil,
        loadRequestID: loadRequestID, blockMathEditingAllowed: allowed)
    ) { [weak self] error in
      if error != nil, self?.acceptedLoadRequestID == loadRequestID,
        self?.sentBlockMathEditingAllowed == allowed
      {
        self?.sentBlockMathEditingAllowed = nil
      }
    }
  }

  func presentDocument(
    title: String? = nil, range: (Int, Int)? = nil,
    completion: @escaping (Error?) -> Void = { _ in }
  ) {
    guard lifecycle == .ready, let documentID = revisionTracker.documentID,
      let revision = revisionTracker.latestRevision, let loadRequestID = acceptedLoadRequestID,
      (title != nil) != (range != nil)
    else {
      completion(EditorBridgeError.editorNotReady)
      return
    }
    let requestID = UUID().uuidString
    presentationRequests[requestID] = PresentationRequest(
      documentID: documentID, revision: revision, loadRequestID: loadRequestID,
      completion: completion)
    let command = BridgeNativeCommand(
      protocolVersion: 1, type: title != nil ? .setDocumentTitle : .revealRange,
      requestID: requestID, documentID: documentID, revision: revision, text: nil, command: nil,
      title: title, selectionAnchor: range?.0, selectionHead: range?.1, loadRequestID: loadRequestID
    )
    do { try command.validate() } catch {
      presentationRequests.removeValue(forKey: requestID)?.completion(error)
      return
    }
    sendImmediately(command) { [weak self] error in
      if let error { self?.presentationRequests.removeValue(forKey: requestID)?.completion(error) }
    }
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: self?.requestTimeout ?? .seconds(5))
      self?.presentationRequests.removeValue(forKey: requestID)?.completion(
        EditorBridgeError.requestTimedOut)
    }
  }

  private func failPresentationRequests(_ error: Error) {
    let pending = Array(presentationRequests.values)
    presentationRequests.removeAll()
    for request in pending { request.completion(error) }
  }

  private func handlePresentationApplied(_ event: BridgeEditorEvent) {
    guard let requestID = event.requestID,
      let request = presentationRequests.removeValue(forKey: requestID)
    else { return }
    guard event.documentID == request.documentID, event.revision == request.revision,
      event.loadRequestID == request.loadRequestID,
      acceptedLoadRequestID == request.loadRequestID,
      revisionTracker.documentID == request.documentID,
      revisionTracker.latestRevision == request.revision,
      event.outcome == "applied" || event.outcome == "sourceChoice"
    else {
      request.completion(EditorBridgeError.staleRevision)
      return
    }
    request.completion(nil)
  }

  func executeEditorCommand(
    _ command: BridgeEditorCommand,
    completion: @escaping (Error?) -> Void = { _ in },
    isCurrent: (() -> Bool)? = nil
  ) {
    guard !command.bindsSelection else {
      completion(EditorBridgeError.invalidMessage)
      return
    }
    enqueueMutation(.editorCommand(command), isCurrent: isCurrent, completion: completion)
  }

  func executeSelectionCommand(
    _ command: BridgeEditorCommand,
    at state: BridgeEditorState,
    isCurrent: @escaping () -> Bool,
    completion: @escaping (Error?) -> Void = { _ in }
  ) {
    guard command.bindsSelection || command == .blockSource,
      let anchor = state.selectionAnchor, let head = state.selectionHead
    else {
      completion(EditorBridgeError.invalidMessage)
      return
    }
    // Keep the queried revision with its endpoints even while another command is in flight.
    enqueueMutation(
      .selectionCommand(
        command, anchor: anchor, head: head, sourceDraftBinding: state.sourceDraftBinding,
        tableCommandBinding: command.requiresTableAuthorization ? state.tableCommandBinding : nil,
        isCurrent: isCurrent),
      requiredBinding: (state.documentID, state.revision), completion: completion)
  }

  func applyImageImport(
    documentEpoch: UUID,
    assetID: UUID,
    uri: String,
    alt: String,
    title: String?,
    displayURL: URL,
    selectionAnchor: Int,
    selectionHead: Int,
    clipboardTarget: (
      token: String, state: BridgeEditorState, isCurrent: () -> Bool, didApprove: () -> Void
    )? = nil,
    completion: @escaping (Error?) -> Void
  ) {
    enqueueMutation(
      .imageImport(
        documentEpoch: documentEpoch.uuidString.lowercased(),
        assetID: assetID.uuidString.lowercased(), uri: uri, alt: alt,
        title: title, displayURL: displayURL.absoluteString,
        selectionAnchor: selectionAnchor, selectionHead: selectionHead,
        clipboardImage: clipboardTarget.map { ($0.token, $0.didApprove) }),
      requiredBinding: clipboardTarget.map { ($0.state.documentID, $0.state.revision) },
      isCurrent: clipboardTarget?.isCurrent,
      completion: completion)
  }

  private func setImageDescriptors(
    documentEpoch: UUID,
    ownership: BridgeImageOwnershipProof,
    descriptors: [BridgeImageDescriptor],
    completion: @escaping (Error?) -> Void = { _ in }
  ) {
    enqueueMutation(
      .imageDescriptors(
        documentEpoch: documentEpoch.uuidString.lowercased(), ownership: ownership,
        descriptors: descriptors),
      requiredBinding: (ownership.documentID, ownership.revision),
      completion: completion)
  }

  func setImageDescriptors(
    documentEpoch: UUID,
    ownership: BridgeImageOwnershipProof,
    makeDescriptors: () throws -> [BridgeImageDescriptor],
    completion: @escaping (Error?) -> Void = { _ in }
  ) {
    guard currentBindingMatches(ownership) else {
      completion(EditorBridgeError.staleRevision)
      return
    }
    do {
      setImageDescriptors(
        documentEpoch: documentEpoch, ownership: ownership,
        descriptors: try makeDescriptors(), completion: completion)
    } catch {
      completion(error)
    }
  }

  func prepareImageSave(
    documentEpoch: UUID,
    ownership: BridgeImageOwnershipProof,
    rewrites: [BridgeImageRewrite],
    completion: @escaping (Error?) -> Void
  ) {
    enqueueMutation(
      .imageSave(
        documentEpoch: documentEpoch.uuidString.lowercased(), ownership: ownership,
        rewrites: rewrites),
      requiredBinding: (ownership.documentID, ownership.revision),
      completion: completion)
  }

  private func enqueueMutation(
    _ payload: MutationPayload,
    requiredBinding: (documentID: String, revision: Int)? = nil,
    isCurrent: (() -> Bool)? = nil,
    completion: @escaping (Error?) -> Void
  ) {
    guard lifecycle == .ready else {
      completion(
        lifecycle == .loading
          ? EditorBridgeError.editorNotReady : EditorBridgeError.editorUnavailable
      )
      return
    }
    guard let documentID = revisionTracker.documentID,
      let revision = revisionTracker.latestRevision
    else {
      completion(EditorBridgeError.editorUnavailable)
      return
    }
    if let requiredBinding,
      requiredBinding.documentID != documentID || requiredBinding.revision != revision
    {
      completion(EditorBridgeError.staleRevision)
      return
    }
    editorCommandQueue.append(
      EditorCommandRequest(
        payload: payload,
        binding: requiredBinding ?? (payload.requiresStrictBinding ? (documentID, revision) : nil),
        attempt: 1,
        isCurrent: isCurrent,
        completion: completion)
    )
    processNextEditorCommand()
  }

  private func currentBindingMatches(_ ownership: BridgeImageOwnershipProof) -> Bool {
    lifecycle == .ready && revisionTracker.documentID == ownership.documentID
      && revisionTracker.latestRevision == ownership.revision
  }

  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage,
    replyHandler: @escaping @MainActor (Any?, String?) -> Void
  ) {
    guard message.frameInfo.isMainFrame,
      message.frameInfo.securityOrigin.protocol == EditorResourceSchemeHandler.scheme,
      message.frameInfo.securityOrigin.host == "app",
      let requestID = message.body as? String
    else {
      replyHandler(false, nil)
      return
    }
    if message.name == "darterInlineMath" {
      replyHandler(
        message.webView === webView && inlineMathConfirmation?.requestID == requestID
          && inlineMathConfirmation?.isCurrent() == true, nil)
      return
    }
    if message.name == "darterSourceLink" {
      if let confirmation = clipboardLinkConfirmation, confirmation.requestID == requestID {
        replyHandler(confirmation.isCurrent(), nil)
        return
      }
      replyHandler(
        lifecycle == .ready && requestID == acceptedLoadRequestID
          && acceptedLoadRequestID == pendingLoadRequestID
          && delegate?.editorBridgeAllowsSourceLinkConfirmation(self) == true, nil)
      return
    }
    if message.name == "darterClipboardLink" {
      guard var active = activeEditorCommand, active.requestID == requestID,
        !active.clipboardLinkRead,
        case .selectionCommand(.insertClipboardLink, _, _, _, _, let isCurrent) =
          active.request.payload,
        let binding = active.request.binding, canPresentDocument,
        pendingLoadRequestID == acceptedLoadRequestID,
        revisionTracker.documentID == binding.documentID,
        revisionTracker.latestRevision == binding.revision, isCurrent()
      else {
        replyHandler(false, nil)
        return
      }
      active.clipboardLinkRead = true
      activeEditorCommand = active
      replyHandler(delegate?.editorBridgeReadClipboardLink(self) as Any? ?? NSNull(), nil)
      return
    }
    if message.name == "darterTableInsertion" || message.name == "darterTableInsertionCommit" {
      let committing = message.name == "darterTableInsertionCommit"
      guard var confirmation = tableInsertionConfirmation, confirmation.requestID == requestID,
        confirmation.prepared == committing, let webView, message.webView === webView
      else {
        replyHandler(false, nil)
        return
      }
      tableInsertionConfirmation = nil
      guard confirmation.isCurrent() else {
        replyHandler(false, nil)
        return
      }
      guard confirmation.permissionGeneration == documentEditingPermissionGeneration,
        blockMathEditingAllowed == true,
        delegate?.editorBridgeAllowsTableInsertion(self) == true
      else {
        replyHandler("permissionDenied", nil)
        return
      }
      if !committing {
        confirmation.prepared = true
        tableInsertionConfirmation = confirmation
        replyHandler(true, nil)
        return
      }
      // A prepare reply only advances the request. Native owns the final dispatch,
      // and the Web callback validates and applies synchronously in its own process.
      webView.callAsyncJavaScript(
        "return window.darter?.commitTableInsertion(requestID) ?? false",
        arguments: ["requestID": requestID], in: nil, in: .page
      ) { result in
        let receipt = try? result.get()
        if receipt as? String == "permissionDenied" {
          replyHandler("permissionDenied", nil)
        } else {
          replyHandler(receipt as? Bool == true, nil)
        }
      }
      return
    }
    if message.name == "darterTableCommand" {
      replyHandler(
        authorizeSelectionCommand(requestID) { $0.requiresTableAuthorization && $1 != nil }, nil)
      return
    }
    if message.name == "darterFootnoteCommand" {
      replyHandler(
        authorizeSelectionCommand(requestID) { command, _ in command == .insertFootnote }, nil)
      return
    }
    if message.name == "darterHeadingStep" {
      replyHandler(
        authorizeSelectionCommand(requestID) { command, _ in command.isHeadingStep }, nil)
      return
    }
    if message.name == "darterClipboardImage" {
      guard let activeEditorCommand, activeEditorCommand.requestID == requestID,
        let didApprove = activeEditorCommand.request.payload.clipboardImageApproval,
        approvedClipboardImageRequestID != requestID,
        let binding = activeEditorCommand.request.binding,
        lifecycle == .ready, pendingLoadRequestID == acceptedLoadRequestID,
        revisionTracker.documentID == binding.documentID,
        revisionTracker.latestRevision == binding.revision,
        activeEditorCommand.request.isCurrent?() == true
      else {
        replyHandler(false, nil)
        return
      }
      approvedClipboardImageRequestID = requestID
      didApprove()
      replyHandler(true, nil)
      return
    }
    guard message.name == "darterFormulaCopy", requestID == pendingFormulaSaveConfirmationID,
      let authorize = authorizeFormulaCopy
    else {
      replyHandler(false, nil)
      return
    }
    authorizeFormulaCopy = nil
    replyHandler(authorize(), nil)
  }

  private func authorizeSelectionCommand(
    _ requestID: String, accepts: (BridgeEditorCommand, String?) -> Bool
  ) -> Bool {
    guard var active = activeEditorCommand, active.requestID == requestID,
      !active.selectionAuthorizationConsumed,
      case .selectionCommand(let command, _, _, _, let tableBinding, let isCurrent) = active.request
        .payload,
      accepts(command, tableBinding), let binding = active.request.binding
    else { return false }
    active.selectionAuthorizationConsumed = true
    activeEditorCommand = active
    return canPresentDocument && acceptedLoadRequestID == pendingLoadRequestID
      && revisionTracker.documentID == binding.documentID
      && revisionTracker.latestRevision == binding.revision
      && isCurrent()
  }

  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    if message.name == "darterOpenLink" {
      guard let webView, message.webView === webView, message.frameInfo.isMainFrame,
        message.frameInfo.securityOrigin.protocol == EditorResourceSchemeHandler.scheme,
        message.frameInfo.securityOrigin.host == "app",
        message.frameInfo.securityOrigin.port == 0,
        let serialized = message.body as? String, serialized.utf8.count <= 8192,
        let request = try? JSONDecoder().decode(LinkOpenRequest.self, from: Data(serialized.utf8)),
        !request.href.isEmpty, !request.href.hasPrefix("#"),
        matchesDocumentLoad(documentID: request.documentID, loadRequestID: request.loadRequestID)
      else { return }
      delegate?.editorBridge(self, didRequestLinkOpen: request.href)
      return
    }
    guard message.name == "darter" else { return }
    guard
      message.frameInfo.isMainFrame,
      message.frameInfo.securityOrigin.protocol == EditorResourceSchemeHandler.scheme,
      message.frameInfo.securityOrigin.host == "app"
    else {
      becomeUnavailable(EditorBridgeError.invalidMessage)
      return
    }
    // Geometry-only UI event; it never enters the document/revision state machine.
    if let serialized = message.body as? String, serialized.utf8.count <= 512,
      let data = serialized.data(using: .utf8),
      let layout = try? JSONDecoder().decode(TitlebarDragLayout.self, from: data),
      layout.type == "titlebarLayout"
    {
      (webView as? InkoraWebView)?.titlebarDragSurface.apply(layout)
      return
    }
    guard
      let serialized = message.body as? String,
      let data = serialized.data(using: .utf8),
      let editorEvent = try? JSONDecoder().decode(BridgeEditorEvent.self, from: data)
    else {
      invalidateBridge(EditorBridgeError.invalidMessage, category: "invalid_message")
      return
    }

    do {
      try editorEvent.validate()
    } catch BridgeProtocolValidationError.unsupportedVersion {
      invalidateBridge(EditorBridgeError.protocolMismatch, category: "protocol_mismatch")
      return
    } catch {
      invalidateBridge(EditorBridgeError.invalidMessage, category: "invalid_message")
      return
    }

    receiveEditorEvent(editorEvent)
  }

  func receiveEditorEvent(_ editorEvent: BridgeEditorEvent) {
    switch editorEvent.type {
    case .presentationApplied: handlePresentationApplied(editorEvent)
    case .commandsChanged:
      guard editorEvent.documentID == revisionTracker.documentID,
        editorEvent.revision == revisionTracker.latestRevision,
        let commands = editorEvent.availableCommands, let width = editorEvent.readingWidth
      else { return }
      delegate?.editorBridge(
        self, didChangeCommands: commands, readingWidth: width, viewMode: editorEvent.viewMode,
        sidebar: editorEvent.sidebar, sourceState: editorEvent.state)
    case .ready:
      completeReadyHandshake()
    case .stateChanged:
      handleStateChanged(editorEvent)
    case .snapshotReady:
      handleSnapshotReady(editorEvent)
    case .editorError:
      handleEditorError(editorEvent)
    case .imageAccessRequested:
      guard editorEvent.documentID == revisionTracker.documentID,
        let revision = editorEvent.revision,
        revision == revisionTracker.latestRevision,
        let href = editorEvent.href,
        let ownership = editorEvent.imageOwnership,
        ownership.documentID == editorEvent.documentID,
        ownership.revision == revision,
        ownership.imageURIs.contains(href)
      else { return }
      delegate?.editorBridge(self, didRequestImageAccess: href, ownership: ownership)
    }
  }

  func failPendingRequests(_ error: Error) {
    failPresentationRequests(error)
    let requests = Array(snapshotRequests.values)
    snapshotRequests.removeAll()
    for request in requests {
      request.completion(.failure(error))
    }
    let stateCallbacks = Array(stateRequests.values)
    stateRequests.removeAll()
    for callback in stateCallbacks { callback(.failure(error)) }
    failEditorCommands(error)
  }

  func becomeUnavailable(_ error: Error, recordsDiagnostic: Bool = true) {
    lifecycle = .unavailable
    failPendingRequests(error)
    if recordsDiagnostic {
      diagnostics.record(
        BridgeDiagnosticEvent(
          name: .bridgeUnavailable,
          requestID: nil,
          revision: currentDocument?.revision,
          category: diagnosticCategory(for: error)
        )
      )
    }
    delegate?.editorBridge(self, didBecomeUnavailable: error)
  }

  private func handleStateChanged(_ event: BridgeEditorEvent) {
    guard let state = event.state else { return }
    if event.requestID == pendingLoadRequestID,
      state.documentID == revisionTracker.documentID,
      state.revision == revisionTracker.latestRevision
    {
      acceptedLoadRequestID = pendingLoadRequestID
    }
    let exactBindingWasCurrent: Bool
    if let activeEditorCommand,
      activeEditorCommand.request.payload.requiresExactAcknowledgementBinding,
      let binding = activeEditorCommand.request.binding
    {
      exactBindingWasCurrent =
        revisionTracker.documentID == binding.documentID
        && revisionTracker.latestRevision == binding.revision
        && state.documentID == binding.documentID && state.revision == binding.revision
    } else if let activeEditorCommand,
      activeEditorCommand.request.payload.clipboardImageApproval != nil,
      let binding = activeEditorCommand.request.binding
    {
      exactBindingWasCurrent =
        approvedClipboardImageRequestID == event.requestID
        && state.documentID == binding.documentID && state.revision == binding.revision + 1
    } else {
      exactBindingWasCurrent = true
    }
    if revisionTracker.accept(state) {
      delegate?.editorBridge(self, didChangeState: state)
    }
    guard let requestID = event.requestID else { return }
    if let callback = stateRequests.removeValue(forKey: requestID) {
      callback(.success(state))
      return
    }
    guard
      let activeEditorCommand,
      activeEditorCommand.requestID == requestID
    else { return }
    self.activeEditorCommand = nil
    if approvedClipboardImageRequestID == requestID {
      approvedClipboardImageRequestID = nil
    }
    guard exactBindingWasCurrent else {
      activeEditorCommand.request.completion(EditorBridgeError.staleRevision)
      processNextEditorCommand()
      return
    }
    if case .selectionCommand(.insertTable, _, _, _, _, let isCurrent) =
      activeEditorCommand.request.payload,
      let binding = activeEditorCommand.request.binding, let loadRequestID = acceptedLoadRequestID,
      state.documentID == binding.documentID, state.revision == binding.revision
    {
      tableInsertionConfirmation = TableInsertionConfirmation(
        requestID: requestID,
        permissionGeneration: activeEditorCommand.editingPermissionGeneration,
        isCurrent: { [weak self] in
          guard let self else { return false }
          return self.canPresentDocument && self.acceptedLoadRequestID == loadRequestID
            && self.pendingLoadRequestID == loadRequestID
            && self.revisionTracker.documentID == binding.documentID
            && self.revisionTracker.latestRevision == binding.revision && isCurrent()
        }
      )
    }
    if activeEditorCommand.clipboardLinkRead, let loadRequestID = acceptedLoadRequestID,
      case .selectionCommand(.insertClipboardLink, _, _, _, _, let isCurrent) =
        activeEditorCommand.request.payload
    {
      clipboardLinkConfirmation = (
        requestID,
        { [weak self] in
          guard let self else { return false }
          return self.canPresentDocument && self.acceptedLoadRequestID == loadRequestID
            && self.pendingLoadRequestID == loadRequestID
            && self.revisionTracker.documentID == state.documentID
            && self.revisionTracker.latestRevision == state.revision && isCurrent()
        }
      )
    }
    activeEditorCommand.request.completion(nil)
    processNextEditorCommand()
  }

  private func handleSnapshotReady(_ event: BridgeEditorEvent) {
    guard let requestID = event.requestID else {
      invalidateBridge(EditorBridgeError.invalidMessage, category: "invalid_message")
      return
    }
    guard
      let request = snapshotRequests.removeValue(forKey: requestID),
      case .snapshot(let documentID, let minimumRevision) = request.phase
    else {
      return
    }
    guard
      event.documentID == documentID,
      let revision = event.revision,
      revision >= minimumRevision,
      let text = event.text,
      event.blockMathSaveAsReceipt.map({
        $0.loadRequestID == request.saveAsLoadRequestID && $0.loadRequestID == acceptedLoadRequestID
      }) != false
    else {
      diagnostics.record(
        BridgeDiagnosticEvent(
          name: .snapshotFailed,
          requestID: requestID,
          revision: event.revision,
          category: "stale_revision"
        )
      )
      request.completion(.failure(EditorBridgeError.staleRevision))
      return
    }
    revisionTracker.observeSnapshot(documentID: documentID, revision: revision)
    if event.blockMathSaveAsReceipt == nil && !request.imageDescriptorsOnly {
      currentDocument = LoadedDocument(documentID: documentID, revision: revision, text: text)
    }
    diagnostics.record(
      BridgeDiagnosticEvent(
        name: .snapshotSucceeded,
        requestID: requestID,
        revision: revision,
        category: "snapshot"
      )
    )
    request.completion(
      .success(
        BridgeSnapshot(
          documentID: documentID, revision: revision, text: text,
          imageOwnership: event.imageOwnership,
          blockMathSaveAsReceipt: event.blockMathSaveAsReceipt,
          acceptedImageOwnership: event.acceptedImageOwnership, imageRewrites: request.imageRewrites
        ))
    )
  }

  private func handleEditorError(_ event: BridgeEditorEvent) {
    guard let code = event.code, let action = event.action, let message = event.message else {
      invalidateBridge(EditorBridgeError.invalidMessage, category: "invalid_message")
      return
    }
    let error = EditorBridgeError.remote(code, action, message)
    if let requestID = event.requestID, let callback = stateRequests.removeValue(forKey: requestID)
    {
      callback(.failure(error))
      return
    }
    if let requestID = event.requestID,
      let request = presentationRequests.removeValue(forKey: requestID)
    {
      request.completion(error)
      return
    }
    let requestRevision = event.requestID.flatMap { snapshotRequests[$0]?.minimumRevision }
    diagnostics.record(
      BridgeDiagnosticEvent(
        name: .remoteError,
        requestID: event.requestID,
        revision: requestRevision ?? revisionTracker.latestRevision,
        category: code.rawValue
      )
    )

    if action == .stopSaving {
      becomeUnavailable(error, recordsDiagnostic: false)
      return
    }

    if let requestID = event.requestID,
      let activeEditorCommand,
      activeEditorCommand.requestID == requestID
    {
      self.activeEditorCommand = nil
      if action == .retry, activeEditorCommand.request.binding == nil,
        activeEditorCommand.request.attempt < maximumEditorCommandAttempts
      {
        if let documentID = event.documentID, let revision = event.revision {
          revisionTracker.observeSnapshot(documentID: documentID, revision: revision)
        }
        editorCommandQueue.insert(
          EditorCommandRequest(
            payload: activeEditorCommand.request.payload,
            binding: activeEditorCommand.request.binding,
            attempt: activeEditorCommand.request.attempt + 1,
            isCurrent: activeEditorCommand.request.isCurrent,
            completion: activeEditorCommand.request.completion
          ),
          at: 0
        )
      } else {
        activeEditorCommand.request.completion(error)
        if activeEditorCommand.request.payload.clipboardImageApproval == nil {
          delegate?.editorBridge(self, didReceiveRecoverableError: error)
        }
      }
      processNextEditorCommand()
      return
    }

    if let requestID = event.requestID {
      guard let request = snapshotRequests.removeValue(forKey: requestID) else { return }
      if action == .retry && request.attempt < maximumSnapshotAttempts {
        beginSnapshotBarrier(
          completion: request.completion, attempt: request.attempt + 1,
          saveAsLoadRequestID: request.saveAsLoadRequestID,
          imageOwnership: request.imageOwnership, imageRewrites: request.imageRewrites,
          imageDescriptorsOnly: request.imageDescriptorsOnly)
      } else {
        request.completion(.failure(error))
        if action == .notify {
          delegate?.editorBridge(self, didReceiveRecoverableError: error)
        }
      }
    } else {
      failPendingRequests(error)
      if action == .notify {
        delegate?.editorBridge(self, didReceiveRecoverableError: error)
      }
    }
  }

  private func scheduleTimeout(for requestID: String) {
    let requestTimeout = self.requestTimeout
    Task { @MainActor [weak self] in
      do {
        try await Task.sleep(for: requestTimeout)
      } catch {
        return
      }
      guard let request = self?.snapshotRequests.removeValue(forKey: requestID) else { return }
      self?.diagnostics.record(
        BridgeDiagnosticEvent(
          name: .snapshotFailed,
          requestID: requestID,
          revision: request.minimumRevision,
          category: "timeout"
        )
      )
      request.completion(.failure(EditorBridgeError.requestTimedOut))
    }
  }

  private func processNextEditorCommand() {
    guard activeEditorCommand == nil, !editorCommandQueue.isEmpty else { return }
    guard
      lifecycle == .ready,
      let documentID = revisionTracker.documentID,
      let revision = revisionTracker.latestRevision
    else {
      failEditorCommands(EditorBridgeError.editorUnavailable)
      return
    }

    let request = editorCommandQueue.removeFirst()
    guard request.isCurrent?() != false else {
      request.completion(EditorBridgeError.staleRevision)
      processNextEditorCommand()
      return
    }
    if case .selectionCommand(_, _, _, _, _, let isCurrent) = request.payload,
      request.binding?.documentID != documentID || request.binding?.revision != revision
        || !isCurrent()
    {
      request.completion(EditorBridgeError.staleRevision)
      processNextEditorCommand()
      return
    }
    let commandDocumentID = request.binding?.documentID ?? documentID
    let commandRevision = request.binding?.revision ?? revision
    let requestID = UUID().uuidString
    activeEditorCommand = ActiveEditorCommand(
      requestID: requestID, request: request,
      editingPermissionGeneration: documentEditingPermissionGeneration)
    if case .selectionCommand(.insertInlineMath, _, _, _, _, let isCurrent) = request.payload,
      let loadRequestID = acceptedLoadRequestID
    {
      // The modal can outlive the command acknowledgement. Keep its dispatch binding for confirmation.
      inlineMathConfirmation = (
        requestID,
        { [weak self] in
          guard let self, self.canPresentDocument, self.acceptedLoadRequestID == loadRequestID,
            self.pendingLoadRequestID == loadRequestID,
            self.revisionTracker.documentID == commandDocumentID,
            self.revisionTracker.latestRevision == commandRevision
          else { return false }
          return isCurrent()
        }
      )
    }
    scheduleEditorCommandTimeout(for: requestID)
    sendImmediately(
      request.payload.command(
        requestID: requestID, documentID: commandDocumentID, revision: commandRevision,
        loadRequestID: acceptedLoadRequestID)
    ) { [weak self] error in
      guard let self, let error else { return }
      guard self.activeEditorCommand?.requestID == requestID else { return }
      self.activeEditorCommand = nil
      request.completion(error)
      self.delegate?.editorBridge(self, didReceiveRecoverableError: error)
      self.processNextEditorCommand()
    }
  }

  private func scheduleEditorCommandTimeout(for requestID: String) {
    let requestTimeout = self.requestTimeout
    Task { @MainActor [weak self] in
      do {
        try await Task.sleep(for: requestTimeout)
      } catch {
        return
      }
      guard let self, self.activeEditorCommand?.requestID == requestID else { return }
      let request = self.activeEditorCommand?.request
      self.activeEditorCommand = nil
      request?.completion(EditorBridgeError.requestTimedOut)
      self.delegate?.editorBridge(
        self,
        didReceiveRecoverableError: EditorBridgeError.requestTimedOut
      )
      self.processNextEditorCommand()
    }
  }

  private func failEditorCommands(_ error: Error) {
    tableInsertionConfirmation = nil
    clipboardLinkConfirmation = nil
    approvedClipboardImageRequestID = nil
    let queued = editorCommandQueue
    editorCommandQueue.removeAll()
    let active = activeEditorCommand
    activeEditorCommand = nil
    active?.request.completion(error)
    for request in queued {
      request.completion(error)
    }
  }

  private func beginSnapshotBarrier(
    completion: @escaping (Result<BridgeSnapshot, Error>) -> Void,
    attempt: Int, saveAsLoadRequestID: String?,
    imageOwnership: BridgeImageOwnershipProof?, imageRewrites: [BridgeImageRewrite]?,
    imageDescriptorsOnly: Bool
  ) {
    if let saveAsLoadRequestID, saveAsLoadRequestID != acceptedLoadRequestID {
      completion(.failure(EditorBridgeError.staleRevision))
      return
    }
    guard
      let documentID = revisionTracker.documentID,
      let revision = revisionTracker.latestRevision
    else {
      completion(.failure(EditorBridgeError.editorUnavailable))
      return
    }
    let requestID = UUID().uuidString
    snapshotRequests[requestID] = SnapshotRequest(
      phase: .snapshot(documentID: documentID, minimumRevision: revision),
      saveAsLoadRequestID: saveAsLoadRequestID, imageDescriptorsOnly: imageDescriptorsOnly,
      imageOwnership: imageOwnership, imageRewrites: imageRewrites,
      attempt: attempt,
      completion: completion
    )
    diagnostics.record(
      BridgeDiagnosticEvent(
        name: .snapshotRequested,
        requestID: requestID,
        revision: revision,
        category: "snapshot"
      )
    )
    scheduleTimeout(for: requestID)
    sendImmediately(
      .createSnapshot(
        requestID: requestID,
        documentID: documentID,
        revision: revision, saveAsLoadRequestID: saveAsLoadRequestID,
        imageOwnership: imageOwnership, rewrites: imageRewrites,
        imageDescriptorsOnly: imageDescriptorsOnly ? true : nil
      )
    ) { [weak self] error in
      guard let self, let error else { return }
      guard let request = self.snapshotRequests.removeValue(forKey: requestID) else { return }
      self.diagnostics.record(
        BridgeDiagnosticEvent(
          name: .snapshotFailed,
          requestID: requestID,
          revision: request.minimumRevision,
          category: self.diagnosticCategory(for: error)
        )
      )
      request.completion(.failure(error))
    }
  }

  private func sendCurrentDocument(completion: ((Error?) -> Void)? = nil) {
    guard let currentDocument else {
      completion?(nil)
      return
    }
    revisionTracker.beginDocument(
      documentID: currentDocument.documentID,
      revision: currentDocument.revision
    )
    let loadRequestID = UUID().uuidString
    pendingLoadRequestID = loadRequestID
    acceptedLoadRequestID = nil
    sentBlockMathEditingAllowed = blockMathEditingAllowed
    sendImmediately(
      .loadDocument(
        requestID: loadRequestID,
        documentID: currentDocument.documentID,
        revision: currentDocument.revision,
        text: currentDocument.text, blockMathEditingAllowed: blockMathEditingAllowed
      )
    ) { error in
      completion?(error)
    }
  }

  private func completeReadyHandshake() {
    sendCurrentDocument { [weak self] error in
      guard let self else { return }
      if let error {
        self.becomeUnavailable(error)
        return
      }
      self.lifecycle = .ready
      self.diagnostics.record(
        BridgeDiagnosticEvent(
          name: .recoveryCompleted,
          requestID: nil,
          revision: self.currentDocument?.revision,
          category: "lifecycle"
        )
      )
      self.delegate?.editorBridgeDidBecomeReady(self)
    }
  }

  private func invalidateBridge(_ error: Error, category: String) {
    diagnostics.record(
      BridgeDiagnosticEvent(
        name: .invalidMessage,
        requestID: nil,
        revision: revisionTracker.latestRevision,
        category: category
      )
    )
    becomeUnavailable(error, recordsDiagnostic: false)
  }

  private func diagnosticCategory(for error: Error) -> String {
    guard let bridgeError = error as? EditorBridgeError else { return "navigation" }
    switch bridgeError {
    case .editorUnavailable:
      return "editor_unavailable"
    case .editorNotReady:
      return "editor_not_ready"
    case .invalidMessage:
      return "invalid_message"
    case .javaScriptEvaluation:
      return "javascript_evaluation"
    case .protocolMismatch:
      return "protocol_mismatch"
    case .remote(let code, _, _):
      return code.rawValue
    case .requestTimedOut:
      return "timeout"
    case .staleRevision:
      return "stale_revision"
    }
  }

  private func sendImmediately(
    _ command: BridgeNativeCommand,
    completion: ((Error?) -> Void)? = nil
  ) {
    do {
      try command.validate()
      let data = try JSONEncoder().encode(command)
      guard let serialized = String(data: data, encoding: .utf8) else {
        throw EditorBridgeError.invalidMessage
      }
      let literalData = try JSONEncoder().encode(serialized)
      guard let literal = String(data: literalData, encoding: .utf8) else {
        throw EditorBridgeError.invalidMessage
      }

      let script = "window.darter.receive(\(literal))"
      if let evaluator {
        evaluator(script) { error in
          if let error {
            completion?(EditorBridgeError.javaScriptEvaluation(error.localizedDescription))
          } else {
            completion?(nil)
          }
        }
      } else if let webView {
        webView.evaluateJavaScript(script) { _, error in
          if let error {
            completion?(EditorBridgeError.javaScriptEvaluation(error.localizedDescription))
          } else {
            completion?(nil)
          }
        }
      } else {
        completion?(EditorBridgeError.javaScriptEvaluation("Web view is unavailable"))
      }
    } catch {
      completion?(error)
    }
  }
}
