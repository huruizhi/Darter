import AppKit
import UniformTypeIdentifiers
import WebKit

@MainActor
final class EditorViewController: NSViewController, EditorBridgeDelegate,
  NSUserInterfaceValidations, WKNavigationDelegate, WKUIDelegate
{
  private struct PreparedImageDescriptor {
    let descriptor: BridgeImageDescriptor
    let provisionalToken: UUID?
  }

  @MainActor private final class ClipboardImageImport {
    enum Phase { case capture, filePicker, directoryPicker, applying }

    let token = UUID().uuidString
    weak var document: InkoraDocument?
    let epoch: UUID
    let state: BridgeEditorState
    let fileURL: URL?
    weak var window: NSWindow?
    let hadWindow: Bool
    weak var responder: NSResponder?
    weak var sheet: NSWindow?
    var switchedWindow = false
    var approved = false
    var phase = Phase.capture

    init(document: InkoraDocument, epoch: UUID, state: BridgeEditorState, window: NSWindow?) {
      self.document = document
      self.epoch = epoch
      self.state = state
      self.fileURL = document.fileURL
      self.window = window
      self.hadWindow = window != nil
      self.responder = window?.firstResponder
    }
  }

  typealias ImageSaveDirectoryAuthorizer = (
    _ documentURL: URL,
    _ role: String,
    _ access: AssetDirectoryAccess,
    _ completion: @escaping (URL?) -> Void
  ) -> Void

  weak var document: InkoraDocument?

  let sidebarDocumentController: NSDocumentController
  private let sidebarWindowPresenter: (NSWindow) -> Void
  private let sidebarFolderPicker: (NSWindow, @escaping (URL?) -> Void) -> Void
  private let sidebarSnapshotRequester:
    ((@escaping (Result<BridgeSnapshot, Error>) -> Void) -> Void)?
  private var sidebarNavigationID = UUID()
  private let sidebarDocumentFactory: ((String) throws -> NSDocument)?
  private let resourceBundle: Bundle
  private let requestTimeout: Duration
  private let diagnostics: BridgeDiagnostics
  private var bridge: EditorBridge?
  private var sidebarBridge: SidebarWorkspaceBridge?
  private var resourceSchemeHandler: EditorResourceSchemeHandler?
  private let assetBroker = DocumentAssetBroker()
  private var assetSchemeHandler: DocumentAssetSchemeHandler?
  private var documentEpoch = UUID()
  private var webView: WKWebView?
  private var editorState: BridgeEditorState?
  private weak var sourceLinkOriginWindow: NSWindow?
  private var editorCommandWindowGeneration = 0
  private var sourceLinkOriginGeneration: Int?
  private var diagnosticRevision: String?
  private var automaticRecoveryAttempts = 0
  private let maximumAutomaticRecoveryAttempts = 1
  private var pendingImageRecoveryDeferred = false
  private var pendingImageRecoveryInFlight = false
  private let imageSaveDirectoryAuthorizer: ImageSaveDirectoryAuthorizer?
  private let clipboardPasteboard: () -> NSPasteboard
  private let imageFilePicker: ((@escaping (URL?) -> Void) -> Void)?
  private let linkOpenCoordinator: LinkOpenCoordinator
  private var pendingLinkFragment: (documentID: String, href: String)?
  private var clipboardImageImport: ClipboardImageImport?

  init(
    document: InkoraDocument,
    resourceBundle: Bundle = .main,
    requestTimeout: Duration = .seconds(5),
    diagnostics: BridgeDiagnostics = BridgeDiagnostics(),
    imageSaveDirectoryAuthorizer: ImageSaveDirectoryAuthorizer? = nil,
    clipboardPasteboard: @escaping () -> NSPasteboard = { .general },
    imageFilePicker: ((@escaping (URL?) -> Void) -> Void)? = nil,
    linkOpenCoordinator: LinkOpenCoordinator = LinkOpenCoordinator(),
    sidebarDocumentController: NSDocumentController = .shared,
    sidebarDocumentFactory: ((String) throws -> NSDocument)? = nil,
    sidebarWindowPresenter: @escaping (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) },
    sidebarSnapshotRequester: ((@escaping (Result<BridgeSnapshot, Error>) -> Void) -> Void)? = nil,
    sidebarFolderPicker: @escaping (NSWindow, @escaping (URL?) -> Void) -> Void = {
      SidebarWorkspaceBridge.chooseDirectory(for: $0, completion: $1)
    }
  ) {
    self.document = document
    self.sidebarDocumentController = sidebarDocumentController
    self.sidebarDocumentFactory = sidebarDocumentFactory
    self.sidebarWindowPresenter = sidebarWindowPresenter
    self.sidebarFolderPicker = sidebarFolderPicker
    self.sidebarSnapshotRequester = sidebarSnapshotRequester
    self.resourceBundle = resourceBundle
    self.requestTimeout = requestTimeout
    self.diagnostics = diagnostics
    self.imageSaveDirectoryAuthorizer = imageSaveDirectoryAuthorizer
    self.clipboardPasteboard = clipboardPasteboard
    self.imageFilePicker = imageFilePicker
    self.linkOpenCoordinator = linkOpenCoordinator
    super.init(nibName: nil, bundle: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(editorWindowDidResignKey(_:)),
      name: NSWindow.didResignKeyNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(clipboardImageWindowDidBecomeKey(_:)),
      name: NSWindow.didBecomeKeyNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(clipboardImageApplicationDidResignActive),
      name: NSApplication.didResignActiveNotification, object: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  override func loadView() {
    // ENC-002: an undecodable document never reaches the web editor; the
    // window shows the reason instead. There is no editable surface and no
    // decoded text, so no mojibake can appear or be saved.
    if let encodingError = document?.encodingError {
      presentEncodingError(encodingError)
      return
    }
    guard let resourceSchemeHandler = EditorResourceSchemeHandler(bundle: resourceBundle) else {
      presentResourceError(message: "The editor resources are missing.")
      return
    }

    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    configuration.mediaTypesRequiringUserActionForPlayback = .all
    configuration.setURLSchemeHandler(
      resourceSchemeHandler,
      forURLScheme: EditorResourceSchemeHandler.scheme
    )
    let assetSchemeHandler = DocumentAssetSchemeHandler(broker: assetBroker)
    configuration.setURLSchemeHandler(
      assetSchemeHandler,
      forURLScheme: DocumentAssetSchemeHandler.scheme
    )

    let bridge = EditorBridge(
      delegate: self,
      requestTimeout: requestTimeout,
      diagnostics: diagnostics
    )
    configuration.userContentController.add(bridge, name: "darter")
    configuration.userContentController.add(bridge, name: "darterOpenLink")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterFormulaCopy")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterSourceLink")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterInlineMath")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterClipboardLink")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterTableInsertion")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterTableInsertionCommit")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterTableCommand")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterFootnoteCommand")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterHeadingStep")
    configuration.userContentController.addScriptMessageHandler(
      bridge, contentWorld: .page, name: "darterClipboardImage")
    let sidebarBridge = SidebarWorkspaceBridge(
      current: { [weak self] in
        guard let document = self?.document else { return nil }
        return SidebarWorkspaceBridge.Context(
          documentID: document.bridgeDocumentID, revision: document.bridgeRevision,
          fileURL: document.fileURL)
      },
      chooseFolder: { [weak self] completion in
        guard let self, let window = self.view.window else {
          completion(nil)
          return
        }
        self.sidebarFolderPicker(window, completion)
      },
      mayOpen: { [weak self] binding, completion in
        self?.bridge?.requestState { result in
          guard case .success(let state) = result,
            state.documentID == binding.documentID, state.revision == binding.revision,
            state.availableCommands?.contains(.find) == true
          else {
            completion(false)
            return
          }
          completion(true)
        }
      },
      openFile: { _, _, completion in completion(SidebarCatalogError.unavailable) },
      openVerifiedFile: { [weak self] file, access, completion in
        guard let self else {
          completion(EditorBridgeError.editorUnavailable)
          return
        }
        self.navigateSidebarFile(file, access: access, completion: completion)
      },
      didChooseFolder: { [weak self] access in self?.document?.sidebarFolderAccess = access })
    sidebarBridge.useFolder(document?.sidebarFolderAccess)
    configuration.userContentController.add(sidebarBridge, name: "darterSidebar")

    let webView = InkoraWebView(frame: .zero, configuration: configuration)
    let contextMenu = EditorContextMenu(
      currentEpoch: { [weak self] snapshot in
        guard let self, self.ownsEditorCommandFocus,
          self.bridge?.matchesContextMenuLoad(snapshot) == true
        else { return nil }
        return self.documentEpoch
      },
      canWrite: { [weak self] in self?.document?.canEditOriginalNow() == true },
      pasteboard: clipboardPasteboard,
      openLink: { [weak self] href, snapshot in
        self?.openLink(href, fromPreview: snapshot.previewLink == true)
      },
      performCommand: { [weak self] command, snapshot, isCurrent in
        self?.performEditorCommand(command, contextMenuOrigin: snapshot, isCurrent: isCurrent)
      })
    configuration.userContentController.add(contextMenu, name: "darterContextMenu")
    webView.editorContextMenu = contextMenu
    webView.imageFileHandler = { [weak self] url in self?.beginImageImport(fileURL: url) }
    webView.bitmapPNGHandler = { [weak self] data in self?.beginPastedImageImport(data) }
    webView.sourceShortcut = { [weak self] command in
      guard let self, self.isSourceShortcutCommand(command, in: self.editorState?.viewMode),
        self.editorState?.sourceShortcutBinding != nil, self.hasWritableDocument,
        self.ownsEditorCommandFocus,
        !(command.isSourceInlineFormat || command.isSourceBlockFormat)
          || self.webView?.inputContext?.client.hasMarkedText() != true
      else { return false }
      self.performEditorCommand(command, sourceShortcut: true)
      return true
    }
    webView.visualBoundFormatShortcut = { [weak self] command in
      guard let self, self.ownsEditorCommandFocus, self.editorState?.viewMode == .visual else {
        return false
      }
      self.performEditorCommand(command)
      return true
    }
    webView.setAccessibilityIdentifier("MarkdownEditor")
    webView.setAccessibilityLabel("Markdown document content")
    webView.navigationDelegate = self
    webView.uiDelegate = self
    bridge.attach(webView: webView)
    sidebarBridge.attach(webView)
    if let document {
      documentEpoch = assetBroker.beginDocument(documentID: document.bridgeDocumentID)
      bridge.loadDocument(
        documentID: document.bridgeDocumentID,
        revision: document.bridgeRevision,
        text: document.text, blockMathEditingAllowed: hasWritableDocument
      )
    }

    self.bridge = bridge
    self.sidebarBridge = sidebarBridge
    self.resourceSchemeHandler = resourceSchemeHandler
    self.assetSchemeHandler = assetSchemeHandler
    self.webView = webView
    presentEditor(webView)

    document?.configureImageSavePreparer { [weak self] targetURL, snapshot, completion in
      self?.prepareImagesForSave(to: targetURL, snapshot: snapshot, completion: completion)
        ?? completion(.failure(EditorBridgeError.editorUnavailable))
    }

    loadEditor(into: webView)
  }

  func requestText(completion: @escaping (Result<String, Error>) -> Void) {
    guard let bridge else {
      completion(.failure(EditorBridgeError.editorUnavailable))
      return
    }
    bridge.requestSnapshot(completion: completion)
  }

  func requestSnapshot(completion: @escaping (Result<BridgeSnapshot, Error>) -> Void) {
    requestSnapshot(forSaveAs: false, completion: completion)
  }

  func requestSaveAsSnapshot(completion: @escaping (Result<BridgeSnapshot, Error>) -> Void) {
    requestSnapshot(forSaveAs: true, completion: completion)
  }

  func readSavedImageOwners(in raw: String, completion: @escaping ([String]?) -> Void) {
    guard let webView else {
      completion(nil)
      return
    }
    var pending: (([String]?) -> Void)? = completion
    let finish: ([String]?) -> Void = { owners in
      let callback = pending
      pending = nil
      callback?(owners)
    }
    webView.callAsyncJavaScript(
      "return window.darter?.confirmedSavedImageOwners(raw) ?? null",
      arguments: ["raw": raw], in: nil, in: .page
    ) { result in
      finish((try? result.get()) as? [String])
    }
    let timeout = requestTimeout
    Task { @MainActor in
      try? await Task.sleep(for: timeout)
      finish(nil)
    }
  }

  func requestSaveAsImageSnapshot(
    ownership: BridgeImageOwnershipProof, rewrites: [BridgeImageRewrite],
    completion: @escaping (Result<BridgeSnapshot, Error>) -> Void
  ) {
    guard let bridge else {
      completion(.failure(EditorBridgeError.editorUnavailable))
      return
    }
    bridge.requestVersionedSnapshot(
      forSaveAs: true, imageOwnership: ownership, imageRewrites: rewrites, completion: completion)
  }

  private func requestSnapshot(
    forSaveAs: Bool, completion: @escaping (Result<BridgeSnapshot, Error>) -> Void
  ) {
    guard let bridge else {
      completion(.failure(EditorBridgeError.editorUnavailable))
      return
    }
    // Resigning the native first responder commits the real macOS IME before
    // the Web runtime drains compositionend and captures its revision.
    // An idle snapshot must not reset WebKit's native selection on focus restore.
    // If the client is unavailable, retain the existing conservative commit path.
    let hasMarkedText = !forSaveAs && (webView?.inputContext?.client.hasMarkedText() ?? true)
    let restoreFocus = hasMarkedText && view.window?.firstResponder?.isKind(of: NSView.self) == true
    if hasMarkedText { view.window?.makeFirstResponder(nil) }
    bridge.requestVersionedSnapshot(forSaveAs: forSaveAs) { [weak self] result in
      if restoreFocus, let self, self.view.window?.attachedSheet == nil {
        self.view.window?.makeFirstResponder(self.webView)
      }
      completion(result)
    }
  }

  func requestRecoverySnapshot(completion: @escaping (Result<BridgeSnapshot, Error>) -> Void) {
    guard let bridge else { return }
    bridge.requestVersionedSnapshot(completion: completion)
  }

  func reloadDocument() {
    sourceLinkOriginGeneration = nil
    pendingLinkFragment = nil
    if let pending = pendingSidebarLocation {
      pendingSidebarLocation = nil
      pending.completion(EditorBridgeError.staleRevision)
    }
    guard let document else { return }
    editorState = nil
    if let encodingError = document.encodingError {
      presentEncodingError(encodingError)
      NSApplication.shared.mainMenu?.update()
      return
    }
    bridge?.loadDocument(
      documentID: document.bridgeDocumentID, revision: document.bridgeRevision, text: document.text,
      blockMathEditingAllowed: hasWritableDocument)
    documentEpoch = assetBroker.beginDocument(documentID: document.bridgeDocumentID)
    if let webView { presentEditor(webView) }
    NSApplication.shared.mainMenu?.update()
  }

  func prepareSidebarImagesForSave(
    to url: URL, snapshot: BridgeSnapshot,
    completion: @escaping (Result<DocumentImageSavePreparation?, Error>) -> Void
  ) {
    prepareImagesForSave(to: url, snapshot: snapshot, completion: completion)
  }

  private var pendingSidebarLocation:
    (id: UUID, documentID: String, from: Int, to: Int, completion: (Error?) -> Void)?

  func publishDocumentPresentation() {
    guard let document, editorState?.documentID == document.bridgeDocumentID,
      bridge?.canPresentDocument == true
    else { return }
    bridge?.updateDocumentEditingAllowed(hasWritableDocument)
    bridge?.presentDocument(title: document.displayName)
    if let fragment = pendingLinkFragment, fragment.documentID == document.bridgeDocumentID,
      bridge?.navigateLinkFragment(
        fragment.href, documentID: fragment.documentID, fromPreview: editorState?.viewMode == .split
      )
        == true
    {
      pendingLinkFragment = nil
    }
    if let location = pendingSidebarLocation, location.documentID == document.bridgeDocumentID {
      pendingSidebarLocation = nil
      guard let bridge else {
        location.completion(EditorBridgeError.editorUnavailable)
        return
      }
      bridge.presentDocument(range: (location.from, location.to), completion: location.completion)
    }
  }

  func navigateLinkFragment(_ href: String) {
    guard let document else { return }
    pendingLinkFragment = (document.bridgeDocumentID, href)
    publishDocumentPresentation()
  }

  private func openLink(_ href: String, fromPreview: Bool = false) {
    guard let document, ownsEditorCommandFocus,
      webView?.inputContext?.client.hasMarkedText() != true
    else { return }
    if href.hasPrefix("#") {
      bridge?.navigateLinkFragment(
        href, documentID: document.bridgeDocumentID, fromPreview: fromPreview)
      return
    }
    let source = document.fileURL
    let epoch = documentEpoch
    linkOpenCoordinator.open(
      href, relativeTo: source, authorizedDirectories: linkDirectories(for: document),
      in: view.window
    ) {
      [weak self, weak document] in
      guard let self, let document else { return false }
      return self.document === document && self.documentEpoch == epoch && document.fileURL == source
    }
  }

  private func linkDirectories(for document: InkoraDocument) -> [URL] {
    var directories = [document.sidebarFolderAccess?.url].compactMap { $0 }
    if let source = document.fileURL {
      for role in ["document-read-directory", "document-directory"] {
        if let directory = document.restoredImageDirectory(role: role, for: source) {
          directories.append(directory)
        }
      }
    }
    return directories
  }

  func navigateSidebarFile(
    _ file: SidebarCatalog.OpenedFile, access: SidebarWorkspaceBridge.FolderAccess,
    completion: @escaping (Error?) -> Void
  ) {
    guard let source = document else {
      completion(EditorBridgeError.editorUnavailable)
      return
    }
    let epoch = documentEpoch
    let navigationID = UUID()
    sidebarNavigationID = navigationID
    source.reviewSidebarNavigation { [weak self, weak source] allowed in
      guard let self, let source, allowed, self.document === source, self.documentEpoch == epoch,
        self.sidebarNavigationID == navigationID
      else {
        completion(CocoaError(.userCancelled))
        return
      }
      let reviewedRevision = source.bridgeRevision
      do {
        let file = try file.revalidatedForNavigation()
        let documents = self.sidebarDocumentController
        let target: InkoraDocument
        if let existing = documents.document(for: file.url) {
          guard let existing = existing as? InkoraDocument else {
            throw SidebarCatalogError.unavailable
          }
          target = existing
        } else {
          guard
            let created = try
              (self.sidebarDocumentFactory?("net.daringfireball.markdown")
              ?? documents.makeUntitledDocument(ofType: "net.daringfireball.markdown"))
              as? InkoraDocument
          else { throw SidebarCatalogError.unavailable }
          try created.readSidebarFile(data: file.data, url: file.url, modified: file.modified)
          target = created
        }
        if file.location != nil,
          let controller = target.windowControllers.first?.window?.contentViewController
            as? EditorViewController
        {
          let requester = controller.sidebarSnapshotRequester ?? controller.requestSnapshot
          requester { [weak self, weak source] result in
            guard let self, let source, self.document === source, self.documentEpoch == epoch,
              source.bridgeRevision == reviewedRevision, self.sidebarNavigationID == navigationID,
              case .success(let snapshot) = result,
              (file.data.starts(with: [0xEF, 0xBB, 0xBF]) ? Data([0xEF, 0xBB, 0xBF]) : Data())
                + Data(snapshot.text.utf8) == file.data
            else {
              completion(SidebarCatalogError.unavailable)
              return
            }
            self.finishSidebarNavigation(
              file, access: access, source: source, target: target, completion: completion)
          }
        } else {
          self.finishSidebarNavigation(
            file, access: access, source: source, target: target, completion: completion)
        }
      } catch { completion(error) }
    }
  }

  private func finishSidebarNavigation(
    _ file: SidebarCatalog.OpenedFile, access: SidebarWorkspaceBridge.FolderAccess,
    source: InkoraDocument, target: InkoraDocument, completion: @escaping (Error?) -> Void
  ) {
    do {
      let file = try file.revalidatedForNavigation()
      let documents = sidebarDocumentController
      target.sidebarFolderAccess = access
      if target !== source, let existing = target.windowControllers.first {
        // Existing document identity and its editing session remain authoritative.
        if let controller = existing.window?.contentViewController as? EditorViewController {
          controller.queueSidebarLocation(file, for: target, completion: completion)
        }
        if let window = existing.window { sidebarWindowPresenter(window) }
        if !(existing.window?.contentViewController is EditorViewController) {
          completion(EditorBridgeError.editorUnavailable)
        }
        return
      }
      if target !== source {
        guard
          let windowController = source.windowControllers.first(where: {
            $0.window?.contentViewController === self
          })
        else {
          completion(SidebarCatalogError.unavailable)
          return
        }
        source.removeWindowController(windowController)
        source.detachSidebarEditor()
        if !documents.documents.contains(where: { $0 === target }) {
          documents.addDocument(target)
        }
        target.addWindowController(windowController)
        self.document = target
        target.attachSidebarEditor(self)
        target.windowControllers.first?.window?.title = target.displayName
        self.reloadDocument()
        source.close()
      }
      self.queueSidebarLocation(file, for: target, completion: completion)
    } catch { completion(error) }
  }

  private func queueSidebarLocation(
    _ file: SidebarCatalog.OpenedFile, for target: InkoraDocument,
    completion: @escaping (Error?) -> Void
  ) {
    guard let location = file.location else {
      completion(nil)
      return
    }
    let bom = file.data.starts(with: [0xEF, 0xBB, 0xBF]) ? 1 : 0
    let pendingID = UUID()
    pendingSidebarLocation = (
      pendingID, target.bridgeDocumentID, location.utf16Location - bom,
      location.utf16Location + location.utf16Length - bom, completion
    )
    publishDocumentPresentation()
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: self?.requestTimeout ?? .seconds(5))
      guard let self, let pending = self.pendingSidebarLocation, pending.id == pendingID else {
        return
      }
      self.pendingSidebarLocation = nil
      pending.completion(EditorBridgeError.requestTimedOut)
    }
  }

  func confirmSaved(_ snapshot: BridgeSnapshot) {
    guard let bridge else { return }
    bridge.confirmSaved(snapshot)
    refreshImageDescriptors(using: snapshot)
    publishDocumentPresentation()
  }

  func confirmFormulaCopy(
    _ snapshot: BridgeSnapshot, adoptWrittenCopy: @escaping () -> Bool,
    completion: @escaping (Bool) -> Void
  ) {
    guard let bridge else {
      completion(false)
      return
    }
    bridge.confirmFormulaCopy(
      snapshot, adoptWrittenCopy: adoptWrittenCopy, completion: completion)
  }

  func canPerformEditorCommand(_ command: BridgeEditorCommand) -> Bool {
    guard let editorState else { return false }
    if command.isFindNavigation, !isViewMenuTarget { return false }
    if command.isSidebarAction,
      !isViewMenuTarget || webView?.inputContext?.client.hasMarkedText() == true
    {
      return false
    }
    if command.requiresTableAuthorization, editorState.tableCommandBinding == nil { return false }
    if isViewLoaded, view.window?.attachedSheet != nil { return false }
    if command == .insertClipboardImage,
      clipboardImageImport != nil || !hasWritableDocument || !ownsEditorCommandFocus
    {
      return false
    }
    let sourceShortcut = isSourceShortcutCommand(command, in: editorState.viewMode)
    if command == .removeLink, !hasWritableDocument {
      return false
    }
    if command == .formatClearInline,
      !hasWritableDocument || webView?.inputContext?.client.hasMarkedText() == true
    {
      return false
    }
    if sourceShortcut, command.isSourceInlineFormat,
      editorState.sourceDraftBinding == nil || webView?.inputContext?.client.hasMarkedText() == true
    {
      return false
    }
    if command.isHeadingStep, webView?.inputContext?.client.hasMarkedText() == true { return false }
    if command.requiresEditorCommandFocus || sourceShortcut || command == .insertTable,
      !ownsEditorCommandFocus
    {
      return false
    }
    if command.requiresWritableInsertion || command.isTableOperation || sourceShortcut
      || command == .insertClipboardLink || command == .insertTable || command.isListFormat
      || command.isHeadingStep,
      !hasWritableDocument
    {
      return false
    }
    switch command {
    case .undo: return editorState.availableCommands?.contains(command) ?? editorState.canUndo
    case .redo: return editorState.availableCommands?.contains(command) ?? editorState.canRedo
    default: return editorState.availableCommands?.contains(command) == true
    }
  }

  private var hasWritableDocument: Bool {
    guard let state = document?.fileState else { return false }
    return state == .current || state == .moved
  }

  private func isSourceShortcutCommand(
    _ command: BridgeEditorCommand, in viewMode: BridgeEditorViewMode?
  ) -> Bool {
    (command.isSourceInlineFormat || command.isSourceBlockFormat || command == .insertLink
      || command == .insertClipboardLink || command == .insertCodeBlock || command == .insertTable)
      && (viewMode == .source || viewMode == .split)
  }

  private var ownsEditorCommandFocus: Bool {
    guard let document, editorState?.documentID == document.bridgeDocumentID,
      let webView
    else { return false }
    // A headless WKWebView follows the web focus check. In an AppKit window,
    // the active document and its WebKit responder must also own native focus.
    guard let window = webView.window else { return true }
    guard window.isKeyWindow, window.attachedSheet == nil,
      let responder = window.firstResponder as? NSView
    else { return false }
    return responder.isDescendant(of: webView)
  }

  func prepareMenuCompositionCancellation(from responder: NSView, clearMarkedText: Bool) {
    guard ownsEditorCommandFocus, let webView,
      webView.window?.firstResponder === responder
    else { return }
    let epoch = documentEpoch
    // Arm restoration on menu open, before AppKit can end the composition.
    webView.evaluateJavaScript("window.darter?.prepareMenuCompositionCancellation()") {
      [weak self, weak responder] prepared, _ in
      guard clearMarkedText, prepared as? Bool == true, let self, let responder,
        self.documentEpoch == epoch,
        self.ownsEditorCommandFocus, self.webView?.window?.firstResponder === responder,
        let context = responder.inputContext
      else { return }
      // AppKit can lose its mark during menu tracking while WebKit still
      // holds preedit. End the WebKit composition without committing it.
      context.client.setMarkedText(
        "", selectedRange: NSRange(location: 0, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
      context.discardMarkedText()
    }
  }

  func refreshEditorCommands(
    verifyFormats: Bool = false, verifyTables: Bool = false, verifyInlineMath: Bool = false,
    verifyMathBlock: Bool = false,
    verifyHorizontalRule: Bool = false, verifySourceLink: Bool = false,
    verifySourceCodeBlock: Bool = false, verifySourceTable: Bool = false,
    verifyMermaid: Bool = false, verifyFootnote: Bool = false,
    completion: @escaping () -> Void = {}
  ) {
    guard let bridge else {
      completion()
      return
    }
    bridge.requestState(
      verifyFormats: verifyFormats, verifyTables: verifyTables, verifyInlineMath: verifyInlineMath,
      verifyMathBlock: verifyMathBlock,
      verifyHorizontalRule: verifyHorizontalRule, verifySourceLink: verifySourceLink,
      verifySourceCodeBlock: verifySourceCodeBlock, verifySourceTable: verifySourceTable,
      verifyMermaid: verifyMermaid, verifyFootnote: verifyFootnote
    ) { _ in
      completion()
    }
  }

  var isViewMenuTarget: Bool {
    guard document != nil, isViewLoaded else { return false }
    // A detached editor remains usable in hostless tests when there is no key window.
    return view.window?.isKeyWindow ?? (NSApplication.shared.keyWindow == nil)
  }

  var canOpenSidebarFolder: Bool {
    isViewLoaded && view.window != nil && canPerformEditorCommand(.showFolderView)
  }

  func openSidebarFolder() {
    guard canOpenSidebarFolder, let window = view.window else { return }
    let epoch = documentEpoch
    let generation = editorCommandWindowGeneration
    bridge?.requestState { [weak self, weak window] result in
      guard let self, let window, self.view.window === window, self.documentEpoch == epoch,
        self.editorCommandWindowGeneration == generation, self.canOpenSidebarFolder,
        case .success(let state) = result,
        state.availableCommands?.contains(.showFolderView) == true
      else { return }
      self.sidebarFolderPicker(window) { [weak self, weak window] url in
        guard let self, let window, self.view.window === window, self.documentEpoch == epoch,
          let url, let document = self.document, let sidebarBridge = self.sidebarBridge
        else { return }
        let access = SidebarWorkspaceBridge.FolderAccess(url)
        document.sidebarFolderAccess = access
        sidebarBridge.useFolder(access)
        sidebarBridge.reconnectAndShowFolder()
      }
    }
  }

  func performEditorCommand(
    _ command: BridgeEditorCommand, sourceShortcut: Bool = false,
    contextMenuOrigin: EditorContextMenuSnapshot? = nil, isCurrent: (() -> Bool)? = nil
  ) {
    guard isCurrent?() != false else { return }
    if command == .insertClipboardImage {
      beginClipboardImageImport()
      return
    }
    if command.isSidebarAction {
      guard canPerformEditorCommand(command) else { return }
      bridge?.executeEditorCommand(
        command,
        isCurrent: { [weak self] in
          self?.canPerformEditorCommand(command) == true && isCurrent?() != false
        })
      return
    }
    if command.isHistory {
      guard canPerformEditorCommand(command) else { return }
      bridge?.executeEditorCommand(command, isCurrent: isCurrent)
      return
    }
    let insertsInlineMath = command == .insertInlineMath
    let originMode = contextMenuOrigin?.viewMode ?? editorState?.viewMode
    let sourceDraftCommand =
      isSourceShortcutCommand(command, in: originMode)
      || ((insertsInlineMath || command == .insertMathBlock || command == .insertMermaid
        || command == .insertFootnote)
        && (contextMenuOrigin?.sourceDraftBinding ?? editorState?.sourceDraftBinding) != nil)
    let clipboardLink = command == .insertClipboardLink
    let removesLink = command == .removeLink
    let clearsInline = command == .formatClearInline
    let sourceInline = sourceDraftCommand && command.isSourceInlineFormat
    let sourceLink = sourceDraftCommand && (command == .insertLink || clipboardLink)
    let sourceCode = sourceDraftCommand && command == .insertCodeBlock
    let sourceTable = sourceDraftCommand && command == .insertTable
    let sourceBlockFormat = sourceDraftCommand && command.isSourceBlockFormat
    // A stale or missing Web observation can reject a shortcut, never move its target.
    let shortcutOrigin = sourceShortcut ? editorState : nil
    if sourceShortcut, shortcutOrigin?.sourceShortcutBinding == nil { return }
    let windowGeneration = editorCommandWindowGeneration
    let insertsTable = command == .insertTable
    let visualBoundFormat = (command.isListFormat || command.isHeadingStep) && !sourceBlockFormat
    let originFileURL = insertsTable || insertsInlineMath ? document?.fileURL : nil
    let needsCommitAuthorization =
      command.requiresTableAuthorization || command == .insertFootnote || visualBoundFormat
      || sourceBlockFormat
    let permissionGeneration = bridge?.documentEditingPermissionGeneration
    let guardsInlineWritePermission = removesLink || sourceInline || clearsInline
    let guardsWindow =
      command.isTableOperation || sourceDraftCommand || command == .insertFootnote || clipboardLink
      || insertsTable || insertsInlineMath || removesLink || clearsInline || visualBoundFormat
    let bindsMenuOrigin =
      command.isTableOperation || command.requiresWritableInsertion
      || (sourceDraftCommand && !sourceShortcut) || clipboardLink
      || ((removesLink || clearsInline) && !sourceShortcut) || visualBoundFormat
    if command.isVisualFormat || bindsMenuOrigin || insertsTable, !ownsEditorCommandFocus { return }
    let menuOrigin = bindsMenuOrigin && contextMenuOrigin == nil ? editorState : nil
    let menuWindow = webView?.window
    let hadMenuWindow = menuWindow != nil
    if let contextMenuOrigin {
      guard ownsEditorCommandFocus, contextMenuOrigin.availableCommands.contains(command) else {
        return
      }
    } else if bindsMenuOrigin {
      guard
        visualBoundFormat
          ? menuOrigin?.viewMode == .visual && document?.canEditOriginalNow() == true
          : canPerformEditorCommand(command),
        menuOrigin?.selectionAnchor != nil, menuOrigin?.selectionHead != nil
      else { return }
    }
    // Cached menu validation is advisory. Revalidate on the same loaded document
    // before opening a panel or sending an action; Web repeats the live guards.
    let epoch = documentEpoch
    bridge?.requestState(
      verifyFormats: (contextMenuOrigin != nil && command.isVisualFormat)
        || visualBoundFormat || clearsInline || sourceBlockFormat
        || (sourceInline && !removesLink),
      verifyTables: command.isTableOperation, verifyInlineMath: insertsInlineMath,
      verifyMathBlock: command == .insertMathBlock,
      verifyHorizontalRule: command == .insertHorizontalRule,
      verifySourceLink: sourceLink || (sourceInline && removesLink),
      verifySourceCodeBlock: sourceCode, verifySourceTable: sourceTable,
      verifyMermaid: command == .insertMermaid, verifyFootnote: command == .insertFootnote
    ) {
      [weak self, weak menuWindow] result in
      guard let self, self.documentEpoch == epoch,
        isCurrent?() != false,
        case .success(let state) = result,
        contextMenuOrigin?.matches(state) != false,
        command.isVisualFormat && !visualBoundFormat && !clearsInline && !sourceBlockFormat
          && !sourceInline && contextMenuOrigin == nil
          ? self.ownsEditorCommandFocus && state.documentID == self.document?.bridgeDocumentID
          : state.availableCommands?.contains(command) == true
            && self.canPerformEditorCommand(command)
      else { return }
      if guardsWindow {
        guard !hadMenuWindow || menuWindow != nil, self.webView?.window === menuWindow,
          self.editorCommandWindowGeneration == windowGeneration
        else { return }
      }
      if insertsTable || guardsInlineWritePermission || insertsInlineMath || sourceBlockFormat,
        self.bridge?.documentEditingPermissionGeneration != permissionGeneration
      {
        return
      }
      if let origin = menuOrigin {
        guard state.documentID == origin.documentID, state.revision == origin.revision,
          state.selectionAnchor == origin.selectionAnchor,
          state.selectionHead == origin.selectionHead
        else { return }
        if command.requiresTableAuthorization,
          state.tableCommandBinding != origin.tableCommandBinding
        {
          return
        }
        if needsCommitAuthorization,
          self.bridge?.documentEditingPermissionGeneration != permissionGeneration
        {
          return
        }
        if command.requiresWritableInsertion || sourceDraftCommand || clipboardLink {
          guard !hadMenuWindow || menuWindow != nil, self.webView?.window === menuWindow,
            state.viewMode == origin.viewMode,
            state.sourceDraftBinding == origin.sourceDraftBinding
          else { return }
        }
        if visualBoundFormat, state.viewMode != .visual { return }
      }
      if command.requiresTableAuthorization, let contextMenuOrigin,
        state.tableCommandBinding != contextMenuOrigin.tableCommandBinding
      {
        return
      }
      if command == .insertLink || clipboardLink || command == .insertCodeBlock
        || command == .insertTable || command.isSourceInlineFormat || command.isSourceBlockFormat
      {
        guard sourceDraftCommand == self.isSourceShortcutCommand(command, in: state.viewMode) else {
          return
        }
      }
      if let origin = shortcutOrigin {
        guard state.documentID == origin.documentID, state.revision == origin.revision,
          state.sourceShortcutBinding == origin.sourceShortcutBinding
        else { return }
      }
      if command == .insertImage {
        self.chooseImage(nil)
      } else if command.bindsSelection || (command == .blockSource && contextMenuOrigin != nil) {
        if sourceDraftCommand {
          guard state.sourceDraftBinding != nil else { return }
        }
        if sourceLink && !clipboardLink {
          self.sourceLinkOriginWindow = menuWindow
          self.sourceLinkOriginGeneration = windowGeneration
        }
        self.bridge?.executeSelectionCommand(
          command, at: state,
          isCurrent: { [weak self, weak menuWindow = menuWindow] in
            guard let self, self.documentEpoch == epoch, isCurrent?() != false else { return false }
            if clipboardLink || (removesLink && !sourceInline) { self.document?.refreshFileState() }
            if guardsWindow || state.sourceDraftBinding != nil,
              hadMenuWindow && menuWindow == nil || self.webView?.window !== menuWindow
            {
              return false
            }
            if guardsWindow, self.editorCommandWindowGeneration != windowGeneration { return false }
            if insertsTable || insertsInlineMath, self.document?.fileURL != originFileURL {
              return false
            }
            if needsCommitAuthorization || guardsInlineWritePermission || insertsInlineMath,
              self.bridge?.documentEditingPermissionGeneration != permissionGeneration
            {
              return false
            }
            if visualBoundFormat || insertsInlineMath || sourceInline || sourceBlockFormat
              || clearsInline,
              self.document?.canEditOriginalNow() != true
            {
              return false
            }
            if sourceInline || sourceBlockFormat || clearsInline || command.isHeadingStep,
              self.webView?.inputContext?.client.hasMarkedText() == true
            {
              return false
            }
            if !insertsTable,
              command.requiresWritableInsertion || command.isTableOperation
                || sourceDraftCommand || clipboardLink || removesLink,
              !self.hasWritableDocument
            {
              return false
            }
            return !(command.requiresEditorCommandFocus || sourceDraftCommand || insertsTable)
              || self.ownsEditorCommandFocus
          })
      } else {
        self.bridge?.executeEditorCommand(command, isCurrent: isCurrent)
      }
    }
  }

  @objc func inkoraUndo(_ sender: Any?) { performEditorCommand(.undo) }
  @objc func inkoraRedo(_ sender: Any?) { performEditorCommand(.redo) }

  @objc func inkoraEditorAction(_ sender: NSMenuItem) {
    guard let name = sender.representedObject as? String,
      let command = BridgeEditorCommand(rawValue: name)
    else { return }
    let guardsWindowGeneration = command.isFindNavigation || command.isSidebarAction
    guard sender.menu is EditorViewMenu || guardsWindowGeneration else {
      performEditorCommand(command)
      return
    }
    guard isViewMenuTarget else { return }
    let window = view.window
    let windowGeneration = editorCommandWindowGeneration
    performEditorCommand(
      command,
      isCurrent: { [weak self] in
        guard let self, self.isViewMenuTarget else { return false }
        return self.view.window === window
          && (!guardsWindowGeneration || self.editorCommandWindowGeneration == windowGeneration)
      })
  }

  func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
    switch item.action {
    case #selector(inkoraUndo(_:)): return canPerformEditorCommand(.undo)
    case #selector(inkoraRedo(_:)): return canPerformEditorCommand(.redo)
    case #selector(inkoraEditorAction(_:)):
      guard let menuItem = item as? NSMenuItem,
        let name = menuItem.representedObject as? String,
        let command = BridgeEditorCommand(rawValue: name)
      else { return false }
      if menuItem.menu is EditorViewMenu, !isViewMenuTarget {
        menuItem.state = .off
        return false
      }
      let state = editorState.flatMap { $0.documentID == document?.bridgeDocumentID ? $0 : nil }
      let checked: Bool? =
        switch command {
        case .visualMode: state?.viewMode == .visual
        case .sourceMode: state?.viewMode == .source
        case .splitMode: state?.viewMode == .split
        case .formatTaskList:
          ownsEditorCommandFocus && hasWritableDocument && state?.taskListActive == true
        case .showOutlineView: state?.sidebar?.expanded == true && state?.sidebar?.view == .outline
        case .showFolderView: state?.sidebar?.expanded == true && state?.sidebar?.view == .files
        case .readingWidth760: state?.readingWidth == 760
        case .readingWidth900: state?.readingWidth == 900
        default:
          EditorCommandMenus.textStyleShortcuts.firstIndex { $0.1 == command }.map { level in
            ownsEditorCommandFocus && hasWritableDocument && state?.sourceHeadingLevel == level
          }
        }
      if let checked { menuItem.state = checked ? .on : .off }
      return canPerformEditorCommand(command)
    default: return true
    }
  }

  func editorBridge(
    _ bridge: EditorBridge, didChangeCommands commands: [BridgeEditorCommand], readingWidth: Int,
    viewMode: BridgeEditorViewMode?, sidebar: BridgeSidebarState?, sourceState: BridgeEditorState?
  ) {
    guard let state = editorState else { return }
    editorState = BridgeEditorState(
      documentID: state.documentID, revision: state.revision,
      dirty: state.dirty, canUndo: state.canUndo, canRedo: state.canRedo,
      selectionAnchor: sourceState?.selectionAnchor ?? state.selectionAnchor,
      selectionHead: sourceState?.selectionHead ?? state.selectionHead,
      availableCommands: commands, readingWidth: readingWidth, viewMode: viewMode,
      taskListActive: sourceState?.taskListActive,
      sourceHeadingLevel: sourceState?.sourceHeadingLevel,
      sidebar: sidebar ?? state.sidebar,
      sourceDraftBinding: sourceState?.sourceDraftBinding,
      sourceLinkBinding: sourceState?.sourceLinkBinding,
      tableCommandBinding: state.tableCommandBinding)
    NSApplication.shared.mainMenu?.update()
  }

  func editorBridgeAllowsSourceLinkConfirmation(_ bridge: EditorBridge) -> Bool {
    sourceLinkOriginGeneration == editorCommandWindowGeneration
      && sourceLinkOriginWindow === webView?.window
      && hasWritableDocument && ownsEditorCommandFocus
  }

  func editorBridgeAllowsTableInsertion(_ bridge: EditorBridge) -> Bool {
    document?.canEditOriginalNow() == true
  }

  func editorBridgeReadClipboardLink(_ bridge: EditorBridge) -> String? {
    guard let items = clipboardPasteboard().pasteboardItems, items.count == 1 else { return nil }
    let item = items[0]
    if item.types.contains(.URL) { return item.string(forType: .URL) }
    guard let text = item.string(forType: .string) else { return nil }
    // A plain-text address list can also parse as one URL path. Keep that
    // ambiguity in manual entry while preserving nested queries and fragments.
    let beforeQueryOrFragment = text.prefix { $0 != "?" && $0 != "#" }
    guard
      beforeQueryOrFragment.range(
        of: "[,;]https?://", options: [.regularExpression, .caseInsensitive]) == nil
    else { return nil }
    return text
  }

  @objc private func editorWindowDidResignKey(_ notification: Notification) {
    if let window = notification.object as? NSWindow, window === webView?.window {
      editorCommandWindowGeneration += 1
      bridge?.updateDocumentEditingAllowed(hasWritableDocument, invalidatingTableCommands: true)
    }
  }

  @objc private func clipboardImageWindowDidBecomeKey(_ notification: Notification) {
    guard let operation = clipboardImageImport, let window = notification.object as? NSWindow,
      window !== operation.window, window !== operation.sheet
    else { return }
    operation.switchedWindow = true
  }

  @objc private func clipboardImageApplicationDidResignActive() {
    clipboardImageImport?.switchedWindow = true
  }

  func editorBridgeDidBecomeReady(_ bridge: EditorBridge) {
    automaticRecoveryAttempts = 0
    if let document, document.opensSidebarFolderWhenReady {
      document.opensSidebarFolderWhenReady = false
      bridge.executeEditorCommand(.showFolderView)
    }
    publishDocumentPresentation()
    refreshEditorCommands()
    refreshImageDescriptors()
  }

  func editorBridge(_ bridge: EditorBridge, didReceiveRecoverableError error: Error) {
    if let bridgeError = error as? EditorBridgeError,
      case .remote(.commandRejected, .notify, _) = bridgeError
    {
      // A rejected history command must not steal focus from an active IME session.
      NSSound.beep()
      return
    }
    guard let window = view.window else { return }
    NSAlert(error: error).beginSheetModal(for: window)
  }

  func editorBridge(_ bridge: EditorBridge, didBecomeUnavailable error: Error) {
    if let pending = pendingSidebarLocation {
      pendingSidebarLocation = nil
      pending.completion(error)
    }
    editorState = nil
    NSApplication.shared.mainMenu?.update()
    presentResourceError(message: error.localizedDescription)
  }

  func editorBridge(_ bridge: EditorBridge, didChangeState state: BridgeEditorState) {
    editorState = state
    captureTestSnapshot(state, bridge: bridge)
    document?.editorDidChangeState(state)
    publishDocumentPresentation()
    NSApplication.shared.mainMenu?.update()
  }

  func editorBridge(_ bridge: EditorBridge, didRequestLinkOpen href: String) {
    guard bridge === self.bridge else { return }
    openLink(href)
  }

  func editorBridge(
    _ bridge: EditorBridge,
    didRequestImageAccess href: String,
    ownership: BridgeImageOwnershipProof
  ) {
    guard let documentURL = document?.fileURL else { return }
    let ownershipEpoch = documentEpoch
    requestDirectoryAuthorization(
      for: documentURL, role: "document-read-directory", access: .readOnly
    ) { [weak self] directory in
      guard let self, let directory else { return }
      guard self.documentEpoch == ownershipEpoch else { return }
      self.sendImageDescriptors(ownership: ownership) {
        let accessed = directory.startAccessingSecurityScopedResource()
        defer { if accessed { directory.stopAccessingSecurityScopedResource() } }
        return [
          self.existingImageDescriptor(
            href: href, documentURL: documentURL, authorizedDirectory: directory)
        ]
      }
    }
  }

  // Explicitly enabled only in the isolated UI application; no production I/O.
  private func captureTestSnapshot(_ state: BridgeEditorState, bridge: EditorBridge) {
    guard Bundle.main.bundleIdentifier == "com.huruizhi.Darter.UITesting",
      let path = ProcessInfo.processInfo.environment["INKORA_MARKDOWN_SNAPSHOT_SOURCE"]
    else { return }
    let identity = "\(state.documentID):\(state.revision)"
    guard diagnosticRevision != identity else { return }
    diagnosticRevision = identity
    bridge.requestVersionedSnapshot { result in
      guard case .success(let snapshot) = result else { return }
      do {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(snapshot.text.utf8).write(to: url, options: .atomic)
      } catch {
        NSLog("INK-024 diagnostic snapshot failed: %@", error.localizedDescription)
      }
    }
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction
  ) async -> WKNavigationActionPolicy {
    guard let url = navigationAction.request.url else {
      return .cancel
    }

    return EditorNavigationPolicy.allows(url) ? .allow : .cancel
  }

  func webView(
    _ webView: WKWebView,
    didStartProvisionalNavigation navigation: WKNavigation!
  ) {
    bridge?.prepareForNavigation()
  }

  func webView(
    _ webView: WKWebView,
    didFail navigation: WKNavigation!,
    withError error: Error
  ) {
    bridge?.becomeUnavailable(error)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    document?.preserveDirtyForEditorRecovery()
    bridge?.webContentProcessDidTerminate()
    if automaticRecoveryAttempts < maximumAutomaticRecoveryAttempts {
      automaticRecoveryAttempts += 1
      recoverEditor()
    }
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    bridge?.becomeUnavailable(error)
  }

  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    nil
  }

  private func loadEditor(into webView: WKWebView) {
    guard let indexURL = URL(string: "\(EditorResourceSchemeHandler.scheme)://app/index.html")
    else {
      presentResourceError(message: "The editor URL is invalid.")
      return
    }
    webView.load(URLRequest(url: indexURL))
  }

  @objc
  func recoverEditor() {
    guard let bridge, let webView else {
      presentResourceError(message: EditorBridgeError.editorUnavailable.localizedDescription)
      return
    }
    bridge.prepareForRecovery()
    presentEditor(webView)
    loadEditor(into: webView)
  }

  @objc
  func convertBareCRToLF(_ sender: Any?) {
    document?.convertBareCRToLF()
  }

  private func presentEditor(_ webView: WKWebView) {
    webView.removeFromSuperview()
    guard document?.isBareCRReadOnly == true else {
      guard let pending = document?.pendingRecoveredImages, !pending.isEmpty else {
        view = webView
        return
      }
      let recovery = PendingImageRecoveryBannerView(
        count: pending.count,
        collapsed: pendingImageRecoveryDeferred,
        target: self,
        confirmAction: #selector(confirmPendingImageRecovery(_:)),
        laterAction: #selector(deferPendingImageRecovery(_:)))
      let stack = NSStackView(views: [recovery, webView])
      stack.orientation = .vertical
      stack.alignment = .width
      stack.spacing = 0
      view = stack
      return
    }
    let message = NSTextField(
      wrappingLabelWithString:
        "含 bare CR 换行，整篇只读。转换会统一为 LF 且不可撤销；保存前原文件不变。")
    message.setAccessibilityIdentifier("BareCRExplanation")
    let button = NSButton(
      title: "转换为 LF 并编辑", target: self,
      action: #selector(convertBareCRToLF(_:)))
    button.keyEquivalent = "l"
    button.keyEquivalentModifierMask = [.command, .option]
    button.setAccessibilityIdentifier("ConvertBareCRToLF")
    button.setAccessibilityHelp("Command-Option-L。转换不可撤销，不会自动保存。")
    let stack = NSStackView(views: [message, button, webView])
    stack.orientation = .vertical
    stack.alignment = .width
    stack.spacing = 8
    view = stack
  }

  @objc
  private func confirmPendingImageRecovery(_ sender: Any?) {
    guard !pendingImageRecoveryInFlight,
      let document,
      let asset = document.pendingRecoveredImages.first
    else { return }
    pendingImageRecoveryInFlight = true
    pendingImageRecoveryDeferred = false
    let handoff = PendingImageRecoveryHandoff(
      document: document, expectedDocumentEpoch: documentEpoch)
    handoff.confirm(
      assetID: asset.id,
      captureIntent: { [weak self, weak document] completion in
        guard let self, let document else {
          completion(.failure(EditorBridgeError.editorUnavailable))
          return
        }
        self.captureImportIntent(document: document, completion: completion)
      },
      apply: { [weak self] asset, intent, completion in
        guard let self else {
          completion(EditorBridgeError.editorUnavailable)
          return
        }
        do {
          guard intent.documentEpoch == self.documentEpoch,
            let anchor = intent.selectionAnchor,
            let head = intent.selectionHead
          else { throw EditorBridgeError.staleRevision }
          let capability = try self.register(asset)
          guard let bridge = self.bridge else { throw EditorBridgeError.editorUnavailable }
          bridge.applyImageImport(
            documentEpoch: self.documentEpoch,
            assetID: asset.id,
            uri: asset.markdownURI,
            alt: "",
            title: nil,
            displayURL: capability.url,
            selectionAnchor: anchor,
            selectionHead: head,
            completion: completion)
        } catch {
          completion(error)
        }
      },
      snapshot: { [weak self] completion in
        guard let bridge = self?.bridge else {
          completion(.failure(EditorBridgeError.editorUnavailable))
          return
        }
        bridge.requestVersionedSnapshot(completion: completion)
      },
      completion: { [weak self] error in
        guard let self else { return }
        self.pendingImageRecoveryInFlight = false
        if let error {
          self.presentImageError(error)
        } else if let webView = self.webView {
          self.refreshImageDescriptors()
          self.presentEditor(webView)
        }
      })
  }

  @objc
  private func deferPendingImageRecovery(_ sender: Any?) {
    pendingImageRecoveryDeferred = true
    if let webView { presentEditor(webView) }
  }

  private func presentResourceError(message: String) {
    let recoveryView = EditorRecoveryView(
      message: message,
      target: self,
      action: #selector(recoverEditor)
    )
    view = recoveryView
  }

  private func presentEncodingError(_ error: InkoraDocumentError) {
    view = EditorEncodingErrorView(error: error)
  }

  @objc
  private func chooseImage(_ sender: Any?) {
    let owner = document
    let epoch = documentEpoch
    let revision = document?.bridgeRevision
    selectImageFile { [weak self] url in
      guard let url, let self, self.document === owner, self.documentEpoch == epoch,
        self.document?.bridgeRevision == revision
      else { return }
      self.beginImageImport(fileURL: url)
    }
  }

  private func selectImageFile(
    for operation: ClipboardImageImport? = nil, completion: @escaping (URL?) -> Void
  ) {
    if let imageFilePicker {
      imageFilePicker(completion)
      return
    }
    guard let window = view.window, window.attachedSheet == nil else {
      completion(nil)
      return
    }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.png, .jpeg, .gif, .webP]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    operation?.sheet = panel
    panel.beginSheetModal(for: window) { response in
      let url = response == .OK ? panel.url : nil
      if operation == nil {
        completion(url)
      } else {
        DispatchQueue.main.async { completion(url) }
      }
    }
  }

  private func beginClipboardImageImport() {
    guard canPerformEditorCommand(.insertClipboardImage), let state = editorState,
      let document, let webView, let anchor = state.selectionAnchor, let head = state.selectionHead
    else { return }
    document.refreshFileState()
    guard hasWritableDocument else { return }
    let operation = ClipboardImageImport(
      document: document, epoch: documentEpoch, state: state, window: webView.window)
    clipboardImageImport = operation
    webView.callAsyncJavaScript(
      "return window.darter?.captureClipboardImageTarget(token, documentID, revision, anchor, head)",
      arguments: [
        "token": operation.token, "documentID": state.documentID,
        "revision": state.revision, "anchor": anchor, "head": head,
      ], in: nil, in: .page
    ) { [weak self] result in
      guard let self else { return }
      guard (try? result.get()) as? Bool == true, self.isClipboardImageCurrent(operation) else {
        self.finishClipboardImage(operation)
        return
      }
      if let source = ClipboardImageSource.read(from: self.clipboardPasteboard()) {
        self.authorizeClipboardImage(source, operation: operation)
        return
      }
      operation.phase = .filePicker
      self.selectImageFile(for: operation) { [weak self] url in
        guard let self, self.clipboardImageImport === operation, operation.phase == .filePicker
        else { return }
        operation.phase = .capture
        self.revalidateClipboardImage(operation) {
          guard let url else {
            self.finishClipboardImage(operation)
            return
          }
          guard let source = ClipboardImageSource.localFile(url) else {
            self.finishClipboardImage(operation)
            self.presentImageError(LocalImageError.unsupportedFormat)
            return
          }
          self.authorizeClipboardImage(source, operation: operation)
        }
      }
    }
  }

  private func isClipboardImageCurrent(_ operation: ClipboardImageImport) -> Bool {
    guard clipboardImageImport === operation, !operation.switchedWindow,
      let owner = operation.document, document === owner, documentEpoch == operation.epoch,
      owner.fileURL == operation.fileURL,
      owner.bridgeRevision == operation.state.revision, editorState?.viewMode == .visual,
      hasWritableDocument, ownsEditorCommandFocus, webView?.window === operation.window
    else { return false }
    return !operation.hadWindow
      || (operation.window != nil && operation.responder != nil
        && operation.window?.firstResponder === operation.responder)
  }

  private func revalidateClipboardImage(
    _ operation: ClipboardImageImport, then proceed: @escaping () -> Void
  ) {
    operation.document?.refreshFileState()
    guard isClipboardImageCurrent(operation), let webView else {
      finishClipboardImage(operation)
      return
    }
    webView.callAsyncJavaScript(
      "return window.darter?.isClipboardImageTargetCurrent(token)",
      arguments: ["token": operation.token], in: nil, in: .page
    ) { [weak self] result in
      guard let self else { return }
      guard (try? result.get()) as? Bool == true, self.isClipboardImageCurrent(operation) else {
        self.finishClipboardImage(operation)
        return
      }
      proceed()
    }
  }

  private func finishClipboardImage(_ operation: ClipboardImageImport) {
    guard clipboardImageImport === operation else { return }
    clipboardImageImport = nil
    webView?.callAsyncJavaScript(
      "window.darter?.finishClipboardImageTarget(token)",
      arguments: ["token": operation.token], in: nil, in: .page, completionHandler: nil)
    NSApplication.shared.mainMenu?.update()
  }

  private func authorizeClipboardImage(
    _ source: LocalImageSession.ImportSource, operation: ClipboardImageImport
  ) {
    let role = "document-directory"
    guard let documentURL = operation.fileURL else {
      applyClipboardImage(source, directory: nil, operation: operation)
      return
    }
    if let directory = restoredDirectory(role: role, for: documentURL) {
      applyClipboardImage(source, directory: directory, operation: operation)
      return
    }
    operation.phase = .directoryPicker
    let receiveDirectory: (URL?) -> Void = { [weak self] directory in
      guard let self, self.clipboardImageImport === operation, operation.phase == .directoryPicker
      else { return }
      operation.phase = .capture
      self.revalidateClipboardImage(operation) {
        guard let directory else {
          self.finishClipboardImage(operation)
          return
        }
        do {
          try operation.document?.rememberImageDirectory(
            directory, for: documentURL, role: role, access: .readWrite)
          self.applyClipboardImage(source, directory: directory, operation: operation)
        } catch {
          self.finishClipboardImage(operation)
          self.presentImageError(error)
        }
      }
    }
    if let imageSaveDirectoryAuthorizer {
      imageSaveDirectoryAuthorizer(documentURL, role, .readWrite, receiveDirectory)
    } else {
      selectImageDirectory(
        for: documentURL, access: .readWrite, operation: operation,
        completion: receiveDirectory)
    }
  }

  private func applyClipboardImage(
    _ source: LocalImageSession.ImportSource, directory: URL?, operation: ClipboardImageImport
  ) {
    operation.document?.refreshFileState()
    guard isClipboardImageCurrent(operation), let owner = operation.document, let bridge,
      let anchor = operation.state.selectionAnchor, let head = operation.state.selectionHead
    else {
      finishClipboardImage(operation)
      return
    }
    operation.phase = .applying
    let accessed = directory?.startAccessingSecurityScopedResource() ?? false
    defer { if accessed { directory?.stopAccessingSecurityScopedResource() } }
    do {
      let session = try owner.localImages()
      let asset = try session.importSource(
        source, documentURL: operation.fileURL, authorizedDirectory: directory,
        importIntent: .init(
          documentID: session.documentID, sessionID: session.sessionID,
          documentEpoch: operation.epoch,
          revision: operation.state.revision, selectionAnchor: anchor, selectionHead: head,
          recoveryState: .requiresConfirmation), rollbackPublicationOnRejection: true)
      let capability: DocumentAssetCapability
      do {
        capability = try register(asset)
      } catch {
        try session.discardUninsertedImage(assetID: asset.id, authorizedDirectory: directory)
        throw error
      }
      let broker = assetBroker
      let settle: (Bool) -> Void = { [weak self] accepted in
        self?.finishClipboardImage(operation)
        do {
          if accepted {
            try session.markInsertionAccepted(assetID: asset.id)
          } else {
            broker.discardCapability(token: capability.token)
            try session.discardUninsertedImage(assetID: asset.id, authorizedDirectory: directory)
          }
        } catch { self?.presentImageError(error) }
      }
      bridge.applyImageImport(
        documentEpoch: operation.epoch, assetID: asset.id, uri: asset.markdownURI, alt: "",
        title: nil,
        displayURL: capability.url, selectionAnchor: anchor, selectionHead: head,
        clipboardTarget: (
          operation.token, operation.state,
          { [weak self] in
            guard let self else { return false }
            operation.document?.refreshFileState()
            return self.isClipboardImageCurrent(operation)
          }, { operation.approved = true }
        )
      ) { [weak webView] error in
        guard error != nil else {
          settle(true)
          return
        }
        if let error = error as? EditorBridgeError, case .remote = error {
          settle(false)
          return
        }
        guard operation.approved, let webView else {
          settle(false)
          return
        }
        // If the acknowledgement was lost after Native approval, ask the same
        // Web page for its receipt before removing bytes the Markdown may own.
        webView.callAsyncJavaScript(
          "return window.darter?.finishClipboardImageTarget(token)",
          arguments: ["token": operation.token], in: nil, in: .page
        ) { result in settle((try? result.get()) as? Bool == true) }
      }
    } catch {
      finishClipboardImage(operation)
      presentImageError(error)
    }
  }

  private func beginImageImport(fileURL: URL) {
    withAuthorizedDocumentDirectory { [weak self] directory in
      guard let self, let document else { return }
      captureImportIntent(document: document) { [weak self, weak document] result in
        guard let self, let document else { return }
        do {
          let asset = try document.importLocalImage(
            fileURL: fileURL, authorizedDirectory: directory, importIntent: result.get())
          presentImportedImage(asset)
        } catch { presentImageError(error) }
      }
    }
  }

  private func beginPastedImageImport(_ data: Data) {
    withAuthorizedDocumentDirectory { [weak self] directory in
      guard let self, let document else { return }
      captureImportIntent(document: document) { [weak self, weak document] result in
        guard let self, let document else { return }
        do {
          let asset = try document.importPastedPNG(
            data, authorizedDirectory: directory, importIntent: result.get())
          presentImportedImage(asset)
        } catch { presentImageError(error) }
      }
    }
  }

  private func captureImportIntent(
    document: InkoraDocument,
    completion: @escaping (Result<LocalImageAsset.ImportIntent, Error>) -> Void
  ) {
    guard let bridge else {
      completion(.failure(EditorBridgeError.editorUnavailable))
      return
    }
    bridge.requestState { [weak self, weak document] result in
      guard let self, let document else { return }
      completion(
        Result {
          let state = try result.get()
          guard state.documentID == document.bridgeDocumentID,
            let anchor = state.selectionAnchor, let head = state.selectionHead
          else { throw EditorBridgeError.staleRevision }
          let session = try document.localImages()
          return LocalImageAsset.ImportIntent(
            documentID: session.documentID,
            sessionID: session.sessionID,
            documentEpoch: documentEpoch,
            revision: state.revision,
            selectionAnchor: anchor,
            selectionHead: head,
            recoveryState: .active)
        })
    }
  }

  private func withAuthorizedDocumentDirectory(
    completion: @escaping (URL?) -> Void
  ) {
    guard let document, let documentURL = document.fileURL else {
      completion(nil)
      return
    }
    if let restored = restoredDirectory(role: "document-directory", for: documentURL) {
      completion(restored)
      return
    }
    requestDirectoryAuthorization(
      for: documentURL, role: "document-directory", access: .readWrite,
      completion: completion)
  }

  private func requestDirectoryAuthorization(
    for documentURL: URL,
    role: String,
    access: AssetDirectoryAccess,
    completion: @escaping (URL?) -> Void
  ) {
    selectImageDirectory(for: documentURL, access: access) { [weak self] url in
      guard let url else {
        completion(nil)
        return
      }
      do {
        try self?.document?.rememberImageDirectory(
          url, for: documentURL, role: role, access: access)
        completion(url)
      } catch {
        self?.presentImageError(error)
        completion(nil)
      }
    }
  }

  private func selectImageDirectory(
    for documentURL: URL, access: AssetDirectoryAccess, operation: ClipboardImageImport? = nil,
    completion: @escaping (URL?) -> Void
  ) {
    guard let window = view.window, window.attachedSheet == nil else {
      completion(nil)
      return
    }
    let panel = NSOpenPanel()
    panel.message =
      access == .readWrite
      ? "请选择 Markdown 所在目录，以写入旁置 .assets 文件夹。"
      : "请选择包含 Markdown 与相对图片的目录；原引用不会改变。"
    panel.prompt = "授权此目录"
    panel.directoryURL = documentURL.deletingLastPathComponent()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    operation?.sheet = panel
    panel.beginSheetModal(for: window) { response in
      let url = response == .OK ? panel.url : nil
      if operation == nil {
        completion(url)
      } else {
        DispatchQueue.main.async { completion(url) }
      }
    }
  }

  private func restoredDirectory(role: String, for documentURL: URL) -> URL? {
    guard let document,
      let directory = document.restoredImageDirectory(role: role, for: documentURL)
    else {
      return nil
    }
    let parent = documentURL.deletingLastPathComponent().standardizedFileURL
    let grant = directory.standardizedFileURL
    guard parent.path == grant.path || parent.path.hasPrefix(grant.path + "/") else {
      return nil
    }
    return directory
  }

  private func presentImportedImage(_ asset: LocalImageAsset) {
    do {
      guard let anchor = asset.importIntent?.selectionAnchor,
        let head = asset.importIntent?.selectionHead
      else { throw LocalImageError.unresolvedMarkdownOwner }
      let capability = try register(asset)
      bridge?.applyImageImport(
        documentEpoch: documentEpoch,
        assetID: asset.id,
        uri: asset.markdownURI,
        alt: "",
        title: nil,
        displayURL: capability.url,
        selectionAnchor: anchor,
        selectionHead: head
      ) { [weak self] error in
        if let error {
          self?.presentImageError(error)
        } else {
          try? self?.document?.localImages().markInsertionAccepted(assetID: asset.id)
        }
      }
    } catch { presentImageError(error) }
  }

  private func register(
    _ asset: LocalImageAsset, provisional: Bool = false
  ) throws -> DocumentAssetCapability {
    guard let document else { throw EditorBridgeError.editorUnavailable }
    let root: URL
    let basePath: String
    let relativePath: String
    if asset.state == .draft || asset.state == .awaitingMarkdown {
      root = asset.storageURL.deletingLastPathComponent()
      basePath = ""
      relativePath = Self.percentEncode(asset.storageURL.lastPathComponent)
    } else if let documentURL = document.fileURL {
      guard
        let authorizedRoot =
          try document.resolveImageDirectory(role: "document-directory", for: documentURL)
          ?? document.resolveImageDirectory(role: "document-read-directory", for: documentURL)
      else { throw LocalImageError.unauthorizedDirectory }
      root = authorizedRoot
      basePath = try Self.relativeEncodedPath(
        from: root, to: documentURL.deletingLastPathComponent())
      relativePath = asset.markdownURI
    } else {
      throw LocalImageError.corruptManifest
    }
    let capability =
      try provisional
      ? assetBroker.provision(
        documentID: document.bridgeDocumentID, epoch: documentEpoch, rootURL: root,
        percentEncodedBasePath: basePath, percentEncodedRelativePath: relativePath,
        sha256: asset.sha256, mimeType: asset.mimeType)
      : assetBroker.register(
        documentID: document.bridgeDocumentID, epoch: documentEpoch, rootURL: root,
        percentEncodedBasePath: basePath, percentEncodedRelativePath: relativePath,
        sha256: asset.sha256, mimeType: asset.mimeType)
    let status =
      provisional
      ? assetBroker.validateProvisional(token: capability.token).status
      : assetBroker.read(token: capability.token).status
    guard status == .ready else {
      assetBroker.discardCapability(token: capability.token)
      throw LocalImageError.unauthorizedDirectory
    }
    return capability
  }

  func refreshImageDescriptors() {
    bridge?.requestVersionedSnapshot(imageDescriptorsOnly: true) { [weak self] result in
      guard let self, case .success(let snapshot) = result else { return }
      self.refreshImageDescriptors(using: snapshot)
    }
  }

  private func refreshImageDescriptors(using snapshot: BridgeSnapshot) {
    guard let ownership = try? snapshot.requireImageOwnership() else { return }
    sendImageDescriptors(ownership: ownership) { [weak self] in
      guard let self, let document = self.document,
        let session = try? document.localImages()
      else { return [] }
      return self.preparedImageDescriptors(
        document: document, session: session, ownership: ownership)
    } completion: { [weak self] success in
      guard success, let self, let session = try? self.document?.localImages() else { return }
      let owners = Set(ownership.imageURIs)
      for asset in session.assets where asset.insertion == .pending {
        if asset.recoveryDisposition != nil
          || asset.importIntent?.recoveryState == .requiresConfirmation
        {
          continue
        } else if owners.contains(asset.markdownURI) {
          try? session.markInsertionAccepted(assetID: asset.id)
        } else if !session.wasRestored,
          let intent = asset.importIntent,
          intent.documentID == session.documentID,
          intent.sessionID == session.sessionID,
          intent.documentEpoch == self.documentEpoch,
          intent.revision == self.editorState?.revision,
          intent.recoveryState == .active
        {
          self.presentImportedImage(asset)
        } else {
          try? session.requireInsertionConfirmation(assetID: asset.id)
        }
      }
    }
  }

  private func preparedImageDescriptors(
    document: InkoraDocument,
    session: LocalImageSession,
    ownership: BridgeImageOwnershipProof
  ) -> [PreparedImageDescriptor] {
    let owners = Set(ownership.imageURIs)
    var descriptors = session.assets.filter { owners.contains($0.markdownURI) }.map {
      asset -> PreparedImageDescriptor in
      do {
        let capability = try register(asset, provisional: true)
        return PreparedImageDescriptor(
          descriptor: BridgeImageDescriptor(
            href: asset.markdownURI, status: .ready,
            displayURL: capability.url.absoluteString, message: nil),
          provisionalToken: capability.token)
      } catch LocalImageError.unauthorizedDirectory {
        return PreparedImageDescriptor(
          descriptor: BridgeImageDescriptor(
            href: asset.markdownURI, status: .denied, displayURL: nil,
            message: LocalImageError.unauthorizedDirectory.localizedDescription),
          provisionalToken: nil)
      } catch {
        return PreparedImageDescriptor(
          descriptor: BridgeImageDescriptor(
            href: asset.markdownURI, status: .error, displayURL: nil,
            message: error.localizedDescription), provisionalToken: nil)
      }
    }
    var known = Set(descriptors.map(\.descriptor.href))
    if let documentURL = document.fileURL {
      let grant =
        document.restoredImageDirectory(role: "document-directory", for: documentURL)
        ?? document.restoredImageDirectory(role: "document-read-directory", for: documentURL)
      guard let grant else {
        for href in LocalImageMigrationCoordinator.localImageURIs(in: ownership.imageURIs)
        where known.insert(href).inserted {
          descriptors.append(
            PreparedImageDescriptor(
              descriptor: BridgeImageDescriptor(
                href: href, status: .denied, displayURL: nil,
                message: LocalImageError.unauthorizedDirectory.localizedDescription),
              provisionalToken: nil))
        }
        return descriptors
      }
      let accessed = grant.startAccessingSecurityScopedResource()
      defer { if accessed { grant.stopAccessingSecurityScopedResource() } }
      for href in LocalImageMigrationCoordinator.localImageURIs(in: ownership.imageURIs)
      where known.insert(href).inserted {
        descriptors.append(
          existingImageDescriptor(
            href: href, documentURL: documentURL, authorizedDirectory: grant))
      }
    }
    return descriptors
  }

  private func existingImageDescriptor(
    href: String,
    documentURL: URL,
    authorizedDirectory: URL
  ) -> PreparedImageDescriptor {
    guard let document else {
      return PreparedImageDescriptor(
        descriptor: BridgeImageDescriptor(
          href: href, status: .error, displayURL: nil,
          message: EditorBridgeError.editorUnavailable.localizedDescription),
        provisionalToken: nil)
    }
    do {
      let imageURL = try LocalImageMigrationCoordinator.resolveExistingImage(
        uri: href, documentURL: documentURL, authorizedDirectory: authorizedDirectory)
      let inspection = try LocalImageSession.inspectExternalFile(imageURL)
      guard
        let relativePath = LocalImageMigrationCoordinator.percentEncodedFilePath(
          forLocalImageURI: href)
      else { throw LocalImageError.unsafePath }
      let basePath = try Self.relativeEncodedPath(
        from: authorizedDirectory, to: documentURL.deletingLastPathComponent())
      let capability = try assetBroker.provision(
        documentID: document.bridgeDocumentID, epoch: documentEpoch,
        rootURL: authorizedDirectory, percentEncodedBasePath: basePath,
        percentEncodedRelativePath: relativePath, sha256: inspection.sha256,
        mimeType: inspection.mimeType)
      guard assetBroker.validateProvisional(token: capability.token).status == .ready else {
        assetBroker.discardProvisional(tokens: [capability.token])
        throw LocalImageError.unauthorizedDirectory
      }
      return PreparedImageDescriptor(
        descriptor: BridgeImageDescriptor(
          href: href, status: .ready, displayURL: capability.url.absoluteString,
          message: nil), provisionalToken: capability.token)
    } catch let error as LocalImageError {
      let status: BridgeImageStatus
      switch error {
      case .unauthorizedDirectory: status = .denied
      case .unsupportedFormat: status = .unsupported
      case .invalidSource: status = .missing
      default: status = .error
      }
      return PreparedImageDescriptor(
        descriptor: BridgeImageDescriptor(
          href: href, status: status, displayURL: nil,
          message: error.localizedDescription), provisionalToken: nil)
    } catch {
      return PreparedImageDescriptor(
        descriptor: BridgeImageDescriptor(
          href: href, status: .error, displayURL: nil,
          message: error.localizedDescription), provisionalToken: nil)
    }
  }

  private func sendImageDescriptors(
    ownership: BridgeImageOwnershipProof,
    prepare: @escaping () -> [PreparedImageDescriptor],
    completion: @escaping (Bool) -> Void = { _ in }
  ) {
    guard let bridge else {
      completion(false)
      return
    }
    let expectedEpoch = documentEpoch
    bridge.requestVersionedSnapshot(imageDescriptorsOnly: true) { [weak self, weak bridge] result in
      guard let self, let bridge, self.documentEpoch == expectedEpoch,
        case .success(let snapshot) = result,
        let currentOwnership = try? snapshot.requireImageOwnership(),
        currentOwnership == ownership
      else {
        completion(false)
        return
      }
      var prepared: [PreparedImageDescriptor] = []
      bridge.setImageDescriptors(
        documentEpoch: expectedEpoch, ownership: ownership,
        makeDescriptors: {
          prepared = prepare()
          return prepared.map(\.descriptor)
        }
      ) { [weak self] error in
        guard let self else {
          completion(false)
          return
        }
        let tokens = prepared.compactMap(\.provisionalToken)
        guard error == nil else {
          self.assetBroker.discardProvisional(tokens: tokens)
          completion(false)
          return
        }
        do {
          try self.assetBroker.commitProvisional(tokens: tokens)
          completion(true)
        } catch {
          self.assetBroker.discardProvisional(tokens: tokens)
          completion(false)
        }
      }
    }
  }

  func prepareImagesForSave(
    to targetURL: URL,
    snapshot: BridgeSnapshot,
    completion: @escaping (Result<DocumentImageSavePreparation?, Error>) -> Void
  ) {
    guard let document else {
      completion(.success(nil))
      return
    }
    let ownership: BridgeImageOwnershipProof
    do {
      ownership = try snapshot.requireAcceptedImageOwnership()
    } catch {
      completion(.failure(error))
      return
    }
    if ownership.imageURIs.isEmpty {
      completion(.success(nil))
      return
    }
    let localOwners = LocalImageMigrationCoordinator.localImageURIs(in: ownership.imageURIs)
    let hasDraftOwner = ownership.imageURIs.contains(where: LocalImageAsset.isDraftURI)
    if localOwners.isEmpty && !hasDraftOwner {
      completion(.success(nil))
      return
    }
    let session: LocalImageSession
    do {
      session = try document.localImages()
      if hasDraftOwner { try session.requireConfirmedDraftImages(in: ownership.imageURIs) }
    } catch {
      completion(.failure(error))
      return
    }
    let ownershipEpoch = documentEpoch
    let needsMigration =
      (document.fileURL.map {
        $0.standardizedFileURL != targetURL.standardizedFileURL
      } ?? false)
      && !localOwners.isEmpty
    guard hasDraftOwner || needsMigration else {
      completion(.success(nil))
      return
    }
    let receiveTarget: (URL?) -> Void = { [weak self] directory in
      guard let self else { return }
      guard self.documentEpoch == ownershipEpoch else {
        completion(.failure(EditorBridgeError.staleRevision))
        return
      }
      guard let directory else {
        completion(.failure(CocoaError(.userCancelled)))
        return
      }
      let finish: (URL?) -> Void = { [weak self] sourceDirectory in
        guard let self else { return }
        guard self.documentEpoch == ownershipEpoch else {
          completion(.failure(EditorBridgeError.staleRevision))
          return
        }
        guard let bridge = self.bridge else {
          completion(.failure(EditorBridgeError.editorUnavailable))
          return
        }
        bridge.requestVersionedSnapshot(forSaveAs: snapshot.blockMathSaveAsReceipt != nil) {
          [weak self, weak bridge] result in
          guard let self, let bridge, self.documentEpoch == ownershipEpoch else {
            completion(.failure(EditorBridgeError.staleRevision))
            return
          }
          do {
            let currentSnapshot = try result.get()
            guard try currentSnapshot.requireAcceptedImageOwnership() == ownership,
              snapshot.blockMathSaveAsReceipt == nil || currentSnapshot == snapshot
            else {
              throw EditorBridgeError.staleRevision
            }
            let plan = try document.prepareLocalImagesForSave(
              documentURL: targetURL, authorizedDirectory: directory,
              snapshot: currentSnapshot)
            var preparation = DocumentImageSavePreparation(
              managedPlan: plan,
              sourceAuthorizedDirectory: sourceDirectory,
              targetAuthorizedDirectory: directory)
            guard let plan else {
              completion(.success(preparation))
              return
            }
            let assetsByURI = Dictionary(
              uniqueKeysWithValues: session.assets.map { ($0.markdownURI, $0) })
            let rewrites = try plan.rewrites.map { source, target -> BridgeImageRewrite in
              guard let asset = assetsByURI[source] else {
                throw LocalImageError.corruptManifest
              }
              return BridgeImageRewrite(
                assetID: asset.id.uuidString.lowercased(), from: source, to: target)
            }
            if rewrites.isEmpty {
              completion(.success(preparation))
              return
            }
            if snapshot.blockMathSaveAsReceipt != nil {
              preparation.mathSaveRewrites = rewrites
              completion(.success(preparation))
              return
            }
            bridge.prepareImageSave(
              documentEpoch: ownershipEpoch, ownership: ownership, rewrites: rewrites
            ) { error in
              if let error {
                completion(.failure(error))
              } else {
                completion(.success(preparation))
              }
            }
          } catch { completion(.failure(error)) }
        }
      }
      if needsMigration, let sourceURL = document.fileURL {
        if let restored = restoredDirectory(role: "save-as-source", for: sourceURL) {
          finish(restored)
          return
        }
        authorizeImageSaveDirectory(
          for: sourceURL, role: "save-as-source", access: .readOnly
        ) { sourceDirectory in
          guard let sourceDirectory else {
            completion(.failure(CocoaError(.userCancelled)))
            return
          }
          finish(sourceDirectory)
        }
      } else {
        finish(nil)
      }
    }
    if let restored = restoredDirectory(role: "document-directory", for: targetURL) {
      receiveTarget(restored)
    } else {
      authorizeImageSaveDirectory(
        for: targetURL, role: "document-directory", access: .readWrite,
        completion: receiveTarget)
    }
  }

  private func authorizeImageSaveDirectory(
    for documentURL: URL,
    role: String,
    access: AssetDirectoryAccess,
    completion: @escaping (URL?) -> Void
  ) {
    if let imageSaveDirectoryAuthorizer {
      imageSaveDirectoryAuthorizer(documentURL, role, access, completion)
    } else {
      requestDirectoryAuthorization(
        for: documentURL, role: role, access: access, completion: completion)
    }
  }

  private func presentImageError(_ error: Error) {
    guard let window = view.window else { return }
    NSAlert(error: error).beginSheetModal(for: window)
  }

  private static func percentEncode(_ value: String) -> String {
    value.utf8.map { byte in
      switch byte {
      case 65...90, 97...122, 48...57, 45, 46, 95, 126:
        String(UnicodeScalar(byte))
      default:
        String(format: "%%%02X", byte)
      }
    }.joined()
  }

  private static func relativeEncodedPath(from root: URL, to directory: URL) throws -> String {
    let root = root.standardizedFileURL
    let directory = directory.standardizedFileURL
    guard directory.path == root.path || directory.path.hasPrefix(root.path + "/") else {
      throw LocalImageError.unauthorizedDirectory
    }
    return directory.pathComponents.dropFirst(root.pathComponents.count)
      .map(percentEncode).joined(separator: "/")
  }
}

@MainActor
enum InkoraPastePayload {
  case ordinary
  case file(URL)
  case bitmapPNG(Data)
  case none
}

@MainActor
final class InkoraWebView: WKWebView {
  let titlebarDragSurface = WindowTitlebarDragSurface(frame: .zero)
  var editorContextMenu: EditorContextMenu?
  var imageFileHandler: ((URL) -> Void)?
  var bitmapPNGHandler: ((Data) -> Void)?
  var sourceShortcut: ((BridgeEditorCommand) -> Bool)?
  var visualBoundFormatShortcut: ((BridgeEditorCommand) -> Bool)?
  var pastePayloadProvider: @MainActor () -> InkoraPastePayload =
    InkoraWebView.systemPastePayload

  override init(frame: CGRect, configuration: WKWebViewConfiguration) {
    super.init(frame: frame, configuration: configuration)
    registerForDraggedTypes([.fileURL])
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: WindowTitlebarDragSurface.layoutScript,
        injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    titlebarDragSurface.frame = bounds
    titlebarDragSurface.autoresizingMask = [.width, .height]
    addSubview(titlebarDragSurface)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
    super.willOpenMenu(menu, with: event)
    if let editorContextMenu {
      editorContextMenu.populate(menu, event: event, in: self)
    } else {
      menu.removeAllItems()
    }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    if let dragSurface = titlebarDragSurface.hitTest(convert(point, from: superview)) {
      return dragSurface
    }
    return super.hitTest(point)
  }

  override func setFrameSize(_ newSize: NSSize) {
    if newSize != frame.size { titlebarDragSurface.clear() }
    super.setFrameSize(newSize)
  }

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
    Self.fileURLs(from: sender.draggingPasteboard).isEmpty ? super.draggingEntered(sender) : .copy
  }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    let urls = Self.fileURLs(from: sender.draggingPasteboard)
    guard !urls.isEmpty else { return super.performDragOperation(sender) }
    for url in urls { imageFileHandler?(url) }
    return true
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let key = event.charactersIgnoringModifiers?.lowercased()
    let inlineShortcuts =
      EditorCommandMenus.inlineFormatShortcuts + [EditorCommandMenus.removeLinkShortcut]
    if let shortcut = inlineShortcuts.first(where: {
      $0.2.lowercased() == key && $0.3 == modifiers
    }), sourceShortcut?(shortcut.1) == true {
      return true
    }
    let blockShortcuts =
      EditorCommandMenus.textStyleShortcuts + EditorCommandMenus.headingStepShortcuts
      + EditorCommandMenus.containerFormatShortcuts
    if let shortcut = blockShortcuts.first(where: {
      $0.3 == modifiers && ($0.2 == key || (modifiers.contains(.shift) && $0.2 == event.characters))
    }), sourceShortcut?(shortcut.1) == true {
      return true
    }
    let visualBoundShortcuts =
      EditorCommandMenus.listFormatShortcuts + EditorCommandMenus.headingStepShortcuts
    if let shortcut = visualBoundShortcuts.first(where: {
      $0.2 == key && $0.3 == modifiers
    }),
      visualBoundFormatShortcut?(shortcut.1) == true
    {
      return true
    }
    if modifiers == [.command, .option], key == "c", sourceShortcut?(.insertCodeBlock) == true {
      return true
    }
    if modifiers == [.command, .option], key == "t", sourceShortcut?(.insertTable) == true {
      return true
    }
    guard modifiers == .command
    else { return super.performKeyEquivalent(with: event) }
    if key == "k", sourceShortcut?(.insertLink) == true { return true }
    guard key == "v" else { return super.performKeyEquivalent(with: event) }
    switch pastePayloadProvider() {
    case .ordinary, .none:
      return super.performKeyEquivalent(with: event)
    case .file(let url):
      imageFileHandler?(url)
      return true
    case .bitmapPNG(let png):
      bitmapPNGHandler?(png)
      return true
    }
  }

  private static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
    (pasteboard.readObjects(
      forClasses: [NSURL.self],
      options: [
        .urlReadingFileURLsOnly: true
      ]) as? [URL]) ?? []
  }

  private static func systemPastePayload() -> InkoraPastePayload {
    let pasteboard = NSPasteboard.general
    if pasteboard.string(forType: .string) != nil { return .ordinary }
    if let url = fileURLs(from: pasteboard).first { return .file(url) }
    if let image = NSImage(pasteboard: pasteboard),
      let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:])
    {
      return .bitmapPNG(png)
    }
    return .none
  }
}

/// Read-only explanation surface for documents opened in the ENC-002
/// encoding-error state: reason, suggestion, and no editing affordances.
@MainActor
final class EditorEncodingErrorView: NSView {
  init(error: InkoraDocumentError) {
    let titleLabel = NSTextField(labelWithString: error.errorDescription ?? "")
    let reasonLabel = NSTextField(labelWithString: error.failureReason ?? "")
    let suggestionLabel = NSTextField(labelWithString: error.recoverySuggestion ?? "")
    super.init(frame: .zero)
    setAccessibilityIdentifier("EncodingError")

    for (label, identifier) in [
      (titleLabel, "EncodingErrorTitle"), (reasonLabel, "EncodingErrorReason"),
      (suggestionLabel, "EncodingErrorSuggestion"),
    ] {
      label.alignment = .center
      label.maximumNumberOfLines = 0
      label.lineBreakMode = .byWordWrapping
      label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      label.setAccessibilityIdentifier(identifier)
      label.setAccessibilityValue(label.stringValue)
    }

    let stack = NSStackView(views: [titleLabel, reasonLabel, suggestionLabel])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
      stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }
}

@MainActor
final class PendingImageRecoveryBannerView: NSView {
  init(
    count: Int,
    collapsed: Bool,
    target: AnyObject,
    confirmAction: Selector,
    laterAction: Selector
  ) {
    super.init(frame: .zero)
    setAccessibilityIdentifier("PendingImageRecoveryBanner")
    let confirm = NSButton(
      title: collapsed ? "继续恢复图片（\(count)）" : "按当前光标插入下一张",
      target: target,
      action: confirmAction)
    confirm.keyEquivalent = "i"
    confirm.keyEquivalentModifierMask = [.command, .option]
    confirm.setAccessibilityIdentifier("ConfirmPendingImageRecovery")
    confirm.setAccessibilityHelp("重新读取当前光标后插入；不会使用崩溃前的旧选区。")

    let arranged: [NSView]
    if collapsed {
      arranged = [confirm]
    } else {
      let message = NSTextField(
        wrappingLabelWithString:
          "已验证 \(count) 个待恢复图片。确认后将重新读取当前光标，再插入下一张；旧选区不会自动重放。")
      message.setAccessibilityIdentifier("PendingImageRecoveryExplanation")
      let later = NSButton(title: "稍后", target: target, action: laterAction)
      later.keyEquivalent = "l"
      later.keyEquivalentModifierMask = [.command, .option]
      later.setAccessibilityIdentifier("DeferPendingImageRecovery")
      later.setAccessibilityHelp("收起提示；仍可在文档顶部继续恢复。")
      arranged = [message, confirm, later]
    }
    let stack = NSStackView(views: arranged)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }
}

@MainActor
final class EditorRecoveryView: NSView {
  let messageLabel: NSTextField
  let retryButton: NSButton

  init(message: String, target: AnyObject, action: Selector) {
    messageLabel = NSTextField(
      labelWithString: "Darter could not load the editor: \(message)"
    )
    retryButton = NSButton(title: "Reload Editor", target: target, action: action)
    super.init(frame: .zero)
    retryButton.setAccessibilityIdentifier("ReloadEditorButton")
    retryButton.setAccessibilityRole(.button)
    setAccessibilityIdentifier("EditorRecovery")

    messageLabel.alignment = .center
    messageLabel.maximumNumberOfLines = 0
    messageLabel.lineBreakMode = .byWordWrapping
    messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    messageLabel.setAccessibilityIdentifier("EditorRecoveryMessage")
    messageLabel.setAccessibilityValue(messageLabel.stringValue)

    let stack = NSStackView(views: [messageLabel, retryButton])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
      messageLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }
}

@MainActor
enum EditorNavigationPolicy {
  static func allows(_ url: URL) -> Bool {
    return url.scheme == EditorResourceSchemeHandler.scheme && url.host == "app"
      && url.user == nil && url.password == nil && url.port == nil
  }
}
