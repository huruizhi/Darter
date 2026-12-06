import type { SidebarCatalog, SidebarLibraryAction, SidebarSearchResult } from "./sidebar-library";

export type SidebarFolderCatalog = SidebarCatalog & { folders?: readonly string[] };

type ContextMenuTarget = { targetKind: "file"; fileID: string }
  | { targetKind: "folder"; folderRelativePath: string }
  | { targetKind: "root" };
type SidebarContextMenuAction = ContextMenuTarget & {
  type: "contextMenu"; catalogID: string; clientX: number; clientY: number;
};
export type SidebarAction = SidebarLibraryAction | SidebarContextMenuAction;

interface Binding { documentID: string; revision: number }

/** The sidebar channel never emits editor state, snapshots, or save failures. */
export class SidebarConnection {
  private catalogID?: string;
  private searchQuery?: string;
  private contextID?: string;
  private readyID?: string;
  private listID?: string;
  private searchID?: string;
  // Completed searches still own Native hit capabilities until explicitly revoked.
  private searchIntentID?: string;
  private openID?: string;
  private menuID?: string;
  private bindingID?: string;
  private folderAuthorized = false;
  private serial = 0;
  private readonly instance = Math.random().toString(36).slice(2);

  constructor(private readonly options: {
    binding: () => Binding | undefined;
    send: (serialized: string) => boolean;
    catalog: (catalog: SidebarFolderCatalog) => void;
    result: (query: string, result: SidebarSearchResult) => void;
    reset?: () => void;
    error: (message: string) => void;
  }) {}

  get hasFolder(): boolean { return this.folderAuthorized; }

  connect(folderAuthorized = false): void {
    this.options.reset?.();
    this.folderAuthorized = folderAuthorized;
    this.catalogID = undefined;
    this.contextID = undefined;
    this.searchID = undefined;
    this.searchIntentID = undefined;
    this.openID = undefined;
    this.menuID = undefined;
    this.bindingID = this.options.binding()?.documentID;
    this.readyID = this.nextID();
    this.listID = this.readyID;
    this.post({ action: "ready", requestID: this.readyID });
  }

  perform(action: SidebarAction): void {
    if (this.bindingID !== this.options.binding()?.documentID) return;
    if (action.type === "cancelSearch") {
      const targetSearchRequestID = this.searchIntentID;
      const targetOpenRequestID = this.openID;
      this.searchID = undefined;
      this.searchIntentID = undefined;
      this.openID = undefined;
      if (this.contextID && this.catalogID && (targetSearchRequestID || targetOpenRequestID)) {
        this.post({ action: "cancelSearch", requestID: this.nextID(), contextID: this.contextID,
          catalogID: this.catalogID,
          ...(targetSearchRequestID ? { targetSearchRequestID } : {}),
          ...(targetOpenRequestID ? { targetOpenRequestID } : {}),
        });
      }
      return;
    }
    if ((action.type === "search" || action.type === "open") && action.catalogID !== this.catalogID) return;
    if (action.type === "contextMenu" && (!this.folderAuthorized || this.listID || action.catalogID !== this.catalogID)) return;
    if (!this.contextID) { this.options.error("侧栏尚未就绪，请稍后重试。"); return; }
    const requestID = this.nextID();
    if (action.type === "chooseFolder" || action.type === "refresh") { this.listID = requestID; this.searchID = undefined; this.searchIntentID = undefined; this.openID = undefined; }
    if (action.type === "search") { this.searchID = requestID; this.searchIntentID = requestID; this.openID = undefined; this.searchQuery = action.query; }
    if (action.type === "open") this.openID = requestID;
    if (action.type === "contextMenu") this.menuID = requestID;
    const { type, ...fields } = action;
    this.post({ ...fields, action: type, requestID, contextID: this.contextID });
  }

  receive(serialized: string): void {
    if (serialized.length > 20_000_000) return;
    let value: unknown;
    try { value = JSON.parse(serialized); } catch { return; }
    if (!record(value) || value.documentID !== this.bindingID ||
      value.documentID !== this.options.binding()?.documentID || typeof value.contextID !== "string" ||
      value.kind !== "invalidated" && typeof value.requestID !== "string") return;
    if (value.kind === "ready" && value.requestID === this.readyID) {
      this.contextID = value.contextID;
      this.readyID = undefined;
      this.folderAuthorized = value.folderAuthorized === true;
      return;
    }
    if (value.contextID !== this.contextID) return;
    if (value.kind === "invalidated" && this.catalogID !== undefined && value.catalogID === this.catalogID) { this.perform({ type: "refresh" }); return; }
    if (value.kind === "folderAuthorized" && value.requestID === this.listID) {
      this.folderAuthorized = true;
    } else if ((value.kind === "catalog" && value.requestID === this.listID ||
      value.kind === "workspaceChanged" && !this.listID && value.catalogID === this.catalogID) && catalog(value.catalog)) {
      this.searchID = undefined;
      this.searchIntentID = undefined;
      this.openID = undefined;
      this.menuID = undefined;
      this.catalogID = value.catalog.id;
      this.folderAuthorized = true;
      this.listID = undefined;
      this.options.catalog(value.catalog);
    } else if (value.kind === "search" && value.requestID === this.searchID &&
      value.query === this.searchQuery && typeof value.query === "string" && result(value.result)) {
      this.searchID = undefined;
      this.options.result(value.query, value.result);
    } else if (value.kind === "error" && typeof value.message === "string" &&
      typeof value.requestID === "string" && [this.listID, this.searchID, this.openID, this.menuID].includes(value.requestID)) {
        if (value.requestID === this.listID) this.listID = undefined;
        if (value.requestID === this.openID) this.openID = undefined;
        if (value.requestID === this.searchID) this.searchID = undefined;
        if (value.requestID === this.menuID) this.menuID = undefined;
        this.options.error(value.message);
      }
  }

  private nextID(): string { return `sidebar-${this.instance}-${++this.serial}`; }
  private post(value: Record<string, unknown>): void {
    const binding = this.options.binding();
    if (!binding) return;
    if (!this.options.send(JSON.stringify({ ...binding, ...value })) && value.action !== "ready") {
      this.options.error("请在Darter应用中使用文件夹侧栏。");
    }
  }
}

function record(value: unknown): value is Record<string, unknown> { return value !== null && typeof value === "object" && !Array.isArray(value); }
function catalog(value: unknown): value is SidebarFolderCatalog {
  return record(value) && typeof value.id === "string" && typeof value.rootName === "string" &&
    typeof value.incomplete === "boolean" && Number.isInteger(value.skippedFiles) && (value.skippedFiles as number) >= 0 &&
    (value.folders === undefined || Array.isArray(value.folders) && value.folders.length <= 10_000 && value.folders.every(relativePath)) &&
    Array.isArray(value.files) && value.files.length <= 10_000 && value.files.every(file =>
      record(file) && relativePath(file.relativePath) && [file.id, file.name, file.summary].every(field => typeof field === "string"));
}
function relativePath(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const parts = value.split("/");
  return parts.length <= 33 && parts.every(part => part.length > 0 && part !== "." && part !== "..");
}
function result(value: unknown): value is SidebarSearchResult {
  return record(value) && typeof value.truncated === "boolean" && Array.isArray(value.hits) &&
    value.hits.length <= 1_000 && value.hits.every(hit => record(hit) && typeof hit.fileID === "string" &&
      typeof hit.snippet === "string" && typeof hit.line === "number" && Number.isSafeInteger(hit.line) && hit.line > 0 &&
      (hit.hitID === undefined || typeof hit.hitID === "string") &&
      (hit.fileVersion === undefined || typeof hit.fileVersion === "string") &&
      [hit.utf16Location, hit.utf16Length].every(offset => offset === undefined || typeof offset === "number" && Number.isSafeInteger(offset) && offset >= 0));
}
