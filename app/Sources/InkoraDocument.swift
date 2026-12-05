import AppKit

struct DocumentImageSavePreparation {
  let managedPlan: LocalImageSavePlan?
  let sourceAuthorizedDirectory: URL?
  let targetAuthorizedDirectory: URL?
  var mathSaveRewrites: [BridgeImageRewrite] = []
}

enum InkoraDocumentError: LocalizedError {
  case invalidUTF8
  case utf16Detected
  case utf32Detected

  var errorDescription: String? {
    switch self {
    case .invalidUTF8, .utf16Detected, .utf32Detected:
      "Darter currently supports UTF-8 Markdown files only."
    }
  }

  var failureReason: String? {
    switch self {
    case .invalidUTF8:
      "The selected file is not valid UTF-8 text."
    case .utf16Detected:
      "The selected file starts with a UTF-16 byte-order mark."
    case .utf32Detected:
      "The selected file starts with a UTF-32 byte-order mark."
    }
  }

  var recoverySuggestion: String? {
    "Convert the file to UTF-8 in another editor, then open it again."
  }
}

private struct UnadoptedFormulaCopy: LocalizedError {
  let destination: URL
  var destinationChanged = false

  var errorDescription: String? {
    if destinationChanged {
      return "副本「\(destination.lastPathComponent)」在另存期间被移除或修改。当前草稿仍在原文件中。"
    }
    return "已写入副本「\(destination.lastPathComponent)」。当前编辑会话已变化，仍在原文件中。"
  }
}

private struct WrittenFormulaCopy: Equatable {
  private struct Identity: Equatable {
    let volume: UInt64
    let file: UInt64

    init(url: URL) throws {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular,
        let volume = attributes[.systemNumber] as? NSNumber,
        let file = attributes[.systemFileNumber] as? NSNumber
      else { throw DocumentFileState.externalChange }
      self.volume = volume.uint64Value
      self.file = file.uint64Value
    }
  }

  let disk: DocumentDiskVersion
  private let identity: Identity

  init(url: URL) throws {
    let accessed = url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    identity = try Identity(url: url)
    disk = try DocumentDiskVersion(url: url)
    guard try Identity(url: url) == identity else { throw DocumentFileState.externalChange }
  }
}

@objc(InkoraDocument)
final class InkoraDocument: NSDocument {
  typealias SnapshotRequester = (@escaping (Result<BridgeSnapshot, Error>) -> Void) -> Void
  typealias ImageSavePreparer = (
    _ targetURL: URL,
    _ snapshot: BridgeSnapshot,
    _ completion: @escaping (Result<DocumentImageSavePreparation?, Error>) -> Void
  ) -> Void

  enum SnapshotFailureAction {
    case close
    case quit

    var discardButtonTitle: String {
      switch self {
      case .close: "不保存并关闭"
      case .quit: "不保存并退出"
      }
    }
  }

  private struct PendingSave {
    let url: URL
    let typeName: String
    let operation: NSDocument.SaveOperationType
    let completion: (Error?) -> Void
  }

  // Referenced from the nonisolated NSDocument read override; Data constants
  // are immutable and Sendable, so they carry no actor isolation.
  private nonisolated static let utf8BOM = Data([0xEF, 0xBB, 0xBF])
  private nonisolated static let utf32LEBOM = Data([0xFF, 0xFE, 0x00, 0x00])
  private nonisolated static let utf32BEBOM = Data([0x00, 0x00, 0xFE, 0xFF])
  private nonisolated static let utf16LEBOM = Data([0xFF, 0xFE])
  private nonisolated static let utf16BEBOM = Data([0xFE, 0xFF])

  private(set) var bridgeDocumentID = UUID().uuidString
  // Window navigation may share an explicit directory grant. It is not document content.
  var sidebarFolderAccess: SidebarWorkspaceBridge.FolderAccess?
  var opensSidebarFolderWhenReady = false
  private var diskVersion: DocumentDiskVersion?
  private var missingOriginal = false
  private(set) var fileState: DocumentFileState = .current
  // ENC-002: an undecodable file opens in a read-only error state instead of
  // failing the open; the reason drives the window content and save errors.
  var encodingError: InkoraDocumentError? { encodingErrorStorage.get() }
  private var reviewingFileState = false
  private let editorResourceBundle: Bundle
  private let dataWriter: any DocumentDataWriting
  private let revisionStorage = DocumentRevisionStorage()
  private let textStorage = DocumentTextStorage()
  private let bomStorage = DocumentBOMStorage()
  private let encodingErrorStorage = DocumentEncodingErrorStorage()
  private weak var editorViewController: EditorViewController?
  private var navigationReview: DocumentNavigationReview?
  var navigationReviewer: ((@escaping (Bool) -> Void) -> Void)?
  var snapshotFailurePresenter: ((SnapshotFailureAction, @escaping (Bool) -> Void) -> Void)?
  private var discardedForTermination = false
  private var snapshotRequester: SnapshotRequester?
  private var pendingSaves: [PendingSave] = []
  private var saveInProgress = false
  private var recoverySnapshotRequester: SnapshotRequester?
  private var recoveryStore = RecoveryStore.applicationStore()
  private var recoveryID = UUID()
  private var recoveryTask: Task<Void, Never>?
  private var recoveryEpoch = 0
  private var recoveryClosed = false
  private var recoveredUnsaved = false
  private var recoverySourceURL: URL?
  private var recoverySourceFingerprint: RecoveryFingerprint?
  private var lastRecoveryData: Data?
  private(set) var recoveryError: Error?
  private let openHistory: DocumentOpenHistory
  private var localImageSession: LocalImageSession?
  private var preparedImageSave: DocumentImageSavePreparation?
  private var preparedImageMigration: LocalImageMigrationPlan?
  private var imageSavePreparer: ImageSavePreparer?
  private(set) var imageMigrationRecovery = LocalImageMigrationCoordinator.RecoveryDiscovery(
    records: [], rejected: [])

  override init() {
    openHistory = .shared
    editorResourceBundle = .main
    dataWriter = AtomicDocumentDataWriter()
    super.init()
  }

  init(editorResourceBundle: Bundle) {
    openHistory = .shared
    self.editorResourceBundle = editorResourceBundle
    dataWriter = AtomicDocumentDataWriter()
    super.init()
  }

  init(
    editorResourceBundle: Bundle = .main,
    snapshotRequester: @escaping SnapshotRequester,
    dataWriter: any DocumentDataWriting = AtomicDocumentDataWriter(),
    openHistory: DocumentOpenHistory = .shared
  ) {
    self.editorResourceBundle = editorResourceBundle
    self.snapshotRequester = snapshotRequester
    self.dataWriter = dataWriter
    self.openHistory = openHistory
    super.init()
  }

  convenience init(recoveryDraft: RecoveryDraft, recoveryStore: RecoveryStore) throws {
    self.init()
    try recoveryDraft.validate()
    self.recoveryStore = recoveryStore
    recoveryID = recoveryDraft.id
    recoverySourceURL = recoveryDraft.resolvedSourceURL()
    recoverySourceFingerprint = recoveryDraft.sourceFingerprint
    try read(from: recoveryDraft.data, ofType: "net.daringfireball.markdown")
    fileType = "net.daringfireball.markdown"
    revisionStorage.set(recoveryDraft.revision)
    recoveredUnsaved = true
    lastRecoveryData = recoveryDraft.data
    synchronizeEditedState(true)
  }

  convenience init(
    recoveryDraft: RecoveryDraft,
    pendingImageRecovery: LocalImageStore.RecoveryCandidate,
    recoveryStore: RecoveryStore,
    snapshotRequester: SnapshotRequester? = nil
  ) throws {
    guard recoveryDraft.id == pendingImageRecovery.sessionID else {
      throw LocalImageError.corruptManifest
    }
    try self.init(recoveryDraft: recoveryDraft, recoveryStore: recoveryStore)
    self.snapshotRequester = snapshotRequester
    try attachPendingImageRecovery(pendingImageRecovery, store: recoveryStore)
  }

  convenience init(
    pendingImageRecovery: LocalImageStore.RecoveryCandidate,
    recoveryStore: RecoveryStore,
    snapshotRequester: SnapshotRequester? = nil
  ) throws {
    self.init()
    self.recoveryStore = recoveryStore
    self.snapshotRequester = snapshotRequester
    try read(from: Data(), ofType: "net.daringfireball.markdown")
    fileType = "net.daringfireball.markdown"
    try attachPendingImageRecovery(pendingImageRecovery, store: recoveryStore)
  }

  private func attachPendingImageRecovery(
    _ candidate: LocalImageStore.RecoveryCandidate,
    store: RecoveryStore
  ) throws {
    let session = try LocalImageStore(
      root: store.directory.appendingPathComponent("LocalImages", isDirectory: true)
    ).begin(documentID: candidate.documentID, sessionID: candidate.sessionID)
    guard session.assets.map(\.id) == candidate.assets.map(\.id) else {
      throw LocalImageError.corruptManifest
    }
    recoveryID = candidate.sessionID
    bridgeDocumentID = candidate.documentID
    localImageSession = session
  }

  func preserveDirtyForEditorRecovery() {
    // A replayed snapshot initializes a clean Web session, but it is not a disk save.
    recoveredUnsaved = recoveredUnsaved || isDocumentEdited
  }

  func configureRecovery(store: RecoveryStore, snapshotRequester: SnapshotRequester? = nil) {
    recoveryStore = store
    recoverySnapshotRequester = snapshotRequester
    imageMigrationRecovery = LocalImageMigrationCoordinator(
      journalRoot: store.directory.appendingPathComponent(
        "ImageMigrationJournal", isDirectory: true)
    ).discoverRecovery()
  }

  func configureImageSavePreparer(_ preparer: ImageSavePreparer?) {
    imageSavePreparer = preparer
  }

  func localImages() throws -> LocalImageSession {
    if let localImageSession { return localImageSession }
    guard let recoveryStore else { throw CocoaError(.fileNoSuchFile) }
    let root = recoveryStore.directory.appendingPathComponent("LocalImages", isDirectory: true)
    let session = try LocalImageStore(root: root).begin(
      documentID: recoveryID.uuidString.lowercased(), sessionID: recoveryID)
    localImageSession = session
    return session
  }

  var pendingRecoveredImages: [LocalImageAsset] {
    guard let session = try? localImages() else { return [] }
    return session.assets.filter {
      $0.insertion == .pending
        && ($0.importIntent?.recoveryState == .requiresConfirmation
          || $0.recoveryDisposition != nil)
    }
  }

  func rememberImageDirectory(
    _ directory: URL,
    for documentURL: URL,
    role: String,
    access: AssetDirectoryAccess
  ) throws {
    guard let recoveryStore else { throw CocoaError(.fileNoSuchFile) }
    let store = AssetBookmarkStore(
      url: recoveryStore.directory.appendingPathComponent(
        "LocalImages/\(recoveryID.uuidString.lowercased())-bookmarks.json")
    )
    try store.remember(directory, role: role, access: access)
    if role == "document-directory" || role == "document-read-directory" {
      try AssetBookmarkStore(
        url: recoveryStore.directory.appendingPathComponent(
          "LocalImages/Documents/\(Self.imageDocumentKey(documentURL)).json")
      ).remember(directory, role: role, access: access)
    }
  }

  func restoredImageDirectory(role: String, for documentURL: URL) -> URL? {
    try? resolveImageDirectory(role: role, for: documentURL)
  }

  func resolveImageDirectory(role: String, for documentURL: URL) throws -> URL? {
    guard let recoveryStore else { return nil }
    if role == "document-directory" || role == "document-read-directory",
      let directory = try AssetBookmarkStore(
        url: recoveryStore.directory.appendingPathComponent(
          "LocalImages/Documents/\(Self.imageDocumentKey(documentURL)).json")
      ).resolve(role: role)
    {
      return directory
    }
    return try AssetBookmarkStore(
      url: recoveryStore.directory.appendingPathComponent(
        "LocalImages/\(recoveryID.uuidString.lowercased())-bookmarks.json")
    ).resolve(role: role)
  }

  private static func imageDocumentKey(_ url: URL) -> String {
    RecoveryFingerprint.hash(Data(url.standardizedFileURL.absoluteString.utf8))
  }

  func importLocalImage(
    fileURL: URL,
    preferredName: String? = nil,
    authorizedDirectory: URL?,
    importIntent: LocalImageAsset.ImportIntent? = nil
  ) throws -> LocalImageAsset {
    let sourceAccessed = fileURL.startAccessingSecurityScopedResource()
    let directoryAccessed = authorizedDirectory?.startAccessingSecurityScopedResource() ?? false
    defer {
      if sourceAccessed { fileURL.stopAccessingSecurityScopedResource() }
      if directoryAccessed { authorizedDirectory?.stopAccessingSecurityScopedResource() }
    }
    return try localImages().importFile(
      from: fileURL, preferredName: preferredName, documentURL: self.fileURL,
      authorizedDirectory: authorizedDirectory, importIntent: importIntent)
  }

  func importPastedPNG(
    _ data: Data,
    preferredName: String = "Pasted Image.png",
    authorizedDirectory: URL?,
    importIntent: LocalImageAsset.ImportIntent? = nil
  ) throws -> LocalImageAsset {
    let directoryAccessed = authorizedDirectory?.startAccessingSecurityScopedResource() ?? false
    defer { if directoryAccessed { authorizedDirectory?.stopAccessingSecurityScopedResource() } }
    return try localImages().importBitmapPNG(
      data, preferredName: preferredName, documentURL: fileURL,
      authorizedDirectory: authorizedDirectory, importIntent: importIntent)
  }

  func prepareLocalImagesForSave(
    documentURL: URL,
    authorizedDirectory: URL,
    snapshot: BridgeSnapshot
  ) throws -> LocalImageSavePlan? {
    let ownership = try snapshot.requireAcceptedImageOwnership()
    let session = try localImages()
    guard ownership.imageURIs.contains(where: LocalImageAsset.isDraftURI) else { return nil }
    try session.requireConfirmedDraftImages(in: ownership.imageURIs)
    let accessed = authorizedDirectory.startAccessingSecurityScopedResource()
    defer { if accessed { authorizedDirectory.stopAccessingSecurityScopedResource() } }
    let destinations: Set<URL>
    if snapshot.blockMathSaveAsReceipt != nil,
      let fileURL,
      fileURL.deletingLastPathComponent().standardizedFileURL
        != documentURL.deletingLastPathComponent().standardizedFileURL
    {
      destinations = try LocalImageMigrationCoordinator.migrationDestinations(
        for: ownership.imageURIs, documentURL: documentURL, authorizedDirectory: authorizedDirectory
      )
    } else {
      destinations = []
    }
    return try session.prepareFirstSave(
      documentURL: documentURL, authorizedDirectory: authorizedDirectory,
      ownerURIs: ownership.imageURIs, migrationDestinations: destinations)
  }

  var text: String {
    textStorage.get()
  }

  var isBareCRReadOnly: Bool { Self.containsBareCR(textStorage.get()) }

  // Native save/recovery gate mirrors line-endings.ts's bare_cr classification.
  // Scan UTF-8: Swift Character treats CRLF as one grapheme cluster.
  private nonisolated static func containsBareCR(_ text: String) -> Bool {
    let bytes = Array(text.utf8)
    return bytes.indices.contains {
      bytes[$0] == 13 && ($0 + 1 == bytes.count || bytes[$0 + 1] != 10)
    }
  }

  /// Explicit, irreversible session boundary. Disk bytes remain untouched until Save.
  func convertBareCRToLF() {
    guard isBareCRReadOnly, !saveInProgress else { return }
    textStorage.set(
      text.replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n"))
    bridgeDocumentID = UUID().uuidString
    revisionStorage.set(0)
    recoveredUnsaved = true
    synchronizeEditedState(true)
    editorViewController?.reloadDocument()
    refreshFileState()
    scheduleRecovery()
  }

  var bridgeRevision: Int {
    revisionStorage.get()
  }

  override class var autosavesInPlace: Bool {
    false
  }

  override func makeWindowControllers() {
    let editorViewController = EditorViewController(
      document: self,
      resourceBundle: editorResourceBundle
    )
    let window = NSWindow(contentViewController: editorViewController)
    window.setContentSize(NSSize(width: 900, height: 700))
    window.minSize = NSSize(width: 480, height: 320)
    window.title = displayName
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.isMovableByWindowBackground = false
    window.setAccessibilityIdentifier("DocumentWindow")
    // Automatic NSDocument state restoration is off: the launch policy
    // (LastDocumentRestoreController) reopens exactly the last successfully
    // opened document instead of every window that existed at quit. Window
    // geometry still survives relaunches via the frame autosave name.
    window.isRestorable = false
    // AppKit permits only one live window per autosave name. A per-file
    // name lets a document retain its frame even while Untitled stays open.
    let frameName =
      fileURL.map { "InkoraDocumentWindow-" + $0.resolvingSymlinksInPath().absoluteString }
      ?? "InkoraDocumentWindow"
    window.setFrameUsingName(frameName)
    window.setFrameAutosaveName(frameName)
    if Bundle.main.bundleIdentifier == "com.huruizhi.Darter.UITesting",
      ProcessInfo.processInfo.environment["INKORA_TEST_FIXED_PRESENTATION"] == "1"
    {
      window.appearance = NSAppearance(named: .aqua)
      window.setContentSize(NSSize(width: 900, height: 700))
      window.setFrameOrigin(NSPoint(x: 80, y: 80))
    }

    let windowController = NSWindowController(window: window)
    addWindowController(windowController)
    self.editorViewController = editorViewController
    refreshFileState()
    snapshotRequester = editorViewController.requestSnapshot
  }

  override func read(from data: Data, ofType typeName: String) throws {
    if data.starts(with: Self.utf32LEBOM) || data.starts(with: Self.utf32BEBOM) {
      enterEncodingError(.utf32Detected)
      return
    }
    if data.starts(with: Self.utf16LEBOM) || data.starts(with: Self.utf16BEBOM) {
      enterEncodingError(.utf16Detected)
      return
    }
    // ENC-001: a leading UTF-8 BOM is allowed; its presence is document state.
    // Strip it before decoding and re-emit it on every write path.
    let hasBOM = data.starts(with: Self.utf8BOM)
    let body = hasBOM ? data.dropFirst(Self.utf8BOM.count) : data[...]
    guard let decoded = String(data: body, encoding: .utf8) else {
      enterEncodingError(.invalidUTF8)
      return
    }
    encodingErrorStorage.set(nil)
    textStorage.set(decoded)
    bomStorage.set(hasBOM)
    revisionStorage.set(0)
  }

  /// ENC-002: never guess a conversion and never show mojibake. The original
  /// bytes stay untouched on disk while the document opens read-only with
  /// the detected reason.
  private nonisolated func enterEncodingError(_ error: InkoraDocumentError) {
    encodingErrorStorage.set(error)
    textStorage.set("")
    bomStorage.set(false)
    revisionStorage.set(0)
  }

  override func read(from url: URL, ofType typeName: String) throws {
    let accessed = url.startAccessingSecurityScopedResource()
    defer {
      if accessed {
        url.stopAccessingSecurityScopedResource()
      }
    }
    let version = try DocumentDiskVersion(url: url)
    try read(from: version.data, ofType: typeName)
    diskVersion = version
    fileModificationDate = version.modified
    MainActor.assumeIsolated {
      guard encodingErrorStorage.get() == nil else { return }
      openHistory.noteDocumentOpened(url)
      RecentDocumentNoter.shared.noteDocumentOpened(url)
    }
  }

  override func data(ofType typeName: String) throws -> Data {
    if let encodingError { throw encodingError }
    if isBareCRReadOnly { throw DocumentFileState.bareCR }
    return encodedDocumentData()
  }

  override func write(
    to url: URL,
    ofType typeName: String,
    for saveOperation: NSDocument.SaveOperationType,
    originalContentsURL absoluteOriginalContentsURL: URL?
  ) throws {
    let accessed = url.startAccessingSecurityScopedResource()
    defer {
      if accessed {
        url.stopAccessingSecurityScopedResource()
      }
    }
    // NSDocument invokes this inside its coordinated safe-save operation. Check
    // the original again, after the asynchronous snapshot and before writing.
    // This override is nonisolated, so read the lock-guarded storage directly.
    if let encodingError = encodingErrorStorage.get() { throw encodingError }
    let text = saveOperation == .saveToOperation ? textStorage.textForWriting() : textStorage.get()
    if Self.containsBareCR(text) { throw DocumentFileState.bareCR }
    if saveOperation == .saveOperation,
      let original = absoluteOriginalContentsURL, original == fileURL
    {
      try validateOriginalForSaving()
    }
    try dataWriter.write(encodedDocumentData(text), to: url)
  }

  private func encodedDocumentData(_ text: String? = nil) -> Data {
    let body = Data((text ?? textStorage.get()).utf8)
    guard bomStorage.get() else { return body }
    return Self.utf8BOM + body
  }

  override func save(
    to url: URL,
    ofType typeName: String,
    for saveOperation: NSDocument.SaveOperationType,
    completionHandler: @escaping (Error?) -> Void
  ) {
    // ENC-002 read-only error state: saving anywhere would either overwrite
    // the untouched original bytes with an empty buffer or write mojibake.
    if let encodingError {
      completionHandler(encodingError)
      return
    }
    guard !isBareCRReadOnly else {
      completionHandler(DocumentFileState.bareCR)
      return
    }
    pendingSaves.append(
      PendingSave(
        url: url,
        typeName: typeName,
        operation: saveOperation,
        completion: completionHandler
      )
    )
    processNextSave()
  }

  func editorDidChangeState(_ state: BridgeEditorState) {
    guard !isBareCRReadOnly, encodingError == nil else { return }
    guard state.documentID == bridgeDocumentID else { return }
    guard state.revision >= revisionStorage.get() else { return }
    let dirty = state.dirty || missingOriginal || recoveredUnsaved
    let recoveryChanged = state.revision > revisionStorage.get() || dirty != isDocumentEdited
    revisionStorage.set(state.revision)
    synchronizeEditedState(dirty)
    if recoveryChanged { scheduleRecovery() }

  }

  // ProseMirror owns history. Native change count is a boolean projection of its
  // saved baseline, not a second undo stack (revisions also increase on Undo).
  private func synchronizeEditedState(_ dirty: Bool) {
    let dirty = dirty && !isBareCRReadOnly && encodingError == nil
    guard dirty != isDocumentEdited else { return }
    updateChangeCount(dirty ? .changeDone : .changeCleared)
  }

  /// The same NSDocument close/save/cancel chain used by a window close.
  func reviewSidebarNavigation(completion: @escaping (Bool) -> Void) {
    if let navigationReviewer {
      navigationReviewer(completion)
      return
    }
    guard navigationReview == nil else {
      completion(false)
      return
    }
    let review = DocumentNavigationReview { [weak self] allowed in
      self?.navigationReview = nil
      completion(allowed)
    }
    navigationReview = review
    prepareForClose { [self] error in
      if let error {
        presentError(error)
        review.document(self, shouldClose: false, contextInfo: nil)
        return
      }
      reviewClose(
        withDelegate: review,
        shouldClose: #selector(DocumentNavigationReview.document(_:shouldClose:contextInfo:)),
        contextInfo: nil)
    }
  }

  func readSidebarFile(data: Data, url: URL, modified: Date? = nil) throws {
    try read(from: data, ofType: "net.daringfireball.markdown")
    fileURL = url
    fileType = "net.daringfireball.markdown"
    diskVersion = DocumentDiskVersion(sidebarData: data, modified: modified)
    fileModificationDate = modified
    refreshFileState()
    openHistory.noteDocumentOpened(url)
    RecentDocumentNoter.shared.noteDocumentOpened(url)
  }

  func attachSidebarEditor(_ controller: EditorViewController) {
    editorViewController = controller
    snapshotRequester = controller.requestSnapshot
    recoverySnapshotRequester = controller.requestRecoverySnapshot
    configureImageSavePreparer { [weak controller] targetURL, snapshot, completion in
      controller?.prepareSidebarImagesForSave(
        to: targetURL, snapshot: snapshot, completion: completion)
        ?? completion(.failure(EditorBridgeError.editorUnavailable))
    }
  }

  func detachSidebarEditor() {
    editorViewController = nil
    snapshotRequester = nil
    recoverySnapshotRequester = nil
    configureImageSavePreparer(nil)
  }

  func prepareForClose(completion: @escaping (Error?) -> Void) {
    // The encoding error state has no editor session to snapshot and is
    // never dirty, so closing needs no save review at all.
    guard encodingError == nil, !isBareCRReadOnly else {
      completion(nil)
      return
    }
    guard let snapshotRequester else {
      completion(nil)
      return
    }
    snapshotRequester { result in
      switch result {
      case .success:
        completion(nil)
      case .failure(let error):
        completion(error)
      }
    }
  }

  override func canClose(
    withDelegate delegate: Any?,
    shouldClose shouldCloseSelector: Selector?,
    contextInfo: UnsafeMutableRawPointer?
  ) {
    let reply: (Bool) -> Void = { [self] allowed in
      guard let target = delegate as? NSObject, let selector = shouldCloseSelector else { return }
      typealias Callback =
        @convention(c) (
          AnyObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?
        ) -> Void
      let callback = unsafeBitCast(target.method(for: selector), to: Callback.self)
      callback(target, selector, self, allowed, contextInfo)
    }
    // AppKit can call canClose again during its review of the remaining documents.
    if discardedForTermination && !isDocumentEdited {
      reply(true)
      return
    }
    prepareForClose { [self] error in
      if error != nil {
        confirmDiscardAfterSnapshotFailure(for: .close, completion: reply)
        return
      }
      reviewClose(
        withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
    }
  }

  private func reviewClose(
    withDelegate delegate: Any?, shouldClose: Selector?, contextInfo: UnsafeMutableRawPointer?
  ) {
    super.canClose(withDelegate: delegate, shouldClose: shouldClose, contextInfo: contextInfo)
  }

  func confirmDiscardAfterSnapshotFailure(
    for action: SnapshotFailureAction, completion: @escaping (Bool) -> Void
  ) {
    let finish: (Bool) -> Void = { [self] discard in
      if discard {
        updateChangeCount(.changeCleared)
        if action == .close {
          finishRecoveryForNormalTermination()
        } else {
          discardedForTermination = true
          clearRecoveryForClose()
        }
      }
      completion(discard)
    }
    if let snapshotFailurePresenter {
      snapshotFailurePresenter(action, finish)
      return
    }
    let alert = NSAlert()
    let documentName = displayName ?? "未命名文档"
    alert.messageText = "无法为「\(documentName)」取得可保存的内容"
    alert.informativeText =
      "选择「\(action.discardButtonTitle)」将放弃此窗口中未保存的更改、未提交的源码草稿及待修复的编辑。磁盘上的原文件保持不变。"
    alert.addButton(withTitle: "返回编辑器")
    alert.addButton(withTitle: action.discardButtonTitle)
    if let window = windowControllers.first?.window, window.isVisible, window.attachedSheet == nil {
      alert.beginSheetModal(for: window) { finish($0 == .alertSecondButtonReturn) }
    } else {
      finish(alert.runModal() == .alertSecondButtonReturn)
    }
  }

  func endTerminationReview() {
    discardedForTermination = false
  }

  private func isDifferentSaveAsDestination(_ save: PendingSave) -> Bool {
    guard save.operation == .saveAsOperation,
      let original = fileURL,
      original.standardizedFileURL.resolvingSymlinksInPath()
        != save.url.standardizedFileURL.resolvingSymlinksInPath()
    else { return false }
    // The same existing file can also be addressed through an alias or with
    // different case on a case-insensitive volume.
    let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
    if let source = (try? original.resourceValues(forKeys: keys))?.fileResourceIdentifier
      as? NSObject,
      let destination = (try? save.url.resourceValues(forKeys: keys))?.fileResourceIdentifier
        as? NSObject, source == destination
    {
      return false
    }
    return true
  }

  private func snapshotRequester(for save: PendingSave) -> SnapshotRequester? {
    if isDifferentSaveAsDestination(save), let editorViewController {
      return editorViewController.requestSaveAsSnapshot
    }
    return snapshotRequester
  }

  private func processNextSave() {
    guard !saveInProgress, let save = pendingSaves.first else { return }
    if fileState == .readOnly, save.url == fileURL, save.operation == .saveOperation {
      refreshFileState()
      if fileState == .readOnly {
        resolveFileState()
        return
      }
    }
    guard let snapshotRequester = snapshotRequester(for: save) else {
      finishCurrentSave(EditorBridgeError.editorUnavailable)
      return
    }

    saveInProgress = true
    snapshotRequester { [weak self] result in
      guard let self else { return }
      switch result {
      case .failure(let error):
        self.finishCurrentSave(error)
      case .success(let snapshot):
        self.prepareImagesAndPersist(snapshot, for: save, using: snapshotRequester)
      }
    }
  }

  private func prepareImagesAndPersist(
    _ snapshot: BridgeSnapshot,
    for save: PendingSave,
    using snapshotRequester: @escaping SnapshotRequester
  ) {
    if let imageSavePreparer {
      imageSavePreparer(save.url, snapshot) { [weak self] result in
        guard let self else { return }
        switch result {
        case .success(let plan):
          self.preparedImageSave = plan
          if snapshot.blockMathSaveAsReceipt == nil, plan?.managedPlan?.rewrites.isEmpty == false {
            self.requestSnapshotForSave(save, using: snapshotRequester)
          } else {
            self.completeSavePreparation(snapshot, for: save, using: snapshotRequester)
          }
        case .failure(let error):
          self.finishCurrentSave(error)
        }
      }
      return
    }
    completeSavePreparation(snapshot, for: save, using: snapshotRequester)
  }

  private func completeSavePreparation(
    _ snapshot: BridgeSnapshot, for save: PendingSave, using snapshotRequester: SnapshotRequester
  ) {
    guard snapshot.blockMathSaveAsReceipt != nil else {
      acceptSnapshotForSave(snapshot, for: save)
      return
    }
    if let rewrites = preparedImageSave?.mathSaveRewrites, !rewrites.isEmpty {
      guard let controller = editorViewController, controller.document === self,
        let ownership = try? snapshot.requireAcceptedImageOwnership()
      else {
        finishCurrentSave(EditorBridgeError.staleRevision)
        return
      }
      controller.requestSaveAsImageSnapshot(ownership: ownership, rewrites: rewrites) {
        [weak self] result in
        guard let self else { return }
        guard case .success(let current) = result,
          current.blockMathSaveAsReceipt == snapshot.blockMathSaveAsReceipt,
          current.acceptedImageOwnership == ownership,
          current.documentID == snapshot.documentID, current.revision == snapshot.revision
        else {
          self.finishCurrentSave(EditorBridgeError.staleRevision)
          return
        }
        self.acceptSnapshotForSave(current, for: save)
      }
      return
    }
    // A permission or save panel may have remained open while the author
    // edited or switched documents. Recheck the exact draft before writing.
    snapshotRequester { [weak self] result in
      guard let self else { return }
      guard case .success(let current) = result, current == snapshot else {
        self.finishCurrentSave(EditorBridgeError.staleRevision)
        return
      }
      self.acceptSnapshotForSave(snapshot, for: save)
    }
  }

  private func requestSnapshotForSave(
    _ save: PendingSave,
    using snapshotRequester: @escaping SnapshotRequester
  ) {
    snapshotRequester { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let snapshot):
        self.acceptSnapshotForSave(snapshot, for: save)
      case .failure(let error):
        self.finishCurrentSave(error)
      }
    }
  }

  private func acceptSnapshotForSave(_ snapshot: BridgeSnapshot, for save: PendingSave) {
    if snapshot.blockMathSaveAsReceipt == nil { textStorage.set(snapshot.text) }
    if save.url == fileURL {
      refreshFileState()
      if fileState != .current && fileState != .moved {
        resolveFileState()
        return
      }
    }
    persist(snapshot, for: save)
  }

  private func persist(_ snapshot: BridgeSnapshot, for save: PendingSave) {
    guard snapshot.imageOwnership?.imageURIs.contains(where: LocalImageAsset.isDraftURI) != true
    else {
      finishCurrentSave(LocalImageError.unresolvedMarkdownOwner)
      return
    }
    guard save.operation != .saveOperation || save.url == fileURL else {
      finishCurrentSave(DocumentFileState.moved)
      return
    }
    if save.url == fileURL {
      do { try validateOriginalForSaving() } catch {
        finishCurrentSave(error)
        return
      }
    }
    if snapshot.blockMathSaveAsReceipt != nil {
      guard isDifferentSaveAsDestination(save), snapshot.documentID == bridgeDocumentID,
        snapshot.revision == bridgeRevision, editorViewController?.document === self
      else {
        finishCurrentSave(EditorBridgeError.staleRevision)
        return
      }
    }
    if let plan = preparedImageSave?.managedPlan {
      let accessed = plan.authorizedDirectory.startAccessingSecurityScopedResource()
      defer { if accessed { plan.authorizedDirectory.stopAccessingSecurityScopedResource() } }
      do {
        let session = try localImages()
        try session.validateMarkdownOwners(
          try snapshot.requireImageOwnership().imageURIs, for: plan)
        try session.publish(plan)
      } catch {
        finishCurrentSave(error)
        return
      }
    }
    if let sourceURL = fileURL,
      sourceURL.standardizedFileURL != save.url.standardizedFileURL,
      let sourceGrant = preparedImageSave?.sourceAuthorizedDirectory,
      let targetGrant = preparedImageSave?.targetAuthorizedDirectory,
      let recoveryStore
    {
      let sourceAccessed = sourceGrant.startAccessingSecurityScopedResource()
      let targetAccessed = targetGrant.startAccessingSecurityScopedResource()
      defer {
        if sourceAccessed { sourceGrant.stopAccessingSecurityScopedResource() }
        if targetAccessed { targetGrant.stopAccessingSecurityScopedResource() }
      }
      do {
        let formulaCopy = snapshot.blockMathSaveAsReceipt != nil
        let ownership = try snapshot.requireAcceptedImageOwnership()
        let migrator = LocalImageMigrationCoordinator(
          journalRoot: recoveryStore.directory.appendingPathComponent(
            "ImageMigrationJournal", isDirectory: true))
        let migration = try migrator.prepare(
          markdown: snapshot.text,
          ownerURIs: ownership.imageURIs,
          sourceDocumentURL: sourceURL,
          targetDocumentURL: save.url,
          sourceAuthorizedDirectory: sourceGrant,
          targetAuthorizedDirectory: targetGrant,
          excludingURIs: formulaCopy
            ? [] : Set(preparedImageSave?.managedPlan?.items.map(\.targetURI) ?? []))
        try migrator.publish(migration)
        preparedImageMigration = migration
      } catch {
        finishCurrentSave(error)
        return
      }
    }
    let copiesFormulaDraft = snapshot.blockMathSaveAsReceipt != nil
    if copiesFormulaDraft { textStorage.setSaveCandidate(snapshot.text) }
    // Keep provisional resource bytes alive across the coordinated write. A
    // surviving disk owner is independent of the editor's import acknowledgement.
    let imageDirectory: URL?
    let imageClaims: [LocalImageSession.SavePublicationClaim]
    if LocalImageSession.hasPendingPublications, snapshot.documentID == bridgeDocumentID,
      let ownership = try? snapshot.requireImageOwnership(), !ownership.imageURIs.isEmpty
    {
      imageDirectory =
        preparedImageSave?.targetAuthorizedDirectory
        ?? restoredImageDirectory(role: "document-directory", for: save.url)
        ?? restoredImageDirectory(role: "document-read-directory", for: save.url)
      imageClaims = LocalImageSession.reservePublicationsForSave(
        ownerURIs: ownership.imageURIs, documentURL: save.url, documentDirectory: imageDirectory)
    } else {
      imageDirectory = nil
      imageClaims = []
    }
    let expectedImageOwnerBytes = imageClaims.isEmpty ? nil : encodedDocumentData(snapshot.text)
    // Save To writes the copy without adopting it or changing the native
    // save point before WebKit acknowledges the exact formula draft.
    super.save(
      to: save.url, ofType: save.typeName,
      for: copiesFormulaDraft ? .saveToOperation : save.operation
    ) { [weak self] error in
      let finish: (DocumentDiskVersion?) -> Void = { [weak self] verifiedDisk in
        guard let self else { return }
        self.textStorage.setSaveCandidate(nil)
        if let error {
          self.finishCurrentSave(error)
        } else if copiesFormulaDraft {
          self.adoptFormulaCopy(snapshot, for: save)
        } else {
          self.finishSavedDocument(snapshot, for: save, verifiedDiskVersion: verifiedDisk)
        }
      }
      guard let expectedImageOwnerBytes else {
        finish(nil)
        return
      }
      let disk = try? DocumentDiskVersion(url: save.url)
      if let disk, disk.data == expectedImageOwnerBytes {
        LocalImageSession.finishSavePublications(imageClaims, committed: true)
        finish(disk)
        return
      }
      let settle: ([String]?) -> Void = { owners in
        let verifiedOwners = owners.flatMap { imageURIs in
          (try? DocumentDiskVersion(url: save.url)) == disk ? imageURIs : nil
        }
        LocalImageSession.reconcileSavePublications(
          imageClaims, diskOwnerURIs: verifiedOwners, documentURL: save.url,
          documentDirectory: imageDirectory)
        finish(nil)
      }
      guard let disk, let raw = String(data: disk.data, encoding: .utf8),
        let controller = self?.editorViewController
      else {
        settle(nil)
        return
      }
      controller.readSavedImageOwners(in: raw, completion: settle)
    }
  }

  private func adoptFormulaCopy(_ snapshot: BridgeSnapshot, for save: PendingSave) {
    var unadopted = UnadoptedFormulaCopy(destination: save.url)
    guard snapshot.documentID == bridgeDocumentID,
      let controller = editorViewController, controller.document === self
    else {
      finishCurrentSave(unadopted)
      return
    }
    guard let committed = try? WrittenFormulaCopy(url: save.url),
      committed.disk.data == encodedDocumentData(snapshot.text)
    else {
      unadopted.destinationChanged = true
      finishCurrentSave(unadopted)
      return
    }
    let originalURL = fileURL
    let originalType = fileType
    let originalModificationDate = fileModificationDate
    var adopted = false
    let adoptWrittenCopy = { [weak self, weak controller] in
      guard let self, let controller, controller.document === self,
        self.editorViewController === controller, snapshot.documentID == self.bridgeDocumentID,
        self.fileURL == originalURL
      else { return false }
      guard (try? WrittenFormulaCopy(url: save.url)) == committed else {
        unadopted.destinationChanged = true
        return false
      }
      // Web holds the validated draft at this decision. The verified URL
      // becomes the document destination in this same native callback.
      self.fileURL = save.url
      self.fileType = save.typeName
      self.fileModificationDate = committed.disk.modified
      adopted = true
      return true
    }
    controller.confirmFormulaCopy(snapshot, adoptWrittenCopy: adoptWrittenCopy) {
      [weak self, weak controller] accepted in
      guard let self else { return }
      guard accepted, adopted, let controller, snapshot.documentID == self.bridgeDocumentID,
        self.editorViewController === controller, controller.document === self
      else {
        if adopted, self.fileURL == save.url {
          self.fileURL = originalURL
          self.fileType = originalType
          self.fileModificationDate = originalModificationDate
          self.refreshFileState()
        }
        self.finishCurrentSave(unadopted)
        return
      }
      self.textStorage.set(snapshot.text)
      self.finishSavedDocument(snapshot, for: save, verifiedDiskVersion: committed.disk)
      controller.refreshImageDescriptors()
    }
  }

  private func finishSavedDocument(
    _ snapshot: BridgeSnapshot, for save: PendingSave,
    verifiedDiskVersion: DocumentDiskVersion? = nil
  ) {
    if let session = localImageSession {
      if let plan = preparedImageSave?.managedPlan {
        try? session.confirmMarkdownCommit(plan)
      }
      try? session.retireTransferredStorageIfPossible()
    }
    if let migration = preparedImageMigration, let recoveryStore {
      try? LocalImageMigrationCoordinator(
        journalRoot: recoveryStore.directory.appendingPathComponent(
          "ImageMigrationJournal", isDirectory: true)
      )
      .confirm(migration)
    }
    preparedImageSave = nil
    preparedImageMigration = nil
    invalidateRecoveryWork()
    recoveredUnsaved = false
    retireRecovery()
    missingOriginal = false
    if let verifiedDiskVersion {
      diskVersion = verifiedDiskVersion
    } else if let committed = try? DocumentDiskVersion(url: save.url),
      committed.data == encodedDocumentData(snapshot.text)
    {
      diskVersion = committed
    }
    refreshFileState()
    let acceptedRevision = snapshot.revision + (snapshot.blockMathSaveAsReceipt == nil ? 0 : 1)
    synchronizeEditedState(bridgeRevision > acceptedRevision)
    if snapshot.blockMathSaveAsReceipt == nil { editorViewController?.confirmSaved(snapshot) }
    finishCurrentSave(nil)
  }

  func refreshFileState() {
    guard encodingError == nil else {
      // The encoding error dominates disk state: no reload prompt, no dirty
      // forcing, and no recovery scheduling for an undecodable document.
      fileState = .unsupportedEncoding
      updateFileStateSubtitle()
      return
    }
    if isBareCRReadOnly {
      fileState = .bareCR
      synchronizeEditedState(false)
      updateFileStateSubtitle()
      return
    }
    fileState = .current
    guard let url = fileURL else { return }
    let wasEdited = isDocumentEdited
    fileState = inspectOriginal(at: url)
    if fileState == .deleted {
      missingOriginal = true
      synchronizeEditedState(true)
    }
    updateFileStateSubtitle()
    if !wasEdited && isDocumentEdited { scheduleRecovery() }
  }

  // A rejected editor action must not change the edited flag or schedule recovery.
  func canEditOriginalNow() -> Bool {
    guard encodingError == nil, !isBareCRReadOnly else { return false }
    guard let url = fileURL else { return true }
    return inspectOriginal(at: url) == .current
  }

  private func inspectOriginal(at url: URL) -> DocumentFileState {
    if missingOriginal { return .deleted }
    let accessed = url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    do {
      do {
        _ = try FileManager.default.attributesOfItem(atPath: url.path)
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return .deleted
      }
      if let diskVersion, try DocumentDiskVersion(url: url) != diskVersion {
        return .externalChange
      }
      guard try DocumentFileState.isWritable(url),
        try DocumentFileState.isWritable(url.deletingLastPathComponent(), checkAccess: false)
      else { return .readOnly }
      return .current
    } catch {
      return .readOnly  // Fail closed if metadata or contents cannot be inspected.
    }
  }

  private func updateFileStateSubtitle() {
    for controller in windowControllers {
      controller.window?.subtitle = fileState == .current ? "" : fileState.localizedDescription
      controller.window?.setAccessibilityTitle(displayName)
    }
    editorViewController?.publishDocumentPresentation()
  }

  private func validateOriginalForSaving() throws {
    if let encodingError { throw encodingError }
    if isBareCRReadOnly { throw DocumentFileState.bareCR }
    refreshFileState()
    guard fileState == .current || fileState == .moved else { throw fileState }
  }

  override func presentedItemDidChange() {
    // Do not call NSDocument's implicit revert: local edits belong to the editor.
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.saveInProgress else { return }
      self.refreshFileState()
      guard self.fileState == .externalChange, !self.reviewingFileState,
        self.editorViewController != nil
      else { return }
      self.reviewingFileState = true
      self.prepareForClose { error in
        self.reviewingFileState = false
        guard error == nil, !self.saveInProgress else { return }
        self.presentFileStateChoices(completion: {})
      }
    }
  }

  override func presentedItemDidMove(to newURL: URL) {
    super.presentedItemDidMove(to: newURL)
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.fileURL = newURL
      if newURL.pathComponents.contains(".Trash") || newURL.pathComponents.contains(".Trashes") {
        self.missingOriginal = true
        self.refreshFileState()
      } else {
        self.refreshFileState()
        if self.fileState == .current { self.fileState = .moved }
        self.updateFileStateSubtitle()
      }
    }
  }

  override func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
    DispatchQueue.main.async { [weak self] in
      self?.missingOriginal = true
      self?.refreshFileState()
    }
    completionHandler(nil)
  }

  func reloadFromDisk() throws {
    guard !saveInProgress, let url = fileURL else { throw CocoaError(.userCancelled) }
    try read(from: url, ofType: fileType ?? "net.daringfireball.markdown")
    invalidateRecoveryWork()
    retireRecovery()
    recoveredUnsaved = false
    bridgeDocumentID = UUID().uuidString
    missingOriginal = false
    synchronizeEditedState(false)
    editorViewController?.reloadDocument()
    refreshFileState()
  }

  private func resolveFileState() {
    // Headless callers receive a typed error; real windows offer actionable choices.
    guard editorViewController != nil else {
      finishCurrentSave(fileState)
      return
    }
    let error = fileState
    finishCurrentSave(CocoaError(.userCancelled))
    fileState = error
    presentFileStateChoices(completion: {})
  }

  private func presentFileStateChoices(completion: @escaping () -> Void) {
    guard let window = windowControllers.first?.window, window.attachedSheet == nil else {
      completion()
      return
    }
    let conflict = fileState == .externalChange
    let alert = NSAlert()
    alert.messageText = fileState.localizedDescription
    alert.informativeText =
      conflict
      ? (isDocumentEdited
        ? "本地编辑与磁盘内容冲突。重新加载会丢弃本地编辑；保留编辑请另存为。"
        : "磁盘内容已改变。请选择重新加载，或另存当前内容。")
      : "当前内容仍保留在窗口中，请保存到其他位置。"
    alert.addButton(withTitle: conflict ? "重新加载" : "另存为…")
    if conflict { alert.addButton(withTitle: "保留编辑并另存为…") }
    alert.addButton(withTitle: "取消")
    alert.window.setAccessibilityIdentifier("FileStateDialog")
    for (index, button) in alert.buttons.enumerated() {
      button.setAccessibilityIdentifier("FileStateButton\(index)")
    }
    alert.beginSheetModal(for: window) { [weak self] response in
      guard let self else { return }
      if conflict && response == .alertFirstButtonReturn {
        do { try self.reloadFromDisk() } catch { self.presentError(error) }
      } else if (!conflict && response == .alertFirstButtonReturn)
        || (conflict && response == .alertSecondButtonReturn)
      {
        self.saveAs(nil)
      }
      completion()
    }
  }

  private func invalidateRecoveryWork() {
    recoveryEpoch += 1
    recoveryTask?.cancel()
    recoveryTask = nil
  }

  private func scheduleRecovery() {
    guard !isBareCRReadOnly, !recoveryClosed, recoveryStore != nil else { return }
    invalidateRecoveryWork()
    guard isDocumentEdited else {
      retireRecovery()
      return
    }
    recoveryTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(1)) } catch { return }
      self?.captureRecovery()
    }
  }

  func captureRecovery() {
    guard !isBareCRReadOnly, !recoveryClosed, recoveryStore != nil, isDocumentEdited,
      !saveInProgress,
      let requester = recoverySnapshotRequester ?? editorViewController?.requestRecoverySnapshot
    else { return }
    let epoch = recoveryEpoch
    let id = bridgeDocumentID
    // Background capture never resigns first responder. The Web runtime refuses
    // snapshots while composing; the next committed state schedules another try.
    requester { [weak self] result in
      guard let self, epoch == self.recoveryEpoch, id == self.bridgeDocumentID,
        self.isDocumentEdited, !self.saveInProgress
      else { return }
      switch result {
      case .success(let snapshot):
        do { try self.writeRecovery(snapshot) } catch { self.reportRecoveryError(error) }
      case .failure(let error):
        if case EditorBridgeError.remote(.editorNotReady, _, _) = error {
          // A cancelled composition may publish no change. Retry later without
          // committing it, so earlier dirty edits still get a durable draft.
          self.scheduleRecovery()
        }
      }
    }
  }

  enum RecoveryPersistenceResult: Equatable {
    case persisted(RecoveryStore.WriteReceipt)
    case rejected
  }

  @discardableResult
  func writeRecovery(
    _ snapshot: BridgeSnapshot, requireExactReceipt: Bool = false
  ) throws -> RecoveryPersistenceResult {
    guard !isBareCRReadOnly, !recoveryClosed, let recoveryStore,
      snapshot.documentID == bridgeDocumentID,
      snapshot.revision >= bridgeRevision, isDocumentEdited
    else { return .rejected }
    let data = (bomStorage.get() ? Self.utf8BOM : Data()) + Data(snapshot.text.utf8)
    let source = fileURL ?? recoverySourceURL
    let fingerprint =
      diskVersion.map { RecoveryFingerprint(data: $0.data, modified: $0.modified) }
      ?? recoverySourceFingerprint
    let accessed = source?.startAccessingSecurityScopedResource() ?? false
    defer { if accessed { source?.stopAccessingSecurityScopedResource() } }
    let bookmark = try? source?.bookmarkData(
      options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
      includingResourceValuesForKeys: nil, relativeTo: nil)
    let draft = RecoveryDraft(
      id: recoveryID, revision: snapshot.revision, data: data,
      sourceURL: source, sourceFingerprint: fingerprint, bookmark: bookmark)
    let receipt = try recoveryStore.write(
      draft, requireExactRevision: requireExactReceipt)
    guard receipt.draftID == recoveryID, receipt.revision == snapshot.revision,
      receipt.payloadHash == draft.payloadHash
    else { return .rejected }
    lastRecoveryData = data
    recoveryError = nil
    #if DEBUG
      let args = ProcessInfo.processInfo.arguments
      if UUID(uuidString: recoveryStore.directory.lastPathComponent) != nil,
        args.contains("--inkora-test-crash-after-draft")
      {
        // Simulate a killed process only inside an isolated UI-test recovery session.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { _exit(99) }
      }
    #endif
    return .persisted(receipt)
  }

  func persistRecoveredImageHandoff(
    _ snapshot: BridgeSnapshot,
    assetID: UUID,
    freshIntent: LocalImageAsset.ImportIntent
  ) throws {
    let session = try localImages()
    guard snapshot.documentID == bridgeDocumentID,
      let asset = session.assets.first(where: { $0.id == assetID }),
      asset.recoveryIntent == freshIntent,
      try snapshot.requireImageOwnership().imageURIs.contains(asset.markdownURI)
    else { throw LocalImageError.unresolvedMarkdownOwner }
    guard case .persisted = try writeRecovery(snapshot, requireExactReceipt: true) else {
      throw LocalImageError.unresolvedMarkdownOwner
    }
    try session.completeRecoveredInsertion(assetID: assetID, freshIntent: freshIntent)
  }

  private func retireRecovery() {
    guard let recoveryStore else { return }
    do {
      try recoveryStore.retire(recoveryID)
      lastRecoveryData = nil
      recoveryError = nil
    } catch { reportRecoveryError(error) }
  }

  private func reportRecoveryError(_ error: Error) {
    recoveryError = error
    for controller in windowControllers {
      controller.window?.subtitle = "恢复草稿写入或清理失败；请手动保存"
      controller.window?.setAccessibilityTitle(displayName)
    }
  }

  func finishRecoveryForNormalTermination() {
    recoveryClosed = true
    clearRecoveryForClose()
  }

  private func clearRecoveryForClose() {
    invalidateRecoveryWork()
    retireRecovery()
  }

  override func close() {
    finishRecoveryForNormalTermination()
    super.close()
  }

  private func finishCurrentSave(_ error: Error?) {
    guard !pendingSaves.isEmpty else { return }
    let save = pendingSaves.removeFirst()
    if error != nil {
      preparedImageSave = nil
      preparedImageMigration = nil
    }
    saveInProgress = false
    save.completion(error)
    processNextSave()
    if pendingSaves.isEmpty && isDocumentEdited { scheduleRecovery() }
  }
}

private final class DocumentTextStorage: @unchecked Sendable {
  private let lock = NSLock()
  private var text = ""
  private var saveCandidate: String?

  func get() -> String {
    lock.withLock { text }
  }

  func textForWriting() -> String {
    lock.withLock { saveCandidate ?? text }
  }

  func setSaveCandidate(_ candidate: String?) {
    lock.withLock { saveCandidate = candidate }
  }

  func set(_ updatedText: String) {
    lock.withLock {
      text = updatedText
    }
  }
}

private final class DocumentBOMStorage: @unchecked Sendable {
  private let lock = NSLock()
  private var present = false

  func get() -> Bool {
    lock.withLock { present }
  }

  func set(_ updatedPresent: Bool) {
    lock.withLock {
      present = updatedPresent
    }
  }
}

private final class DocumentRevisionStorage: @unchecked Sendable {
  private let lock = NSLock()
  private var revision = 0

  func get() -> Int {
    lock.withLock { revision }
  }

  func set(_ updatedRevision: Int) {
    lock.withLock {
      revision = updatedRevision
    }
  }
}

private final class DocumentEncodingErrorStorage: @unchecked Sendable {
  private let lock = NSLock()
  private var error: InkoraDocumentError?

  func get() -> InkoraDocumentError? {
    lock.withLock { error }
  }

  func set(_ updatedError: InkoraDocumentError?) {
    lock.withLock { error = updatedError }
  }
}

@MainActor
private final class DocumentNavigationReview: NSObject {
  let completion: (Bool) -> Void
  init(completion: @escaping (Bool) -> Void) { self.completion = completion }
  @objc func document(
    _ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?
  ) {
    completion(shouldClose)
  }
}

extension DocumentDiskVersion {
  init(sidebarData: Data, modified: Date?) {
    self.data = sidebarData
    self.modified = modified
  }
}
