import XCTest

final class BridgeProtocolTests: XCTestCase {
  func testInlineMathQueryAndDirectedSelectionRoundTrip() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let ordinary = BridgeNativeCommand.queryState(requestID: "ordinary")
    let verify = BridgeNativeCommand.queryState(requestID: "verify-inline", verifyInlineMath: true)
    XCTAssertNil(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(ordinary)).verifyInlineMath)
    XCTAssertEqual(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(verify)).verifyInlineMath,
      true)
    let action = BridgeNativeCommand.execute(
      requestID: "inline", documentID: "doc", revision: 5, command: .insertInlineMath,
      selectionAnchor: 48, selectionHead: 42,
      sourceDraftBinding: .init(loadRequestID: "source", draftVersion: 4, viewMode: .split))
    try action.validate()
    XCTAssertEqual(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(action)), action)
    XCTAssertThrowsError(
      try BridgeNativeCommand.execute(
        requestID: "unbound", documentID: "doc", revision: 5, command: .insertInlineMath
      ).validate())
  }

  func testTableAvailabilityIsOptInAndCommandsRequireAPairedDirectedSelection() throws {
    let plain = BridgeNativeCommand.queryState(requestID: "plain", observeCommands: true)
    let table = BridgeNativeCommand.queryState(requestID: "tables", verifyTables: true)
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    XCTAssertNil(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(plain)).verifyTables)
    XCTAssertTrue(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(table)).verifyTables == true
    )
    let action = BridgeNativeCommand.execute(
      requestID: "table", documentID: "doc", revision: 5, command: .tableDeleteColumn,
      selectionAnchor: 48, selectionHead: 42)
    try action.validate()
    XCTAssertEqual(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(action)), action)
    XCTAssertThrowsError(
      try BridgeNativeCommand.execute(
        requestID: "unbound", documentID: "doc", revision: 5, command: .tableDeleteColumn
      ).validate())
  }

  func testOnlyExplicitStateQueriesRequestFormatProofs() throws {
    let plain = BridgeNativeCommand.queryState(requestID: "plain", observeCommands: true)
    let format = BridgeNativeCommand.queryState(requestID: "format", verifyFormats: true)
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    XCTAssertNil(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(plain)).verifyFormats)
    XCTAssertEqual(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(format)).verifyFormats, true
    )
  }

  func testListFormatCommandsAndCheckedStateRoundTrip() throws {
    let commands: [BridgeEditorCommand] = [.formatTaskList, .formatIndentList, .formatOutdentList]
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    for command in commands {
      let action = BridgeNativeCommand.execute(
        requestID: command.rawValue, documentID: "doc", revision: 5, command: command,
        selectionAnchor: 48, selectionHead: 42)
      try action.validate()
      XCTAssertEqual(
        try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(action)), action)
      XCTAssertThrowsError(
        try BridgeNativeCommand.execute(
          requestID: "unbound", documentID: "doc", revision: 5, command: command
        ).validate())
    }
    let state = BridgeEditorState(
      documentID: "doc", revision: 5, dirty: false, canUndo: false, canRedo: false,
      selectionAnchor: 48, selectionHead: 42, availableCommands: commands,
      viewMode: .visual, taskListActive: true)
    XCTAssertEqual(try decoder.decode(BridgeEditorState.self, from: encoder.encode(state)), state)
  }

  func testSourceLinkQueryAndSelectionGenerationRoundTrip() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let ordinary = BridgeNativeCommand.queryState(requestID: "ordinary")
    let verify = BridgeNativeCommand.queryState(requestID: "verify-link", verifySourceLink: true)
    XCTAssertNil(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(ordinary)).verifySourceLink)
    XCTAssertEqual(
      try decoder.decode(BridgeNativeCommand.self, from: encoder.encode(verify)).verifySourceLink,
      true)
    func stateEvent(mode: BridgeEditorViewMode, version: Int) -> BridgeEditorEvent {
      let state = BridgeEditorState(
        documentID: "document", revision: 10, dirty: false, canUndo: false, canRedo: false,
        viewMode: mode,
        sourceLinkBinding: .init(
          loadRequestID: "source-load", draftVersion: version, viewMode: .source))
      return BridgeEditorEvent(
        protocolVersion: 1, type: .commandsChanged, requestID: nil, documentID: "document",
        revision: 10,
        state: state, text: nil, code: nil, action: nil, message: nil, availableCommands: [],
        readingWidth: 900,
        viewMode: mode)
    }
    let active = stateEvent(mode: .source, version: 3)
    let decoded = try decoder.decode(BridgeEditorEvent.self, from: encoder.encode(active))
    try decoded.validate()
    XCTAssertEqual(decoded, active)
    XCTAssertNil(decoded.state?.selectionAnchor)
    XCTAssertThrowsError(try stateEvent(mode: .split, version: 3).validate())
    XCTAssertThrowsError(try stateEvent(mode: .source, version: -1).validate())
  }

  func testSourceBlockFormatHeadingCheckRequiresDraftBinding() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let binding = BridgeSourceDraftCommandBinding(
      loadRequestID: "load", draftVersion: 7, viewMode: .split)
    func event(level: Int, binding: BridgeSourceDraftCommandBinding?) -> BridgeEditorEvent {
      let state = BridgeEditorState(
        documentID: "doc", revision: 5, dirty: false, canUndo: true, canRedo: false,
        selectionAnchor: 12, selectionHead: 10, availableCommands: [.formatParagraph],
        viewMode: .split, sourceHeadingLevel: level, sourceDraftBinding: binding)
      return BridgeEditorEvent(
        protocolVersion: 1, type: .stateChanged, requestID: "verify-formats", documentID: "doc",
        revision: 5, state: state, text: nil, code: nil, action: nil, message: nil)
    }
    for level in [0, 6] {
      let decoded = try decoder.decode(
        BridgeEditorEvent.self, from: encoder.encode(event(level: level, binding: binding)))
      try decoded.validate()
      XCTAssertEqual(decoded.state?.sourceHeadingLevel, level)
      XCTAssertEqual(decoded.state?.sourceDraftBinding, binding)
    }
    XCTAssertThrowsError(try event(level: 2, binding: nil).validate())
    XCTAssertThrowsError(try event(level: 7, binding: binding).validate())
  }

  func testPresentationCommandsAndAvailabilityRoundTripWithoutContentFields() throws {
    for name in [
      "sourceMode", "visualMode", "splitMode", "blockSource", "applySource", "cancelSource",
      "insertTable", "insertImage", "insertClipboardImage", "insertClipboardLink",
      "find", "showReplace", "findNext", "findPrevious", "toggleOutline", "showOutlineView",
      "showFolderView", "findInFolder", "readingWidth760", "readingWidth900",
    ] {
      let command = try XCTUnwrap(BridgeEditorCommand(rawValue: name))
      let payload = BridgeNativeCommand.execute(
        requestID: name, documentID: "doc", revision: 3, command: command,
        selectionAnchor: 0, selectionHead: 0)
      try payload.validate()
      let decoded = try JSONDecoder().decode(
        BridgeNativeCommand.self, from: JSONEncoder().encode(payload))
      XCTAssertEqual(decoded, payload)
      XCTAssertNil(decoded.text)
    }
    let state = BridgeEditorState(
      documentID: "doc", revision: 3, dirty: false, canUndo: false,
      canRedo: false, availableCommands: [.sourceMode, .find, .findNext, .findPrevious],
      readingWidth: 900, viewMode: .split, sidebar: .init(expanded: true, view: .files))
    let decoded = try JSONDecoder().decode(
      BridgeEditorState.self, from: JSONEncoder().encode(state))
    XCTAssertEqual(decoded, state)
  }

  func testClipboardLinkSelectionCanBePublishedWithoutClipboardImage() throws {
    func event(anchor: Int?, head: Int?, mode: BridgeEditorViewMode = .visual) -> BridgeEditorEvent
    {
      let state = BridgeEditorState(
        documentID: "doc", revision: 3, dirty: false, canUndo: false, canRedo: false,
        selectionAnchor: anchor, selectionHead: head, availableCommands: [.insertClipboardLink],
        readingWidth: 900, viewMode: mode)
      return BridgeEditorEvent(
        protocolVersion: 1, type: .commandsChanged, requestID: nil, documentID: "doc", revision: 3,
        state: state, text: nil, code: nil, action: nil, message: nil,
        availableCommands: [.insertClipboardLink], readingWidth: 900, viewMode: mode)
    }
    try event(anchor: 8, head: 2).validate()
    XCTAssertThrowsError(try event(anchor: 8, head: nil).validate())
    XCTAssertThrowsError(try event(anchor: 8, head: 2, mode: .source).validate())
  }

  func testCommandChangeDecodesViewModeAndAllowsReadOnlyOmission() throws {
    let decoder = JSONDecoder()
    let base: [String: Any] = [
      "protocolVersion": 1, "type": "commandsChanged", "documentID": "doc", "revision": 3,
      "availableCommands": ["find", "readingWidth760"], "readingWidth": 760,
    ]
    for (name, mode) in [
      ("visual", BridgeEditorViewMode.visual), ("source", .source), ("split", .split),
    ] {
      var json = base
      json["viewMode"] = name
      let event = try decoder.decode(
        BridgeEditorEvent.self, from: JSONSerialization.data(withJSONObject: json))
      try event.validate()
      XCTAssertEqual(event.viewMode, mode)
      XCTAssertEqual(event.readingWidth, 760)
      XCTAssertNil(event.state)
    }
    let readOnly = try decoder.decode(
      BridgeEditorEvent.self, from: JSONSerialization.data(withJSONObject: base))
    try readOnly.validate()
    XCTAssertNil(readOnly.viewMode)
  }

  func testCommandValidationRejectsMissingFieldsAndUnsafeRevisions() throws {
    let valid: [String: Any] = [
      "protocolVersion": 1, "type": "loadDocument", "requestID": "r",
      "documentID": "d", "revision": 0, "text": "",
    ]
    let invalid: [(String, Any?, BridgeProtocolValidationError)] = [
      ("protocolVersion", 2, .unsupportedVersion),
      ("requestID", "", .missingField("requestID")),
      ("documentID", "", .missingField("documentID")),
      ("text", nil, .missingField("text")),
      ("revision", -1, .invalidRevision),
      ("revision", BridgeProtocolV1.maxSafeRevision + 1, .invalidRevision),
    ]
    for (key, value, expected) in invalid {
      var json = valid
      json[key] = value
      let command = try JSONDecoder().decode(
        BridgeNativeCommand.self, from: JSONSerialization.data(withJSONObject: json))
      XCTAssertThrowsError(try command.validate()) {
        XCTAssertEqual($0 as? BridgeProtocolValidationError, expected, key)
      }
    }
    for revision in [0, BridgeProtocolV1.maxSafeRevision] {
      try BridgeNativeCommand.loadDocument(
        requestID: "r", documentID: "d", revision: revision, text: ""
      ).validate()
    }
  }

  func testSnapshotEventValidationRejectsMissingFieldsAndUnsafeRevisions() throws {
    let valid: [String: Any] = [
      "protocolVersion": 1, "type": "snapshotReady", "requestID": "r",
      "documentID": "d", "revision": 0, "text": "",
    ]
    for key in ["requestID", "documentID", "revision", "text"] {
      var json = valid
      json.removeValue(forKey: key)
      let event = try JSONDecoder().decode(
        BridgeEditorEvent.self, from: JSONSerialization.data(withJSONObject: json))
      XCTAssertThrowsError(try event.validate()) {
        XCTAssertEqual($0 as? BridgeProtocolValidationError, .missingField(key))
      }
    }
    for revision in [-1, BridgeProtocolV1.maxSafeRevision + 1] {
      var json = valid
      json["revision"] = revision
      let event = try JSONDecoder().decode(
        BridgeEditorEvent.self, from: JSONSerialization.data(withJSONObject: json))
      XCTAssertThrowsError(try event.validate()) {
        XCTAssertEqual($0 as? BridgeProtocolValidationError, .invalidRevision)
      }
    }
  }

  func testLoadDocumentRoundTripsMarkdownBytes() throws {
    let markdown = "# 中文\r\n\r\nemoji: 🖋️"
    let command = BridgeNativeCommand.loadDocument(
      requestID: "load-1",
      documentID: "doc-1",
      revision: 0,
      text: markdown
    )

    try command.validate()
    let decoded = try JSONDecoder().decode(
      BridgeNativeCommand.self,
      from: JSONEncoder().encode(command)
    )

    XCTAssertEqual(decoded, command)
    XCTAssertEqual(decoded.text, markdown)
  }

  func testSnapshotEventRoundTripsRevisionAndText() throws {
    let json = """
      {
        "protocolVersion": 1,
        "type": "snapshotReady",
        "requestID": "snapshot-1",
        "documentID": "doc-1",
        "revision": 7,
        "text": "![图](Old.assets/a.png)",
        "imageOwnership": {
          "documentID": "doc-1",
          "revision": 7,
          "raw": "![图](Old.assets/a.png)",
          "imageURIs": ["Old.assets/a.png"]
        }
      }
      """
    let event = try JSONDecoder().decode(BridgeEditorEvent.self, from: Data(json.utf8))

    try event.validate()
    XCTAssertEqual(event.type, .snapshotReady)
    XCTAssertEqual(event.revision, 7)
    XCTAssertEqual(event.text, "![图](Old.assets/a.png)")
    XCTAssertEqual(event.imageOwnership?.imageURIs, ["Old.assets/a.png"])
  }

  func testSnapshotRejectsImageOwnershipFromAnotherAcceptedDocumentVersion() throws {
    let mismatches: [[String: Any]] = [
      ["documentID": "other", "revision": 7, "raw": "same", "imageURIs": []],
      ["documentID": "doc-1", "revision": 6, "raw": "same", "imageURIs": []],
      ["documentID": "doc-1", "revision": 7, "raw": "other", "imageURIs": []],
      ["documentID": "doc-1", "revision": 7, "raw": "same", "imageURIs": [""]],
    ]
    for proof in mismatches {
      let json: [String: Any] = [
        "protocolVersion": 1, "type": "snapshotReady", "requestID": "snapshot-1",
        "documentID": "doc-1", "revision": 7, "text": "same",
        "imageOwnership": proof,
      ]
      let event = try JSONDecoder().decode(
        BridgeEditorEvent.self, from: JSONSerialization.data(withJSONObject: json))
      XCTAssertThrowsError(try event.validate())
    }
  }

  func testStateChangedValidatesAndRoundTripsDirectedSelection() throws {
    let json = """
      {
        "protocolVersion": 1,
        "type": "stateChanged",
        "requestID": "state-selection",
        "state": {
          "documentID": "doc-1",
          "revision": 7,
          "dirty": true,
          "canUndo": true,
          "canRedo": false,
          "selectionAnchor": 9,
          "selectionHead": 3
        }
      }
      """
    let event = try JSONDecoder().decode(BridgeEditorEvent.self, from: Data(json.utf8))
    try event.validate()
    XCTAssertEqual(event.state?.selectionAnchor, 9)
    XCTAssertEqual(event.state?.selectionHead, 3)
    XCTAssertEqual(
      try JSONDecoder().decode(
        BridgeEditorEvent.self, from: JSONEncoder().encode(event)), event)
  }

  func testMarkSavedCommandRoundTripsExactSnapshot() throws {
    let markdown = "# 已保存\r\n\r\n正文"
    let command = BridgeNativeCommand.markSaved(
      requestID: "saved-1",
      documentID: "doc-1",
      revision: 7,
      text: markdown
    )

    try command.validate()
    let decoded = try JSONDecoder().decode(
      BridgeNativeCommand.self,
      from: JSONEncoder().encode(command)
    )

    XCTAssertEqual(decoded, command)
    XCTAssertEqual(decoded.text, markdown)
  }

  func testEditorCommandFactoryCarriesDocumentRevision() throws {
    let command = BridgeNativeCommand.execute(
      requestID: "undo-1",
      documentID: "doc-1",
      revision: 8,
      command: .undo
    )

    try command.validate()
    XCTAssertEqual(command.type, .executeCommand)
    XCTAssertEqual(command.documentID, "doc-1")
    XCTAssertEqual(command.revision, 8)
    XCTAssertEqual(command.command, .undo)
  }

  func testFormatAndAuthorizedTableCommandsRequireBothSafeDirectedEndpoints() throws {
    let actions: [BridgeEditorCommand] = [
      .formatBold, .formatClearInline, .removeLink, .tableAlignAllLeft, .tableAlignAllCenter,
      .tableAlignAllRight,
      .tableFormat,
    ]
    for action in actions {
      let binding = action.requiresTableAuthorization ? "load:1" : nil
      let reverse = BridgeNativeCommand.execute(
        requestID: "selection-1", documentID: "doc-1", revision: 8, command: action,
        selectionAnchor: 6, selectionHead: 2, tableCommandBinding: binding)
      try reverse.validate()
      let decoded = try JSONDecoder().decode(
        BridgeNativeCommand.self, from: JSONEncoder().encode(reverse))
      XCTAssertEqual(decoded, reverse)

      for (anchor, head) in [
        (nil, 2), (6, nil), (-1, 2), (6, BridgeProtocolV1.maxSafeRevision + 1),
      ] {
        let invalid = BridgeNativeCommand.execute(
          requestID: "selection-invalid", documentID: "doc-1", revision: 8, command: action,
          selectionAnchor: anchor, selectionHead: head, tableCommandBinding: binding)
        XCTAssertThrowsError(try invalid.validate()) { error in
          XCTAssertEqual(error as? BridgeProtocolValidationError, .missingField("selection"))
        }
      }
      if action.requiresTableAuthorization {
        let missingBinding = BridgeNativeCommand.execute(
          requestID: "binding-missing", documentID: "doc-1", revision: 8, command: action,
          selectionAnchor: 6, selectionHead: 2)
        XCTAssertThrowsError(try missingBinding.validate()) { error in
          XCTAssertEqual(
            error as? BridgeProtocolValidationError, .missingField("tableCommandBinding"))
        }
      }
    }
  }

  func testImageCommandsRoundTripWithStrictDocumentEpochAndCapabilities() throws {
    let descriptor = BridgeImageDescriptor(
      href: "Note.assets/a.png", status: .ready,
      displayURL: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174000",
      message: nil)
    let importCommand = BridgeNativeCommand.applyImageImport(
      requestID: "image-1", documentID: "doc-1", revision: 4,
      documentEpoch: "epoch-1", assetID: "asset-1", uri: "Note.assets/a.png",
      alt: "图", title: nil, displayURL: descriptor.displayURL!,
      selectionAnchor: 3, selectionHead: 1)
    let ownership = BridgeImageOwnershipProof(
      documentID: "doc-1", revision: 4, raw: "![a](Note.assets/a.png)",
      imageURIs: ["Note.assets/a.png", "darter-draft://asset/asset-1"])
    let descriptors = BridgeNativeCommand.setImageDescriptors(
      requestID: "descriptors-1", documentID: "doc-1", revision: 4,
      documentEpoch: "epoch-1", ownership: ownership, descriptors: [descriptor])
    let prepare = BridgeNativeCommand.prepareImageSave(
      requestID: "prepare-1", documentID: "doc-1", revision: 4,
      documentEpoch: "epoch-1", ownership: ownership,
      rewrites: [
        BridgeImageRewrite(
          assetID: "asset-1", from: "darter-draft://asset/asset-1",
          to: "Note.assets/a.png")
      ])

    for command in [importCommand, descriptors, prepare] {
      try command.validate()
      XCTAssertEqual(
        try JSONDecoder().decode(BridgeNativeCommand.self, from: JSONEncoder().encode(command)),
        command)
    }
  }

  func testImageDescriptorRejectsFileURLAndReadyWithoutCapability() throws {
    let invalid = BridgeNativeCommand.setImageDescriptors(
      requestID: "bad", documentID: "doc-1", revision: 0,
      documentEpoch: "epoch-1",
      ownership: BridgeImageOwnershipProof(
        documentID: "doc-1", revision: 0, raw: "![a](a.png)", imageURIs: ["a.png"]),
      descriptors: [
        BridgeImageDescriptor(
          href: "a.png", status: .ready, displayURL: "file:///tmp/a.png", message: nil)
      ])
    XCTAssertThrowsError(try invalid.validate())
  }

  func testLegacyImageCommandDecodesButCannotRunWithoutOwnershipProof() throws {
    let json = """
      {"protocolVersion":1,"type":"setImageDescriptors","requestID":"legacy",\
      "documentID":"doc-1","revision":0,"documentEpoch":"epoch-1","descriptors":[]}
      """
    let command = try JSONDecoder().decode(BridgeNativeCommand.self, from: Data(json.utf8))
    XCTAssertThrowsError(try command.validate()) {
      XCTAssertEqual(
        $0 as? BridgeProtocolValidationError, .missingField("imageOwnership"))
    }
  }

  func testImageAccessRequestRequiresCurrentDocumentRevisionAndHrefShape() throws {
    let json = """
      {"protocolVersion":1,"type":"imageAccessRequested","documentID":"doc-1",\
      "revision":3,"href":"Old.assets/a.png","imageOwnership":{\
      "documentID":"doc-1","revision":3,"raw":"![a](Old.assets/a.png)",\
      "imageURIs":["Old.assets/a.png"]}}
      """
    let event = try JSONDecoder().decode(BridgeEditorEvent.self, from: Data(json.utf8))
    try event.validate()
    XCTAssertEqual(event.href, "Old.assets/a.png")
    XCTAssertEqual(event.imageOwnership?.raw, "![a](Old.assets/a.png)")

    let missing = """
      {"protocolVersion":1,"type":"imageAccessRequested","documentID":"doc-1","revision":3}
      """
    let invalid = try JSONDecoder().decode(BridgeEditorEvent.self, from: Data(missing.utf8))
    XCTAssertThrowsError(try invalid.validate()) {
      XCTAssertEqual($0 as? BridgeProtocolValidationError, .missingField("href"))
    }

    let foreignOwner = """
      {"protocolVersion":1,"type":"imageAccessRequested","documentID":"doc-1",\
      "revision":3,"href":"Old.assets/a.png","imageOwnership":{\
      "documentID":"doc-1","revision":2,"raw":"![a](Old.assets/a.png)",\
      "imageURIs":["Old.assets/a.png"]}}
      """
    let foreignEvent = try JSONDecoder().decode(
      BridgeEditorEvent.self, from: Data(foreignOwner.utf8))
    XCTAssertThrowsError(try foreignEvent.validate()) {
      XCTAssertEqual($0 as? BridgeProtocolValidationError, .invalidImageOwnership)
    }

    let unownedHref = """
      {"protocolVersion":1,"type":"imageAccessRequested","documentID":"doc-1",\
      "revision":3,"href":"Old.assets/a.png","imageOwnership":{\
      "documentID":"doc-1","revision":3,"raw":"plain","imageURIs":[]}}
      """
    let unownedEvent = try JSONDecoder().decode(
      BridgeEditorEvent.self, from: Data(unownedHref.utf8))
    XCTAssertThrowsError(try unownedEvent.validate()) {
      XCTAssertEqual($0 as? BridgeProtocolValidationError, .invalidImageOwnership)
    }
  }

  func testRevisionTrackerRejectsWrongDocumentAndOlderRevision() {
    var tracker = BridgeRevisionTracker()
    tracker.beginDocument(documentID: "doc-1", revision: 4)

    XCTAssertTrue(
      tracker.accept(
        BridgeEditorState(
          documentID: "doc-1",
          revision: 5,
          dirty: true,
          canUndo: true,
          canRedo: false
        )
      )
    )
    XCTAssertFalse(
      tracker.accept(
        BridgeEditorState(
          documentID: "doc-1",
          revision: 3,
          dirty: true,
          canUndo: true,
          canRedo: false
        )
      )
    )
    XCTAssertFalse(
      tracker.accept(
        BridgeEditorState(
          documentID: "doc-2",
          revision: 6,
          dirty: true,
          canUndo: true,
          canRedo: false
        )
      )
    )
    XCTAssertEqual(tracker.latestRevision, 5)

    tracker.observeSnapshot(documentID: "doc-1", revision: 7)
    tracker.observeSnapshot(documentID: "doc-1", revision: 6)
    tracker.observeSnapshot(documentID: "doc-2", revision: 9)
    XCTAssertEqual(tracker.latestRevision, 7)
  }

  func testErrorCodesHaveDeterministicRecoveryActions() {
    XCTAssertEqual(BridgeErrorCode.editorNotReady.recoveryAction, .retry)
    XCTAssertEqual(BridgeErrorCode.staleRevision.recoveryAction, .retry)
    XCTAssertEqual(BridgeErrorCode.commandRejected.recoveryAction, .notify)
    XCTAssertEqual(BridgeErrorCode.invalidMessage.recoveryAction, .stopSaving)
    XCTAssertEqual(BridgeErrorCode.internalError.recoveryAction, .stopSaving)
  }

  func testEventRejectsMismatchedErrorAction() throws {
    let json = """
      {
        "protocolVersion": 1,
        "type": "editorError",
        "code": "stale_revision",
        "action": "stop_saving",
        "message": "stale"
      }
      """
    let event = try JSONDecoder().decode(BridgeEditorEvent.self, from: Data(json.utf8))

    XCTAssertThrowsError(try event.validate()) { error in
      XCTAssertEqual(error as? BridgeProtocolValidationError, .invalidErrorAction)
    }
  }
}
