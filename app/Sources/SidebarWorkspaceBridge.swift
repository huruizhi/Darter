import AppKit
import WebKit

/// UI-only messages stay separate from the document save/history protocol.
@MainActor
final class SidebarWorkspaceBridge: NSObject, WKScriptMessageHandler {
  struct Context: Equatable {
    let documentID: String
    let revision: Int
    let fileURL: URL?

    init(documentID: String, revision: Int, fileURL: URL? = nil) {
      self.documentID = documentID
      self.revision = revision
      self.fileURL = fileURL
    }
  }

  private struct Request: Decodable {
    enum Action: String, Decodable {
      case ready, chooseFolder, refresh, search, open, cancelSearch, contextMenu
    }
    let action: Action
    let requestID: String
    let documentID: String
    let revision: Int
    var contextID: String?
    let catalogID: String?
    let fileID: String?
    let hitID: String?
    let targetSearchRequestID: String?
    let targetOpenRequestID: String?
    let query: String?
    let options: SidebarSearchOptions?
    let targetKind: SidebarCatalog.MenuTarget.Kind?
    let folderRelativePath: String?
    let clientX: Double?
    let clientY: Double?
  }

  private struct CatalogReply: Encodable {
    let id: String
    let rootName: String
    let files: [SidebarFile]
    let folders: [String]
    let incomplete: Bool
    let skippedFiles: Int
  }

  private struct Reply: Encodable {
    let requestID: String
    let documentID: String
    let contextID: String
    let kind: String
    var catalog: CatalogReply?
    var result: SidebarSearchResult?
    var query: String?
    var message: String?
    var catalogID: String?
    var cancelledSearch: Bool?
    var cancelledOpen: Bool?
    var folderAuthorized: Bool?
  }

  final class FolderAccess: @unchecked Sendable {
    let url: URL
    let identity: SidebarCatalog.RootIdentity?
    private let active: Bool
    private let stopAccess: @Sendable (URL) -> Void
    init(
      _ url: URL,
      startAccess: @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
      stopAccess: @escaping @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    ) {
      self.url = url
      self.stopAccess = stopAccess
      active = startAccess(url)
      identity = try? SidebarCatalog.rootIdentity(folder: url)
    }
    deinit { if active { stopAccess(url) } }
  }

  private let replySink: ((String) -> Void)?
  private let current: () -> Context?
  private let chooseFolder: (@escaping (URL?) -> Void) -> Void
  private let didChooseFolder: (FolderAccess) -> Void
  private let openFile: (URL, FolderAccess, @escaping (Error?) -> Void) -> Void
  private let openVerifiedFile:
    ((SidebarCatalog.OpenedFile, FolderAccess, @escaping (Error?) -> Void) -> Void)?
  private let mayOpen: (Context, @escaping (Bool) -> Void) -> Void
  private let menuPresenter: SidebarContextMenu.MenuPresenter
  private let promptPresenter: SidebarContextMenu.PromptPresenter
  private let workspaceRevealer: SidebarContextMenu.WorkspaceRevealer
  private let copyRelativePath: (String) -> Void
  private let openDocuments: () -> [InkoraDocument]
  private let reviewDocument: SidebarContextMenu.DocumentReviewer
  private let trashItem: (URL) throws -> Void
  private weak var webView: WKWebView?
  private var contextID = UUID().uuidString
  private var access: FolderAccess?
  private var catalog: SidebarCatalog?
  private var scanTask: Task<SidebarCatalog, Error>?
  private var searchTask: Task<SidebarSearchResult, Error>?
  private var scanID = UUID()
  private var searchID = UUID()
  private var navigationID = UUID()
  private var autoOpenID: UUID?
  private var menuID = UUID()
  private var activeSearchRequestID: String?
  private var activeOpenRequestID: String?
  private var searchHits: [String: SidebarSearchHit] = [:]
  // Foundation requires invalidation on the timer's installation thread. The
  // registration is main-actor-only; the Sendable owner can be released anywhere.
  // Deferred cleanup retains only the registration, never a deinitializing owner.
  final class WatchTimer: Sendable {
    @MainActor
    private final class Registration {
      let timer: Timer
      let onInvalidated: (@MainActor () -> Void)?
      private var invalidated = false

      init(_ timer: Timer, onInvalidated: (@MainActor () -> Void)?) {
        precondition(Thread.isMainThread)
        self.timer = timer
        self.onInvalidated = onInvalidated
      }

      func invalidate() {
        precondition(Thread.isMainThread)
        guard !invalidated else { return }
        invalidated = true
        timer.invalidate()
        onInvalidated?()
      }
    }

    private let registration: Registration

    @MainActor
    init(_ timer: Timer, onInvalidated: (@MainActor () -> Void)? = nil) {
      registration = Registration(timer, onInvalidated: onInvalidated)
    }

    func invalidate() {
      let registration = registration
      if Thread.isMainThread {
        MainActor.assumeIsolated { registration.invalidate() }
      } else {
        DispatchQueue.main.async { registration.invalidate() }
      }
    }

    deinit { invalidate() }
  }
  private var watcher: WatchTimer?
  private var watchTask: Task<SidebarCatalog, Error>?
  private var invalidated = false

  init(
    current: @escaping () -> Context?,
    chooseFolder: @escaping (@escaping (URL?) -> Void) -> Void,
    mayOpen: @escaping (Context, @escaping (Bool) -> Void) -> Void,
    openFile: @escaping (URL, FolderAccess, @escaping (Error?) -> Void) -> Void,
    openVerifiedFile: (
      (SidebarCatalog.OpenedFile, FolderAccess, @escaping (Error?) -> Void) -> Void
    )? = nil,
    replySink: ((String) -> Void)? = nil,
    didChooseFolder: @escaping (FolderAccess) -> Void = { _ in },
    menuPresenter: @escaping SidebarContextMenu.MenuPresenter = SidebarContextMenu.showMenu,
    promptPresenter: @escaping SidebarContextMenu.PromptPresenter = SidebarContextMenu.showPrompt,
    workspaceRevealer: @escaping SidebarContextMenu.WorkspaceRevealer = {
      NSWorkspace.shared.activateFileViewerSelecting([$0])
    },
    copyRelativePath: @escaping (String) -> Void = { path in
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(path, forType: .string)
    },
    openDocuments: @escaping () -> [InkoraDocument] = {
      NSDocumentController.shared.documents.compactMap { $0 as? InkoraDocument }
    },
    reviewDocument: @escaping SidebarContextMenu.DocumentReviewer = SidebarContextMenu
      .reviewDocument,
    trashItem: @escaping (URL) throws -> Void = {
      try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }
  ) {
    self.replySink = replySink
    self.current = current
    self.chooseFolder = chooseFolder
    self.didChooseFolder = didChooseFolder
    self.mayOpen = mayOpen
    self.openFile = openFile
    self.openVerifiedFile = openVerifiedFile
    self.menuPresenter = menuPresenter
    self.promptPresenter = promptPresenter
    self.workspaceRevealer = workspaceRevealer
    self.copyRelativePath = copyRelativePath
    self.openDocuments = openDocuments
    self.reviewDocument = reviewDocument
    self.trashItem = trashItem
  }

  deinit {
    scanTask?.cancel()
    searchTask?.cancel()
    watchTask?.cancel()
    watcher?.invalidate()
  }

  func attach(_ webView: WKWebView) {
    cancelPending()
    self.webView = webView
    contextID = UUID().uuidString
  }

  func useFolder(_ access: FolderAccess?) {
    cancelPending()
    self.access = access
    catalog = nil
  }

  static func chooseDirectory(for window: NSWindow?, completion: @escaping (URL?) -> Void) {
    guard window?.attachedSheet == nil else {
      completion(nil)
      return
    }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "打开文件夹"
    panel.message = "选择用于侧栏浏览和搜索的文件夹。"
    let finish: (NSApplication.ModalResponse) -> Void = { response in
      completion(response == .OK ? panel.url : nil)
    }
    if let window {
      panel.beginSheetModal(for: window, completionHandler: finish)
    } else {
      panel.begin(completionHandler: finish)
    }
  }

  func reconnectAndShowFolder() {
    guard let documentID = current()?.documentID,
      let data = try? JSONEncoder().encode(documentID)
    else { return }
    let argument = String(decoding: data, as: UTF8.self)
    webView?.evaluateJavaScript(
      "window.darterSidebar?.folderOpened(\(argument))", completionHandler: nil)
  }

  private func cancelPending() {
    scanTask?.cancel()
    searchTask?.cancel()
    watchTask?.cancel()
    watcher?.invalidate()
    watcher = nil
    watchTask = nil
    scanID = UUID()
    searchID = UUID()
    navigationID = UUID()
    menuID = UUID()
    searchHits.removeAll()
    activeSearchRequestID = nil
    activeOpenRequestID = nil
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    let trusted =
      message.frameInfo.isMainFrame && message.webView === webView
      && message.frameInfo.securityOrigin.protocol == EditorResourceSchemeHandler.scheme
      && message.frameInfo.securityOrigin.host == "app"
      && message.frameInfo.request.url?.scheme == EditorResourceSchemeHandler.scheme
      && message.frameInfo.request.url?.host == "app"
    guard let text = message.body as? String else { return }
    receive(text, trustedMainFrame: trusted)
  }

  // Hostless seam; production trust is derived only from WK frame identity above.
  func receive(_ text: String, trustedMainFrame: Bool) {
    guard trustedMainFrame, text.utf8.count <= 16_384,
      let request = try? JSONDecoder().decode(Request.self, from: Data(text.utf8)),
      !request.requestID.isEmpty, request.requestID.utf8.count <= 200,
      let binding = current(), request.documentID == binding.documentID,
      request.revision <= binding.revision, request.revision >= 0,
      request.revision <= BridgeProtocolV1.maxSafeRevision
    else { return }
    if request.action == .ready {
      cancelPending()
      contextID = UUID().uuidString
      send(
        Reply(
          requestID: request.requestID, documentID: binding.documentID, contextID: contextID,
          kind: "ready", folderAuthorized: access != nil))
      if let catalog {
        sendCatalog(catalog, request: request)
        startWatching()
      } else if access != nil {
        var bound = request
        bound.contextID = contextID
        scan(bound)
      }
      return
    }
    guard request.contextID == contextID else { return }
    switch request.action {
    case .ready: break
    case .chooseFolder:
      activeOpenRequestID = nil
      let generation = UUID()
      navigationID = generation
      mayOpen(binding) { [weak self] allowed in
        guard let self, allowed, self.matches(request), self.navigationID == generation else {
          return
        }
        let context = self.contextID
        self.chooseFolder { [weak self] url in
          guard let self, let url, self.current()?.documentID == binding.documentID,
            self.contextID == context, self.navigationID == generation
          else { return }
          let access = FolderAccess(url)
          self.useFolder(access)
          self.didChooseFolder(access)
          self.send(
            Reply(
              requestID: request.requestID, documentID: binding.documentID, contextID: context,
              kind: "folderAuthorized"))
          self.scan(request)
        }
      }
    case .refresh: scan(request)
    case .search:
      activeSearchRequestID = request.requestID
      activeOpenRequestID = nil
      // The refreshed tree can reissue its query while a newly created file is opening.
      if navigationID != autoOpenID { navigationID = UUID() }
      searchTask?.cancel()
      searchID = UUID()
      searchHits.removeAll()
      guard !invalidated, let catalog, request.catalogID == catalog.id, let query = request.query,
        let options = request.options, query.utf16.count <= 2_000
      else {
        reject(request, "文档列表已变化，请刷新后搜索。")
        return
      }
      searchTask?.cancel()
      searchHits.removeAll()
      let generation = UUID()
      searchID = generation
      let task = Task.detached(priority: .userInitiated) {
        try catalog.search(query, options: options, cancelled: { Task.isCancelled })
      }
      searchTask = task
      Task { [weak self] in
        let result = await task.result
        guard let self, self.searchID == generation, self.matches(request),
          self.catalog?.id == catalog.id
        else { return }
        switch result {
        case .success(let value):
          self.searchHits = Dictionary(uniqueKeysWithValues: value.hits.map { ($0.hitID, $0) })
          self.send(
            Reply(
              requestID: request.requestID, documentID: request.documentID,
              contextID: self.contextID, kind: "search", result: value, query: query))
        case .failure(let error): self.reject(request, error.localizedDescription)
        }
      }
    case .cancelSearch:
      guard let catalog, request.catalogID == catalog.id else { return }
      func validTarget(_ id: String?) -> Bool {
        guard let id else { return false }
        return !id.isEmpty && id.utf8.count <= 200
      }
      guard validTarget(request.targetSearchRequestID) || validTarget(request.targetOpenRequestID)
      else { return }
      let cancelSearch =
        request.targetSearchRequestID != nil
        && request.targetSearchRequestID == activeSearchRequestID
      let cancelOpen =
        request.targetOpenRequestID != nil
        && request.targetOpenRequestID == activeOpenRequestID
      if cancelSearch {
        searchTask?.cancel()
        searchID = UUID()
        activeSearchRequestID = nil
        searchHits.removeAll()
      }
      if cancelOpen {
        navigationID = UUID()
        activeOpenRequestID = nil
      }
      send(
        Reply(
          requestID: request.requestID, documentID: request.documentID,
          contextID: contextID, kind: "cancelled", catalogID: catalog.id,
          cancelledSearch: cancelSearch, cancelledOpen: cancelOpen))
    case .open: open(request, binding: binding)
    case .contextMenu: showContextMenu(request)
    }
  }

  private func open(_ request: Request, binding: Context) {
    guard !invalidated, request.revision == binding.revision, let catalog, let access,
      request.catalogID == catalog.id, let fileID = request.fileID
    else {
      reject(request, "文档或列表已变化，请重新选择。")
      return
    }
    let hit = request.action == .open ? request.hitID.flatMap { searchHits[$0] } : nil
    guard request.action != .open || request.hitID == nil || hit?.fileID == fileID else {
      navigationID = UUID()
      activeOpenRequestID = request.requestID
      reject(request, "搜索结果已变化，请重新搜索。")
      return
    }
    openValidated(request, binding: binding, access: access, requiresVerifiedFile: hit != nil) {
      try catalog.openFile(id: fileID, catalogID: catalog.id, hit: hit)
    }
  }

  private func openValidated(
    _ request: Request, binding: Context, access: FolderAccess,
    requiresVerifiedFile: Bool = false, autoOpen: Bool = false,
    resolve: @escaping () throws -> SidebarCatalog.OpenedFile
  ) {
    let generation = UUID()
    let catalogID = catalog?.id
    navigationID = generation
    autoOpenID = autoOpen ? generation : nil
    activeOpenRequestID = request.requestID
    mayOpen(binding) { [weak self] allowed in
      guard let self else { return }
      guard allowed, self.matches(request), self.current() == binding,
        self.navigationID == generation, self.catalog?.id == catalogID, self.access === access
      else {
        if self.autoOpenID == generation { self.autoOpenID = nil }
        return
      }
      do {
        let file = try resolve().validatingNavigation { [weak self, access] in
          guard let self, !self.invalidated, self.matches(request), self.current() == binding,
            self.navigationID == generation, self.catalog?.id == catalogID, self.access === access
          else { throw SidebarCatalogError.staleFile }
        }
        let completion: (Error?) -> Void = { [weak self] error in
          guard let self else { return }
          if self.autoOpenID == generation { self.autoOpenID = nil }
          guard self.navigationID == generation, self.matches(request),
            self.catalog?.id == catalogID
          else { return }
          if let error { self.reportOpenError(request, error) }
        }
        if let verified = self.openVerifiedFile {
          verified(file, access, completion)
        } else {
          // Legacy callers can still open cards; precise navigation requires verified bytes.
          guard !requiresVerifiedFile else { throw SidebarCatalogError.staleFile }
          self.openFile(file.url, access, completion)
        }
      } catch {
        if self.autoOpenID == generation { self.autoOpenID = nil }
        self.reportOpenError(request, error)
      }
    }
  }

  private func reportOpenError(_ request: Request, _ error: Error) {
    if request.action == .contextMenu {
      if (error as? CocoaError)?.code != .userCancelled {
        showMenuError(error.localizedDescription)
      }
    } else {
      reject(request, error.localizedDescription)
    }
  }

  private struct MenuSelection {
    let request: Request
    let generation: UUID
    let access: FolderAccess
    let catalogID: String?
    let workspace: SidebarCatalog.AuthorizedFolder
    let target: SidebarCatalog.MenuTarget
  }

  private func showContextMenu(_ request: Request) {
    guard let kind = request.targetKind, let access, let identity = access.identity,
      request.catalogID == nil || request.catalogID == catalog?.id,
      let point = menuPoint(request)
    else { return }
    let workspace = SidebarCatalog.AuthorizedFolder(url: access.url, identity: identity)
    let target: SidebarCatalog.MenuTarget
    do {
      switch kind {
      case .root:
        guard request.fileID == nil, request.folderRelativePath == nil else { return }
        target = workspace.rootTarget
      case .file:
        guard !invalidated, let catalog, request.catalogID == catalog.id,
          let fileID = request.fileID, request.folderRelativePath == nil
        else { return }
        target = try catalog.menuFile(fileID)
      case .folder:
        guard !invalidated, let catalog, request.catalogID == catalog.id,
          let path = request.folderRelativePath, request.fileID == nil
        else { return }
        target = try catalog.menuFolder(path)
      }
      _ = try workspace.checkedURL(for: target)
    } catch { return }
    let generation = UUID()
    menuID = generation
    let selection = MenuSelection(
      request: request, generation: generation, access: access, catalogID: catalog?.id,
      workspace: workspace, target: target)
    let menu = SidebarContextMenu(kind: kind) { [weak self] action in
      self?.performMenuAction(action, selection: selection)
    }
    menuPresenter(menu, point, webView)
  }

  private func menuPoint(_ request: Request) -> NSPoint? {
    guard let clientX = request.clientX, let clientY = request.clientY,
      clientX.isFinite, clientY.isFinite, clientX >= 0, clientY >= 0
    else { return nil }
    guard let webView else { return NSPoint(x: clientX, y: clientY) }
    let bounds = webView.bounds
    let x = clientX * webView.pageZoom
    let y = clientY * webView.pageZoom
    guard x <= bounds.width, y <= bounds.height else { return nil }
    return NSPoint(x: bounds.minX + x, y: webView.isFlipped ? bounds.minY + y : bounds.maxY - y)
  }

  private func isCurrent(_ selection: MenuSelection) -> Bool {
    matches(selection.request) && menuID == selection.generation && access === selection.access
      && catalog?.id == selection.catalogID && (!invalidated || selection.catalogID == nil)
  }

  private func performMenuAction(_ action: SidebarContextMenu.Action, selection: MenuSelection) {
    guard isCurrent(selection) else { return }
    do {
      let url = try selection.workspace.checkedURL(for: selection.target)
      switch action {
      case .open:
        if let binding = current() { open(selection.request, binding: binding) }
      case .copyPath:
        copyRelativePath(selection.target.relativePath)
      case .reveal:
        workspaceRevealer(url)
      case .newMarkdown, .newFolder, .rename:
        let isRename = action == .rename
        if isRename && hasEditedDocument(in: selection.target, at: url) { return }
        promptPresenter(
          .name(action: action, initial: isRename ? selection.target.name : ""), webView?.window
        ) { [weak self] answer in
          guard let self, self.isCurrent(selection), case .name(let input) = answer else { return }
          if isRename {
            self.changeOnDisk(.rename(input), selection: selection)
          } else {
            self.createItem(input, markdown: action == .newMarkdown, selection: selection)
          }
        }
      case .trash:
        guard !hasEditedDocument(in: selection.target, at: url) else { return }
        promptPresenter(.confirmTrash(name: selection.target.name), webView?.window) {
          [weak self] answer in
          guard let self, self.isCurrent(selection), case .confirmed = answer else { return }
          self.changeOnDisk(.trash, selection: selection)
        }
      }
    } catch { showMenuError(error.localizedDescription) }
  }

  private func createItem(_ name: String, markdown: Bool, selection: MenuSelection) {
    do {
      let created = try selection.workspace.create(name, markdown: markdown, at: selection.target)
      scan(selection.request) { [weak self] in
        guard let self, let created, let binding = self.current() else { return }
        self.openValidated(
          selection.request, binding: binding, access: selection.access, autoOpen: true
        ) {
          try selection.workspace.openCreatedMarkdown(created)
        }
      }
    } catch { showMenuError(error.localizedDescription) }
  }

  private enum DiskChange {
    case rename(String)
    case trash
  }

  private struct DocumentMatch: Equatable {
    let document: InkoraDocument
    let originalURL: URL
    let suffix: [String]
    let revision: Int

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.document === rhs.document && lhs.originalURL == rhs.originalURL
        && lhs.suffix == rhs.suffix
        && lhs.revision == rhs.revision
    }
  }

  private func documents(matching target: SidebarCatalog.MenuTarget, at url: URL) -> [DocumentMatch]
  {
    let targetPath = url.standardizedFileURL.path
    return openDocuments().compactMap { document in
      guard let original = document.fileURL else { return nil }
      let file = original.resolvingSymlinksInPath().standardizedFileURL
      if target.kind == .file {
        guard file.path == targetPath || target.identifies(file) else { return nil }
        return DocumentMatch(
          document: document, originalURL: original, suffix: [], revision: document.bridgeRevision)
      }
      // A document may have been opened through a symlink. Protect both the URL
      // that the document owns and the resolved location of its data.
      guard
        let suffix = descendantSuffix(
          original.standardizedFileURL, target: target, path: targetPath)
          ?? descendantSuffix(file, target: target, path: targetPath)
      else { return nil }
      return DocumentMatch(
        document: document, originalURL: original, suffix: suffix, revision: document.bridgeRevision
      )
    }
  }

  private func descendantSuffix(_ file: URL, target: SidebarCatalog.MenuTarget, path: String)
    -> [String]?
  {
    var suffix = [file.lastPathComponent]
    var parent = file.deletingLastPathComponent()
    while parent.pathComponents.count > 1 {
      if parent.path == path || target.identifies(parent) { return suffix.reversed() }
      suffix.append(parent.lastPathComponent)
      parent.deleteLastPathComponent()
    }
    return nil
  }

  private static let editedDocumentMessage = "请先保存或关闭正在编辑的文档后再执行此操作。"

  private func hasEditedDocument(in target: SidebarCatalog.MenuTarget, at url: URL) -> Bool {
    guard documents(matching: target, at: url).contains(where: { $0.document.isDocumentEdited })
    else { return false }
    showMenuError(Self.editedDocumentMessage)
    return true
  }

  private func changeOnDisk(_ change: DiskChange, selection: MenuSelection) {
    do {
      let url = try selection.workspace.checkedURL(for: selection.target)
      let opened = documents(matching: selection.target, at: url)
      reviewClean(opened[...]) { [weak self] allowed in
        guard let self, self.isCurrent(selection) else { return }
        guard allowed, self.documents(matching: selection.target, at: url) == opened,
          opened.allSatisfy({ !$0.document.isDocumentEdited })
        else {
          self.showMenuError(Self.editedDocumentMessage)
          return
        }
        do {
          switch change {
          case .rename(let input):
            let renamed = try selection.workspace.rename(selection.target, to: input)
            for match in opened {
              // An independent hard link still names the original inode after this move.
              if selection.target.kind != .file || !selection.target.identifies(match.originalURL) {
                match.document.fileURL = match.suffix.reduce(renamed) {
                  $0.appendingPathComponent($1)
                }
              }
              match.document.refreshFileState()
              for controller in match.document.windowControllers {
                controller.synchronizeWindowTitleWithDocumentName()
              }
            }
          case .trash:
            try selection.workspace.trash(selection.target, using: self.trashItem)
            for match in opened { match.document.close() }
          }
          self.scan(selection.request)
        } catch { self.showMenuError(error.localizedDescription) }
      }
    } catch { showMenuError(error.localizedDescription) }
  }

  private func reviewClean(
    _ documents: ArraySlice<DocumentMatch>, completion: @escaping (Bool) -> Void
  ) {
    guard let match = documents.first else {
      completion(true)
      return
    }
    guard !match.document.isDocumentEdited else {
      completion(false)
      return
    }
    reviewDocument(match.document) { [weak self] allowed in
      guard let self, allowed else {
        completion(false)
        return
      }
      self.reviewClean(documents.dropFirst(), completion: completion)
    }
  }

  private func showMenuError(_ message: String) {
    promptPresenter(.error(message), webView?.window) { _ in }
  }

  private func scan(_ request: Request, didScan: (() -> Void)? = nil) {
    guard let access, access.identity != nil else {
      reject(request, "请先打开一个文件夹。")
      return
    }
    scanTask?.cancel()
    searchTask?.cancel()
    searchID = UUID()
    navigationID = UUID()
    searchHits.removeAll()
    activeSearchRequestID = nil
    activeOpenRequestID = nil
    watcher?.invalidate()
    watchTask?.cancel()
    watchTask = nil
    catalog = nil
    let generation = UUID()
    scanID = generation
    let task = Task.detached(priority: .userInitiated) {
      // Capturing the lease keeps its grant active through cancellation and read completion.
      try withExtendedLifetime(access) {
        try SidebarCatalog.scan(
          folder: access.url, expectedRoot: access.identity, cancelled: { Task.isCancelled })
      }
    }
    scanTask = task
    Task { [weak self] in
      let result = await task.result
      guard let self, self.scanID == generation, self.matches(request) else { return }
      switch result {
      case .success(let catalog):
        self.catalog = catalog
        self.sendCatalog(catalog, request: request)
        self.startWatching()
      case .failure(let error): self.reject(request, error.localizedDescription)
      }
      didScan?()
    }
  }

  // Polling is intentionally bounded by Catalog limits and runs off the main actor. It
  // catches nested file writes as well as directory membership changes without keeping
  // thousands of vnode descriptors open. No filesystem paths cross the Web boundary.
  private func startWatching() {
    watcher?.invalidate()
    invalidated = false
    watcher = WatchTimer(
      Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.pollChanges() }
      })
  }

  func pollChanges() {
    guard !invalidated, watchTask == nil, let access, access.identity != nil, let catalog,
      let binding = current()
    else {
      return
    }
    let context = contextID
    let task = Task.detached(priority: .utility) {
      try withExtendedLifetime(access) {
        try SidebarCatalog.scan(
          folder: access.url, expectedRoot: access.identity, cancelled: { Task.isCancelled })
      }
    }
    watchTask = task
    Task { [weak self] in
      let result = await task.result
      guard let self, self.contextID == context, self.catalog?.id == catalog.id else { return }
      self.watchTask = nil
      let changed: Bool
      switch result {
      case .success(let next): changed = next.contentVersion != catalog.contentVersion
      case .failure: changed = true
      }
      guard changed, self.current()?.documentID == binding.documentID else { return }
      self.invalidated = true
      self.searchTask?.cancel()
      self.searchID = UUID()
      self.navigationID = UUID()
      self.searchHits.removeAll()
      self.activeSearchRequestID = nil
      self.activeOpenRequestID = nil
      self.send(
        Reply(
          requestID: UUID().uuidString, documentID: binding.documentID,
          contextID: context, kind: "invalidated", catalogID: catalog.id))
    }
  }

  private func matches(_ request: Request) -> Bool {
    current()?.documentID == request.documentID && request.contextID == contextID
  }

  private func sendCatalog(_ catalog: SidebarCatalog, request: Request) {
    let currentURL = current()?.fileURL?.standardizedFileURL.resolvingSymlinksInPath()
    let files = catalog.files.map { file in
      var value = file
      value.isCurrent =
        currentURL
        == catalog.root.appendingPathComponent(file.relativePath).resolvingSymlinksInPath()
      return value
    }
    send(
      Reply(
        requestID: request.requestID, documentID: request.documentID,
        contextID: contextID, kind: request.action == .contextMenu ? "workspaceChanged" : "catalog",
        catalog: CatalogReply(
          id: catalog.id, rootName: catalog.root.lastPathComponent, files: files,
          folders: catalog.folders,
          incomplete: catalog.incomplete, skippedFiles: catalog.skippedFiles),
        catalogID: request.action == .contextMenu ? request.catalogID : nil))
  }

  private func reject(_ request: Request, _ message: String) {
    guard matches(request) else { return }
    send(
      Reply(
        requestID: request.requestID, documentID: request.documentID,
        contextID: contextID, kind: "error", message: message))
  }

  private func send(_ reply: Reply) {
    guard let data = try? JSONEncoder().encode(reply),
      let json = String(data: data, encoding: .utf8),
      let argument = try? JSONEncoder().encode(json),
      let text = String(data: argument, encoding: .utf8)
    else { return }
    replySink?(json)
    webView?.evaluateJavaScript("window.darterSidebar?.receive(\(text))", completionHandler: nil)
  }
}
