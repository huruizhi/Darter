import Foundation

enum BridgeProtocolV1 {
  static let version = 1
  static let maxSafeRevision = 9_007_199_254_740_991
}

enum BridgeCommandType: String, Codable {
  case loadDocument
  case createSnapshot
  case markSaved
  case executeCommand
  case queryState
  case setDocumentTitle, revealRange
  case setBlockMathEditingAllowed
  case applyImageImport
  case setImageDescriptors
  case prepareImageSave
}

enum BridgeEventType: String, Codable {
  case ready
  case stateChanged
  case snapshotReady
  case editorError
  case imageAccessRequested
  case commandsChanged
  case presentationApplied
}

enum BridgeEditorCommand: String, Codable {
  case undo
  case redo
  case sourceMode, visualMode, splitMode, blockSource, applySource, cancelSource
  case insertTable, insertImage, insertClipboardImage, find, showReplace, toggleOutline
  case findNext, findPrevious
  case showOutlineView, showFolderView, findInFolder
  case readingWidth760, readingWidth900
  case insertLink, insertClipboardLink, removeLink, insertCodeBlock, insertInlineMath,
    insertMathBlock,
    insertHorizontalRule,
    insertMermaid, insertFootnote
  case tableAddRowBefore, tableAddRowAfter, tableDeleteRow
  case tableAddColumnBefore, tableAddColumnAfter, tableDeleteColumn
  case tableAlignLeft, tableAlignCenter, tableAlignRight, tableAlignNone
  case tableAlignAllLeft, tableAlignAllCenter, tableAlignAllRight, tableFormat, tableDelete
  case formatBold, formatItalic, formatStrike, formatInlineCode, formatClearInline
  case formatParagraph, formatHeading1, formatHeading2, formatHeading3, formatHeading4,
    formatHeading5, formatHeading6
  case formatIncreaseHeading, formatDecreaseHeading
  case formatOrderedList, formatBulletList, formatQuote
  case formatTaskList, formatIndentList, formatOutdentList

  var isHistory: Bool { self == .undo || self == .redo }
  var isFindNavigation: Bool { self == .findNext || self == .findPrevious }
  var isSidebarAction: Bool {
    self == .toggleOutline || self == .showOutlineView || self == .showFolderView
      || self == .findInFolder
  }
  var bindsSelection: Bool { self == .insertTable || requiresEditorCommandFocus }
  var requiresEditorCommandFocus: Bool {
    self == .insertLink || self == .insertClipboardLink || self == .removeLink
      || self == .insertCodeBlock
      || requiresWritableInsertion
      || isVisualFormat || isTableOperation
  }

  var requiresWritableInsertion: Bool {
    self == .insertMathBlock || self == .insertHorizontalRule || self == .insertMermaid
      || self == .insertFootnote || self == .insertInlineMath
  }

  var requiresTableAuthorization: Bool {
    self == .tableAlignAllLeft || self == .tableAlignAllCenter || self == .tableAlignAllRight
      || self == .tableFormat
  }

  var isTableOperation: Bool {
    switch self {
    case .tableAddRowBefore, .tableAddRowAfter, .tableDeleteRow,
      .tableAddColumnBefore, .tableAddColumnAfter, .tableDeleteColumn,
      .tableAlignLeft, .tableAlignCenter, .tableAlignRight, .tableAlignNone,
      .tableAlignAllLeft, .tableAlignAllCenter, .tableAlignAllRight, .tableFormat, .tableDelete:
      true
    default: false
    }
  }

  var isVisualFormat: Bool {
    switch self {
    case .formatBold, .formatItalic, .formatStrike, .formatInlineCode, .formatClearInline: true
    default: isSourceBlockFormat
    }
  }

  var isSourceBlockFormat: Bool {
    switch self {
    case .formatParagraph, .formatHeading1, .formatHeading2, .formatHeading3, .formatHeading4,
      .formatHeading5,
      .formatHeading6, .formatIncreaseHeading, .formatDecreaseHeading,
      .formatOrderedList, .formatBulletList, .formatQuote,
      .formatTaskList, .formatIndentList, .formatOutdentList:
      true
    default: false
    }
  }

  var isListFormat: Bool {
    self == .formatTaskList || self == .formatIndentList || self == .formatOutdentList
  }

  var isHeadingStep: Bool {
    self == .formatIncreaseHeading || self == .formatDecreaseHeading
  }

  var isSourceInlineFormat: Bool {
    switch self {
    case .formatBold, .formatItalic, .formatStrike, .formatInlineCode, .formatClearInline,
      .removeLink:
      true
    default: false
    }
  }
}

enum BridgeEditorViewMode: String, Codable {
  case visual, source, split
}

struct BridgeSourceDraftCommandBinding: Codable, Equatable {
  let loadRequestID: String
  let draftVersion: Int
  let viewMode: BridgeEditorViewMode

  func validate() throws {
    guard !loadRequestID.isEmpty, draftVersion >= 0,
      draftVersion <= BridgeProtocolV1.maxSafeRevision,
      viewMode == .source || viewMode == .split
    else { throw BridgeProtocolValidationError.missingField("sourceDraftBinding") }
  }
}

enum BridgeImageStatus: String, Codable {
  case ready
  case missing
  case denied
  case unsupported
  case error
  case pending
}

struct BridgeImageDescriptor: Codable, Equatable {
  let href: String
  let status: BridgeImageStatus
  let displayURL: String?
  let message: String?
}

struct BridgeImageRewrite: Codable, Equatable {
  let assetID: String
  let from: String
  let to: String
}

struct BridgeImageOwnershipProof: Codable, Equatable {
  let documentID: String
  let revision: Int
  let raw: String
  let imageURIs: [String]

  func validate(documentID: String, revision: Int, raw: String) throws {
    guard self.documentID == documentID, self.revision == revision, self.raw == raw else {
      throw BridgeProtocolValidationError.invalidImageOwnership
    }
    guard imageURIs.allSatisfy({ !$0.isEmpty }) else {
      throw BridgeProtocolValidationError.invalidImageOwnership
    }
  }
}

enum BridgeErrorCode: String, Codable, CaseIterable {
  case invalidMessage = "invalid_message"
  case unsupportedVersion = "unsupported_version"
  case editorNotReady = "editor_not_ready"
  case staleRevision = "stale_revision"
  case requestConflict = "request_conflict"
  case commandRejected = "command_rejected"
  case internalError = "internal_error"

  var recoveryAction: BridgeRecoveryAction {
    switch self {
    case .editorNotReady, .staleRevision, .requestConflict:
      .retry
    case .commandRejected:
      .notify
    case .invalidMessage, .unsupportedVersion, .internalError:
      .stopSaving
    }
  }
}

enum BridgeRecoveryAction: String, Codable {
  case retry
  case notify
  case stopSaving = "stop_saving"
}

struct BridgeSidebarState: Codable, Equatable {
  enum View: String, Codable { case outline, files }
  let expanded: Bool
  let view: View
}

struct BridgeEditorState: Codable, Equatable {
  let documentID: String
  let revision: Int
  let dirty: Bool
  let canUndo: Bool
  let canRedo: Bool
  let selectionAnchor: Int?
  let selectionHead: Int?
  let availableCommands: [BridgeEditorCommand]?
  let readingWidth: Int?
  let viewMode: BridgeEditorViewMode?
  let taskListActive: Bool?
  let sourceHeadingLevel: Int?
  let sidebar: BridgeSidebarState?
  let sourceDraftBinding: BridgeSourceDraftCommandBinding?
  let sourceLinkBinding: BridgeSourceDraftCommandBinding?
  let tableCommandBinding: String?

  // The wire field predates the other source shortcuts that now share this binding.
  var sourceShortcutBinding: BridgeSourceDraftCommandBinding? { sourceLinkBinding }

  init(
    documentID: String, revision: Int, dirty: Bool, canUndo: Bool, canRedo: Bool,
    selectionAnchor: Int? = nil, selectionHead: Int? = nil,
    availableCommands: [BridgeEditorCommand]? = nil, readingWidth: Int? = nil,
    viewMode: BridgeEditorViewMode? = nil, taskListActive: Bool? = nil,
    sourceHeadingLevel: Int? = nil,
    sidebar: BridgeSidebarState? = nil,
    sourceDraftBinding: BridgeSourceDraftCommandBinding? = nil,
    sourceLinkBinding: BridgeSourceDraftCommandBinding? = nil, tableCommandBinding: String? = nil
  ) {
    self.documentID = documentID
    self.revision = revision
    self.dirty = dirty
    self.canUndo = canUndo
    self.canRedo = canRedo
    self.selectionAnchor = selectionAnchor
    self.selectionHead = selectionHead
    self.availableCommands = availableCommands
    self.readingWidth = readingWidth
    self.viewMode = viewMode
    self.taskListActive = taskListActive
    self.sourceHeadingLevel = sourceHeadingLevel
    self.sidebar = sidebar
    self.sourceDraftBinding = sourceDraftBinding
    self.sourceLinkBinding = sourceLinkBinding
    self.tableCommandBinding = tableCommandBinding
  }
}

struct BridgeBlockMathSaveAsReceipt: Codable, Equatable {
  let loadRequestID: String
  let draftVersion: Int

  func validate() throws {
    guard !loadRequestID.isEmpty, (0...BridgeProtocolV1.maxSafeRevision).contains(draftVersion)
    else { throw BridgeProtocolValidationError.missingField("blockMathSaveAsReceipt") }
  }
}

struct BridgeNativeCommand: Codable, Equatable {
  let protocolVersion: Int
  let type: BridgeCommandType
  let requestID: String
  let documentID: String?
  let revision: Int?
  let text: String?
  let command: BridgeEditorCommand?
  let documentEpoch: String?
  let assetID: String?
  let uri: String?
  let alt: String?
  let title: String?
  let displayURL: String?
  let selectionAnchor: Int?
  let selectionHead: Int?
  let clipboardImageToken: String?
  let imageOwnership: BridgeImageOwnershipProof?
  let descriptors: [BridgeImageDescriptor]?
  let rewrites: [BridgeImageRewrite]?
  let loadRequestID: String?
  let observeCommands: Bool?
  let sourceDraftBinding: BridgeSourceDraftCommandBinding?
  let tableCommandBinding: String?
  let verifyFormats: Bool?
  let verifyTables: Bool?
  let verifyInlineMath: Bool?
  let verifyMathBlock: Bool?
  let verifyHorizontalRule: Bool?
  let verifySourceLink: Bool?
  let verifySourceCodeBlock: Bool?
  let verifySourceTable: Bool?
  let verifyMermaid: Bool?
  let verifyFootnote: Bool?
  let blockMathEditingAllowed: Bool?
  let saveAsLoadRequestID: String?
  let imageDescriptorsOnly: Bool?
  let blockMathSaveAsReceipt: BridgeBlockMathSaveAsReceipt?
  let verifyBlockMathSaveAs: Bool?
  let authorizeBlockMathSaveAs: Bool?

  init(
    protocolVersion: Int,
    type: BridgeCommandType,
    requestID: String,
    documentID: String?,
    revision: Int?,
    text: String?,
    command: BridgeEditorCommand?,
    documentEpoch: String? = nil,
    assetID: String? = nil,
    uri: String? = nil,
    alt: String? = nil,
    title: String? = nil,
    displayURL: String? = nil,
    selectionAnchor: Int? = nil,
    selectionHead: Int? = nil,
    clipboardImageToken: String? = nil,
    imageOwnership: BridgeImageOwnershipProof? = nil,
    descriptors: [BridgeImageDescriptor]? = nil,
    rewrites: [BridgeImageRewrite]? = nil,
    observeCommands: Bool? = nil, loadRequestID: String? = nil,
    sourceDraftBinding: BridgeSourceDraftCommandBinding? = nil, tableCommandBinding: String? = nil,
    verifyFormats: Bool? = nil,
    verifyTables: Bool? = nil, verifyInlineMath: Bool? = nil, verifyMathBlock: Bool? = nil,
    verifyHorizontalRule: Bool? = nil,
    verifySourceLink: Bool? = nil, verifySourceCodeBlock: Bool? = nil,
    verifySourceTable: Bool? = nil,
    verifyMermaid: Bool? = nil, verifyFootnote: Bool? = nil,
    blockMathEditingAllowed: Bool? = nil,
    saveAsLoadRequestID: String? = nil, imageDescriptorsOnly: Bool? = nil,
    blockMathSaveAsReceipt: BridgeBlockMathSaveAsReceipt? = nil, verifyBlockMathSaveAs: Bool? = nil,
    authorizeBlockMathSaveAs: Bool? = nil
  ) {
    self.protocolVersion = protocolVersion
    self.type = type
    self.requestID = requestID
    self.documentID = documentID
    self.revision = revision
    self.text = text
    self.command = command
    self.documentEpoch = documentEpoch
    self.assetID = assetID
    self.uri = uri
    self.alt = alt
    self.title = title
    self.displayURL = displayURL
    self.selectionAnchor = selectionAnchor
    self.selectionHead = selectionHead
    self.clipboardImageToken = clipboardImageToken
    self.imageOwnership = imageOwnership
    self.descriptors = descriptors
    self.rewrites = rewrites
    self.observeCommands = observeCommands
    self.loadRequestID = loadRequestID
    self.sourceDraftBinding = sourceDraftBinding
    self.tableCommandBinding = tableCommandBinding
    self.verifyFormats = verifyFormats
    self.verifyTables = verifyTables
    self.verifyInlineMath = verifyInlineMath
    self.verifyMathBlock = verifyMathBlock
    self.verifyHorizontalRule = verifyHorizontalRule
    self.verifySourceLink = verifySourceLink
    self.verifySourceCodeBlock = verifySourceCodeBlock
    self.verifySourceTable = verifySourceTable
    self.verifyMermaid = verifyMermaid
    self.verifyFootnote = verifyFootnote
    self.blockMathEditingAllowed = blockMathEditingAllowed
    self.saveAsLoadRequestID = saveAsLoadRequestID
    self.imageDescriptorsOnly = imageDescriptorsOnly
    self.blockMathSaveAsReceipt = blockMathSaveAsReceipt
    self.verifyBlockMathSaveAs = verifyBlockMathSaveAs
    self.authorizeBlockMathSaveAs = authorizeBlockMathSaveAs
  }

  static func loadDocument(
    requestID: String,
    documentID: String,
    revision: Int,
    text: String,
    blockMathEditingAllowed: Bool? = nil
  ) -> Self {
    Self(
      protocolVersion: BridgeProtocolV1.version,
      type: .loadDocument,
      requestID: requestID,
      documentID: documentID,
      revision: revision,
      text: text,
      command: nil,
      documentEpoch: nil,
      assetID: nil,
      uri: nil,
      alt: nil,
      title: nil,
      displayURL: nil,
      descriptors: nil,
      rewrites: nil,
      blockMathEditingAllowed: blockMathEditingAllowed
    )
  }

  static func createSnapshot(
    requestID: String, documentID: String, revision: Int, saveAsLoadRequestID: String? = nil,
    imageOwnership: BridgeImageOwnershipProof? = nil, rewrites: [BridgeImageRewrite]? = nil,
    imageDescriptorsOnly: Bool? = nil
  ) -> Self {
    Self(
      protocolVersion: BridgeProtocolV1.version,
      type: .createSnapshot,
      requestID: requestID,
      documentID: documentID,
      revision: revision,
      text: nil,
      command: nil,
      documentEpoch: nil,
      assetID: nil,
      uri: nil,
      alt: nil,
      title: nil,
      displayURL: nil,
      imageOwnership: imageOwnership,
      descriptors: nil,
      rewrites: rewrites,
      saveAsLoadRequestID: saveAsLoadRequestID, imageDescriptorsOnly: imageDescriptorsOnly
    )
  }

  static func markSaved(
    requestID: String,
    documentID: String,
    revision: Int,
    text: String,
    blockMathSaveAsReceipt: BridgeBlockMathSaveAsReceipt? = nil,
    rewrites: [BridgeImageRewrite]? = nil,
    verifyBlockMathSaveAs: Bool? = nil, authorizeBlockMathSaveAs: Bool? = nil
  ) -> Self {
    Self(
      protocolVersion: BridgeProtocolV1.version,
      type: .markSaved,
      requestID: requestID,
      documentID: documentID,
      revision: revision,
      text: text,
      command: nil,
      documentEpoch: nil,
      assetID: nil,
      uri: nil,
      alt: nil,
      title: nil,
      displayURL: nil,
      descriptors: nil,
      rewrites: rewrites,
      blockMathSaveAsReceipt: blockMathSaveAsReceipt,
      verifyBlockMathSaveAs: verifyBlockMathSaveAs,
      authorizeBlockMathSaveAs: authorizeBlockMathSaveAs
    )
  }

  static func execute(
    requestID: String,
    documentID: String,
    revision: Int,
    command: BridgeEditorCommand,
    selectionAnchor: Int? = nil, selectionHead: Int? = nil,
    sourceDraftBinding: BridgeSourceDraftCommandBinding? = nil, tableCommandBinding: String? = nil,
    loadRequestID: String? = nil
  ) -> Self {
    Self(
      protocolVersion: BridgeProtocolV1.version,
      type: .executeCommand,
      requestID: requestID,
      documentID: documentID,
      revision: revision,
      text: nil,
      command: command,
      documentEpoch: nil,
      assetID: nil,
      uri: nil,
      alt: nil,
      title: nil,
      displayURL: nil,
      selectionAnchor: selectionAnchor, selectionHead: selectionHead,
      descriptors: nil,
      rewrites: nil, loadRequestID: loadRequestID, sourceDraftBinding: sourceDraftBinding,
      tableCommandBinding: tableCommandBinding
    )
  }

  static func queryState(
    requestID: String, observeCommands: Bool = false, verifyFormats: Bool = false,
    verifyTables: Bool = false, verifyInlineMath: Bool = false, verifyMathBlock: Bool = false,
    verifyHorizontalRule: Bool = false,
    verifySourceLink: Bool = false, verifySourceCodeBlock: Bool = false,
    verifySourceTable: Bool = false,
    verifyMermaid: Bool = false, verifyFootnote: Bool = false
  ) -> Self {
    Self(
      protocolVersion: BridgeProtocolV1.version,
      type: .queryState,
      requestID: requestID,
      documentID: nil,
      revision: nil,
      text: nil,
      command: nil,
      documentEpoch: nil,
      assetID: nil,
      uri: nil,
      alt: nil,
      title: nil,
      displayURL: nil,
      descriptors: nil,
      rewrites: nil,
      observeCommands: observeCommands ? true : nil,
      verifyFormats: verifyFormats ? true : nil,
      verifyTables: verifyTables ? true : nil,
      verifyInlineMath: verifyInlineMath ? true : nil,
      verifyMathBlock: verifyMathBlock ? true : nil,
      verifyHorizontalRule: verifyHorizontalRule ? true : nil,
      verifySourceLink: verifySourceLink ? true : nil,
      verifySourceCodeBlock: verifySourceCodeBlock ? true : nil,
      verifySourceTable: verifySourceTable ? true : nil,
      verifyMermaid: verifyMermaid ? true : nil,
      verifyFootnote: verifyFootnote ? true : nil
    )
  }

  static func applyImageImport(
    requestID: String,
    documentID: String,
    revision: Int,
    documentEpoch: String,
    assetID: String,
    uri: String,
    alt: String,
    title: String?,
    displayURL: String,
    selectionAnchor: Int,
    selectionHead: Int,
    clipboardImageToken: String? = nil
  ) -> Self {
    Self(
      protocolVersion: BridgeProtocolV1.version,
      type: .applyImageImport,
      requestID: requestID,
      documentID: documentID,
      revision: revision,
      text: nil,
      command: nil,
      documentEpoch: documentEpoch,
      assetID: assetID,
      uri: uri,
      alt: alt,
      title: title,
      displayURL: displayURL,
      selectionAnchor: selectionAnchor,
      selectionHead: selectionHead,
      clipboardImageToken: clipboardImageToken,
      descriptors: nil,
      rewrites: nil
    )
  }

  static func setImageDescriptors(
    requestID: String,
    documentID: String,
    revision: Int,
    documentEpoch: String,
    ownership: BridgeImageOwnershipProof,
    descriptors: [BridgeImageDescriptor]
  ) -> Self {
    Self(
      protocolVersion: BridgeProtocolV1.version,
      type: .setImageDescriptors,
      requestID: requestID,
      documentID: documentID,
      revision: revision,
      text: nil,
      command: nil,
      documentEpoch: documentEpoch,
      assetID: nil,
      uri: nil,
      alt: nil,
      title: nil,
      displayURL: nil,
      imageOwnership: ownership,
      descriptors: descriptors,
      rewrites: nil
    )
  }

  static func prepareImageSave(
    requestID: String,
    documentID: String,
    revision: Int,
    documentEpoch: String,
    ownership: BridgeImageOwnershipProof,
    rewrites: [BridgeImageRewrite]
  ) -> Self {
    Self(
      protocolVersion: BridgeProtocolV1.version,
      type: .prepareImageSave,
      requestID: requestID,
      documentID: documentID,
      revision: revision,
      text: nil,
      command: nil,
      documentEpoch: documentEpoch,
      assetID: nil,
      uri: nil,
      alt: nil,
      title: nil,
      displayURL: nil,
      imageOwnership: ownership,
      descriptors: nil,
      rewrites: rewrites
    )
  }

  func validate() throws {
    guard protocolVersion == BridgeProtocolV1.version else {
      throw BridgeProtocolValidationError.unsupportedVersion
    }
    guard !requestID.isEmpty else {
      throw BridgeProtocolValidationError.missingField("requestID")
    }

    switch type {
    case .loadDocument:
      try validateDocumentRevision()
      guard text != nil else { throw BridgeProtocolValidationError.missingField("text") }
    case .createSnapshot:
      try validateDocumentRevision()
      if imageDescriptorsOnly == true && (saveAsLoadRequestID != nil || rewrites != nil) {
        throw BridgeProtocolValidationError.invalidImageOwnership
      }
      if saveAsLoadRequestID?.isEmpty == true {
        throw BridgeProtocolValidationError.missingField("saveAsLoadRequestID")
      }
      if rewrites != nil {
        guard saveAsLoadRequestID != nil, let imageOwnership, let documentID, let revision else {
          throw BridgeProtocolValidationError.missingField("imageOwnership")
        }
        try imageOwnership.validate(
          documentID: documentID, revision: revision, raw: imageOwnership.raw)
      }
    case .markSaved:
      try validateDocumentRevision()
      try blockMathSaveAsReceipt?.validate()
      if (rewrites != nil || verifyBlockMathSaveAs != nil || authorizeBlockMathSaveAs != nil)
        && blockMathSaveAsReceipt == nil
      {
        throw BridgeProtocolValidationError.missingField("blockMathSaveAsReceipt")
      }
      if verifyBlockMathSaveAs == true && authorizeBlockMathSaveAs != nil {
        throw BridgeProtocolValidationError.invalidFormulaCopyAuthorization
      }
      guard text != nil else { throw BridgeProtocolValidationError.missingField("text") }
    case .executeCommand:
      try validateDocumentRevision()
      guard let command else { throw BridgeProtocolValidationError.missingField("command") }
      if command.bindsSelection
        || (command == .blockSource && (selectionAnchor != nil || selectionHead != nil))
      {
        guard let selectionAnchor, let selectionHead,
          selectionAnchor >= 0, selectionAnchor <= BridgeProtocolV1.maxSafeRevision,
          selectionHead >= 0, selectionHead <= BridgeProtocolV1.maxSafeRevision
        else { throw BridgeProtocolValidationError.missingField("selection") }
      }
      if command.requiresTableAuthorization, tableCommandBinding?.isEmpty != false {
        throw BridgeProtocolValidationError.missingField("tableCommandBinding")
      }
      if command == .insertFootnote, loadRequestID?.isEmpty != false {
        throw BridgeProtocolValidationError.missingField("loadRequestID")
      }
      try sourceDraftBinding?.validate()
    case .setBlockMathEditingAllowed:
      guard let documentID, !documentID.isEmpty, let loadRequestID, !loadRequestID.isEmpty,
        blockMathEditingAllowed != nil, text == nil
      else { throw BridgeProtocolValidationError.missingField("blockMathEditingAllowed") }
    case .setDocumentTitle, .revealRange:
      try validateDocumentRevision()
      guard let loadRequestID, !loadRequestID.isEmpty, text == nil, imageOwnership == nil else {
        throw BridgeProtocolValidationError.missingField("loadRequestID")
      }
      if type == .setDocumentTitle {
        guard title != nil else { throw BridgeProtocolValidationError.missingField("title") }
      } else {
        guard let selectionAnchor, let selectionHead, selectionAnchor >= 0,
          selectionHead >= selectionAnchor, selectionHead <= BridgeProtocolV1.maxSafeRevision
        else { throw BridgeProtocolValidationError.missingField("selection") }
      }
    case .queryState:
      break
    case .applyImageImport:
      try validateDocumentRevision()
      try validateDocumentEpoch()
      if let clipboardImageToken, clipboardImageToken.isEmpty {
        throw BridgeProtocolValidationError.missingField("clipboardImageToken")
      }
      guard let assetID, !assetID.isEmpty else {
        throw BridgeProtocolValidationError.missingField("assetID")
      }
      guard let uri, !uri.isEmpty else {
        throw BridgeProtocolValidationError.missingField("uri")
      }
      guard alt != nil else { throw BridgeProtocolValidationError.missingField("alt") }
      guard let selectionAnchor, let selectionHead else {
        throw BridgeProtocolValidationError.missingField("selection")
      }
      guard selectionAnchor >= 0, selectionAnchor <= BridgeProtocolV1.maxSafeRevision,
        selectionHead >= 0, selectionHead <= BridgeProtocolV1.maxSafeRevision
      else { throw BridgeProtocolValidationError.invalidRevision }
      guard let displayURL, Self.isCapabilityURL(displayURL) else {
        throw BridgeProtocolValidationError.invalidCapabilityURL
      }
    case .setImageDescriptors:
      try validateDocumentRevision()
      try validateDocumentEpoch()
      guard let imageOwnership, let documentID, let revision else {
        throw BridgeProtocolValidationError.missingField("imageOwnership")
      }
      try imageOwnership.validate(
        documentID: documentID, revision: revision, raw: imageOwnership.raw)
      guard let descriptors else {
        throw BridgeProtocolValidationError.missingField("descriptors")
      }
      for descriptor in descriptors {
        guard !descriptor.href.isEmpty else {
          throw BridgeProtocolValidationError.missingField("descriptors.href")
        }
        guard imageOwnership.imageURIs.contains(descriptor.href) else {
          throw BridgeProtocolValidationError.invalidImageOwnership
        }
        if descriptor.status == .ready {
          guard let displayURL = descriptor.displayURL, Self.isCapabilityURL(displayURL) else {
            throw BridgeProtocolValidationError.invalidCapabilityURL
          }
        } else if descriptor.displayURL != nil {
          throw BridgeProtocolValidationError.invalidCapabilityURL
        }
      }
    case .prepareImageSave:
      try validateDocumentRevision()
      try validateDocumentEpoch()
      guard let imageOwnership, let documentID, let revision else {
        throw BridgeProtocolValidationError.missingField("imageOwnership")
      }
      try imageOwnership.validate(
        documentID: documentID, revision: revision, raw: imageOwnership.raw)
      guard let rewrites, !rewrites.isEmpty else {
        throw BridgeProtocolValidationError.missingField("rewrites")
      }
      for rewrite in rewrites
      where
        rewrite.assetID.isEmpty || rewrite.from.isEmpty || rewrite.to.isEmpty
      {
        throw BridgeProtocolValidationError.invalidImageRewrite
      }
    }
  }

  private func validateDocumentEpoch() throws {
    guard let documentEpoch, !documentEpoch.isEmpty else {
      throw BridgeProtocolValidationError.missingField("documentEpoch")
    }
  }

  private static func isCapabilityURL(_ string: String) -> Bool {
    guard
      let components = URLComponents(string: string),
      components.scheme == "darter-asset",
      components.host == "resource",
      components.user == nil,
      components.password == nil,
      components.port == nil,
      components.query == nil,
      components.fragment == nil
    else { return false }
    let path = components.percentEncodedPath
    guard path.first == "/", !path.dropFirst().contains("/") else { return false }
    return UUID(uuidString: String(path.dropFirst())) != nil
  }

  private func validateDocumentRevision() throws {
    guard let documentID, !documentID.isEmpty else {
      throw BridgeProtocolValidationError.missingField("documentID")
    }
    guard
      let revision,
      revision >= 0,
      revision <= BridgeProtocolV1.maxSafeRevision
    else {
      throw BridgeProtocolValidationError.invalidRevision
    }
  }
}

struct BridgeEditorEvent: Codable, Equatable {
  let protocolVersion: Int
  let type: BridgeEventType
  let requestID: String?
  let documentID: String?
  let revision: Int?
  let state: BridgeEditorState?
  let text: String?
  let code: BridgeErrorCode?
  let action: BridgeRecoveryAction?
  let message: String?
  let href: String?
  let imageOwnership: BridgeImageOwnershipProof?
  let availableCommands: [BridgeEditorCommand]?
  let readingWidth: Int?
  let viewMode: BridgeEditorViewMode?
  let sidebar: BridgeSidebarState?
  let loadRequestID: String?
  let outcome: String?
  let blockMathSaveAsReceipt: BridgeBlockMathSaveAsReceipt?
  let acceptedImageOwnership: BridgeImageOwnershipProof?

  init(
    protocolVersion: Int,
    type: BridgeEventType,
    requestID: String?,
    documentID: String?,
    revision: Int?,
    state: BridgeEditorState?,
    text: String?,
    code: BridgeErrorCode?,
    action: BridgeRecoveryAction?,
    message: String?,
    href: String? = nil,
    imageOwnership: BridgeImageOwnershipProof? = nil,
    availableCommands: [BridgeEditorCommand]? = nil, readingWidth: Int? = nil,
    viewMode: BridgeEditorViewMode? = nil, sidebar: BridgeSidebarState? = nil,
    loadRequestID: String? = nil, outcome: String? = nil,
    blockMathSaveAsReceipt: BridgeBlockMathSaveAsReceipt? = nil,
    acceptedImageOwnership: BridgeImageOwnershipProof? = nil
  ) {
    self.protocolVersion = protocolVersion
    self.type = type
    self.requestID = requestID
    self.documentID = documentID
    self.revision = revision
    self.state = state
    self.text = text
    self.code = code
    self.action = action
    self.message = message
    self.href = href
    self.imageOwnership = imageOwnership
    self.availableCommands = availableCommands
    self.readingWidth = readingWidth
    self.viewMode = viewMode
    self.sidebar = sidebar
    self.loadRequestID = loadRequestID
    self.outcome = outcome
    self.blockMathSaveAsReceipt = blockMathSaveAsReceipt
    self.acceptedImageOwnership = acceptedImageOwnership
  }

  func validate() throws {
    guard protocolVersion == BridgeProtocolV1.version else {
      throw BridgeProtocolValidationError.unsupportedVersion
    }

    switch type {
    case .presentationApplied:
      guard let requestID, !requestID.isEmpty, let documentID, !documentID.isEmpty,
        let revision, let loadRequestID, !loadRequestID.isEmpty,
        let outcome, ["applied", "sourceChoice"].contains(outcome), text == nil
      else { throw BridgeProtocolValidationError.missingField("presentation") }
      try Self.validateRevision(revision)
    case .commandsChanged:
      guard let documentID, !documentID.isEmpty, let revision,
        availableCommands != nil, let readingWidth, [760, 900].contains(readingWidth)
      else { throw BridgeProtocolValidationError.missingField("commands") }
      try Self.validateRevision(revision)
      if let state {
        let hasVisualSelection =
          viewMode == .visual && state.selectionAnchor != nil
          && state.selectionHead != nil
          && (availableCommands?.contains(.insertClipboardImage) == true
            || availableCommands?.contains(.insertClipboardLink) == true
            || availableCommands?.contains(.removeLink) == true)
        guard state.documentID == documentID, state.revision == revision,
          state.viewMode == viewMode,
          state.sourceDraftBinding != nil || state.sourceLinkBinding != nil || hasVisualSelection
        else { throw BridgeProtocolValidationError.missingField("state.sourceBinding") }
        try Self.validateSelectionBindings(state)
      }
    case .ready:
      break
    case .stateChanged:
      guard let state else { throw BridgeProtocolValidationError.missingField("state") }
      guard !state.documentID.isEmpty else {
        throw BridgeProtocolValidationError.missingField("state.documentID")
      }
      try Self.validateRevision(state.revision)
      try Self.validateSelectionBindings(state)
    case .snapshotReady:
      try blockMathSaveAsReceipt?.validate()
      guard let requestID, !requestID.isEmpty else {
        throw BridgeProtocolValidationError.missingField("requestID")
      }
      guard let documentID, !documentID.isEmpty else {
        throw BridgeProtocolValidationError.missingField("documentID")
      }
      guard let revision else { throw BridgeProtocolValidationError.missingField("revision") }
      try Self.validateRevision(revision)
      guard text != nil else { throw BridgeProtocolValidationError.missingField("text") }
      if let acceptedImageOwnership {
        guard blockMathSaveAsReceipt != nil else {
          throw BridgeProtocolValidationError.missingField("blockMathSaveAsReceipt")
        }
        try acceptedImageOwnership.validate(
          documentID: documentID, revision: revision, raw: acceptedImageOwnership.raw)
      }
      if let imageOwnership {
        try imageOwnership.validate(documentID: documentID, revision: revision, raw: text!)
      }
    case .editorError:
      guard let code else { throw BridgeProtocolValidationError.missingField("code") }
      guard action == code.recoveryAction else {
        throw BridgeProtocolValidationError.invalidErrorAction
      }
      guard let message, !message.isEmpty else {
        throw BridgeProtocolValidationError.missingField("message")
      }
    case .imageAccessRequested:
      guard let documentID, !documentID.isEmpty else {
        throw BridgeProtocolValidationError.missingField("documentID")
      }
      guard let revision else { throw BridgeProtocolValidationError.missingField("revision") }
      try Self.validateRevision(revision)
      guard let href, !href.isEmpty else {
        throw BridgeProtocolValidationError.missingField("href")
      }
      if let imageOwnership {
        try imageOwnership.validate(
          documentID: documentID, revision: revision, raw: imageOwnership.raw)
        guard imageOwnership.imageURIs.contains(href) else {
          throw BridgeProtocolValidationError.invalidImageOwnership
        }
      }
    }
  }

  private static func validateSelectionBindings(_ state: BridgeEditorState) throws {
    if let anchor = state.selectionAnchor, let head = state.selectionHead {
      try Self.validateRevision(anchor)
      try Self.validateRevision(head)
    } else if state.selectionAnchor != nil || state.selectionHead != nil {
      throw BridgeProtocolValidationError.missingField("state.selection")
    }
    if let binding = state.tableCommandBinding,
      binding.isEmpty || state.viewMode != .visual || state.selectionAnchor == nil
    {
      throw BridgeProtocolValidationError.missingField("state.tableCommandBinding")
    }
    if let binding = state.sourceDraftBinding {
      try binding.validate()
      guard state.viewMode == binding.viewMode, state.selectionAnchor != nil,
        state.selectionHead != nil
      else { throw BridgeProtocolValidationError.missingField("state.sourceDraftBinding") }
    }
    if let level = state.sourceHeadingLevel,
      state.sourceDraftBinding == nil || !(0...6).contains(level)
    {
      throw BridgeProtocolValidationError.missingField("state.sourceHeadingLevel")
    }
    if let binding = state.sourceLinkBinding {
      try binding.validate()
      guard state.viewMode == binding.viewMode,
        state.sourceDraftBinding == nil || state.sourceDraftBinding == binding
      else { throw BridgeProtocolValidationError.missingField("state.sourceLinkBinding") }
    }
  }

  private static func validateRevision(_ revision: Int) throws {
    guard revision >= 0, revision <= BridgeProtocolV1.maxSafeRevision else {
      throw BridgeProtocolValidationError.invalidRevision
    }
  }
}

enum BridgeProtocolValidationError: Error, Equatable {
  case unsupportedVersion
  case missingField(String)
  case invalidRevision
  case invalidErrorAction
  case invalidCapabilityURL
  case invalidImageRewrite
  case invalidImageOwnership
  case invalidFormulaCopyAuthorization
}

struct BridgeRevisionTracker {
  private(set) var documentID: String?
  private(set) var latestRevision: Int?

  mutating func beginDocument(documentID: String, revision: Int) {
    self.documentID = documentID
    latestRevision = revision
  }

  mutating func accept(_ state: BridgeEditorState) -> Bool {
    guard state.documentID == documentID else { return false }
    guard state.revision >= (latestRevision ?? -1) else { return false }
    latestRevision = state.revision
    return true
  }

  mutating func observeSnapshot(documentID: String, revision: Int) {
    guard documentID == self.documentID else { return }
    latestRevision = max(latestRevision ?? revision, revision)
  }
}
