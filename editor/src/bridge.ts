import { requiresTableAuthorization, TABLE_MENU_COMMANDS, type TableMenuCommand } from "./table-commands";

export const BRIDGE_PROTOCOL_VERSION = 1 as const;
export const TABLE_EDITOR_COMMANDS = Object.keys(TABLE_MENU_COMMANDS) as TableMenuCommand[];

export const LIST_FORMAT_COMMANDS = ["formatTaskList", "formatIndentList", "formatOutdentList"] as const;
export type HeadingStepCommand = "formatIncreaseHeading" | "formatDecreaseHeading";

export function isHeadingStepCommand(command: string): command is HeadingStepCommand {
  return command === "formatIncreaseHeading" || command === "formatDecreaseHeading";
}

export const SOURCE_BLOCK_FORMAT_COMMANDS = [
  "formatParagraph",
  "formatHeading1", "formatHeading2", "formatHeading3", "formatHeading4", "formatHeading5", "formatHeading6",
  "formatIncreaseHeading", "formatDecreaseHeading",
  "formatOrderedList", "formatBulletList", ...LIST_FORMAT_COMMANDS, "formatQuote",
] as const;
export type SourceBlockFormatCommand = typeof SOURCE_BLOCK_FORMAT_COMMANDS[number];
export function isSourceBlockFormatCommand(command: string): command is SourceBlockFormatCommand {
  return (SOURCE_BLOCK_FORMAT_COMMANDS as readonly string[]).includes(command);
}

export const VISUAL_FORMAT_COMMANDS = [
  "formatBold", "formatItalic", "formatStrike", "formatInlineCode", "formatClearInline", ...SOURCE_BLOCK_FORMAT_COMMANDS,
] as const;
export type VisualFormatCommand = typeof VISUAL_FORMAT_COMMANDS[number];
export function isListFormatCommand(command: VisualFormatCommand): boolean {
  return LIST_FORMAT_COMMANDS.some(listCommand => listCommand === command);
}
const VISUAL_INSERTION_COMMANDS = [
  "insertLink", "removeLink", "insertCodeBlock", "insertInlineMath", "insertMathBlock", "insertHorizontalRule", "insertMermaid", "insertFootnote",
] as const;
export type VisualInsertionCommand = typeof VISUAL_INSERTION_COMMANDS[number];

export const EDITOR_COMMANDS = [
  ...VISUAL_FORMAT_COMMANDS,
  ...VISUAL_INSERTION_COMMANDS,
  ...TABLE_EDITOR_COMMANDS,
  "undo", "redo", "sourceMode", "visualMode", "splitMode", "blockSource", "applySource", "cancelSource",
  "insertTable", "insertImage", "insertClipboardImage", "insertClipboardLink", "find", "showReplace", "findNext",
  "findPrevious", "toggleOutline", "showOutlineView", "showFolderView", "findInFolder",
  "readingWidth760", "readingWidth900",
] as const;
export type EditorCommand = typeof EDITOR_COMMANDS[number];
export type EditorViewMode = "visual" | "source" | "split";

export function isVisualFormatCommand(command: string): command is VisualFormatCommand {
  return (VISUAL_FORMAT_COMMANDS as readonly string[]).includes(command);
}

export function isTableEditorCommand(command: string): command is TableMenuCommand {
  return Object.hasOwn(TABLE_MENU_COMMANDS, command);
}

export function commandBindsSelection(command: EditorCommand): boolean {
  return command === "insertTable" || command === "insertClipboardLink" ||
    (VISUAL_INSERTION_COMMANDS as readonly string[]).includes(command) ||
    isVisualFormatCommand(command) || isTableEditorCommand(command);
}

export type EditorErrorCode =
  | "invalid_message"
  | "unsupported_version"
  | "editor_not_ready"
  | "stale_revision"
  | "request_conflict"
  | "command_rejected"
  | "internal_error";
export type RecoveryAction = "retry" | "notify" | "stop_saving";

export interface EditorState {
  documentID: string;
  revision: number;
  dirty: boolean;
  canUndo: boolean;
  canRedo: boolean;
  selectionAnchor?: number;
  selectionHead?: number;
  availableCommands?: EditorCommand[];
  readingWidth?: 760 | 900;
  viewMode?: EditorViewMode;
  taskListActive?: boolean;
  sourceHeadingLevel?: number;
  sidebar?: { expanded: boolean; view: "outline" | "files" };
  sourceDraftBinding?: SourceDraftCommandBinding;
  sourceLinkBinding?: SourceDraftCommandBinding;
  tableCommandBinding?: string;
}

export interface SourceDraftCommandBinding {
  readonly loadRequestID: string;
  readonly draftVersion: number;
  readonly viewMode: "source" | "split";
}

interface BlockMathSaveAsReceipt {
  readonly loadRequestID: string;
  readonly draftVersion: number;
}

type SnapshotOwnership = {
  readonly raw: string;
  readonly imageURIs: readonly string[];
  readonly blockMathSaveAsReceipt?: BlockMathSaveAsReceipt;
  readonly acceptedImageOwnership?: BridgeImageOwnershipProof;
};

export interface EditableState {
  dirty: boolean;
  canUndo: boolean;
  canRedo: boolean;
  selectionAnchor?: number;
  selectionHead?: number;
}

export type ImageDescriptorStatus =
  | "ready" | "missing" | "denied" | "unsupported" | "error" | "pending";

export interface BridgeImageDescriptor {
  href: string;
  status: ImageDescriptorStatus;
  displayURL?: string;
  message?: string;
}

export interface BridgeImageOwnershipProof {
  readonly documentID: string;
  readonly revision: number;
  readonly raw: string;
  readonly imageURIs: readonly string[];
}

export type PresentationCommand = {
  protocolVersion: 1;
  type: "setDocumentTitle" | "revealRange";
  requestID: string;
  documentID: string;
  revision: number;
  loadRequestID: string;
  title?: string;
  selectionAnchor?: number;
  selectionHead?: number;
};

export type NativeCommand = PresentationCommand
  | {
      protocolVersion: 1;
      type: "loadDocument";
      requestID: string;
      documentID: string;
      revision: number;
      text: string;
      blockMathEditingAllowed?: boolean;
    }
  | {
      protocolVersion: 1;
      type: "setBlockMathEditingAllowed";
      requestID: string;
      documentID: string;
      loadRequestID: string;
      blockMathEditingAllowed: boolean;
    }
  | {
      protocolVersion: 1;
      type: "createSnapshot";
      requestID: string;
      documentID: string;
      revision: number;
      saveAsLoadRequestID?: string;
      imageDescriptorsOnly?: boolean;
      imageOwnership?: BridgeImageOwnershipProof;
      rewrites?: Array<{ assetID: string; from: string; to: string }>;
    }
  | {
      protocolVersion: 1;
      type: "markSaved";
      requestID: string;
      documentID: string;
      revision: number;
      text: string;
      blockMathSaveAsReceipt?: BlockMathSaveAsReceipt;
      verifyBlockMathSaveAs?: boolean;
      authorizeBlockMathSaveAs?: boolean;
      rewrites?: Array<{ assetID: string; from: string; to: string }>;
    }
  | {
      protocolVersion: 1;
      type: "executeCommand";
      requestID: string;
      documentID: string;
      revision: number;
      command: EditorCommand;
      selectionAnchor?: number;
      selectionHead?: number;
      sourceDraftBinding?: SourceDraftCommandBinding;
      tableCommandBinding?: string;
      loadRequestID?: string;
    }
  | {
      protocolVersion: 1;
      type: "queryState";
      requestID: string;
      observeCommands?: boolean;
      verifyFormats?: boolean;
      verifyTables?: boolean;
      verifyMathBlock?: boolean;
      verifyInlineMath?: boolean;
      verifyHorizontalRule?: boolean;
      verifySourceLink?: boolean;
      verifySourceCodeBlock?: boolean;
      verifySourceTable?: boolean;
      verifyMermaid?: boolean;
      verifyFootnote?: boolean;
    }
  | {
      protocolVersion: 1;
      type: "applyImageImport";
      requestID: string;
      documentID: string;
      revision: number;
      documentEpoch: string;
      assetID: string;
      uri: string;
      alt: string;
      title: string | null;
      displayURL: string;
      selectionAnchor: number;
      selectionHead: number;
      clipboardImageToken?: string;
    }
  | {
      protocolVersion: 1;
      type: "setImageDescriptors";
      requestID: string;
      documentID: string;
      revision: number;
      documentEpoch: string;
      imageOwnership: BridgeImageOwnershipProof;
      descriptors: BridgeImageDescriptor[];
    }
  | {
      protocolVersion: 1;
      type: "prepareImageSave";
      requestID: string;
      documentID: string;
      revision: number;
      documentEpoch: string;
      imageOwnership: BridgeImageOwnershipProof;
      rewrites: Array<{ assetID: string; from: string; to: string }>;
    };

export type EditorMessage =
  | { protocolVersion: 1; type: "presentationApplied"; requestID: string;
      documentID: string; revision: number; loadRequestID: string; outcome: "applied" | "sourceChoice" }
  | { protocolVersion: 1; type: "commandsChanged"; documentID: string; revision: number;
      availableCommands: EditorCommand[]; readingWidth: 760 | 900; viewMode?: EditorViewMode;
      sidebar?: EditorState["sidebar"]; state?: EditorState }
  | { protocolVersion: 1; type: "ready" }
  | {
      protocolVersion: 1;
      type: "stateChanged";
      requestID?: string;
      state: EditorState;
    }
  | {
      protocolVersion: 1;
      type: "snapshotReady";
      requestID: string;
      documentID: string;
      revision: number;
      text: string;
      imageOwnership?: BridgeImageOwnershipProof;
      blockMathSaveAsReceipt?: BlockMathSaveAsReceipt;
      acceptedImageOwnership?: BridgeImageOwnershipProof;
    }
  | {
      protocolVersion: 1;
      type: "editorError";
      requestID?: string;
      documentID?: string;
      revision?: number;
      code: EditorErrorCode;
      action: RecoveryAction;
      message: string;
    }
  | {
      protocolVersion: 1;
      type: "imageAccessRequested";
      documentID: string;
      revision: number;
      href: string;
      imageOwnership?: BridgeImageOwnershipProof;
    };

function requireBlockMathSaveAsReceipt(value: unknown): BlockMathSaveAsReceipt {
  if (!isRecord(value)) throw Error("Invalid block math Save As receipt");
  return { loadRequestID: requireString(value, "loadRequestID"),
    draftVersion: requireSafePosition(value, "draftVersion") };
}

function requireSourceDraftBinding(value: unknown): SourceDraftCommandBinding {
  if (!isRecord(value) || (value.viewMode !== "source" && value.viewMode !== "split")) {
    throw Error("Invalid source draft command binding");
  }
  return { loadRequestID: requireString(value, "loadRequestID"),
    draftVersion: requireSafePosition(value, "draftVersion"), viewMode: value.viewMode };
}

export function decodeNativeCommand(serialized: string): NativeCommand {
  const value: unknown = JSON.parse(serialized);
  if (!isRecord(value) || typeof value.type !== "string") {
    throw new Error("Invalid native command");
  }
  if (value.protocolVersion !== BRIDGE_PROTOCOL_VERSION) {
    throw new Error("Unsupported Bridge protocol version");
  }
  const requestID = requireString(value, "requestID");

  switch (value.type) {
    case "setDocumentTitle":
    case "revealRange": {
      const command: PresentationCommand = {
        protocolVersion: 1, type: value.type, requestID,
        documentID: requireString(value, "documentID"), revision: requireRevision(value),
        loadRequestID: requireString(value, "loadRequestID"),
      };
      if (value.text !== undefined || value.raw !== undefined) throw Error("Presentation cannot carry document text");
      if (value.type === "setDocumentTitle") command.title = requireString(value, "title", true);
      else {
        for (const key of ["selectionAnchor", "selectionHead"] as const) {
          const offset = value[key];
          if (typeof offset !== "number" || !Number.isSafeInteger(offset) || offset < 0) throw Error("Invalid range");
          command[key] = offset;
        }
        if (command.selectionHead! < command.selectionAnchor!) throw Error("Invalid directed reveal range");
      }
      return command;
    }
    case "setBlockMathEditingAllowed":
      if (typeof value.blockMathEditingAllowed !== "boolean") throw Error("Invalid block math edit permission");
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "setBlockMathEditingAllowed",
        requestID,
        documentID: requireString(value, "documentID"),
        loadRequestID: requireString(value, "loadRequestID"),
        blockMathEditingAllowed: value.blockMathEditingAllowed,
      };
    case "loadDocument":
      if (value.blockMathEditingAllowed !== undefined && typeof value.blockMathEditingAllowed !== "boolean") {
        throw Error("Invalid block math edit permission");
      }
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "loadDocument",
        requestID,
        documentID: requireString(value, "documentID"),
        revision: requireRevision(value),
        text: requireString(value, "text", true),
        ...(value.blockMathEditingAllowed !== undefined
          ? { blockMathEditingAllowed: value.blockMathEditingAllowed } : {}),
      };
    case "createSnapshot":
      if (value.imageDescriptorsOnly !== undefined && (typeof value.imageDescriptorsOnly !== "boolean" ||
          (value.imageDescriptorsOnly && (value.saveAsLoadRequestID !== undefined || value.rewrites !== undefined)))) {
        throw new Error("Invalid image descriptor snapshot scope");
      }
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "createSnapshot",
        requestID,
        documentID: requireString(value, "documentID"),
        revision: requireRevision(value),
        ...(value.saveAsLoadRequestID !== undefined
          ? { saveAsLoadRequestID: requireString(value, "saveAsLoadRequestID") } : {}),
        ...(value.imageDescriptorsOnly === true ? { imageDescriptorsOnly: true } : {}),
        ...(value.rewrites !== undefined ? { rewrites: requireImageRewrites(value.rewrites),
          imageOwnership: requireImageOwnership(value.imageOwnership) } : {}),
      };
    case "markSaved":
      if (value.verifyBlockMathSaveAs !== undefined &&
          (typeof value.verifyBlockMathSaveAs !== "boolean" || value.blockMathSaveAsReceipt === undefined)) {
        throw new Error("Invalid formula Save As verification");
      }
      if (value.authorizeBlockMathSaveAs !== undefined && (typeof value.authorizeBlockMathSaveAs !== "boolean" ||
          value.blockMathSaveAsReceipt === undefined || value.verifyBlockMathSaveAs === true)) {
        throw new Error("Invalid formula Save As authorization");
      }
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "markSaved",
        requestID,
        documentID: requireString(value, "documentID"),
        revision: requireRevision(value),
        text: requireString(value, "text", true),
        ...(value.blockMathSaveAsReceipt !== undefined
          ? { blockMathSaveAsReceipt: requireBlockMathSaveAsReceipt(value.blockMathSaveAsReceipt) } : {}),
        ...(value.verifyBlockMathSaveAs === true ? { verifyBlockMathSaveAs: true } : {}),
        ...(value.authorizeBlockMathSaveAs === true ? { authorizeBlockMathSaveAs: true } : {}),
        ...(value.rewrites !== undefined ? { rewrites: requireImageRewrites(value.rewrites) } : {}),
      };
    case "executeCommand": {
      const command = requireString(value, "command");
      if (!(EDITOR_COMMANDS as readonly string[]).includes(command)) {
        throw new Error("Invalid editor command");
      }
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "executeCommand",
        requestID,
        documentID: requireString(value, "documentID"),
        revision: requireRevision(value),
        command: command as EditorCommand,
        ...(commandBindsSelection(command as EditorCommand) ||
          (command === "blockSource" && (value.selectionAnchor !== undefined || value.selectionHead !== undefined)) ? {
          selectionAnchor: requireSafePosition(value, "selectionAnchor"),
          selectionHead: requireSafePosition(value, "selectionHead"),
        } : {}),
        ...(value.sourceDraftBinding !== undefined ? {
          sourceDraftBinding: requireSourceDraftBinding(value.sourceDraftBinding),
        } : {}),
        ...(requiresTableAuthorization(command) && value.tableCommandBinding !== undefined ? {
          tableCommandBinding: requireString(value, "tableCommandBinding"),
        } : {}),
        ...(command === "insertFootnote" ? { loadRequestID: requireString(value, "loadRequestID") } : {}),
      };
    }
    case "queryState":
      if (value.observeCommands !== undefined && typeof value.observeCommands !== "boolean") {
        throw new Error("Invalid observeCommands");
      }
      if (value.verifyFormats !== undefined && typeof value.verifyFormats !== "boolean") {
        throw new Error("Invalid verifyFormats");
      }
      if (value.verifyTables !== undefined && typeof value.verifyTables !== "boolean") {
        throw new Error("Invalid verifyTables");
      }
      if (value.verifyInlineMath !== undefined && typeof value.verifyInlineMath !== "boolean") {
        throw new Error("Invalid verifyInlineMath");
      }
      if (value.verifyMathBlock !== undefined && typeof value.verifyMathBlock !== "boolean") {
        throw new Error("Invalid verifyMathBlock");
      }
      if (value.verifyHorizontalRule !== undefined && typeof value.verifyHorizontalRule !== "boolean") {
        throw new Error("Invalid verifyHorizontalRule");
      }
      if (value.verifySourceLink !== undefined && typeof value.verifySourceLink !== "boolean") {
        throw new Error("Invalid verifySourceLink");
      }
      if (value.verifySourceCodeBlock !== undefined && typeof value.verifySourceCodeBlock !== "boolean") {
        throw new Error("Invalid verifySourceCodeBlock");
      }
      if (value.verifySourceTable !== undefined && typeof value.verifySourceTable !== "boolean") {
        throw new Error("Invalid verifySourceTable");
      }
      if (value.verifyMermaid !== undefined && typeof value.verifyMermaid !== "boolean") {
        throw new Error("Invalid verifyMermaid");
      }
      if (value.verifyFootnote !== undefined && typeof value.verifyFootnote !== "boolean") {
        throw new Error("Invalid verifyFootnote");
      }
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "queryState",
        requestID,
        ...(value.observeCommands !== undefined ? { observeCommands: value.observeCommands } : {}),
        ...(value.verifyFormats !== undefined ? { verifyFormats: value.verifyFormats } : {}),
        ...(value.verifyTables !== undefined ? { verifyTables: value.verifyTables } : {}),
        ...(value.verifyInlineMath !== undefined ? { verifyInlineMath: value.verifyInlineMath } : {}),
        ...(value.verifyMathBlock !== undefined ? { verifyMathBlock: value.verifyMathBlock } : {}),
        ...(value.verifyHorizontalRule !== undefined ? { verifyHorizontalRule: value.verifyHorizontalRule } : {}),
        ...(value.verifySourceLink !== undefined ? { verifySourceLink: value.verifySourceLink } : {}),
        ...(value.verifySourceCodeBlock !== undefined ? { verifySourceCodeBlock: value.verifySourceCodeBlock } : {}),
        ...(value.verifySourceTable !== undefined ? { verifySourceTable: value.verifySourceTable } : {}),
        ...(value.verifyMermaid !== undefined ? { verifyMermaid: value.verifyMermaid } : {}),
        ...(value.verifyFootnote !== undefined ? { verifyFootnote: value.verifyFootnote } : {}),
      };
    case "applyImageImport":
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "applyImageImport",
        requestID,
        documentID: requireString(value, "documentID"),
        revision: requireRevision(value),
        documentEpoch: requireString(value, "documentEpoch"),
        assetID: requireString(value, "assetID"),
        uri: requireString(value, "uri"),
        alt: requireString(value, "alt", true),
        title: requireNullableString(value, "title"),
        displayURL: requireCapabilityURL(value, "displayURL"),
        selectionAnchor: requireSafePosition(value, "selectionAnchor"),
        selectionHead: requireSafePosition(value, "selectionHead"),
        ...(value.clipboardImageToken !== undefined ? {
          clipboardImageToken: requireString(value, "clipboardImageToken"),
        } : {}),
      };
    case "setImageDescriptors":
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "setImageDescriptors",
        requestID,
        documentID: requireString(value, "documentID"),
        revision: requireRevision(value),
        documentEpoch: requireString(value, "documentEpoch"),
        imageOwnership: requireImageOwnership(value.imageOwnership),
        descriptors: requireImageDescriptors(value.descriptors),
      };
    case "prepareImageSave":
      return {
        protocolVersion: BRIDGE_PROTOCOL_VERSION,
        type: "prepareImageSave",
        requestID,
        documentID: requireString(value, "documentID"),
        revision: requireRevision(value),
        documentEpoch: requireString(value, "documentEpoch"),
        imageOwnership: requireImageOwnership(value.imageOwnership),
        rewrites: requireImageRewrites(value.rewrites),
      };
    default:
      throw new Error(`Unsupported native command: ${value.type}`);
  }
}

function requireImageOwnership(value: unknown): BridgeImageOwnershipProof {
  if (!isRecord(value)) throw new Error("Missing imageOwnership");
  const imageURIs = value.imageURIs;
  if (!Array.isArray(imageURIs) || imageURIs.some(uri => typeof uri !== "string" || uri === "")) {
    throw new Error("Invalid imageOwnership.imageURIs");
  }
  return {
    documentID: requireString(value, "documentID"),
    revision: requireRevision(value),
    raw: requireString(value, "raw", true),
    imageURIs: imageURIs as string[],
  };
}

export function encodeEditorMessage(message: EditorMessage): string {
  return JSON.stringify(message);
}

export function recoveryActionFor(code: EditorErrorCode): RecoveryAction {
  switch (code) {
    case "editor_not_ready":
    case "stale_revision":
    case "request_conflict":
      return "retry";
    case "command_rejected":
      return "notify";
    case "invalid_message":
    case "unsupported_version":
    case "internal_error":
      return "stop_saving";
  }
}

export class EditorProtocolSession {
  private state: EditorState | undefined;
  private readonly usedRequestIDs = new Set<string>();

  loadDocument(
    command: Extract<NativeCommand, { type: "loadDocument" }>,
    editable: EditableState = { dirty: false, canUndo: false, canRedo: false },
  ): EditorMessage {
    const duplicate = this.claimRequest(command.requestID);
    if (duplicate) return duplicate;
    if (
      this.state?.documentID === command.documentID &&
      command.revision < this.state.revision
    ) {
      return this.error("stale_revision", command.requestID, "Load revision is stale");
    }
    this.state = {
      documentID: command.documentID,
      revision: command.revision,
      ...editable,
    };
    return this.stateChanged(command.requestID);
  }

  recordChange(editable: EditableState): EditorMessage | undefined {
    if (!this.state) return undefined;
    if (this.state.revision >= Number.MAX_SAFE_INTEGER) {
      return this.error("internal_error", undefined, "Revision limit reached");
    }
    this.state = {
      ...this.state,
      revision: this.state.revision + 1,
      ...editable,
    };
    return this.stateChanged();
  }

  executeCommand(
    command: Extract<NativeCommand, { type: "executeCommand" }>,
    execute: () => boolean,
    getEditableState: () => EditableState,
    didChange: () => boolean = () => true,
  ): EditorMessage {
    const duplicate = this.claimRequest(command.requestID);
    if (duplicate) return duplicate;
    const mismatch = this.validateDocumentRevision(command);
    if (mismatch) return mismatch;
    if (!this.state || this.state.revision >= Number.MAX_SAFE_INTEGER) {
      return this.error("internal_error", command.requestID, "Revision limit reached");
    }
    if (!execute()) {
      return this.error(
        "command_rejected",
        command.requestID,
        `Command cannot be applied: ${command.command}`,
      );
    }
    this.state = {
      ...this.state,
      revision: this.state.revision + (didChange() ? 1 : 0),
      ...getEditableState(),
    };
    return this.stateChanged(command.requestID);
  }

  createSnapshot(
    command: Extract<NativeCommand, { type: "createSnapshot" }>,
    ownership: SnapshotOwnership | string | (() => SnapshotOwnership | { error: string; code?: EditorErrorCode }),
    acceptedLoadRequestID?: string,
  ): EditorMessage {
    const duplicate = this.claimRequest(command.requestID);
    if (duplicate) return duplicate;
    if (!this.state) {
      return this.error("editor_not_ready", command.requestID, "No document is loaded");
    }
    if (
      command.documentID !== this.state.documentID ||
      command.revision > this.state.revision ||
      (command.saveAsLoadRequestID !== undefined && command.saveAsLoadRequestID !== acceptedLoadRequestID)
    ) {
      return this.error("stale_revision", command.requestID, "Revision is ahead or mismatched");
    }
    const source = typeof ownership === "function" ? ownership() : ownership;
    if (typeof source !== "string" && "error" in source) {
      return this.error(source.code ?? "editor_not_ready", command.requestID, source.error);
    }
    const captured = typeof source === "string"
      ? { raw: source, imageURIs: undefined, blockMathSaveAsReceipt: undefined, acceptedImageOwnership: undefined } : source;
    return {
      protocolVersion: BRIDGE_PROTOCOL_VERSION,
      type: "snapshotReady",
      requestID: command.requestID,
      documentID: command.documentID,
      revision: this.state.revision,
      text: captured.raw,
      ...(captured.blockMathSaveAsReceipt ? { blockMathSaveAsReceipt: captured.blockMathSaveAsReceipt } : {}),
      ...(captured.acceptedImageOwnership ? { acceptedImageOwnership: captured.acceptedImageOwnership } : {}),
      ...(captured.imageURIs ? {
        imageOwnership: {
          documentID: command.documentID,
          revision: this.state.revision,
          raw: captured.raw,
          imageURIs: [...captured.imageURIs],
        },
      } : {}),
    };
  }

  markSaved(
    command: Extract<NativeCommand, { type: "markSaved" }>,
    editable: EditableState | (() => EditableState),
    apply?: () => boolean | void,
    acceptedLoadRequestID?: string,
  ): EditorMessage {
    const duplicate = this.claimRequest(command.requestID);
    if (duplicate) return duplicate;
    if (!this.state) {
      return this.error("editor_not_ready", command.requestID, "No document is loaded");
    }
    if (
      command.documentID !== this.state.documentID ||
      command.revision > this.state.revision
    ) {
      return this.error("stale_revision", command.requestID, "Saved revision is ahead or mismatched");
    }
    const receipt = command.blockMathSaveAsReceipt;
    if (receipt && (receipt.loadRequestID !== acceptedLoadRequestID || command.revision !== this.state.revision)) {
      return this.error("stale_revision", command.requestID, "Saved formula draft no longer belongs to the current load");
    }
    if (apply?.() === false) {
      return this.error("command_rejected", command.requestID, "Saved formula draft has changed");
    }
    if (command.verifyBlockMathSaveAs) return this.stateChanged(command.requestID);
    this.state = {
      ...this.state,
      revision: this.state.revision + (receipt ? 1 : 0),
      ...(typeof editable === "function" ? editable() : editable),
    };
    return this.stateChanged(command.requestID);
  }

  queryState(
    command: Extract<NativeCommand, { type: "queryState" }>,
    editable?: EditableState,
  ): EditorMessage {
    const duplicate = this.claimRequest(command.requestID);
    if (duplicate) return duplicate;
    if (!this.state) {
      return this.error("editor_not_ready", command.requestID, "No document is loaded");
    }
    if (editable) this.state = { ...this.state, ...editable };
    return this.stateChanged(command.requestID);
  }

  executeMutation(
    command: { requestID: string; documentID: string; revision: number },
    execute: () => boolean,
    getEditableState: () => EditableState,
    didChange: () => boolean = () => true,
  ): EditorMessage {
    const duplicate = this.claimRequest(command.requestID);
    if (duplicate) return duplicate;
    const mismatch = this.validateDocumentRevision(command);
    if (mismatch) return mismatch;
    if (!this.state || this.state.revision >= Number.MAX_SAFE_INTEGER) {
      return this.error("internal_error", command.requestID, "Revision limit reached");
    }
    if (!execute()) {
      return this.error("command_rejected", command.requestID, "Image content transaction was rejected");
    }
    this.state = {
      ...this.state,
      revision: this.state.revision + (didChange() ? 1 : 0),
      ...getEditableState(),
    };
    return this.stateChanged(command.requestID);
  }

  acceptsBlockMathPermission(
    command: Extract<NativeCommand, { type: "setBlockMathEditingAllowed" }>,
    acceptedLoadRequestID: string | undefined,
  ): boolean {
    return !this.claimRequest(command.requestID) && command.documentID === this.state?.documentID &&
      command.loadRequestID === acceptedLoadRequestID;
  }

  present(
    command: PresentationCommand, acceptedLoadRequestID: string | undefined,
    apply: () => "applied" | "sourceChoice" | undefined,
  ): EditorMessage {
    const duplicate = this.claimRequest(command.requestID);
    if (duplicate) return duplicate;
    const mismatch = this.validateDocumentRevision(command);
    if (mismatch) return mismatch;
    if (command.loadRequestID !== acceptedLoadRequestID) {
      return this.error("stale_revision", command.requestID, "Load identity does not match");
    }
    const outcome = apply();
    if (!outcome) return this.error("command_rejected", command.requestID, "Presentation was rejected");
    return { protocolVersion: 1, type: "presentationApplied", requestID: command.requestID,
      documentID: command.documentID, revision: command.revision, loadRequestID: command.loadRequestID, outcome };
  }

  acknowledge(
    command: { requestID: string; documentID: string; revision: number },
    editable: EditableState,
  ): EditorMessage {
    const duplicate = this.claimRequest(command.requestID);
    if (duplicate) return duplicate;
    const mismatch = this.validateDocumentRevision(command);
    if (mismatch) return mismatch;
    this.state = { ...this.state!, ...editable };
    return this.stateChanged(command.requestID);
  }

  private validateDocumentRevision(command: {
    requestID: string;
    documentID: string;
    revision: number;
  }): EditorMessage | undefined {
    if (!this.state) {
      return this.error("editor_not_ready", command.requestID, "No document is loaded");
    }
    if (
      command.documentID !== this.state.documentID ||
      command.revision !== this.state.revision
    ) {
      return this.error("stale_revision", command.requestID, "Revision does not match");
    }
    return undefined;
  }

  hasUsedRequestID(requestID: string): boolean {
    return this.usedRequestIDs.has(requestID);
  }

  private claimRequest(requestID: string): EditorMessage | undefined {
    if (this.hasUsedRequestID(requestID)) {
      return this.error("request_conflict", requestID, "requestID was already used");
    }
    this.usedRequestIDs.add(requestID);
    return undefined;
  }

  private stateChanged(requestID?: string): EditorMessage {
    if (!this.state) {
      return this.error("internal_error", requestID, "State is unavailable");
    }
    return {
      protocolVersion: BRIDGE_PROTOCOL_VERSION,
      type: "stateChanged",
      ...(requestID ? { requestID } : {}),
      state: this.state,
    };
  }

  private error(
    code: EditorErrorCode,
    requestID: string | undefined,
    message: string,
  ): EditorMessage {
    return {
      protocolVersion: BRIDGE_PROTOCOL_VERSION,
      type: "editorError",
      ...(requestID ? { requestID } : {}),
      ...(this.state
        ? { documentID: this.state.documentID, revision: this.state.revision }
        : {}),
      code,
      action: recoveryActionFor(code),
      message,
    };
  }
}

function requireRevision(value: Record<string, unknown>): number {
  const revision = value.revision;
  if (!Number.isSafeInteger(revision) || (revision as number) < 0) {
    throw new Error("Invalid revision");
  }
  return revision as number;
}

function requireSafePosition(value: Record<string, unknown>, key: string): number {
  const position = value[key];
  if (!Number.isSafeInteger(position) || (position as number) < 0) {
    throw new Error(`Invalid ${key}`);
  }
  return position as number;
}

function requireString(
  value: Record<string, unknown>,
  key: string,
  allowEmpty = false,
): string {
  const field = value[key];
  if (typeof field !== "string" || (!allowEmpty && field.length === 0)) {
    throw new Error(`Invalid ${key}`);
  }
  return field;
}

function requireNullableString(value: Record<string, unknown>, key: string): string | null {
  const field = value[key];
  // Swift's synthesized Codable omits nil optionals. Treat an omitted nullable
  // field exactly like JSON null so both encoders preserve protocol semantics.
  if (field === undefined) return null;
  if (field !== null && typeof field !== "string") throw new Error(`Invalid ${key}`);
  return field as string | null;
}

const capabilityPattern = /^darter-asset:\/\/resource\/[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function requireCapabilityURL(value: Record<string, unknown>, key: string): string {
  const field = requireString(value, key);
  if (!capabilityPattern.test(field)) throw new Error(`Invalid ${key}`);
  return field;
}

function requireImageDescriptors(value: unknown): BridgeImageDescriptor[] {
  if (!Array.isArray(value)) throw new Error("Invalid image descriptor");
  return value.map(item => {
    if (!isRecord(item)) throw new Error("Invalid image descriptor");
    const href = requireString(item, "href");
    const status = requireString(item, "status") as ImageDescriptorStatus;
    if (!["ready", "missing", "denied", "unsupported", "error", "pending"].includes(status)) {
      throw new Error("Invalid image descriptor");
    }
    const displayURL = item.displayURL === undefined ? undefined : requireCapabilityURL(item, "displayURL");
    const message = item.message === undefined ? undefined : requireString(item, "message");
    if ((status === "ready") !== (displayURL !== undefined)) throw new Error("Invalid image descriptor");
    return { href, status, ...(displayURL ? { displayURL } : {}), ...(message ? { message } : {}) };
  });
}

function requireImageRewrites(value: unknown): Array<{ assetID: string; from: string; to: string }> {
  if (!Array.isArray(value) || value.length === 0) throw new Error("Invalid image rewrites");
  return value.map(item => {
    if (!isRecord(item)) throw new Error("Invalid image rewrites");
    return {
      assetID: requireString(item, "assetID"),
      from: requireString(item, "from"),
      to: requireString(item, "to"),
    };
  });
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
