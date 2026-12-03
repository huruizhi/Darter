import AppKit

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  static func main() {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
  }

  private lazy var mainMenuController = MainMenuController(
    application: NSApplication.shared, documentController: NSDocumentController.shared,
    openRecentMenu: OpenRecentMenuController(
      list: DocumentControllerRecentDocumentList(), openDocument: AppDelegate.openDocumentFromURL)
  )

  private func makeUpdateMenu() -> UpdateMenuController {
    let preferences = UpdatePreferences(defaults: UserDefaults.standard)
    #if DEBUG
      let isDebug = true
    #else
      let isDebug = false
    #endif
    let permitted = UpdateLaunchPolicy.permitsStarting(
      isDebug: isDebug, bundleIdentifier: Bundle.main.bundleIdentifier,
      environment: ProcessInfo.processInfo.environment)
    var driver: (any NativeUpdateDriver)?
    var reason = "此构建仅支持只读发行信息检查；自动安装需要可信签名分发构建。"
    #if INKORA_SPARKLE
      if permitted, UpdateConfiguration(info: Bundle.main.infoDictionary ?? [:]) != nil {
        do { driver = try SparkleUpdateDriver(preferences: preferences) } catch {
          reason = "更新器配置验证失败：\(error.localizedDescription)"
        }
      } else {
        reason = "可信更新源或公钥尚未配置，自动更新未启用。"
      }
    #endif
    if !permitted { reason = "调试与测试构建不启动更新检查。" }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForResource = 30
    return UpdateMenuController(
      service: UpdateService(preferences: preferences, driver: driver, unavailableReason: reason),
      releaseLookup: permitted && driver == nil
        ? ReleaseLookup(
          session: URLSession(
            configuration: configuration, delegate: ReleaseTransportDelegate(), delegateQueue: nil))
        : nil,
      currentBuild: UInt64(
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0)
  }

  private lazy var restoreController = LastDocumentRestoreController(
    history: DocumentOpenHistory.shared,
    documentsAreOpen: { !NSDocumentController.shared.documents.isEmpty },
    openDocument: AppDelegate.openDocumentFromURL,
    openUntitledDocument: {
      _ = try? NSDocumentController.shared.openUntitledDocumentAndDisplay(true)
    }
  )

  func applicationWillFinishLaunching(_ notification: Notification) {
    // AppKit uses the first document controller created during launch as its shared instance.
    _ = InkoraDocumentController()
    DocumentOpenHistory.shared.configure(
      defaults: LaunchDefaultsResolver.defaults(arguments: ProcessInfo.processInfo.arguments)
    )
    RecentDocumentNoter.shared.configure(list: DocumentControllerRecentDocumentList())
    mainMenuController.install()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    mainMenuController.installUpdateMenu(makeUpdateMenu())
    DispatchQueue.main.async { RecoveryCoordinator.shared.reviewDrafts() }
  }

  func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
    if restoreController.restoreLastDocumentIfNeeded() {
      return false
    }
    return true
  }

  func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    true
  }

  private let terminationReview = DocumentTerminationReview()

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !terminationReview.inProgress else { return .terminateLater }
    terminationReview.begin(documents: NSDocumentController.shared.documents) { approved in
      sender.reply(toApplicationShouldTerminate: approved)
    }
    return .terminateLater
  }

  /// Opens `url` through NSDocumentController and keeps the entry at the
  /// front of Open Recent on success.
  private static func openDocumentFromURL(
    _ url: URL, completion: @escaping (Error?) -> Void
  ) {
    NSDocumentController.shared.openDocument(
      withContentsOf: url, display: true
    ) { document, _, error in
      // A read-only encoding-error open (ENC-002) is not a successful open;
      // keep such files out of Open Recent.
      if error == nil, (document as? InkoraDocument)?.encodingError == nil {
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
      }
      completion(error)
    }
  }
}
