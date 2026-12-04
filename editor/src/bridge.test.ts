import { describe, expect, it } from "vitest";

import {
  BRIDGE_PROTOCOL_VERSION,
  decodeNativeCommand,
  EditorProtocolSession,
  encodeEditorMessage,
  recoveryActionFor,
} from "./bridge";

describe("Bridge protocol v1 contracts", () => {
  it.each(["verifyFormats", "verifyHorizontalRule", "verifySourceLink", "verifySourceCodeBlock",
    "verifySourceTable", "verifyMermaid", "verifyFootnote", "verifyInlineMath"])("accepts an optional boolean for %s", field => {
    const query = { protocolVersion: 1, type: "queryState", requestID: "format-menu" };
    expect(decodeNativeCommand(JSON.stringify({ ...query, [field]: true })))
      .toEqual({ ...query, [field]: true });
    expect(() => decodeNativeCommand(JSON.stringify({ ...query, [field]: "true" })))
      .toThrow(`Invalid ${field}`);
  });

  it("decodes loadDocument without changing Markdown bytes", () => {
    const markdown = "# 标题\r\n\r\nemoji: 🖋️";

    expect(
      decodeNativeCommand(
        JSON.stringify({
          protocolVersion: 1,
          type: "loadDocument",
          requestID: "load-1",
          documentID: "doc-1",
          revision: 0,
          text: markdown,
        }),
      ),
    ).toEqual({
      protocolVersion: 1,
      type: "loadDocument",
      requestID: "load-1",
      documentID: "doc-1",
      revision: 0,
      text: markdown,
    });
  });

  it("decodes snapshot, saved-state, command, and state queries", () => {
    expect(
      decodeNativeCommand(
        '{"protocolVersion":1,"type":"createSnapshot","requestID":"snap-1","documentID":"doc-1","revision":4}',
      ),
    ).toMatchObject({ type: "createSnapshot", revision: 4 });
    expect(
      decodeNativeCommand(
        '{"protocolVersion":1,"type":"markSaved","requestID":"saved-1","documentID":"doc-1","revision":4,"text":"exact\\r\\n"}',
      ),
    ).toMatchObject({ type: "markSaved", revision: 4, text: "exact\r\n" });
    expect(
      decodeNativeCommand(
        '{"protocolVersion":1,"type":"executeCommand","requestID":"cmd-1","documentID":"doc-1","revision":4,"command":"undo"}',
      ),
    ).toMatchObject({ type: "executeCommand", command: "undo" });
    expect(
      decodeNativeCommand(
        '{"protocolVersion":1,"type":"queryState","requestID":"state-1"}',
      ),
    ).toEqual({
      protocolVersion: BRIDGE_PROTOCOL_VERSION,
      type: "queryState",
      requestID: "state-1",
    });
  });

  it("strictly decodes image import, descriptor, and first-save commands", () => {
    expect(decodeNativeCommand(JSON.stringify({
      protocolVersion: 1,
      type: "applyImageImport",
      requestID: "image-1",
      documentID: "doc-1",
      revision: 4,
      documentEpoch: "epoch-1",
      assetID: "asset-1",
      uri: "Note.assets/a%20b.png",
      alt: "a b",
      title: null,
      displayURL: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174000",
      selectionAnchor: 3,
      selectionHead: 1,
    }))).toMatchObject({ type: "applyImageImport", assetID: "asset-1", title: null });
    expect(decodeNativeCommand(JSON.stringify({
      protocolVersion: 1,
      type: "setImageDescriptors",
      requestID: "descriptors-1",
      documentID: "doc-1",
      revision: 4,
      documentEpoch: "epoch-1",
      imageOwnership: {
        documentID: "doc-1", revision: 4, raw: "![a](Note.assets/a.png)",
        imageURIs: ["Note.assets/a.png"],
      },
      descriptors: [{ href: "Note.assets/a.png", status: "missing", message: "图片缺失" }],
    }))).toMatchObject({ type: "setImageDescriptors", descriptors: [{ status: "missing" }] });
    expect(decodeNativeCommand(JSON.stringify({
      protocolVersion: 1,
      type: "prepareImageSave",
      requestID: "prepare-1",
      documentID: "doc-1",
      revision: 4,
      documentEpoch: "epoch-1",
      imageOwnership: {
        documentID: "doc-1", revision: 4,
        raw: "![a](darter-draft://asset/asset-1)",
        imageURIs: ["darter-draft://asset/asset-1"],
      },
      rewrites: [{
        assetID: "asset-1",
        from: "darter-draft://asset/asset-1",
        to: "Note.assets/a.png",
      }],
    }))).toMatchObject({ type: "prepareImageSave", rewrites: [{ assetID: "asset-1" }] });

    expect(() => decodeNativeCommand(JSON.stringify({
      protocolVersion: 1, type: "setImageDescriptors", requestID: "bad",
      documentID: "doc-1", revision: 4, documentEpoch: "epoch-1",
      imageOwnership: {
        documentID: "doc-1", revision: 4, raw: "![x](x)", imageURIs: ["x"],
      },
      descriptors: [{ href: "x", status: "ready", displayURL: "file:///tmp/x" }],
    }))).toThrow("Invalid displayURL");
    expect(() => decodeNativeCommand(JSON.stringify({
      protocolVersion: 1, type: "setImageDescriptors", requestID: "missing-proof",
      documentID: "doc-1", revision: 4, documentEpoch: "epoch-1", descriptors: [],
    }))).toThrow("Missing imageOwnership");
  });

  it("rejects unsupported versions, invalid revisions, and malformed commands", () => {
    expect(() =>
      decodeNativeCommand(
        '{"protocolVersion":0,"type":"queryState","requestID":"state-1"}',
      ),
    ).toThrow("Unsupported Bridge protocol version");
    expect(() =>
      decodeNativeCommand(
        '{"protocolVersion":1,"type":"createSnapshot","requestID":"snap-1","documentID":"doc-1","revision":-1}',
      ),
    ).toThrow("Invalid revision");
    expect(() =>
      decodeNativeCommand(
        '{"protocolVersion":1,"type":"executeCommand","requestID":"cmd-1","documentID":"doc-1","revision":0,"command":"formatDisk"}',
      ),
    ).toThrow("Invalid editor command");
  });

  it.each(["formatBold", "formatClearInline", "removeLink"])("requires safe directed selection endpoints for %s", command => {
    const decode = (selectionAnchor: unknown, selectionHead: unknown) => decodeNativeCommand(JSON.stringify({
      protocolVersion: 1, type: "executeCommand", requestID: "format-1",
      documentID: "doc-1", revision: 8, command, selectionAnchor, selectionHead,
    }));
    expect(decode(6, 2)).toMatchObject({ selectionAnchor: 6, selectionHead: 2 });
    expect(() => decode(undefined, 2)).toThrow("Invalid selectionAnchor");
    expect(() => decode(6, undefined)).toThrow("Invalid selectionHead");
    expect(() => decode(-1, 2)).toThrow("Invalid selectionAnchor");
    expect(() => decode(6, Number.MAX_SAFE_INTEGER + 1)).toThrow("Invalid selectionHead");
  });

  it("encodes every editor event with protocolVersion", () => {
    expect(
      encodeEditorMessage({ protocolVersion: 1, type: "ready" }),
    ).toBe('{"protocolVersion":1,"type":"ready"}');
    expect(
      JSON.parse(
        encodeEditorMessage({
          protocolVersion: 1,
          type: "stateChanged",
          requestID: "load-1",
          state: {
            documentID: "doc-1",
            revision: 2,
            dirty: true,
            canUndo: true,
            canRedo: false,
          },
        }),
      ),
    ).toMatchObject({ type: "stateChanged", state: { revision: 2 } });
    expect(
      JSON.parse(
        encodeEditorMessage({
          protocolVersion: 1,
          type: "snapshotReady",
          requestID: "snap-1",
          documentID: "doc-1",
          revision: 2,
          text: "正文",
          imageOwnership: {
            documentID: "doc-1",
            revision: 2,
            raw: "正文",
            imageURIs: [],
          },
        }),
      ),
    ).toMatchObject({
      type: "snapshotReady",
      text: "正文",
      imageOwnership: { documentID: "doc-1", revision: 2, raw: "正文", imageURIs: [] },
    });
    expect(
      JSON.parse(
        encodeEditorMessage({
          protocolVersion: 1,
          type: "editorError",
          code: "invalid_message",
          action: "stop_saving",
          message: "bad command",
        }),
      ),
    ).toMatchObject({ type: "editorError", action: "stop_saving" });
    expect(JSON.parse(encodeEditorMessage({
      protocolVersion: 1,
      type: "imageAccessRequested",
      documentID: "doc-1",
      revision: 2,
      href: "Old.assets/a.png",
    }))).toEqual({
      protocolVersion: 1,
      type: "imageAccessRequested",
      documentID: "doc-1",
      revision: 2,
      href: "Old.assets/a.png",
    });
  });

  it("keeps revisions monotonic and rejects stale or duplicate requests", () => {
    const session = new EditorProtocolSession();
    const loaded = session.loadDocument({
      protocolVersion: 1,
      type: "loadDocument",
      requestID: "load-1",
      documentID: "doc-1",
      revision: 4,
      text: "first",
    });
    expect(loaded).toMatchObject({ type: "stateChanged", state: { revision: 4 } });

    expect(
      session.recordChange({ dirty: true, canUndo: true, canRedo: false }),
    ).toMatchObject({
      type: "stateChanged",
      state: { revision: 5, dirty: true, canUndo: true, canRedo: false },
    });
    expect(
      session.createSnapshot(
        {
          protocolVersion: 1,
          type: "createSnapshot",
          requestID: "snap-minimum",
          documentID: "doc-1",
          revision: 4,
        },
        { raw: "current after fast input", imageURIs: ["a.png"] },
      ),
    ).toMatchObject({
      type: "snapshotReady",
      revision: 5,
      text: "current after fast input",
      imageOwnership: {
        documentID: "doc-1",
        revision: 5,
        raw: "current after fast input",
        imageURIs: ["a.png"],
      },
    });
    const currentCommand = {
      protocolVersion: 1 as const,
      type: "createSnapshot" as const,
      requestID: "snap-current",
      documentID: "doc-1",
      revision: 5,
    };
    expect(session.createSnapshot(currentCommand, { raw: "current", imageURIs: [] })).toMatchObject({
      type: "snapshotReady",
      revision: 5,
      text: "current",
    });
    expect(session.createSnapshot(currentCommand, { raw: "duplicate", imageURIs: [] })).toMatchObject({
      type: "editorError",
      code: "request_conflict",
    });
    expect(
      session.createSnapshot(
        { ...currentCommand, requestID: "snap-ahead", revision: 6 },
        { raw: "future", imageURIs: [] },
      ),
    ).toMatchObject({ type: "editorError", code: "stale_revision" });
    expect(
      session.loadDocument({
        protocolVersion: 1,
        type: "loadDocument",
        requestID: "load-stale",
        documentID: "doc-1",
        revision: 3,
        text: "old",
      }),
    ).toMatchObject({ type: "editorError", code: "stale_revision" });
  });

  it("keeps an accepted snapshot immutable across later edits", () => {
    const session = new EditorProtocolSession();
    session.loadDocument({
      protocolVersion: 1,
      type: "loadDocument",
      requestID: "load-snapshot",
      documentID: "doc-snapshot",
      revision: 0,
      text: "before",
    });
    const snapshot = session.createSnapshot(
      {
        protocolVersion: 1,
        type: "createSnapshot",
        requestID: "snapshot-before-edit",
        documentID: "doc-snapshot",
        revision: 0,
      },
      "before",
    );
    session.recordChange({ dirty: true, canUndo: true, canRedo: false });

    expect(snapshot).toMatchObject({
      type: "snapshotReady",
      revision: 0,
      text: "before",
    });
  });

  it("marks an accepted historical revision saved without advancing revision", () => {
    const session = new EditorProtocolSession();
    session.loadDocument({
      protocolVersion: 1,
      type: "loadDocument",
      requestID: "load-save",
      documentID: "doc-save",
      revision: 3,
      text: "before",
    });
    session.recordChange({ dirty: true, canUndo: true, canRedo: false });
    session.recordChange({ dirty: true, canUndo: true, canRedo: false });

    expect(
      session.markSaved(
        {
          protocolVersion: 1,
          type: "markSaved",
          requestID: "saved-historical",
          documentID: "doc-save",
          revision: 4,
          text: "snapshot",
        },
        { dirty: true, canUndo: true, canRedo: false },
      ),
    ).toMatchObject({
      type: "stateChanged",
      state: { revision: 5, dirty: true, canUndo: true, canRedo: false },
    });
    expect(
      session.markSaved(
        {
          protocolVersion: 1,
          type: "markSaved",
          requestID: "saved-ahead",
          documentID: "doc-save",
          revision: 6,
          text: "future",
        },
        { dirty: false, canUndo: true, canRedo: false },
      ),
    ).toMatchObject({ type: "editorError", code: "stale_revision" });
  });

  it("validates every saved receipt before running its side effect", () => {
    const session = new EditorProtocolSession();
    session.loadDocument({
      protocolVersion: 1,
      type: "loadDocument",
      requestID: "load-side-effect",
      documentID: "doc-side-effect",
      revision: 2,
      text: "before",
    });
    let applied = 0;
    let stateReads = 0;
    const editable = () => {
      stateReads += 1;
      return { dirty: false, canUndo: true, canRedo: false };
    };
    const apply = () => { applied += 1; };

    expect(session.markSaved({
      protocolVersion: 1, type: "markSaved", requestID: "wrong-document",
      documentID: "other", revision: 2, text: "wrong",
    }, editable, apply)).toMatchObject({ type: "editorError", code: "stale_revision" });
    expect(session.markSaved({
      protocolVersion: 1, type: "markSaved", requestID: "ahead",
      documentID: "doc-side-effect", revision: 3, text: "future",
    }, editable, apply)).toMatchObject({ type: "editorError", code: "stale_revision" });
    expect({ applied, stateReads }).toEqual({ applied: 0, stateReads: 0 });

    const accepted = {
      protocolVersion: 1 as const, type: "markSaved" as const, requestID: "accepted",
      documentID: "doc-side-effect", revision: 2, text: "persisted",
    };
    expect(session.markSaved(accepted, editable, apply)).toMatchObject({
      type: "stateChanged", state: { revision: 2, dirty: false },
    });
    expect({ applied, stateReads }).toEqual({ applied: 1, stateReads: 1 });
    expect(session.markSaved(accepted, editable, apply)).toMatchObject({
      type: "editorError", code: "request_conflict",
    });
    expect({ applied, stateReads }).toEqual({ applied: 1, stateReads: 1 });
  });

  it("classifies errors into retry, notify, and stop-saving actions", () => {
    expect(recoveryActionFor("editor_not_ready")).toBe("retry");
    expect(recoveryActionFor("stale_revision")).toBe("retry");
    expect(recoveryActionFor("command_rejected")).toBe("notify");
    expect(recoveryActionFor("invalid_message")).toBe("stop_saving");
    expect(recoveryActionFor("internal_error")).toBe("stop_saving");
  });

  it("reports editor_not_ready before a document is loaded", () => {
    const session = new EditorProtocolSession();
    expect(
      session.queryState({
        protocolVersion: 1,
        type: "queryState",
        requestID: "state-1",
      }),
    ).toMatchObject({
      type: "editorError",
      code: "editor_not_ready",
      action: "retry",
    });
  });

  it("queryState samples the current directed selection without advancing revision", () => {
    const session = new EditorProtocolSession();
    session.loadDocument({
      protocolVersion: 1, type: "loadDocument", requestID: "load-selection",
      documentID: "doc-selection", revision: 4, text: "正文",
    });
    expect(session.queryState(
      { protocolVersion: 1, type: "queryState", requestID: "state-selection" },
      {
        dirty: true, canUndo: true, canRedo: false,
        selectionAnchor: 7, selectionHead: 3,
      },
    )).toMatchObject({
      type: "stateChanged",
      state: { revision: 4, selectionAnchor: 7, selectionHead: 3 },
    });
  });

  it("applies undo and redo as revisioned command responses", () => {
    const session = new EditorProtocolSession();
    session.loadDocument({
      protocolVersion: 1,
      type: "loadDocument",
      requestID: "load-command",
      documentID: "doc-command",
      revision: 2,
      text: "edited",
    });

    expect(
      session.executeCommand(
        {
          protocolVersion: 1,
          type: "executeCommand",
          requestID: "undo-1",
          documentID: "doc-command",
          revision: 2,
          command: "undo",
        },
        () => true,
        () => ({ dirty: false, canUndo: false, canRedo: true }),
      ),
    ).toMatchObject({
      type: "stateChanged",
      requestID: "undo-1",
      state: {
        revision: 3,
        dirty: false,
        canUndo: false,
        canRedo: true,
      },
    });
  });

  it("stops instead of overflowing the safe revision range", () => {
    const session = new EditorProtocolSession();
    session.loadDocument({
      protocolVersion: 1,
      type: "loadDocument",
      requestID: "load-max",
      documentID: "doc-max",
      revision: Number.MAX_SAFE_INTEGER,
      text: "max",
    });

    expect(
      session.recordChange({ dirty: true, canUndo: true, canRedo: false }),
    ).toMatchObject({
      type: "editorError",
      code: "internal_error",
      action: "stop_saving",
    });
  });
});

describe("additive v1 presentation", () => {
  const title = { protocolVersion: 1 as const, type: "setDocumentTitle" as const,
    requestID: "title", documentID: "doc", revision: 0, loadRequestID: "load", title: "名字.md" };
  it("rejects missing load identity, unsafe ranges and duplicate full text", () => {
    for (const invalid of [
      { ...title, loadRequestID: "" }, { ...title, text: "全文" }, { ...title, raw: "全文" },
      { ...title, type: "revealRange", selectionAnchor: -1, selectionHead: 2 },
      { ...title, type: "revealRange", selectionAnchor: 3, selectionHead: 2 },
    ]) expect(() => decodeNativeCommand(JSON.stringify(invalid))).toThrow();
    expect(decodeNativeCommand(JSON.stringify(title))).toEqual(title);
  });
  it("claims request before side effects and preserves accepted state across ack/reject/reload", () => {
    const session = new EditorProtocolSession();
    session.loadDocument({ protocolVersion: 1, type: "loadDocument", requestID: "load", documentID: "doc", revision: 0, text: "原文\r\n" });
    let applied = 0;
    const apply = () => { applied++; return "applied" as const; };
    expect(session.present(title, "old-load", apply)).toMatchObject({ type: "editorError", code: "stale_revision" });
    expect(applied).toBe(0);
    const command = { ...title, requestID: "title-good" };
    expect(session.present(command, "load", apply)).toMatchObject({ type: "presentationApplied", requestID: "title-good", loadRequestID: "load", outcome: "applied" });
    expect(session.present(command, "load", apply)).toMatchObject({ type: "editorError", code: "request_conflict" });
    expect(applied).toBe(1);
    session.loadDocument({ protocolVersion: 1, type: "loadDocument", requestID: "load-new", documentID: "doc", revision: 0, text: "原文\r\n" });
    expect(session.present({ ...title, requestID: "late" }, "load-new", apply)).toMatchObject({ type: "editorError", code: "stale_revision" });
    expect(applied).toBe(1);
    expect(session.createSnapshot({ protocolVersion: 1, type: "createSnapshot", requestID: "snapshot-after", documentID: "doc", revision: 0 }, { raw: "原文\r\n", imageURIs: [] })).toMatchObject({ text: "原文\r\n", revision: 0 });
  });
});
