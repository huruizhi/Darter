import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum LocalImageError: LocalizedError, Equatable {
  case invalidSource
  case unsupportedFormat
  case sizeLimit
  case unsafePath
  case unauthorizedDirectory
  case checksumMismatch
  case targetConflict
  case corruptManifest
  case unresolvedMarkdownOwner

  var errorDescription: String? {
    switch self {
    case .invalidSource: "图片来源不存在、不是普通文件或不可读取。"
    case .unsupportedFormat: "图片格式不受支持或文件内容与图片不符。"
    case .sizeLimit: "图片超过 25 MiB 限制。"
    case .unsafePath: "图片路径包含不安全的符号链接或越界组件。"
    case .unauthorizedDirectory: "尚未取得目标资源目录的写入授权。"
    case .checksumMismatch: "图片复制后的 SHA-256 校验失败。"
    case .targetConflict: "目标已有同名但内容不同的图片。"
    case .corruptManifest: "图片恢复清单损坏或与磁盘字节不一致。"
    case .unresolvedMarkdownOwner: "图片引用未完成安全路径确认，已阻止保存。"
    }
  }
}

struct LocalImageAsset: Codable, Equatable {
  static func isDraftURI(_ uri: String) -> Bool { uri.lowercased().hasPrefix("darter-draft:") }

  enum Ownership: String, Codable { case session, operation, none }
  enum State: String, Codable { case draft, awaitingMarkdown, published, reused }
  enum Insertion: String, Codable { case pending, accepted }
  enum RecoveryDisposition: String, Codable {
    case pendingConfirmation
    case confirming
    case handedOff
  }

  struct ImportIntent: Codable, Equatable {
    enum RecoveryState: String, Codable { case active, requiresConfirmation }
    let documentID: String
    let sessionID: UUID
    let documentEpoch: UUID
    let revision: Int
    let selectionAnchor: Int?
    let selectionHead: Int?
    var recoveryState: RecoveryState
  }

  let id: UUID
  let originalName: String
  var markdownURI: String
  var storageURL: URL
  let sha256: String
  let byteCount: Int
  let mimeType: String
  var ownership: Ownership
  var state: State
  var insertion: Insertion
  var pendingSaveID: UUID?
  var importIntent: ImportIntent?
  var recoveryIntent: ImportIntent?
  var recoveryDisposition: RecoveryDisposition?
}

struct LocalImageSavePlan: Equatable {
  struct Item: Equatable {
    let assetID: UUID
    let sourceURL: URL
    let targetURL: URL
    let sha256: String
    let targetURI: String
    let reused: Bool
  }

  let id: UUID
  let sessionID: UUID
  let documentURL: URL
  let authorizedDirectory: URL
  let rewrites: [String: String]
  let items: [Item]
}

struct LocalImageInspection: Equatable {
  let sha256: String
  let mimeType: String
}

final class LocalImageStore {
  struct RecoveryCandidate: Equatable {
    let sessionID: UUID
    let documentID: String
    let assets: [LocalImageAsset]
  }

  struct RecoveryDiscovery: Equatable {
    var pending: [RecoveryCandidate] = []
    var rejected: [URL] = []
  }

  let root: URL

  init(root: URL) {
    self.root = root.standardizedFileURL
  }

  func begin(documentID: String, sessionID: UUID = UUID()) throws -> LocalImageSession {
    try LocalImageSession(root: root, documentID: documentID, sessionID: sessionID)
  }

  func discoverRecovery() -> RecoveryDiscovery {
    var discovery = RecoveryDiscovery()
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
    let directories =
      (try? FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: Array(keys),
        options: [.skipsHiddenFiles])) ?? []
    for directory in directories.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
      do {
        let values = try directory.resourceValues(forKeys: keys)
        guard let sessionID = UUID(uuidString: directory.lastPathComponent),
          directory.lastPathComponent == sessionID.uuidString.lowercased()
        else { continue }
        guard values.isDirectory == true, values.isSymbolicLink != true else {
          discovery.rejected.append(directory)
          continue
        }
        let identity = try LocalImageSession.manifestIdentity(in: directory)
        guard identity.sessionID == sessionID else { throw LocalImageError.corruptManifest }
        let session = try begin(documentID: identity.documentID, sessionID: sessionID)
        let pendingIDs = session.assets.filter {
          $0.insertion == .pending
            && ($0.state == .draft || $0.state == .awaitingMarkdown)
        }.map(\.id)
        guard !pendingIDs.isEmpty else { continue }
        for assetID in pendingIDs {
          try session.requireInsertionConfirmation(assetID: assetID)
        }
        discovery.pending.append(
          RecoveryCandidate(
            sessionID: sessionID, documentID: identity.documentID,
            assets: session.assets.filter { pendingIDs.contains($0.id) }))
      } catch {
        discovery.rejected.append(directory)
      }
    }
    return discovery
  }
}

final class LocalImageSession {
  struct ImportSource {
    fileprivate let data: Data
    fileprivate let name: String
    fileprivate let image: (mime: String, extension: String)
  }

  struct SavePublicationClaim {
    fileprivate let owner: UUID
    fileprivate let href: String
    fileprivate let file: URL
    fileprivate let authorizedDirectory: URL
    fileprivate let sha256: String
  }

  private struct Manifest: Codable {
    let schema: Int
    let sessionID: UUID
    let documentID: String
    var assets: [LocalImageAsset]
  }

  fileprivate static func manifestIdentity(in directory: URL) throws -> (
    sessionID: UUID, documentID: String
  ) {
    let manifestURL = directory.appendingPathComponent("manifest.json")
    do {
      let manifest = try JSONDecoder().decode(
        Manifest.self, from: readRegularFile(manifestURL))
      guard [1, 2, 3].contains(manifest.schema), !manifest.documentID.isEmpty else {
        throw LocalImageError.corruptManifest
      }
      return (manifest.sessionID, manifest.documentID)
    } catch let error as LocalImageError {
      throw error
    } catch {
      throw LocalImageError.corruptManifest
    }
  }

  static let maximumBytes = 25 * 1024 * 1024
  private static let provisionalPublications = ProvisionalImagePublications()
  static var hasPendingPublications: Bool { provisionalPublications.hasEntries }
  private let root: URL
  private let directory: URL
  private let manifestURL: URL
  let documentID: String
  let sessionID: UUID
  private(set) var assets: [LocalImageAsset]
  let wasRestored: Bool

  fileprivate init(root: URL, documentID: String, sessionID: UUID) throws {
    guard !documentID.isEmpty else { throw LocalImageError.corruptManifest }
    self.root = root
    self.documentID = documentID
    self.sessionID = sessionID
    directory = root.appendingPathComponent(sessionID.uuidString.lowercased(), isDirectory: true)
    manifestURL = directory.appendingPathComponent("manifest.json")
    if FileManager.default.fileExists(atPath: manifestURL.path) {
      wasRestored = true
      do {
        let manifestData: Data
        do {
          manifestData = try Self.readRegularFile(manifestURL)
        } catch {
          throw LocalImageError.corruptManifest
        }
        let manifest = try JSONDecoder().decode(
          Manifest.self, from: manifestData)
        guard [1, 2, 3].contains(manifest.schema), manifest.sessionID == sessionID,
          manifest.documentID == documentID
        else { throw LocalImageError.corruptManifest }
        for asset in manifest.assets {
          if let intent = asset.importIntent {
            guard !intent.documentID.isEmpty, intent.sessionID == sessionID,
              intent.revision >= 0,
              (intent.selectionAnchor == nil) == (intent.selectionHead == nil),
              (intent.selectionAnchor ?? 0) >= 0, (intent.selectionHead ?? 0) >= 0
            else { throw LocalImageError.corruptManifest }
          }
          if let intent = asset.recoveryIntent {
            guard intent.documentID == documentID, intent.sessionID == sessionID,
              intent.revision >= 0, intent.recoveryState == .active,
              intent.selectionAnchor != nil, intent.selectionHead != nil,
              (intent.selectionAnchor ?? 0) >= 0, (intent.selectionHead ?? 0) >= 0,
              asset.recoveryDisposition != nil
            else { throw LocalImageError.corruptManifest }
          }
          if asset.recoveryDisposition == .confirming && asset.recoveryIntent == nil {
            throw LocalImageError.corruptManifest
          }
          if asset.recoveryDisposition == .handedOff,
            asset.insertion != .accepted || asset.recoveryIntent == nil
          {
            throw LocalImageError.corruptManifest
          }
          try Self.validateStoredAsset(asset, inside: directory)
        }
        assets = manifest.assets
      } catch let error as LocalImageError {
        throw error
      } catch {
        throw LocalImageError.corruptManifest
      }
    } else {
      wasRestored = false
      assets = []
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try persist()
    }
  }

  deinit {
    // A remaining manifest can recover the owner in a different session.
    for asset in assets { Self.provisionalPublications.retainOwner(asset.id) }
  }

  @discardableResult
  func importFile(
    from sourceURL: URL,
    preferredName: String? = nil,
    documentURL: URL?,
    authorizedDirectory: URL?,
    importIntent: LocalImageAsset.ImportIntent? = nil
  ) throws -> LocalImageAsset {
    try importSource(
      Self.fileImportSource(from: sourceURL, preferredName: preferredName),
      documentURL: documentURL,
      authorizedDirectory: authorizedDirectory,
      importIntent: importIntent)
  }

  static func fileImportSource(from url: URL, preferredName: String? = nil) throws -> ImportSource {
    guard url.isFileURL, [nil, "", "localhost"].contains(url.host?.lowercased()) else {
      throw LocalImageError.invalidSource
    }
    let data = try readRegularFile(url)
    return try checkedImportSource(
      data, extension: url.pathExtension, name: preferredName ?? url.lastPathComponent)
  }

  static func inspectExternalFile(_ url: URL) throws -> LocalImageInspection {
    let data = try readRegularFile(url)
    let image = try inspectImage(data, sourceExtension: url.pathExtension)
    return LocalImageInspection(sha256: sha256(data), mimeType: image.mime)
  }

  @discardableResult
  func importBitmapPNG(
    _ data: Data,
    preferredName: String = "Pasted Image.png",
    documentURL: URL?,
    authorizedDirectory: URL?,
    importIntent: LocalImageAsset.ImportIntent? = nil
  ) throws -> LocalImageAsset {
    try importSource(
      Self.bitmapImportSource(data, preferredName: preferredName),
      documentURL: documentURL,
      authorizedDirectory: authorizedDirectory,
      importIntent: importIntent)
  }

  static func bitmapImportSource(
    _ data: Data, preferredName: String = "Pasted Image.png"
  ) throws -> ImportSource {
    try checkedImportSource(data, extension: "png", name: preferredName)
  }

  private static func checkedImportSource(
    _ data: Data, extension sourceExtension: String, name: String
  ) throws -> ImportSource {
    guard data.count <= maximumBytes else { throw LocalImageError.sizeLimit }
    return ImportSource(
      data: data, name: name, image: try inspectImage(data, sourceExtension: sourceExtension))
  }

  func importSource(
    _ source: ImportSource,
    documentURL: URL?,
    authorizedDirectory: URL?,
    importIntent: LocalImageAsset.ImportIntent?,
    rollbackPublicationOnRejection: Bool = false
  ) throws -> LocalImageAsset {
    let (data, image) = (source.data, source.image)
    let requestedName = Self.safeFilename(
      source.name, preferredExtension: image.extension)
    let checksum = Self.sha256(data)
    let id = UUID()
    let asset: LocalImageAsset
    let ownsNewFile: Bool

    if let documentURL {
      guard let authorizedDirectory else { throw LocalImageError.unauthorizedDirectory }
      let assetsDirectory = try Self.assetsDirectory(
        documentURL: documentURL, authorizedDirectory: authorizedDirectory)
      try FileManager.default.createDirectory(
        at: assetsDirectory, withIntermediateDirectories: true)
      let allocated = try Self.allocate(
        preferredName: requestedName, dataSHA: checksum, in: assetsDirectory)
      ownsNewFile = !allocated.reused
      let directoryName = documentURL.deletingPathExtension().lastPathComponent + ".assets"
      asset = LocalImageAsset(
        id: id,
        originalName: requestedName,
        markdownURI: Self.percentEncode(directoryName) + "/" + Self.percentEncode(allocated.name),
        storageURL: allocated.url,
        sha256: checksum,
        byteCount: data.count,
        mimeType: image.mime,
        ownership: allocated.reused ? .none : .operation,
        state: allocated.reused ? .reused : .published,
        insertion: .pending, pendingSaveID: nil, importIntent: importIntent,
        recoveryIntent: nil, recoveryDisposition: nil)
    } else {
      let imports = directory.appendingPathComponent("imports", isDirectory: true)
      try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
      let allocated = try Self.allocate(
        preferredName: requestedName, dataSHA: checksum, in: imports)
      ownsNewFile = !allocated.reused
      asset = LocalImageAsset(
        id: id,
        originalName: allocated.name,
        markdownURI: "darter-draft://asset/\(id.uuidString.lowercased())",
        storageURL: allocated.url,
        sha256: checksum,
        byteCount: data.count,
        mimeType: image.mime,
        ownership: .session,
        state: .draft,
        insertion: .pending, pendingSaveID: nil, importIntent: importIntent,
        recoveryIntent: nil, recoveryDisposition: nil)
    }
    // Reused draft imports may share bytes even though their draft URIs differ.
    if ownsNewFile { try Self.writeNewFile(data, to: asset.storageURL) }
    do {
      guard try Self.sha256(Self.readRegularFile(asset.storageURL)) == checksum else {
        throw LocalImageError.checksumMismatch
      }
      assets.append(asset)
      try persist()
      if asset.state == .reused {
        Self.provisionalPublications.addPendingOwner(asset)
      } else if asset.state == .published, rollbackPublicationOnRejection, let authorizedDirectory {
        Self.provisionalPublications.begin(asset, authorizedDirectory: authorizedDirectory)
      }
    } catch {
      if assets.last?.id == id { assets.removeLast() }
      if ownsNewFile { try Self.removeVerifiedFile(at: asset.storageURL, sha256: asset.sha256) }
      throw error
    }
    return asset
  }

  func discardUninsertedImage(assetID: UUID, authorizedDirectory: URL?) throws {
    guard let index = assets.firstIndex(where: { $0.id == assetID }),
      assets[index].insertion == .pending
    else { return }
    let asset = assets[index]
    let root = asset.state == .draft ? directory : authorizedDirectory
    let accessed = authorizedDirectory?.startAccessingSecurityScopedResource() ?? false
    defer { if accessed { authorizedDirectory?.stopAccessingSecurityScopedResource() } }
    let sharesStorage = assets.contains {
      $0.id != assetID && $0.storageURL.standardizedFileURL == asset.storageURL.standardizedFileURL
    }
    let ownsDraftFile = asset.state == .draft && asset.ownership == .session
    let canRemove = {
      ownsDraftFile || Self.provisionalPublications.canRemove(assetID, at: asset.storageURL)
    }
    let removesFile = !sharesStorage && canRemove()
    if removesFile {
      guard let root,
        asset.storageURL.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"),
        !Self.hasSymlinkComponent(from: root, to: asset.storageURL)
      else { throw LocalImageError.unsafePath }
    }
    assets.remove(at: index)
    do { try persist() } catch {
      assets.insert(asset, at: index)
      throw error
    }
    if removesFile {
      do {
        try Self.removeVerifiedFile(at: asset.storageURL, sha256: asset.sha256, ifOwned: canRemove)
      } catch {
        assets.insert(asset, at: index)
        try persist()
        throw error
      }
    }
    Self.provisionalPublications.discardOwner(assetID)
  }

  private static func removeVerifiedFile(
    at file: URL, sha256 checksum: String, ifOwned: () -> Bool = { true }
  )
    throws
  {
    guard FileManager.default.fileExists(atPath: file.path),
      let bytes = try? readRegularFile(file), sha256(bytes) == checksum, ifOwned()
    else { return }
    try FileManager.default.removeItem(at: file)
  }

  static func reservePublicationsForSave(
    ownerURIs: [String], documentURL: URL, documentDirectory: URL? = nil
  ) -> [SavePublicationClaim] {
    let pendingDirectories = provisionalPublications.authorizedDirectories()
    guard !pendingDirectories.isEmpty else { return [] }
    let directories = documentDirectory.map { Set([$0]) } ?? pendingDirectories
    let localURIs = Set(LocalImageMigrationCoordinator.localImageURIs(in: ownerURIs))
    var claims: [SavePublicationClaim] = []
    var claimed = Set<URL>()
    for directory in directories {
      let accessed = directory.startAccessingSecurityScopedResource()
      defer { if accessed { directory.stopAccessingSecurityScopedResource() } }
      for uri in localURIs {
        guard
          let file = try? LocalImageMigrationCoordinator.resolveExistingImage(
            uri: uri, documentURL: documentURL, authorizedDirectory: directory),
          !claimed.contains(file),
          let claim = provisionalPublications.reserveSave(at: file, href: uri)
        else { continue }
        claimed.insert(file)
        claims.append(claim)
      }
    }
    return claims
  }

  static func reconcileSavePublications(
    _ claims: [SavePublicationClaim], diskOwnerURIs: [String]?, documentURL: URL,
    documentDirectory: URL?
  ) {
    guard let diskOwnerURIs else {
      // When the saved owners cannot be proved, keep bytes already reserved by
      // this save. Neither a failed read nor a lost Web page proves no owner.
      finishSavePublications(claims, committed: true)
      return
    }
    // Re-resolve aliases under the saving document's grant. Exact URI matches
    // also protect owners if the resource cannot be read during settlement.
    let diskClaims = reservePublicationsForSave(
      ownerURIs: diskOwnerURIs, documentURL: documentURL, documentDirectory: documentDirectory)
    finishSavePublications(diskClaims, committed: true)
    let diskOwners = Set(diskOwnerURIs)
    finishSavePublications(claims.filter { diskOwners.contains($0.href) }, committed: true)
    finishSavePublications(claims.filter { !diskOwners.contains($0.href) }, committed: false)
  }

  static func finishSavePublications(_ claims: [SavePublicationClaim], committed: Bool) {
    for claim in claims {
      if committed {
        provisionalPublications.retainOwner(claim.owner)
      } else {
        let directory = claim.authorizedDirectory
        let accessed = directory.startAccessingSecurityScopedResource()
        defer { if accessed { directory.stopAccessingSecurityScopedResource() } }
        let canRemove = { provisionalPublications.canRemove(claim.owner, at: claim.file) }
        if canRemove(), !hasSymlinkComponent(from: directory, to: claim.file) {
          try? removeVerifiedFile(at: claim.file, sha256: claim.sha256, ifOwned: canRemove)
        }
        provisionalPublications.discardOwner(claim.owner)
      }
    }
  }

  func markInsertionAccepted(assetID: UUID) throws {
    guard let index = assets.firstIndex(where: { $0.id == assetID }) else {
      throw LocalImageError.corruptManifest
    }
    assets[index].insertion = .accepted
    Self.provisionalPublications.retainOwner(assetID)
    try persist()
  }

  func requireConfirmedDraftImages(in owners: [String]) throws {
    let confirmed = Set(
      assets.filter {
        ($0.state == .draft || $0.state == .awaitingMarkdown) && $0.insertion == .accepted
      }.map(\.markdownURI))
    guard owners.allSatisfy({ !LocalImageAsset.isDraftURI($0) || confirmed.contains($0) }) else {
      throw LocalImageError.unresolvedMarkdownOwner
    }
  }

  func requireInsertionConfirmation(assetID: UUID) throws {
    guard let index = assets.firstIndex(where: { $0.id == assetID }),
      assets[index].insertion == .pending
    else { throw LocalImageError.corruptManifest }
    let previous = assets[index]
    var intent =
      assets[index].importIntent
      ?? LocalImageAsset.ImportIntent(
        documentID: documentID, sessionID: sessionID,
        documentEpoch: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
        revision: 0, selectionAnchor: nil, selectionHead: nil,
        recoveryState: .requiresConfirmation)
    intent.recoveryState = .requiresConfirmation
    assets[index].importIntent = intent
    assets[index].recoveryDisposition = .pendingConfirmation
    do { try persist() } catch {
      assets[index] = previous
      throw error
    }
  }

  @discardableResult
  func beginRecoveredInsertion(
    assetID: UUID,
    freshIntent: LocalImageAsset.ImportIntent
  ) throws -> LocalImageAsset {
    guard let index = assets.firstIndex(where: { $0.id == assetID }),
      assets[index].insertion == .pending,
      assets[index].recoveryDisposition != .confirming,
      freshIntent.documentID == documentID,
      freshIntent.sessionID == sessionID,
      freshIntent.recoveryState == .active,
      freshIntent.revision >= 0,
      freshIntent.selectionAnchor != nil,
      freshIntent.selectionHead != nil,
      (freshIntent.selectionAnchor ?? -1) >= 0,
      (freshIntent.selectionHead ?? -1) >= 0
    else { throw LocalImageError.corruptManifest }
    let previous = assets[index]
    assets[index].recoveryIntent = freshIntent
    assets[index].recoveryDisposition = .confirming
    do { try persist() } catch {
      assets[index] = previous
      throw error
    }
    return assets[index]
  }

  func cancelRecoveredInsertion(assetID: UUID) throws {
    guard let index = assets.firstIndex(where: { $0.id == assetID }),
      assets[index].insertion == .pending
    else { throw LocalImageError.corruptManifest }
    let previous = assets[index]
    assets[index].recoveryDisposition = .pendingConfirmation
    do { try persist() } catch {
      assets[index] = previous
      throw error
    }
  }

  func completeRecoveredInsertion(
    assetID: UUID,
    freshIntent: LocalImageAsset.ImportIntent
  ) throws {
    guard let index = assets.firstIndex(where: { $0.id == assetID }),
      assets[index].insertion == .pending,
      assets[index].recoveryDisposition == .confirming,
      assets[index].recoveryIntent == freshIntent
    else { throw LocalImageError.corruptManifest }
    let previous = assets[index]
    assets[index].insertion = .accepted
    assets[index].recoveryDisposition = .handedOff
    do { try persist() } catch {
      assets[index] = previous
      throw error
    }
  }

  func prepareFirstSave(
    documentURL: URL,
    authorizedDirectory: URL,
    ownerURIs: [String],
    migrationDestinations: Set<URL> = []
  ) throws -> LocalImageSavePlan {
    let assetsDirectory = try Self.assetsDirectory(
      documentURL: documentURL, authorizedDirectory: authorizedDirectory)
    let directoryPath = assetsDirectory.path.lowercased()
    let migrationReservedNames = try Set(
      migrationDestinations.compactMap { url -> String? in
        let path = url.path.lowercased()
        guard path != directoryPath, !directoryPath.hasPrefix(path + "/") else {
          throw LocalImageError.targetConflict
        }
        let prefix = directoryPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return path.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
      })
    var reservedNames = Set<String>()
    var rewrites: [String: String] = [:]
    var items: [LocalImageSavePlan.Item] = []
    let directoryName = documentURL.deletingPathExtension().lastPathComponent + ".assets"
    let owners = Set(ownerURIs)
    for asset in assets
    where
      (asset.state == .draft || asset.state == .awaitingMarkdown)
      && asset.insertion == .accepted
      && owners.contains(asset.markdownURI)
    {
      try Self.validateStoredAsset(asset, inside: directory)
      let allocation = try Self.allocate(
        preferredName: asset.originalName,
        dataSHA: asset.sha256,
        in: assetsDirectory,
        additionallyReserved: reservedNames, migrationReserved: migrationReservedNames)
      reservedNames.insert(allocation.name)
      let uri = Self.percentEncode(directoryName) + "/" + Self.percentEncode(allocation.name)
      if asset.markdownURI != uri { rewrites[asset.markdownURI] = uri }
      items.append(
        .init(
          assetID: asset.id,
          sourceURL: asset.storageURL,
          targetURL: allocation.url,
          sha256: asset.sha256,
          targetURI: uri,
          reused: allocation.reused))
    }
    return LocalImageSavePlan(
      id: UUID(), sessionID: sessionID, documentURL: documentURL,
      authorizedDirectory: authorizedDirectory.standardizedFileURL,
      rewrites: rewrites, items: items)
  }

  func publish(_ plan: LocalImageSavePlan) throws {
    guard plan.sessionID == sessionID else { throw LocalImageError.corruptManifest }
    _ = try Self.assetsDirectory(
      documentURL: plan.documentURL, authorizedDirectory: plan.authorizedDirectory)
    var updates: [UUID: LocalImageSavePlan.Item] = [:]
    for item in plan.items {
      guard let asset = assets.first(where: { $0.id == item.assetID }),
        asset.sha256 == item.sha256, asset.storageURL == item.sourceURL
      else { throw LocalImageError.corruptManifest }
      let bytes = try Self.readRegularFile(item.sourceURL)
      guard Self.sha256(bytes) == item.sha256 else { throw LocalImageError.checksumMismatch }
      try FileManager.default.createDirectory(
        at: item.targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      if FileManager.default.fileExists(atPath: item.targetURL.path) {
        let existing = try Self.readRegularFile(item.targetURL)
        guard Self.sha256(existing) == item.sha256 else { throw LocalImageError.targetConflict }
      } else {
        try Self.atomicWrite(bytes, to: item.targetURL)
      }
      guard Self.sha256(try Self.readRegularFile(item.targetURL)) == item.sha256 else {
        throw LocalImageError.checksumMismatch
      }
      updates[item.assetID] = item
    }
    for index in assets.indices {
      guard let item = updates[assets[index].id] else { continue }
      assets[index].state = .awaitingMarkdown
      assets[index].ownership = item.reused ? .none : .operation
      assets[index].pendingSaveID = plan.id
    }
    try persist()
  }

  func confirmMarkdownCommit(_ plan: LocalImageSavePlan) throws {
    guard plan.sessionID == sessionID else { throw LocalImageError.corruptManifest }
    let updates = Dictionary(uniqueKeysWithValues: plan.items.map { ($0.assetID, $0) })
    for index in assets.indices {
      guard let item = updates[assets[index].id],
        assets[index].state == .awaitingMarkdown,
        assets[index].pendingSaveID == plan.id
      else { continue }
      assets[index].markdownURI = item.targetURI
      assets[index].state = item.reused ? .reused : .published
      assets[index].pendingSaveID = nil
    }
    try persist()
  }

  func validateMarkdownOwners(_ ownerURIs: [String], for plan: LocalImageSavePlan) throws {
    guard plan.sessionID == sessionID else { throw LocalImageError.corruptManifest }
    let owners = Set(ownerURIs)
    for item in plan.items {
      guard let asset = assets.first(where: { $0.id == item.assetID }),
        asset.sha256 == item.sha256,
        !owners.contains(asset.markdownURI),
        owners.contains(item.targetURI)
      else { throw LocalImageError.unresolvedMarkdownOwner }
    }
  }

  func retireTransferredStorageIfPossible() throws {
    guard !assets.isEmpty,
      assets.allSatisfy({
        $0.insertion == .accepted && ($0.state == .published || $0.state == .reused)
      })
    else { return }
    assets.removeAll()
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
  }

  func abandonRecovery() throws {
    let abandoned = assets.filter { $0.insertion == .pending }
    guard !abandoned.isEmpty else { return }
    let remaining = assets.filter { $0.insertion != .pending }
    let previous = assets
    assets = remaining
    do { try persist() } catch {
      assets = previous
      throw error
    }
    let retainedStorage = Set(remaining.map { $0.storageURL.standardizedFileURL })
    for asset in abandoned {
      let storage = asset.storageURL.standardizedFileURL
      guard storage.path.hasPrefix(directory.standardizedFileURL.path + "/"),
        !retainedStorage.contains(storage),
        FileManager.default.fileExists(atPath: storage.path)
      else { continue }
      try FileManager.default.removeItem(at: storage)
    }
  }

  private func persist() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let manifest = Manifest(schema: 3, sessionID: sessionID, documentID: documentID, assets: assets)
    try Self.atomicWrite(try JSONEncoder().encode(manifest), to: manifestURL)
  }

  private static func validateStoredAsset(_ asset: LocalImageAsset, inside session: URL) throws {
    let storage = asset.storageURL.standardizedFileURL
    let sessionOwned = asset.state == .draft || asset.state == .awaitingMarkdown
    guard !sessionOwned || storage.path.hasPrefix(session.standardizedFileURL.path + "/"),
      asset.byteCount >= 0, asset.byteCount <= maximumBytes
    else { throw LocalImageError.corruptManifest }
    do {
      let bytes = try readRegularFile(storage)
      guard bytes.count == asset.byteCount, sha256(bytes) == asset.sha256 else {
        throw LocalImageError.corruptManifest
      }
    } catch {
      throw LocalImageError.corruptManifest
    }
  }

  private static func readRegularFile(_ url: URL) throws -> Data {
    var information = stat()
    guard lstat(url.path, &information) == 0,
      (information.st_mode & S_IFMT) == S_IFREG
    else { throw LocalImageError.invalidSource }
    guard information.st_size >= 0, information.st_size <= maximumBytes else {
      throw LocalImageError.sizeLimit
    }
    let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw LocalImageError.invalidSource }
    defer { close(descriptor) }
    var data = Data(count: Int(information.st_size))
    let count = data.withUnsafeMutableBytes { bytes -> Int in
      guard let base = bytes.baseAddress else { return 0 }
      var offset = 0
      while offset < bytes.count {
        let amount = Darwin.read(descriptor, base.advanced(by: offset), bytes.count - offset)
        if amount <= 0 { return amount < 0 ? -1 : offset }
        offset += amount
      }
      return offset
    }
    guard count == data.count else { throw LocalImageError.invalidSource }
    return data
  }

  private static func inspectImage(
    _ data: Data, sourceExtension: String
  ) throws -> (mime: String, extension: String) {
    guard !data.isEmpty,
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetCount(source) > 0,
      let type = CGImageSourceGetType(source) as String?,
      let uniformType = UTType(type), uniformType.conforms(to: .image),
      uniformType != .svg,
      CGImageSourceCreateImageAtIndex(source, 0, nil) != nil,
      let mime = uniformType.preferredMIMEType,
      let preferredExtension = uniformType.preferredFilenameExtension
    else { throw LocalImageError.unsupportedFormat }
    let supported = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    guard supported.contains(mime) else { throw LocalImageError.unsupportedFormat }
    let requested = sourceExtension.lowercased()
    let compatible =
      requested.isEmpty || requested == preferredExtension.lowercased()
      || (mime == "image/jpeg" && ["jpg", "jpeg"].contains(requested))
    guard compatible else { throw LocalImageError.unsupportedFormat }
    return (mime, preferredExtension.lowercased())
  }

  private static func assetsDirectory(documentURL: URL, authorizedDirectory: URL) throws -> URL {
    let grant = authorizedDirectory.standardizedFileURL
    let parent = documentURL.deletingLastPathComponent().standardizedFileURL
    guard parent.path == grant.path || parent.path.hasPrefix(grant.path + "/"),
      !hasSymlinkComponent(from: grant, to: parent)
    else { throw LocalImageError.unauthorizedDirectory }
    let name = documentURL.deletingPathExtension().lastPathComponent + ".assets"
    guard !name.isEmpty, name != ".assets", !name.contains("/") else {
      throw LocalImageError.unsafePath
    }
    let directory = parent.appendingPathComponent(name, isDirectory: true)
    guard !hasSymlinkComponent(from: grant, to: directory) else { throw LocalImageError.unsafePath }
    return directory
  }

  private static func hasSymlinkComponent(from root: URL, to target: URL) -> Bool {
    var current = root.standardizedFileURL
    let rootCount = current.pathComponents.count
    for component in target.standardizedFileURL.pathComponents.dropFirst(rootCount) {
      current.appendPathComponent(component)
      var information = stat()
      if lstat(current.path, &information) == 0,
        (information.st_mode & S_IFMT) == S_IFLNK
      {
        return true
      }
    }
    return false
  }

  private static func safeFilename(_ raw: String, preferredExtension: String) -> String {
    let component = URL(fileURLWithPath: raw).lastPathComponent
    var base = URL(fileURLWithPath: component).deletingPathExtension().lastPathComponent
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if base.isEmpty || base == "." || base == ".." { base = "image" }
    base = base.replacingOccurrences(of: "/", with: "-")
      .replacingOccurrences(of: ":", with: "-")
    return "\(base).\(preferredExtension)"
  }

  private static func allocate(
    preferredName: String,
    dataSHA: String,
    in directory: URL,
    additionallyReserved: Set<String> = [],
    migrationReserved: Set<String> = []
  ) throws -> (url: URL, name: String, reused: Bool) {
    let fileURL = URL(fileURLWithPath: preferredName)
    let base = fileURL.deletingPathExtension().lastPathComponent
    let ext = fileURL.pathExtension
    var index = 1
    while true {
      let suffix = index == 1 ? "" : "-\(index)"
      let name = ext.isEmpty ? base + suffix : "\(base)\(suffix).\(ext)"
      if additionallyReserved.contains(name) || migrationReserved.contains(name.lowercased()) {
        index += 1
        continue
      }
      let url = directory.appendingPathComponent(name)
      if !FileManager.default.fileExists(atPath: url.path) {
        return (url, name, false)
      }
      do {
        if sha256(try readRegularFile(url)) == dataSHA { return (url, name, true) }
      } catch LocalImageError.invalidSource {
        throw LocalImageError.unsafePath
      }
      index += 1
    }
  }

  private static func atomicWrite(_ data: Data, to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
  }

  private static func writeNewFile(_ data: Data, to url: URL) throws {
    let staging = url.deletingLastPathComponent().appendingPathComponent(
      ".\(UUID().uuidString).tmp")
    defer { try? FileManager.default.removeItem(at: staging) }
    try data.write(to: staging, options: .withoutOverwriting)
    try FileManager.default.moveItem(at: staging, to: url)
  }

  private static func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
}

// Only files created by a live, rollback-capable import are registered. A
// different session can durably reuse one and retire its own manifest before
// the publishing session receives its reply. Keep that evidence with the
// publication, keyed to the file itself rather than a path spelling.
private final class ProvisionalImagePublications: @unchecked Sendable {
  private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t
    let bornSeconds: Int
    let bornNanoseconds: Int

    init?(_ url: URL) {
      var info = stat()
      guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
      device = info.st_dev
      inode = info.st_ino
      bornSeconds = info.st_birthtimespec.tv_sec
      bornNanoseconds = info.st_birthtimespec.tv_nsec
    }
  }

  private struct Publication {
    let authorizedDirectory: URL
    let sha256: String
    var owners: Set<UUID>
  }

  private let lock = NSLock()
  private var publications: [FileIdentity: Publication] = [:]
  var hasEntries: Bool { lock.withLock { !publications.isEmpty } }

  func begin(_ asset: LocalImageAsset, authorizedDirectory: URL) {
    guard let file = FileIdentity(asset.storageURL) else { return }
    lock.withLock {
      publications[file] = Publication(
        authorizedDirectory: authorizedDirectory, sha256: asset.sha256, owners: [asset.id])
    }
  }

  func addPendingOwner(_ asset: LocalImageAsset) {
    guard let file = FileIdentity(asset.storageURL) else { return }
    lock.withLock { _ = publications[file]?.owners.insert(asset.id) }
  }

  func authorizedDirectories() -> Set<URL> {
    lock.withLock { Set(publications.values.map(\.authorizedDirectory)) }
  }

  func reserveSave(at url: URL, href: String) -> LocalImageSession.SavePublicationClaim? {
    guard let file = FileIdentity(url) else { return nil }
    return lock.withLock {
      guard var publication = publications[file] else { return nil }
      let owner = UUID()
      publication.owners.insert(owner)
      publications[file] = publication
      return LocalImageSession.SavePublicationClaim(
        owner: owner, href: href, file: url, authorizedDirectory: publication.authorizedDirectory,
        sha256: publication.sha256)
    }
  }

  func canRemove(_ owner: UUID, at url: URL) -> Bool {
    guard let file = FileIdentity(url) else { return false }
    return lock.withLock { publications[file]?.owners == [owner] }
  }

  func retainOwner(_ id: UUID) {
    lock.withLock {
      guard let file = publications.first(where: { $0.value.owners.contains(id) })?.key else {
        return
      }
      publications.removeValue(forKey: file)
    }
  }

  func discardOwner(_ id: UUID) {
    lock.withLock {
      guard let file = publications.first(where: { $0.value.owners.contains(id) })?.key else {
        return
      }
      publications[file]?.owners.remove(id)
      if publications[file]?.owners.isEmpty == true { publications.removeValue(forKey: file) }
    }
  }
}
