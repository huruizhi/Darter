import AppKit

@MainActor
struct LinkOpenCoordinator {
  typealias DocumentOpener = @MainActor (URL, @escaping (Result<NSDocument, Error>) -> Void) -> Void
  typealias FileAuthorizer = @MainActor (URL, NSWindow?, @escaping (URL?) -> Void) -> Void

  private let externalURLOpener: (URL) -> Bool
  private let documentOpener: DocumentOpener
  private let openDocuments: () -> [NSDocument]
  private let activateDocument: @MainActor (NSDocument, String?) -> Void
  private let authorizeFile: FileAuthorizer
  private let report: @MainActor (String, NSWindow?) -> Void

  init(
    externalURLOpener: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
    documentOpener: @escaping DocumentOpener = Self.openMarkdown,
    openDocuments: @escaping () -> [NSDocument] = { NSDocumentController.shared.documents },
    activateDocument: @escaping @MainActor (NSDocument, String?) -> Void = Self.activateMarkdown,
    authorizeFile: @escaping FileAuthorizer = Self.chooseFile,
    report: @escaping @MainActor (String, NSWindow?) -> Void = Self.presentMessage
  ) {
    self.externalURLOpener = externalURLOpener
    self.documentOpener = documentOpener
    self.openDocuments = openDocuments
    self.activateDocument = activateDocument
    self.authorizeFile = authorizeFile
    self.report = report
  }

  func open(
    _ href: String, relativeTo source: URL?, authorizedDirectories: @autoclosure () -> [URL] = [],
    in window: NSWindow? = nil, isCurrent: @escaping () -> Bool = { true }
  ) {
    guard isCurrent(), !href.hasPrefix("#") else { return }
    guard !href.isEmpty, href == href.trimmingCharacters(in: .whitespacesAndNewlines),
      !href.contains("\\"), !Self.hasControls(href),
      !Self.hasControls(href.removingPercentEncoding ?? href)
    else {
      report("无法安全打开此链接", window)
      return
    }
    if href.prefix(while: { !"/?#".contains($0) }).contains(":") {
      guard let url = Self.externalURL(href) else {
        report("无法安全打开此链接", window)
        return
      }
      if !externalURLOpener(url) { report("系统无法打开此链接", window) }
      return
    }

    let parts = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
    let pathPart = parts[0].prefix(while: { $0 != "?" })
    guard let path = String(pathPart).removingPercentEncoding,
      !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !Self.hasControls(path),
      !path.prefix(while: { $0 != "/" }).contains(":"),
      Self.isMarkdown(URL(fileURLWithPath: path))
    else {
      report("仅支持打开相对路径的 Markdown 文档", window)
      return
    }
    guard let source, source.isFileURL else {
      report("请先保存当前文档，再打开相对路径链接", window)
      return
    }
    let parent = source.deletingLastPathComponent()
    let target = Self.canonical(parent.appendingPathComponent(path))
    guard Self.isMarkdown(target) else {
      report("仅支持打开相对路径的 Markdown 文档", window)
      return
    }
    let fragment = parts.count == 2 && !parts[1].isEmpty ? "#" + parts[1] : nil
    if let existing = openDocuments().first(where: { $0.fileURL.map(Self.canonical) == target }) {
      activateDocument(existing, fragment)
      return
    }

    let roots = ([parent] + authorizedDirectories()).filter {
      $0.isFileURL && target.pathComponents.starts(with: Self.canonical($0).pathComponents)
    }
    let access = ScopedRead(roots)
    switch Self.fileStatus(target) {
    // The system may grant access to the source file alone, so verify actual reads.
    case .regular where !roots.isEmpty && Self.canRead(target):
      openTarget(target, fragment: fragment, access: access, in: window, isCurrent: isCurrent)
    case .missing:
      report("找不到链接指向的文档：\(target.lastPathComponent)", window)
    case .other:
      report("链接指向的项目不是普通 Markdown 文件", window)
    case .regular, .unverified:
      authorizeFile(target, window) { [weak window] selection in
        guard isCurrent(), let selection, selection.isFileURL,
          Self.canonical(selection) == target
        else { return }
        let access = ScopedRead([selection])
        switch Self.fileStatus(target) {
        case .regular where Self.canRead(target):
          openTarget(target, fragment: fragment, access: access, in: window, isCurrent: isCurrent)
        case .missing:
          report("找不到链接指向的文档：\(target.lastPathComponent)", window)
        case .regular, .other, .unverified:
          report("无法读取链接指向的文档：\(target.lastPathComponent)", window)
        }
      }
    }
  }

  private func openTarget(
    _ target: URL, fragment: String?, access: ScopedRead, in window: NSWindow?,
    isCurrent: @escaping () -> Bool
  ) {
    documentOpener(target) { [weak window] result in
      withExtendedLifetime(access) {
        guard isCurrent() else { return }
        switch result {
        case .success(let document):
          activateDocument(document, fragment)
        case .failure:
          report("无法打开链接指向的文档：\(target.lastPathComponent)", window)
        }
      }
    }
  }

  private static func canonical(_ url: URL) -> URL {
    url.standardizedFileURL.resolvingSymlinksInPath()
  }

  private static func isMarkdown(_ url: URL) -> Bool {
    DefaultMarkdownAppService.fileExtensions.contains(url.pathExtension.lowercased())
  }

  private static func hasControls(_ text: String) -> Bool {
    text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  private static func externalURL(_ href: String) -> URL? {
    let scheme = href.prefix(while: { $0 != ":" }).lowercased()
    guard ["http", "https", "mailto"].contains(scheme) else { return nil }
    let urlCharacters = CharacterSet(
      charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%")
    let url =
      URL(string: href)
      ?? href.addingPercentEncoding(withAllowedCharacters: urlCharacters).flatMap {
        URL(string: $0)
      }
    guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == scheme
    else { return nil }
    if scheme == "mailto" {
      guard parts.host == nil, !parts.path.hasPrefix("/"), parts.fragment == nil,
        !parts.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          || parts.percentEncodedQuery?.isEmpty == false
      else { return nil }
    } else {
      guard let host = parts.host, !host.isEmpty, !hasControls(host),
        host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
      else { return nil }
    }
    return url
  }

  private enum FileStatus { case regular, missing, other, unverified }

  private static func fileStatus(_ url: URL) -> FileStatus {
    do {
      let type =
        try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
      return type == .typeRegular ? .regular : .other
    } catch let error as NSError {
      if error.domain == NSCocoaErrorDomain,
        [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
      {
        return .missing
      }
      if error.domain == NSPOSIXErrorDomain, [Int(ENOENT), Int(ENOTDIR)].contains(error.code) {
        return .missing
      }
      return .unverified
    }
  }

  private static func canRead(_ url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    try? handle.close()
    return true
  }

  private final class ScopedRead {
    private let activeURLs: [URL]

    init(_ urls: [URL]) {
      activeURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    deinit {
      for url in activeURLs { url.stopAccessingSecurityScopedResource() }
    }
  }

  private static func openMarkdown(
    _ url: URL, completion: @escaping (Result<NSDocument, Error>) -> Void
  ) {
    NSDocumentController.shared.openDocument(withContentsOf: url, display: true) {
      document, _, error in
      if let document {
        completion(.success(document))
      } else {
        completion(.failure(error ?? CocoaError(.fileReadUnknown)))
      }
    }
  }

  private static func activateMarkdown(_ document: NSDocument, fragment: String?) {
    if document.windowControllers.isEmpty { document.makeWindowControllers() }
    document.showWindows()
    document.windowControllers.first?.window?.makeKeyAndOrderFront(nil)
    if let fragment,
      let controller = document.windowControllers.first?.window?.contentViewController
        as? EditorViewController
    {
      controller.navigateLinkFragment(fragment)
    }
  }

  private static func chooseFile(
    _ target: URL, window: NSWindow?, completion: @escaping (URL?) -> Void
  ) {
    guard let window, window.attachedSheet == nil else { return }
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.directoryURL = target.deletingLastPathComponent()
    panel.nameFieldStringValue = target.lastPathComponent
    panel.message = "请确认打开链接指向的 Markdown 文档"
    panel.beginSheetModal(for: window) { result in
      completion(result == .OK ? panel.url : nil)
    }
  }

  private static func presentMessage(_ message: String, window: NSWindow?) {
    guard let window, window.attachedSheet == nil else { return }
    let alert = NSAlert()
    alert.messageText = message
    alert.beginSheetModal(for: window)
  }
}
