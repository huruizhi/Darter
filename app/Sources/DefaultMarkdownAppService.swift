import AppKit
import UniformTypeIdentifiers

@MainActor
protocol DefaultApplicationWorkspace {
  func urlForApplication(toOpen contentType: UTType) -> URL?
  func setDefaultApplication(at applicationURL: URL, toOpen contentType: UTType) async throws
}

extension NSWorkspace: DefaultApplicationWorkspace {}

@MainActor
struct DefaultMarkdownAppService {
  static let fileExtensions = ["md", "markdown", "mdown", "mkd", "mkdn"]
  private static let markdownIdentifier = "net.daringfireball.markdown"
  private static let genericTypes: Set<UTType> = [
    .plainText, .text, .data, .item, .content, .utf8PlainText, .utf16PlainText,
    .utf16ExternalPlainText,
  ]

  enum SetupError: LocalizedError {
    case invalidApplicationURL
    case noMarkdownTypes

    var errorDescription: String? {
      switch self {
      case .invalidApplicationURL:
        "找不到有效的 Darter.app 应用包。请在访达中打开 Darter.app 后重试。"
      case .noMarkdownTypes:
        "macOS 未识别可设置的 Markdown 文件类型。"
      }
    }
  }

  struct SettingResult {
    struct Failure {
      let type: UTType
      let reason: String
    }

    var succeeded: [UTType] = []
    var failures: [Failure] = []
  }

  private let applicationURL: URL
  private let workspace: any DefaultApplicationWorkspace
  private let lookupTypes: (String) -> [UTType]

  init(
    applicationURL: URL = Bundle.main.bundleURL,
    workspace: any DefaultApplicationWorkspace = NSWorkspace.shared,
    lookupTypes: @escaping (String) -> [UTType] = { ext in
      [UTType(filenameExtension: ext)].compactMap { $0 }
        + UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil)
    }
  ) {
    self.applicationURL = applicationURL.resolvingSymlinksInPath().standardizedFileURL
    self.workspace = workspace
    self.lookupTypes = lookupTypes
  }

  var isDefault: Bool {
    guard isApplicationBundle else { return false }
    let types = targetTypes
    return !types.isEmpty && types.allSatisfy(isDefaultForType)
  }

  func setAsDefault() async throws -> SettingResult {
    guard isApplicationBundle else { throw SetupError.invalidApplicationURL }
    let types = targetTypes
    guard !types.isEmpty else { throw SetupError.noMarkdownTypes }
    var result = SettingResult()
    for type in types {
      do {
        try await workspace.setDefaultApplication(at: applicationURL, toOpen: type)
        if isDefaultForType(type) {
          result.succeeded.append(type)
        } else {
          result.failures.append(.init(type: type, reason: "macOS 尚未将此类型的默认应用切换为当前 Darter。"))
        }
      } catch {
        result.failures.append(.init(type: type, reason: error.localizedDescription))
      }
    }
    return result
  }

  private var isApplicationBundle: Bool {
    applicationURL.isFileURL && applicationURL.pathExtension.lowercased() == "app"
  }

  private func isDefaultForType(_ type: UTType) -> Bool {
    guard let url = workspace.urlForApplication(toOpen: type) else { return false }
    return url.resolvingSymlinksInPath().standardizedFileURL.path == applicationURL.path
  }

  private var targetTypes: [UTType] {
    var types = [UTType(Self.markdownIdentifier)].compactMap { $0 }
    var identifiers = Set(types.map(\.identifier))
    for ext in Self.fileExtensions {
      for type in lookupTypes(ext) where Self.isMarkdownType(type, for: ext) {
        if identifiers.insert(type.identifier).inserted {
          types.append(type)
        }
      }
    }
    return types
  }

  private static func isMarkdownType(_ type: UTType, for ext: String) -> Bool {
    guard !genericTypes.contains(type) else { return false }
    let extensions = Set(type.tags[.filenameExtension, default: []].map { $0.lowercased() })
    let mimeTypes = type.tags[.mimeType, default: []].map { $0.lowercased() }
    guard extensions.contains(ext), extensions.isDisjoint(with: ["txt", "text"]),
      !mimeTypes.contains("text/plain")
    else { return false }
    if type.isDynamic { return extensions == [ext] }
    return type.conforms(to: .text)
  }
}
