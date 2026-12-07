import CryptoKit
import Darwin
import Foundation

struct SidebarFile: Codable, Equatable, Sendable {
  let id: String
  let name: String
  let relativePath: String
  let summary: String
  var isCurrent: Bool? = nil
}

struct SidebarSearchOptions: Codable, Equatable, Sendable {
  var caseSensitive = false
  var wholeWord = false
  var regularExpression = false
}

struct SidebarSearchHit: Codable, Equatable, Sendable {
  let fileID: String
  let line: Int
  let snippet: String
  let hitID: String
  let fileVersion: String
  let utf16Location: Int
  let utf16Length: Int
}

struct SidebarSearchLocation: Equatable, Sendable {
  let utf16Location: Int
  let utf16Length: Int
}

struct SidebarSearchResult: Codable, Equatable, Sendable {
  let hits: [SidebarSearchHit]
  let truncated: Bool
}

enum SidebarCatalogError: LocalizedError {
  case unavailable
  case staleFile
  case unsafeFile
  case invalidName
  case nameConflict
  case writeFailed
  case sizeLimit
  case invalidEncoding
  case invalidPattern
  case searchTimedOut
  case scanTimedOut
  case cancelled

  var errorDescription: String? {
    switch self {
    case .unavailable: "无法读取所选文件夹，请重新选择。"
    case .staleFile: "文档列表已更新，请从当前列表重新打开。"
    case .unsafeFile: "文件已移动或为符号链接，请刷新列表。"
    case .invalidName: "请输入有效名称，名称不能包含斜线、冒号或空字符。"
    case .nameConflict: "此处已有同名文件或文件夹。"
    case .writeFailed: "无法修改此文件或文件夹，请检查访问权限。"
    case .sizeLimit: "文件超过侧栏读取上限，请通过文件菜单单独打开。"
    case .invalidEncoding: "文件不是有效UTF-8文本，未参与侧栏搜索。"
    case .invalidPattern: "正则表达式无效。"
    case .scanTimedOut: "文件夹读取超时，请选择更小的文件夹。"
    case .searchTimedOut: "搜索超时，请缩小范围或简化正则表达式。"
    case .cancelled: "搜索已取消。"
    }
  }
}

/// An immutable, authorized-folder index. Web receives opaque file IDs, never paths
/// it can substitute into a native read. Every read walks from the root descriptor.
struct SidebarCatalog: Sendable {
  struct RootIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
  }

  static func rootIdentity(folder: URL) throws -> RootIdentity {
    let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw SidebarCatalogError.unavailable }
    defer { Darwin.close(descriptor) }
    var metadata = stat()
    guard fstat(descriptor, &metadata) == 0 else { throw SidebarCatalogError.unavailable }
    return RootIdentity(device: metadata.st_dev, inode: metadata.st_ino)
  }

  struct Limits: Sendable {
    var files = 10_000
    var fileBytes = 5 * 1024 * 1024
    var totalBytes = 50 * 1024 * 1024
    var depth = 32
    var searchHits = 1_000
    var searchSeconds: TimeInterval = 2
    var scanSeconds: TimeInterval = 10
    var directoryEntries = 100_000
  }

  struct OpenedFile: Sendable {
    let url: URL
    let data: Data
    let version: String
    let location: SidebarSearchLocation?
    let modified: Date?
    private let revalidation: (@MainActor @Sendable () throws -> OpenedFile)?

    /// Reopens only the original catalog capability. URL/data are not a durable
    /// navigation grant; callers must use this again after every asynchronous gate.
    @MainActor
    func revalidatedForNavigation() throws -> OpenedFile {
      guard let revalidation else { throw SidebarCatalogError.staleFile }
      return try revalidation()
    }

    func validatingNavigation(
      _ validate: @escaping @MainActor @Sendable () throws -> Void
    ) -> OpenedFile {
      OpenedFile(
        url: url, data: data, version: version, location: location, modified: modified,
        revalidation: {
          try validate()
          let fresh = try self.revalidatedForNavigation()
          // A fresh result must keep the request guard for a later await boundary.
          return fresh.validatingNavigation(validate)
        })
    }

    init(
      url: URL, data: Data, version: String, location: SidebarSearchLocation?,
      modified: Date? = nil,
      revalidation: (@MainActor @Sendable () throws -> OpenedFile)? = nil
    ) {
      self.url = url
      self.data = data
      self.version = version
      self.location = location
      self.modified = modified
      self.revalidation = revalidation
    }
  }

  private struct Entry: Sendable {
    let components: [String]
    let text: String
    let version: String
    let device: dev_t
    let inode: ino_t
  }

  private struct Directory: Sendable {
    let relativePath: String
    let identity: RootIdentity
  }

  let id: String
  let root: URL
  let files: [SidebarFile]
  let incomplete: Bool
  let skippedFiles: Int
  private let entries: [String: Entry]
  private let directories: [Directory]
  private let limits: Limits
  private let rootDevice: dev_t
  private let rootInode: ino_t

  var folders: [String] { directories.map(\.relativePath) }

  var contentVersion: String {
    let listing = files.map { file in
      "\(file.relativePath):\(entries[file.id]?.device ?? 0):\(entries[file.id]?.inode ?? 0):\(entries[file.id]?.version ?? "")"
    }.joined(separator: "\n")
    let directoryListing = directories.map { directory in
      let path = directory.relativePath
      let identity = directory.identity
      return "\(path.utf8.count):\(path):\(identity.device):\(identity.inode)"
    }.joined(separator: "\n")
    return Self.version(
      Data(
        "\(rootDevice):\(rootInode):\(incomplete):\(skippedFiles):\(directoryListing)\n\(listing)"
          .utf8))
  }

  static func scan(
    folder: URL, limits: Limits = Limits(), expectedRoot: RootIdentity? = nil,
    cancelled: @Sendable () -> Bool = { false }
  ) throws -> SidebarCatalog {
    let root = folder.standardizedFileURL
    let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw SidebarCatalogError.unavailable }
    defer { Darwin.close(descriptor) }
    var rootMetadata = stat()
    guard fstat(descriptor, &rootMetadata) == 0 else { throw SidebarCatalogError.unavailable }
    if let expectedRoot {
      guard expectedRoot == RootIdentity(device: rootMetadata.st_dev, inode: rootMetadata.st_ino)
      else { throw SidebarCatalogError.unsafeFile }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + limits.scanSeconds
    var visited = 0
    var files: [SidebarFile] = []
    var entries: [String: Entry] = [:]
    var directories: [Directory] = []
    var totalBytes = 0
    var incomplete = false
    var skippedFiles = 0
    let extensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "txt"]

    func check() throws {
      if cancelled() { throw SidebarCatalogError.cancelled }
      if ProcessInfo.processInfo.systemUptime > deadline {
        throw SidebarCatalogError.scanTimedOut
      }
    }

    func walk(_ parent: Int32, _ components: [String]) throws {
      try check()
      guard components.count <= limits.depth else {
        incomplete = true
        return
      }
      let copy = dup(parent)
      guard copy >= 0, let directory = fdopendir(copy) else {
        if copy >= 0 { Darwin.close(copy) }
        skippedFiles += 1
        return
      }
      defer { closedir(directory) }
      var names: [String] = []
      while let item = readdir(directory) {
        try check()
        visited += 1
        guard visited <= limits.directoryEntries else {
          incomplete = true
          return
        }
        let name = withUnsafePointer(to: item.pointee.d_name) {
          $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
            String(validatingCString: $0)
          }
        }
        if let name, !name.hasPrefix(".") { names.append(name) }
      }
      names.sort { $0.localizedStandardCompare($1) == .orderedAscending }
      for name in names {
        try check()
        guard files.count < limits.files else {
          incomplete = true
          return
        }
        var metadata = stat()
        guard fstatat(parent, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
          skippedFiles += 1
          continue
        }
        let kind = metadata.st_mode & S_IFMT
        let path = components + [name]
        if kind == S_IFDIR {
          guard path.count <= limits.depth, directories.count < limits.files else {
            incomplete = true
            continue
          }
          let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
          if child >= 0 {
            defer { Darwin.close(child) }
            var opened = stat()
            guard fstat(child, &opened) == 0,
              opened.st_dev == metadata.st_dev, opened.st_ino == metadata.st_ino
            else {
              skippedFiles += 1
              continue
            }
            directories.append(
              Directory(
                relativePath: path.joined(separator: "/"),
                identity: RootIdentity(device: opened.st_dev, inode: opened.st_ino)))
            try walk(child, path)
          } else {
            skippedFiles += 1
          }
        } else if kind == S_IFREG,
          extensions.contains((name as NSString).pathExtension.lowercased())
        {
          guard metadata.st_size <= limits.fileBytes else {
            skippedFiles += 1
            continue
          }
          guard totalBytes + Int(metadata.st_size) <= limits.totalBytes else {
            incomplete = true
            continue
          }
          do {
            let read = try read(
              rootDescriptor: descriptor, components: path, maximum: limits.fileBytes,
              cancelled: cancelled)
            let data = read.data
            guard let text = decode(data) else {
              skippedFiles += 1
              continue
            }
            guard totalBytes + data.count <= limits.totalBytes else {
              incomplete = true
              continue
            }
            totalBytes += data.count
            let token = UUID().uuidString
            let displayText = text.first == "\u{FEFF}" ? String(text.dropFirst()) : text
            let summary = displayText.split(whereSeparator: \.isNewline).prefix(2)
              .map { String($0.prefix(140)) }.joined(separator: "\n")
            files.append(
              SidebarFile(
                id: token, name: name, relativePath: path.joined(separator: "/"), summary: summary))
            entries[token] = Entry(
              components: path, text: text, version: version(data), device: read.metadata.st_dev,
              inode: read.metadata.st_ino)
          } catch SidebarCatalogError.cancelled { throw SidebarCatalogError.cancelled } catch {
            skippedFiles += 1
          }
        }
      }
    }
    try walk(descriptor, [])
    try check()
    return SidebarCatalog(
      id: UUID().uuidString, root: root, files: files, incomplete: incomplete,
      skippedFiles: skippedFiles, entries: entries, directories: directories,
      limits: limits,
      rootDevice: rootMetadata.st_dev, rootInode: rootMetadata.st_ino)
  }

  func openFile(id fileID: String, catalogID: String, hit: SidebarSearchHit? = nil) throws
    -> OpenedFile
  {
    guard catalogID == id, let entry = entries[fileID] else { throw SidebarCatalogError.staleFile }
    let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw SidebarCatalogError.unavailable }
    defer { Darwin.close(descriptor) }
    var metadata = stat()
    guard fstat(descriptor, &metadata) == 0, metadata.st_dev == rootDevice,
      metadata.st_ino == rootInode
    else { throw SidebarCatalogError.staleFile }
    let read = try Self.read(
      rootDescriptor: descriptor, components: entry.components, maximum: limits.fileBytes)
    let data = read.data
    guard Self.decode(data) != nil else { throw SidebarCatalogError.invalidEncoding }
    guard read.metadata.st_dev == entry.device, read.metadata.st_ino == entry.inode,
      Self.version(data) == entry.version
    else { throw SidebarCatalogError.staleFile }
    var location: SidebarSearchLocation?
    if let hit {
      guard hit.fileID == fileID, hit.fileVersion == entry.version,
        hit.utf16Location >= 0, hit.utf16Length >= 0,
        hit.utf16Location <= entry.text.utf16.count,
        hit.utf16Length <= entry.text.utf16.count - hit.utf16Location
      else { throw SidebarCatalogError.staleFile }
      location = SidebarSearchLocation(
        utf16Location: hit.utf16Location, utf16Length: hit.utf16Length)
    }
    return OpenedFile(
      url: entry.components.reduce(root) { $0.appendingPathComponent($1) }, data: data,
      version: entry.version, location: location,
      // Match URLResourceValues' Date precision before comparing disk baselines.
      modified: Self.modificationDate(read.metadata),
      revalidation: { try self.openFile(id: fileID, catalogID: catalogID, hit: hit) })
  }

  static func version(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func modificationDate(_ metadata: stat) -> Date {
    Date(
      timeIntervalSinceReferenceDate: Double(metadata.st_mtimespec.tv_sec)
        - Date.timeIntervalBetween1970AndReferenceDate
        + Double(metadata.st_mtimespec.tv_nsec) / 1_000_000_000)
  }

  func search(
    _ query: String, options: SidebarSearchOptions,
    cancelled: @Sendable () -> Bool = { false }
  ) throws -> SidebarSearchResult {
    if cancelled() { throw SidebarCatalogError.cancelled }
    guard !query.isEmpty else {
      return SidebarSearchResult(hits: [], truncated: incomplete || skippedFiles > 0)
    }
    guard query.utf16.count <= 2_000 else { throw SidebarCatalogError.invalidPattern }
    var pattern = options.regularExpression ? query : NSRegularExpression.escapedPattern(for: query)
    if options.wholeWord { pattern = "\\b(?:\(pattern))\\b" }
    let flags: NSRegularExpression.Options =
      options.caseSensitive
      ? [.useUnicodeWordBoundaries] : [.caseInsensitive, .useUnicodeWordBoundaries]
    guard let expression = try? NSRegularExpression(pattern: pattern, options: flags) else {
      throw SidebarCatalogError.invalidPattern
    }
    let deadline = ProcessInfo.processInfo.systemUptime + limits.searchSeconds
    var hits: [SidebarSearchHit] = []
    var truncated = incomplete || skippedFiles > 0
    var timedOut = false
    var wasCancelled = false
    for file in files {
      if cancelled() { throw SidebarCatalogError.cancelled }
      if ProcessInfo.processInfo.systemUptime > deadline {
        throw SidebarCatalogError.searchTimedOut
      }
      guard let entry = entries[file.id] else { continue }
      let text = entry.text
      expression.enumerateMatches(
        in: text, options: [.reportProgress], range: NSRange(text.startIndex..., in: text)
      ) { match, _, stop in
        if cancelled() {
          wasCancelled = true
          stop.pointee = true
          return
        }
        if ProcessInfo.processInfo.systemUptime > deadline {
          timedOut = true
          stop.pointee = true
          return
        }
        guard let match else { return }
        guard hits.count < limits.searchHits else {
          truncated = true
          stop.pointee = true
          return
        }
        // Regex offsets may be inside a grapheme (e.g. a combining accent).
        // NSString keeps those valid UTF-16 hits instead of silently discarding them.
        let source = text as NSString
        let prefix = source.substring(to: match.range.location)
        let line = prefix.reduce(into: 1) { if $1.isNewline { $0 += 1 } }
        let lineRange = source.lineRange(for: NSRange(location: match.range.location, length: 0))
        let before = String(
          source.substring(
            with: NSRange(
              location: lineRange.location,
              length: match.range.location - lineRange.location)
          ).suffix(50))
        let after =
          source.substring(from: match.range.location).prefix(120)
          .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        hits.append(
          SidebarSearchHit(
            fileID: file.id, line: line, snippet: before + after,
            hitID: UUID().uuidString, fileVersion: entry.version,
            utf16Location: match.range.location, utf16Length: match.range.length))
      }
      if wasCancelled { throw SidebarCatalogError.cancelled }
      if timedOut { throw SidebarCatalogError.searchTimedOut }
      if truncated && hits.count >= limits.searchHits { break }
    }
    if cancelled() { throw SidebarCatalogError.cancelled }
    return SidebarSearchResult(hits: hits, truncated: truncated)
  }

  private static func decode(_ data: Data) -> String? {
    guard !data.starts(with: [0xFF, 0xFE]), !data.starts(with: [0xFE, 0xFF]),
      !data.starts(with: [0x00, 0x00, 0xFE, 0xFF])
    else { return nil }
    guard String(data: data, encoding: .utf8) != nil else { return nil }
    // Foundation's String(data:encoding:) consumes a leading UTF-8 BOM. Validate
    // with it, then decode exact code units so search ranges remain raw offsets.
    return String(decoding: data, as: UTF8.self)
  }

  private static func read(
    rootDescriptor: Int32, components: [String], maximum: Int,
    cancelled: @Sendable () -> Bool = { false }
  ) throws -> (data: Data, metadata: stat) {
    var current = dup(rootDescriptor)
    guard current >= 0 else { throw SidebarCatalogError.unavailable }
    defer { Darwin.close(current) }
    for (index, name) in components.enumerated() {
      if cancelled() { throw SidebarCatalogError.cancelled }
      guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
        throw SidebarCatalogError.unsafeFile
      }
      let isFile = index == components.count - 1
      let next = openat(
        current, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | (isFile ? O_NONBLOCK : O_DIRECTORY))
      guard next >= 0 else { throw SidebarCatalogError.unsafeFile }
      Darwin.close(current)
      current = next
    }
    var metadata = stat()
    guard fstat(current, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
      throw SidebarCatalogError.unsafeFile
    }
    guard metadata.st_size <= maximum else { throw SidebarCatalogError.sizeLimit }
    var data = Data()
    var bytes = [UInt8](repeating: 0, count: 32_768)
    while true {
      if cancelled() { throw SidebarCatalogError.cancelled }
      let count = Darwin.read(current, &bytes, bytes.count)
      if count < 0 {
        if errno == EINTR { continue }
        throw SidebarCatalogError.unsafeFile
      }
      if count == 0 {
        var after = stat()
        guard fstat(current, &after) == 0, metadata.st_size == after.st_size,
          metadata.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          metadata.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
          metadata.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
          metadata.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
          data.count == after.st_size
        else { throw SidebarCatalogError.staleFile }
        return (data, after)
      }
      guard data.count + count <= maximum else { throw SidebarCatalogError.sizeLimit }
      data.append(contentsOf: bytes.prefix(count))
    }
  }
}

extension SidebarCatalog {
  struct MenuTarget: Equatable, Sendable {
    enum Kind: String, Decodable, Sendable { case root, folder, file }

    let kind: Kind
    fileprivate let components: [String]
    fileprivate let identity: RootIdentity

    var name: String { components.last ?? "" }
    var relativePath: String { components.joined(separator: "/") }

    func identifies(_ url: URL) -> Bool {
      var metadata = stat()
      return fstatat(AT_FDCWD, url.path, &metadata, 0) == 0
        && RootIdentity(device: metadata.st_dev, inode: metadata.st_ino) == identity
    }
  }

  func menuFile(_ id: String) throws -> MenuTarget {
    guard let entry = entries[id] else { throw SidebarCatalogError.staleFile }
    return MenuTarget(
      kind: .file, components: entry.components,
      identity: RootIdentity(device: entry.device, inode: entry.inode))
  }

  func menuFolder(_ path: String) throws -> MenuTarget {
    guard
      let directory = directories.first(where: { $0.relativePath.utf8.elementsEqual(path.utf8) })
    else { throw SidebarCatalogError.staleFile }
    return MenuTarget(
      kind: .folder, components: directory.relativePath.components(separatedBy: "/"),
      identity: directory.identity)
  }

  // Each operation reopens the grant, walks real directories without following
  // links, and verifies the indexed identity before acting on a name.
  struct AuthorizedFolder: Sendable {
    let url: URL
    let identity: RootIdentity

    var rootTarget: MenuTarget { MenuTarget(kind: .root, components: [], identity: identity) }

    func checkedURL(for target: MenuTarget) throws -> URL {
      try withTarget(target) { url, _ in url }
    }

    func create(_ input: String, markdown: Bool, at target: MenuTarget) throws -> MenuTarget? {
      var name = try Self.checkedName(input)
      let lowercase = name.lowercased()
      if markdown, !lowercase.hasSuffix(".md"), !lowercase.hasSuffix(".markdown") { name += ".md" }
      return try withTarget(target) { _, parent in
        let directory: Int32
        if target.kind == .folder {
          directory = openat(parent, target.name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
          guard directory >= 0 else { throw SidebarCatalogError.unsafeFile }
        } else {
          directory = parent
        }
        defer { if directory != parent { Darwin.close(directory) } }
        if target.kind == .folder, Self.identity(of: directory) != target.identity {
          throw SidebarCatalogError.staleFile
        }
        guard markdown else {
          guard mkdirat(directory, name, 0o777) == 0 else { throw Self.writeError() }
          return nil
        }
        let file = openat(
          directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o666)
        guard file >= 0 else { throw Self.writeError() }
        defer { Darwin.close(file) }
        var metadata = stat()
        guard fstat(file, &metadata) == 0 else { throw Self.writeError() }
        let components =
          target.kind == .file ? Array(target.components.dropLast()) : target.components
        return MenuTarget(
          kind: .file, components: components + [name],
          identity: RootIdentity(device: metadata.st_dev, inode: metadata.st_ino))
      }
    }

    func openCreatedMarkdown(_ target: MenuTarget) throws -> OpenedFile {
      guard target.kind == .file else { throw SidebarCatalogError.unsafeFile }
      return try withTarget(target) { url, parent in
        let read = try SidebarCatalog.read(
          rootDescriptor: parent, components: [target.name], maximum: 0)
        guard
          RootIdentity(device: read.metadata.st_dev, inode: read.metadata.st_ino) == target.identity
        else { throw SidebarCatalogError.staleFile }
        return OpenedFile(
          url: url, data: read.data, version: SidebarCatalog.version(read.data), location: nil,
          modified: SidebarCatalog.modificationDate(read.metadata),
          revalidation: { try self.openCreatedMarkdown(target) })
      }
    }

    func rename(_ target: MenuTarget, to input: String) throws -> URL {
      guard target.kind != .root else { throw SidebarCatalogError.unsafeFile }
      let name = try Self.checkedName(input)
      return try withTarget(target) { url, parent in
        var existing = stat()
        guard fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) != 0 else {
          throw SidebarCatalogError.nameConflict
        }
        guard errno == ENOENT else { throw Self.writeError() }
        guard renameatx_np(parent, target.name, parent, name, UInt32(RENAME_EXCL)) == 0 else {
          throw Self.writeError()
        }
        return url.deletingLastPathComponent().appendingPathComponent(name)
      }
    }

    func trash(_ target: MenuTarget, using trashItem: (URL) throws -> Void) throws {
      guard target.kind != .root else { throw SidebarCatalogError.unsafeFile }
      try withTarget(target) { url, _ in try trashItem(url) }
    }

    private func withTarget<T>(_ target: MenuTarget, _ action: (URL, Int32) throws -> T) throws -> T
    {
      let root = url.standardizedFileURL
      let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
      var descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard descriptor >= 0 else { throw SidebarCatalogError.unavailable }
      defer { Darwin.close(descriptor) }
      guard Self.identity(of: descriptor) == identity else { throw SidebarCatalogError.unsafeFile }
      var parent = resolvedRoot
      for component in target.components.dropLast() {
        let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard next >= 0 else { throw SidebarCatalogError.unsafeFile }
        Darwin.close(descriptor)
        descriptor = next
        parent.appendPathComponent(component, isDirectory: true)
      }
      let resolvedParent = parent.resolvingSymlinksInPath().standardizedFileURL
      // Check the path used for URL-based APIs too, including root replacement.
      guard resolvedParent.path == parent.standardizedFileURL.path,
        resolvedParent.pathComponents.starts(with: resolvedRoot.pathComponents),
        try SidebarCatalog.rootIdentity(folder: resolvedRoot) == identity,
        let parentIdentity = Self.identity(of: descriptor),
        try SidebarCatalog.rootIdentity(folder: resolvedParent) == parentIdentity
      else { throw SidebarCatalogError.unsafeFile }
      if target.kind == .root { return try action(resolvedRoot, descriptor) }
      var metadata = stat()
      guard fstatat(descriptor, target.name, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
        metadata.st_mode & S_IFMT == (target.kind == .file ? S_IFREG : S_IFDIR),
        RootIdentity(device: metadata.st_dev, inode: metadata.st_ino) == target.identity
      else { throw SidebarCatalogError.staleFile }
      return try action(resolvedParent.appendingPathComponent(target.name), descriptor)
    }

    private static func identity(of descriptor: Int32) -> RootIdentity? {
      var metadata = stat()
      guard fstat(descriptor, &metadata) == 0 else { return nil }
      return RootIdentity(device: metadata.st_dev, inode: metadata.st_ino)
    }

    private static func checkedName(_ name: String) throws -> String {
      let forbidden = CharacterSet(charactersIn: "/:\0")
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name != ".",
        name != "..", name.rangeOfCharacter(from: forbidden) == nil
      else { throw SidebarCatalogError.invalidName }
      return name
    }

    private static func writeError() -> SidebarCatalogError {
      errno == EEXIST ? .nameConflict : .writeFailed
    }
  }
}
