import { openTableSizeDialog, type ConfirmTableInsertion } from "./table-size-dialog";
import { Decoration, EditorView } from "prosemirror-view";
import { InkoraEditorSession } from "./editor-session";
import { TextAreaEditorKernel } from "./editor-kernel";
import { classifyLineEndings } from "./line-endings";
import { Selection, TextSelection, type Command, type EditorState, type Transaction } from "prosemirror-state";
import { isListFormatCommand, SOURCE_BLOCK_FORMAT_COMMANDS, TABLE_EDITOR_COMMANDS, VISUAL_FORMAT_COMMANDS,
  type SourceBlockFormatCommand, type VisualFormatCommand, type VisualInsertionCommand } from "./bridge";
import {
  indentListItem, insertCodeBlock, outdentListItem, selectedListItemDepth,
  setHeading, setParagraph, stepHeading, toggleTaskList, wrapBlockquote, wrapBulletList, wrapOrderedList,
} from "./block-editing";
import { analyzeDocument, type DocumentAnalysis } from "./document-analysis";
import {
  sameHeading,
  type HeadingNavigationResult,
  type HeadingNavigationTarget,
} from "./heading-navigation";
import {
  mapRawRangeToTextarea,
  rawOffsetToTextareaOffset,
  readRawSelection,
  textareaProjection,
  type SourceNavigationResult,
} from "./source-navigation";
import { searchSource, type DirectedSelection, type SourceReplacementPlan, type SourceSearchResult, type SearchOptions } from "./source-search";
import { indexVisualText, locateVisualMatch, mapVisualMatches, sameSearchResult, searchVisualText, type VisualSearchNavigation, type VisualSearchLocation } from "./visual-search";
import { isWellFormed, validateSourceReplacementPlan } from "./source-replacement";
import { buildSourceLedger, sourceToVisual } from "./source-ledger";
import { SourceAuthoritySession } from "./source-authority";
import type { ManagedImageInsertion, ManagedImageRewrite, RawSelection } from "./source-authority";
import type { CanonicalImageOwnership } from "./source-authority";
import { normalizeMarkdownLink, parse as parseCanonicalSource } from "./source-document";
import { revealTextareaOffset, textareaOffsetAtPoint } from "./textarea-visibility";
import { footnoteForFragment, fragmentIDs, headingForFragment, revealFootnote, sourceLinkHref } from "./link-navigation";
import { prepareSourceContextSelection, prepareVisualContextSelection, sourceContextDetails,
  visualContextCell, visualContextDetails, type ContextMenuDetails } from "./context-menu";
import { createCodeHighlightDecorations } from "./code-highlighting";
import { contextToolDecorations, focusContextToolbar } from "./context-tools";
import { HeadingEntryPresentation } from "./heading-entry";
import { containsLinkPosition, expandedLinkDecorations, inlineLinkClickPosition } from "./inline-link-entry";
import { captureSourceBlock, mountBlockSourceEditor } from "./block-source-editor";
import { mountBlockMathEditor } from "./block-math-editor";
import { matchBlockMathSource, planBlockMathDeletion, type BlockMathSource } from "./block-math-source";
import { mountSourceSplitPreview } from "./source-split-preview";
import { planDraftHorizontalRule } from "./horizontal-rule-source";
import { planDraftCodeBlock, planDraftMathBlock, planDraftMermaid, planDraftTable } from "./source-draft-block";
import { planDraftFootnote } from "./source-draft-footnote";
import { planDraftInlineMath, type InlineMathTarget } from "./inline-math-source";
import { sourceDraftExistingLinkPlan, sourceDraftLinkPlan, sourceLinkAtSelection, type SourceDraftLinkPlan } from "./source-draft-link";
import { clearableInlineMarks, planSourceDraftInline, sourceDraftInlineContext, type SourceDraftInlineCommand, type SourceDraftInlinePlan } from "./source-draft-inline";
import { sourceDraftBlockFormatTarget, type SourceBlockFormatPlan } from "./source-draft-block-format";
import { autoPairAction, eligiblePairKey } from "./auto-pair";
import { installSourceAutoPair } from "./source-auto-pair";
import type { Mark, Node as PMNode } from "prosemirror-model";
import { footnoteReference, renderInlineMath } from "./technical-preview";
import { protectedPreview } from "./protected-preview";
import { createCodeBlockNodeViews } from "./code-block-view";
import { applyTableCommand, createTableNodeViews, handleTableCanvasMouseDown, handleTableCellKey, handleTableTab, insertDefaultTable, selectedTableCell, tableCommandTransaction, type TableSize } from "./table-editing";
import { DEFAULT_TABLE_SIZE, TABLE_MENU_COMMANDS, type TableMenuCommand } from "./table-commands";
import { createTaskListItemNodeViews } from "./task-list-view";
import {
  normalizedLinkAttrs,
  setLink,
  toggleCode,
  toggleEm,
  toggleStrike,
  toggleStrong,
  unsetLink,
  type LinkAttrs,
} from "./inline-formatting";
import type { SourceLinkOwner } from "./source-ledger";
import {
  createImageNodeViews,
  ImageResourceRegistry,
  type ImageResourceDescriptor,
} from "./image-view";
import { withFormatProof, type FormatProof } from "./format-proof";

const visualFormats: Record<Exclude<VisualFormatCommand, "formatClearInline">, Command> = {
  formatBold: toggleStrong,
  formatItalic: toggleEm,
  formatStrike: toggleStrike,
  formatInlineCode: toggleCode,
  formatParagraph: setParagraph,
  formatHeading1: setHeading(1),
  formatHeading2: setHeading(2),
  formatHeading3: setHeading(3),
  formatHeading4: setHeading(4),
  formatHeading5: setHeading(5),
  formatHeading6: setHeading(6),
  formatIncreaseHeading: stepHeading("formatIncreaseHeading"),
  formatDecreaseHeading: stepHeading("formatDecreaseHeading"),
  formatOrderedList: wrapOrderedList,
  formatBulletList: wrapBulletList,
  formatTaskList: toggleTaskList,
  formatIndentList: indentListItem,
  formatOutdentList: outdentListItem,
  formatQuote: wrapBlockquote,
};

export interface EditorRuntimeStatus {
  dirty: boolean;
  canUndo: boolean;
  canRedo: boolean;
  draftDirty: boolean;
  hasUnresolvedIntent: boolean;
  unresolved: boolean;
  saveEligible: boolean;
}

export type EditorMode = "visual" | "source" | "read_only";
export type RuntimeChangeKind = "document" | "status";
type SourceDraftSnapshot = { raw: string; selection: RawSelection };
type TextareaSelection = readonly [start: number, end: number, direction: HTMLTextAreaElement["selectionDirection"]];
type SourceDraftCommandTarget = SourceDraftSnapshot & {
  draftVersion: number;
  viewMode: "source" | "split";
};

type SourceBlockFormatProof = {
  target: SourceDraftCommandTarget;
  plans: ReadonlyMap<SourceBlockFormatCommand, SourceBlockFormatPlan>;
  taskListActive: boolean;
  headingLevel?: number;
};

function sameDraftTarget(left: SourceDraftCommandTarget | undefined, right: SourceDraftCommandTarget): boolean {
  return left?.draftVersion === right.draftVersion && left.raw === right.raw && left.viewMode === right.viewMode &&
    left.selection.anchor === right.selection.anchor && left.selection.head === right.selection.head;
}

export interface LinkEditBinding {
  readonly raw: string;
  readonly revision: number;
  readonly epoch: number;
  readonly selection: {
    readonly anchor: number;
    readonly head: number;
    readonly affinity: "left" | "right";
  };
  readonly visualSelection: { readonly anchor: number; readonly head: number };
  readonly attrs: LinkAttrs | null;
  readonly target: SourceLinkOwner | null;
}

type SourceLinkConfirmation = (attrs: LinkAttrs) => SourceNavigationResult<{ readonly changed: boolean }>;

export interface ClipboardLinkPrefill {
  readonly requestID: string;
  readonly href?: string;
}

export interface EditorRuntimeOptions {
  readonly allowsBlockMathEditing?: () => boolean;
  readonly documentEditingPermissionGeneration?: () => number;
  readonly allowsInlineEditing?: () => boolean;
  readonly onImageAccessRequest?: (href: string) => void;
  readonly onLinkRequest?: (binding: LinkEditBinding, clipboard?: ClipboardLinkPrefill) => void;
  readonly onSourceLinkRequest?: (confirm: SourceLinkConfirmation, clipboard?: ClipboardLinkPrefill, attrs?: LinkAttrs) => void;
  readonly searchIdentity?: {
    readonly documentID: string;
    readonly epoch: number;
  };
}

export interface RuntimeSearchBinding {
  readonly documentID: string;
  readonly revision: number;
  readonly epoch: number;
  readonly raw: string;
  readonly contentVersion: number;
}

export type RuntimeSearchResult = SourceSearchResult & {
  readonly runtimeBinding: RuntimeSearchBinding;
};

export interface EditorRuntime {
  analyzeDocument(revision: number, raw?: string): DocumentAnalysis;
  readonly status: EditorRuntimeStatus;
  readonly directedSelection: { selectionAnchor: number; selectionHead: number };
  contextMenu?(event: MouseEvent, target: Element, composing: boolean): (ContextMenuDetails & { composing: boolean }) | undefined;
  queryDirectedSelection?(): { selectionAnchor: number | undefined; selectionHead: number | undefined };
  readonly mode: EditorMode;
  readonly sourceNavigation: boolean;
  readonly sourceReplacement: boolean;
  readonly sourceCompositionSettling: boolean;
  readonly searchText: string;
  readonly outlineText: string;
  getText(): string;
  search(query: string, revision: number, options?: SearchOptions): RuntimeSearchResult;
  navigateVisualSearch(raw: string, result: SourceSearchResult, request: VisualSearchNavigation): SourceNavigationResult<VisualSearchLocation>;
  replaceVisualSearch(raw: string, result: SourceSearchResult, kind: "replace-one" | "replace-all", replacement: string): SourceNavigationResult<{ changed: boolean; replacedCount: number }>;
  getSourceSelection(raw: string): SourceNavigationResult<DirectedSelection>;
  selectSourceRange(raw: string, selection: DirectedSelection): SourceNavigationResult;
  applySourceReplacement(plan: SourceReplacementPlan): SourceNavigationResult<{
    readonly changed: boolean;
    readonly replacedCount: number;
  }>;
  readonly composing: boolean;
  readonly auxiliaryInputFocused: boolean;
  readonly sourceTableDialogOpen: boolean;
  readonly blockSourceOpen: boolean;
  openBlockSource(): boolean;
  readonly sourcePreviewOpen: boolean;
  toggleSourcePreview(): boolean;
  invalidateSourceCommandTarget?(): void;
  sourceDraftInsertionTarget?(command: SourceDraftInsertionCommand, verify: boolean): SourceDraftCommandTarget | undefined;
  applySourceDraftInsertion?(command: Exclude<SourceDraftInsertionCommand, "insertTable" | "insertFootnote">): boolean;
  sourceDraftInlineTarget?(command: SourceDraftInlineCommand, verify: boolean): SourceDraftCommandTarget | undefined;
  applySourceDraftInline?(command: SourceDraftInlineCommand): boolean;
  sourceBlockFormats?(verify: boolean): SourceBlockFormatProof | undefined;
  invalidateSourceBlockFormatProof?(): void;
  applySourceBlockFormat?(command: SourceBlockFormatCommand): boolean;
  sourceLinkTarget?(verify: boolean): SourceDraftCommandTarget | undefined;
  sourceShortcutBindingVersion?(): number | undefined;
  requestSourceLink?(clipboard?: ClipboardLinkPrefill): boolean;
  requestSourceTable?(confirmInsertion: ConfirmTableInsertion): boolean;
  insertTable(size?: TableSize): boolean;
  requestTableInsertion(confirmInsertion?: ConfirmTableInsertion): boolean;
  availableVisualFormats(verifySource?: boolean): VisualFormatCommand[];
  readonly taskListActive?: boolean;
  applyVisualFormat(command: VisualFormatCommand): boolean;
  availableVisualInsertions(verifyMathBlock: boolean, verifyHorizontalRule: boolean, verifyMermaid: boolean,
    verifyFootnote: boolean, verifyInlineMath: boolean): VisualInsertionCommand[];
  requestVisualInlineMath?(authorize?: () => Promise<boolean>): boolean;
  applyVisualInsertion(command: Exclude<VisualInsertionCommand, "insertFootnote" | "insertInlineMath">,
    clipboard?: ClipboardLinkPrefill): boolean;
  captureAuthorizedFootnoteInsertion?(): (() => boolean) | undefined;
  availableVisualTableCommands(verifySelection: boolean): TableMenuCommand[];
  readonly visualTableProofVersion?: number;
  invalidateVisualTableProof?(): void;
  captureAuthorizedTableCommand?(command: TableMenuCommand): (() => boolean) | undefined;
  applyVisualTableCommand(command: TableMenuCommand): boolean;
  applyImageDescriptors(values: readonly ImageResourceDescriptor[]): void;
  clipboardImageTarget?(verify: boolean): object | undefined;
  insertImage(value: ManagedImageInsertion, requireClipboardProof?: boolean): boolean;
  rewriteManagedImages(values: readonly ManagedImageRewrite[]): boolean;
  captureImageOwnership(): CanonicalImageOwnership;
  enterSourceMode(): boolean;
  ignoreUnresolvedIntent(): boolean;
  applySourceDraft(): boolean;
  cancelSourceDraft(): boolean;
  snapshotText(): SourceNavigationResult<string>;
  prepareBlockMathSaveAs?(rewrites?: readonly ManagedImageRewrite[]):
    SourceNavigationResult<{ raw: string; draftVersion: number; imageURIs: readonly string[] }> | undefined;
  stageBlockMathSaveAs?(raw: string, draftVersion: number, rewrites?: readonly ManagedImageRewrite[]):
    ((adopted: boolean) => boolean) | undefined;
  prepareMenuCompositionCancellation(): boolean;
  whenCompositionStable(): Promise<boolean>;
  markSaved(text: string): void;
  undo(): boolean;
  redo(): boolean;
  applyLinkEdit(
    binding: LinkEditBinding,
    attrs: LinkAttrs | null,
    fromClipboard?: boolean,
  ): SourceNavigationResult<{ readonly changed: boolean }>;
  navigateRawRange(raw: string, selection: DirectedSelection): SourceNavigationResult;
  navigateToHeading(raw: string, target: HeadingNavigationTarget): HeadingNavigationResult;
  sourceLinkAtPoint?(event: MouseEvent, target: Element): string | undefined;
  expandedLinkAtPoint?(target: Element): string | undefined;
  navigateLinkFragment(href: string, fromPreview: boolean): void;
  focus(): void;
  destroy(): void;
}

export type RuntimeChangeListener = (
  status: EditorRuntimeStatus,
  kind?: RuntimeChangeKind,
) => void;

type SourceDraftInsertionCommand = "insertHorizontalRule" | "insertCodeBlock" | "insertTable" | "insertMathBlock" |
  "insertMermaid" | "insertInlineMath" | "insertFootnote";
type DraftInsertionPlan = { raw: string } & ({ caret: number } | { selection: DirectedSelection });
const draftInsertionPlanners = {
  insertHorizontalRule: planDraftHorizontalRule,
  insertCodeBlock: planDraftCodeBlock,
  insertTable: planDraftTable,
  insertMathBlock: planDraftMathBlock,
  insertInlineMath: planDraftInlineMath,
  insertMermaid: planDraftMermaid,
  insertFootnote: planDraftFootnote,
};

class SourceAuthorityEditorRuntime implements EditorRuntime {
  private readonly ownerWindow: Window;
  private view: EditorView | undefined;
  private blockMathDraftVersion = 0;
  private blockSource: ReturnType<typeof mountBlockSourceEditor> | ReturnType<typeof mountBlockMathEditor> | undefined;
  private blockSourceReturnFocus?: () => void;
  private sourcePreview: ReturnType<typeof mountSourceSplitPreview> | undefined;
  private readonly sourceDraftPast: SourceDraftSnapshot[] = [];
  private readonly sourceDraftFuture: SourceDraftSnapshot[] = [];
  private sourceDraftVersion = 0;
  private sourceTextareaSelection?: TextareaSelection;
  private sourceSelectionRead?: { raw: string; value: string; result: ReturnType<typeof readRawSelection> };
  private readonly sourceDraftInsertionProofs = new Map<SourceDraftInsertionCommand, {
    target: SourceDraftCommandTarget;
    plan: DraftInsertionPlan | undefined;
  }>();
  private readonly sourceDraftInlineProofs = new Map<SourceDraftInlineCommand, {
    target: SourceDraftCommandTarget;
    plan: SourceDraftInlinePlan | undefined;
  }>();
  private draftInlineContext?: { raw: string; context: ReturnType<typeof sourceDraftInlineContext> };
  private sourceLinkProof?: { target: SourceDraftCommandTarget; plan: SourceDraftLinkPlan | undefined };
  private sourceBlockFormatProof?: SourceBlockFormatProof;
  private openingSourcePanel = false;
  private textArea: HTMLTextAreaElement | undefined;
  private sourceKernel: TextAreaEditorKernel | undefined;
  private compositionQuietTimer: number | undefined;
  private compositionPhase: "idle" | "active" | "settling" = "idle";
  private compositionID: unknown;
  private foldLinkAfterComposition = false;
  private menuCompositionCancellation: "idle" | "requested" | "ended" = "idle";
  private sourceCompositionUnsubscribe: (() => void) | undefined;
  private readonly stabilityWaiters = new Set<{
    resolve: (stable: boolean) => void;
    timer: number;
  }>();
  private technicalReturn: {
    raw: string; revision: number; epoch: number;
    selection: { anchor: number; head: number; affinity: "left" | "right" };
    visual: Selection;
  } | undefined;
  private footnoteReturn: { source: HTMLElement; valid: () => boolean; definition: HTMLElement } | undefined;
  private destroyed = false;
  private publishedLogicalRevision = 0;
  private readonly session: SourceAuthoritySession;
  private pendingCompositionConfirmation?: { doc: PMNode; version: number; data: string; composition: boolean };
  private readonly imageResources = new ImageResourceRegistry();
  private readonly headingEntry = new HeadingEntryPresentation();
  private readonly searchIdentity: { readonly documentID: string; readonly epoch: number };

  constructor(
    private readonly parent: HTMLElement,
    text: string,
    private readonly onChange: RuntimeChangeListener,
    private readonly options: EditorRuntimeOptions,
  ) {
    const ownerWindow = parent.ownerDocument.defaultView;
    if (!ownerWindow) throw new Error("Editor runtime requires an attached window");
    this.ownerWindow = ownerWindow;
    this.searchIdentity = captureSearchIdentity(options.searchIdentity);
    this.session = new SourceAuthoritySession(text, {
      requestLink: (state) => this.requestLink(state),
      proveFormat: this.proveFormat,
      removeLink: () => this.applyVisualInsertion("removeLink"),
      clearInline: () => this.applyVisualFormat("formatClearInline"),
    });
    this.renderVisual();
  }

  get mode(): EditorMode {
    return this.textArea ? "source" : "visual";
  }

  get sourceNavigation(): boolean {
    return this.mode === "source";
  }

  get sourceReplacement(): boolean {
    return this.mode === "source";
  }

  private readonly queryCompositions = new Set<object>();
  private readonly focusedQueries = new Set<object>();
  get auxiliaryInputFocused(): boolean { return this.blockSourceOpen || this.focusedQueries.size > 0; }
  get blockSourceOpen(): boolean { return this.blockSource !== undefined; }
  get sourcePreviewOpen(): boolean { return this.sourcePreview !== undefined; }

  toggleSourcePreview(): boolean {
    if (this.blockSourceOpen || this.composing || this.view?.composing) return false;
    if (!this.sourceKernel && !this.enterSourceMode()) return false;
    if (this.sourcePreview) {
      this.sourcePreview.destroy();
      this.sourcePreview = undefined;
    } else {
      this.sourcePreview = mountSourceSplitPreview(this.parent, this.imageResources);
      this.sourcePreview.update(this.sourceKernel!.getText(), true);
    }
    this.invalidateSourceCommandTarget();
    this.onChange(this.status, "status");
    return true;
  }

  invalidateSourceCommandTarget(): void {
    this.sourceDraftVersion += 1;
    this.sourceSelectionRead = undefined;
    this.sourceDraftInsertionProofs.clear();
    this.sourceDraftInlineProofs.clear();
    this.sourceLinkProof = undefined;
    this.sourceBlockFormatProof = undefined;
  }

  private editableSourceDraft(requireFocus: boolean) {
    const area = this.textArea;
    const draft = this.session.draft;
    if (!draft || !area || area.readOnly || area.disabled ||
        (requireFocus && area.ownerDocument.activeElement !== area) || this.sourceKernel?.composingOrSettling ||
        this.composing || this.auxiliaryInputFocused) return;
    return { area, draft };
  }

  private observeTextareaSelection(area: HTMLTextAreaElement): TextareaSelection {
    const selection = [area.selectionStart, area.selectionEnd, area.selectionDirection] as const;
    const before = this.sourceTextareaSelection;
    if (!before || selection.some((value, index) => value !== before[index])) {
      this.sourceTextareaSelection = selection;
      this.invalidateSourceCommandTarget();
    }
    return selection;
  }

  sourceShortcutBindingVersion(): number | undefined {
    if (this.tableDialog || this.options.allowsBlockMathEditing?.() === false) return;
    const source = this.editableSourceDraft(true);
    if (!source) return;
    this.observeTextareaSelection(source.area);
    return this.sourceDraftVersion;
  }

  private readSourceTextareaSelection(raw: string, area: HTMLTextAreaElement): ReturnType<typeof readRawSelection> {
    const selection = this.observeTextareaSelection(area);
    const value = area.value;
    const cached = this.sourceSelectionRead;
    if (cached?.raw === raw && cached.value === value) return cached.result;
    const result = readRawSelection(raw, value, ...selection);
    if (!result.ok && (this.sourceDraftInsertionProofs.size || this.sourceDraftInlineProofs.size || this.sourceLinkProof || this.sourceBlockFormatProof)) {
      this.invalidateSourceCommandTarget();
    }
    this.sourceSelectionRead = { raw, value, result };
    return result;
  }

  private sourceDraftTarget(requireFocus = true): SourceDraftCommandTarget | undefined {
    const source = this.editableSourceDraft(requireFocus);
    if (!source) return;
    const { area, draft } = source;
    const selection = this.readSourceTextareaSelection(draft.raw, area);
    if (!selection.ok) return;
    return {
      raw: draft.raw,
      selection: { ...selection.value, affinity: "right" },
      draftVersion: this.sourceDraftVersion,
      viewMode: this.sourcePreviewOpen ? "split" : "source",
    };
  }

  sourceDraftInsertionTarget(command: SourceDraftInsertionCommand, verify: boolean): SourceDraftCommandTarget | undefined {
    if (!verify && !this.sourceDraftInsertionProofs.has(command)) return;
    const version = this.sourceShortcutBindingVersion();
    if (version === undefined) return;
    const proof = this.sourceDraftInsertionProofs.get(command);
    if (!verify) return proof?.target.draftVersion === version && proof.plan ? proof.target : undefined;
    const target = this.sourceDraftTarget();
    if (!target) return;
    if (sameDraftTarget(proof?.target, target)) return proof?.plan ? target : undefined;
    const plan = draftInsertionPlanners[command](target.raw, target.selection);
    this.sourceDraftInsertionProofs.set(command, { target, plan });
    if (plan) return target;
  }

  applySourceDraftInsertion(command: Exclude<SourceDraftInsertionCommand, "insertTable" | "insertFootnote">): boolean {
    return this.captureSourceDraftInsertion(command)?.() ?? false;
  }

  private captureSourceDraftInsertion(command: SourceDraftInsertionCommand): (() => boolean) | undefined {
    const target = this.sourceDraftInsertionTarget(command, false);
    const proof = this.sourceDraftInsertionProofs.get(command);
    const plan = proof?.plan;
    if (!target || !plan) return;
    return () => {
      const current = this.sourceDraftTarget();
      return !!current && this.sourceDraftInsertionProofs.get(command) === proof &&
        sameDraftTarget(target, current) && this.applySourceDraftEdit(current, plan);
    };
  }

  sourceDraftInlineTarget(command: SourceDraftInlineCommand, verify: boolean): SourceDraftCommandTarget | undefined {
    if (!verify && !this.sourceDraftInlineProofs.has(command)) return;
    const target = this.sourceShortcutBindingVersion() === undefined ? undefined : this.sourceDraftTarget();
    if (!target) return;
    const proof = this.sourceDraftInlineProofs.get(command);
    if (sameDraftTarget(proof?.target, target)) return proof?.plan ? target : undefined;
    if (!verify) return;
    const plan = planSourceDraftInline(this.inlineContextFor(target.raw), target.selection, command);
    this.sourceDraftInlineProofs.set(command, { target, plan });
    if (plan) return target;
  }

  applySourceDraftInline(command: SourceDraftInlineCommand): boolean {
    const target = this.sourceDraftInlineTarget(command, false);
    const plan = this.sourceDraftInlineProofs.get(command)?.plan;
    return !!target && !!plan && this.applySourceDraftEdit(target, plan);
  }

  private inlineContextFor(raw: string) {
    if (this.draftInlineContext?.raw !== raw) {
      this.draftInlineContext = { raw, context: sourceDraftInlineContext(raw) };
    }
    return this.draftInlineContext.context;
  }

  sourceBlockFormats(verify: boolean): SourceBlockFormatProof | undefined {
    if (!verify && !this.sourceBlockFormatProof) return;
    const version = this.sourceShortcutBindingVersion();
    if (version === undefined) return;
    if (this.sourceBlockFormatProof?.target.draftVersion === version) return this.sourceBlockFormatProof;
    if (!verify) return;
    const target = this.sourceDraftTarget();
    if (!target) return;
    const format = sourceDraftBlockFormatTarget(target.raw, target.selection);
    const plans = new Map<SourceBlockFormatCommand, SourceBlockFormatPlan>();
    if (format) for (const command of SOURCE_BLOCK_FORMAT_COMMANDS) {
      const plan = format.plan(command);
      if (plan) plans.set(command, plan);
    }
    this.sourceBlockFormatProof = { target, plans, taskListActive: format?.taskListActive === true, headingLevel: format?.level };
    return this.sourceBlockFormatProof;
  }

  invalidateSourceBlockFormatProof(): void {
    if (this.sourceBlockFormatProof) this.invalidateSourceCommandTarget();
  }

  applySourceBlockFormat(command: SourceBlockFormatCommand): boolean {
    const proof = this.sourceBlockFormats(false);
    const plan = proof?.plans.get(command);
    const current = proof && this.sourceDraftTarget();
    return !!current && !!plan && sameDraftTarget(proof.target, current) &&
      this.applySourceDraftEdit(current, plan);
  }

  sourceLinkTarget(verify: boolean): SourceDraftCommandTarget | undefined {
    if (!this.options.onSourceLinkRequest || (!verify && !this.sourceLinkProof)) return;
    const version = this.sourceShortcutBindingVersion();
    if (version === undefined) return;
    const cached = this.sourceLinkProof;
    if (cached?.target.draftVersion === version && !verify) return cached.plan ? cached.target : undefined;
    if (!verify) return;
    const target = this.sourceDraftTarget();
    if (!target) return;
    if (!sameDraftTarget(this.sourceLinkProof?.target, target)) {
      const context = this.inlineContextFor(target.raw);
      const existing = sourceLinkAtSelection(context, target.selection);
      const plan = context && existing ? sourceDraftExistingLinkPlan(context, target.selection, existing) :
        sourceDraftLinkPlan(context, target.selection);
      this.sourceLinkProof = { target, plan: plan?.({ href: "./link", title: existing?.title }) ? plan : undefined };
    }
    return this.sourceLinkProof?.plan ? target : undefined;
  }

  requestSourceLink(clipboard?: ClipboardLinkPrefill): boolean {
    const proof = this.sourceLinkProof;
    const request = this.options.onSourceLinkRequest;
    if (!proof?.plan || !request || this.options.allowsBlockMathEditing?.() === false) return false;
    const { plan } = proof;
    const target = this.sourceDraftTarget();
    if (!target || !sameDraftTarget(proof.target, target)) return false;
    const existing = sourceLinkAtSelection(this.inlineContextFor(target.raw), target.selection);
    this.openingSourcePanel = true;
    try {
      request(attrs => {
        if (this.options.allowsBlockMathEditing?.() === false ||
            !sameDraftTarget(this.sourceDraftTarget(false), target)) {
          return { ok: false, message: "链接编辑请求已过期，请重新执行 ⌘K" };
        }
        try {
          normalizedLinkAttrs(attrs);
          const insertion = plan(attrs);
          if (insertion?.raw === target.raw) return { ok: true, value: { changed: false } };
          if (insertion && this.applySourceDraftEdit(target, insertion)) {
            return { ok: true, value: { changed: true } };
          }
          return { ok: false, message: "链接地址或标题无法安全写入当前源码" };
        } catch (error) {
          return { ok: false, message: error instanceof Error ? error.message : "链接属性无效" };
        }
      }, clipboard, existing ? { href: existing.href, title: existing.title } : undefined);
    } finally {
      this.openingSourcePanel = false;
    }
    return true;
  }

  private applySourceDraftEdit(
    target: SourceDraftCommandTarget, plan: DraftInsertionPlan | SourceDraftInlinePlan | SourceBlockFormatPlan,
  ): boolean {
    if (!this.sourceKernel || !this.textArea) return false;
    const selection = "selection" in plan ? { ...plan.selection, affinity: target.selection.affinity } :
      { anchor: plan.caret, head: plan.caret, affinity: "right" as const };
    if (!this.session.updateDraft(plan.raw, selection)) return false;
    this.sourceDraftPast.push({ raw: target.raw, selection: target.selection });
    this.sourceDraftFuture.length = 0;
    this.invalidateSourceCommandTarget();
    this.sourceKernel.setText(plan.raw);
    this.applySourceSelection(plan.raw, selection);
    revealTextareaOffset(this.textArea, this.textArea.selectionStart);
    this.sourcePreview?.update(plan.raw, true);
    this.onChange(this.status, "status");
    return true;
  }

  get composing(): boolean {
    return this.queryCompositions.size > 0 || (this.mode === "source"
      ? (this.sourceKernel?.composing ?? false)
      : this.session.composing);
  }

  get sourceCompositionSettling(): boolean {
    return (this.sourceKernel?.compositionSettlingMilliseconds ?? 0) > 0;
  }

  private setQueryComposition(owner: object, active: boolean): void {
    const wasActive = this.queryCompositions.has(owner);
    if (active) this.queryCompositions.add(owner); else this.queryCompositions.delete(owner);
    if (this.destroyed || wasActive === active) return;
    if (!this.composing) this.resolveStabilityWaiters(true);
    this.onChange(this.status, "status");
  }

  get status(): EditorRuntimeStatus {
    return {
      dirty: this.session.documentDirty,
      canUndo: this.sourceDraftPast.length > 0 || (!this.session.draftDirty && this.session.past.length > 0),
      canRedo: this.sourceDraftFuture.length > 0 || (!this.session.draftDirty && this.session.future.length > 0),
      draftDirty: this.session.draftDirty,
      hasUnresolvedIntent: this.session.unresolvedIntent !== null,
      unresolved: this.session.unresolvedIntent !== null || this.session.issues.length > 0,
      saveEligible: this.session.saveEligible,
    };
  }

  get directedSelection(): { selectionAnchor: number; selectionHead: number } {
    const selection = this.session.draft?.selection ?? this.session.rawSelection;
    return { selectionAnchor: selection.anchor, selectionHead: selection.head };
  }

  queryDirectedSelection(): { selectionAnchor: number | undefined; selectionHead: number | undefined } {
    if (!this.textArea || !this.session.draft) return this.directedSelection;
    const selection = this.readSourceTextareaSelection(this.session.draft.raw, this.textArea);
    return {
      selectionAnchor: selection.ok ? selection.value.anchor : undefined,
      selectionHead: selection.ok ? selection.value.head : undefined,
    };
  }

  contextMenu(event: MouseEvent, target: Element, composing: boolean): (ContextMenuDetails & { composing: boolean }) | undefined {
    if (this.blockSourceOpen || this.sourceTableDialogOpen || this.tableDialog) return;
    const previewLink = target.closest(".source-split-preview a[data-inkora-href]");
    const previewHref = previewLink?.getAttribute("data-inkora-href");
    if (this.sourcePreview && previewHref && this.parent.contains(previewLink ?? null)) {
      return { ...sourceContextDetails(undefined, { anchor: 0, head: 0 }), clickedLinkHref: previewHref,
        previewLink: true, composing: composing || this.sourceCompositionSettling };
    }
    const area = this.textArea;
    const draft = this.session.draft;
    if (area === target && draft) {
      composing ||= this.sourceCompositionSettling;
      const offset = composing ? undefined : prepareSourceContextSelection(area, event);
      const current = this.readSourceTextareaSelection(draft.raw, area);
      const offsetInRaw = offset === undefined ? undefined : readRawSelection(draft.raw, area.value, offset, offset, "none");
      return { ...sourceContextDetails(this.inlineContextFor(draft.raw), current.ok ? current.value : draft.selection,
        offsetInRaw?.ok ? offsetInRaw.value : undefined), composing };
    }
    const view = this.view;
    if (!view?.editable || !view.dom.contains(target) || target.closest('input, textarea, select, button, dialog, [role="toolbar"]')) return;
    composing ||= view.composing;
    const cell = visualContextCell(view, target);
    const expandedHref = this.expandedLinkAtPoint(target);
    if (!composing) prepareVisualContextSelection(view, event, expandedHref ? undefined : cell);
    const details = visualContextDetails(
      view, target, !composing && !!captureSourceBlock(this.session.currentRaw, view.state), cell,
    );
    if (cell && !composing) details.linkHref = this.linkEditTarget(view.state)?.href;
    if (expandedHref) {
      details.linkHref = expandedHref;
      if (cell) details.clickedLinkHref = expandedHref;
    }
    return { ...details, composing };
  }

  expandedLinkAtPoint(target: Element): string | undefined {
    const literal = target.closest('.inkora-inline-link-expanded');
    if (literal && this.view?.dom.contains(literal)) return this.session.projection.expandedLink?.owner?.href;
  }

  sourceLinkAtPoint(event: MouseEvent, target: Element): string | undefined {
    const area = this.textArea;
    const draft = this.session.draft;
    if (target !== area || !draft) return;
    // Consume the gesture before WebKit can move the caret during composition.
    if (this.composing || this.sourceCompositionSettling) return "";
    const offset = textareaOffsetAtPoint(area, event.clientX, event.clientY);
    if (offset === undefined) return;
    const selection = readRawSelection(draft.raw, area.value, offset, offset, "none");
    if (selection.ok) return sourceLinkHref(this.inlineContextFor(draft.raw), selection.value);
  }

  navigateLinkFragment(href: string, fromPreview: boolean): void {
    if (this.blockSourceOpen || this.composing || this.view?.composing || this.sourceCompositionSettling) return;
    const ids = fragmentIDs(href);
    const raw = this.mode === "source" ? this.searchText : this.outlineText;
    if (fromPreview && this.sourcePreview) {
      if (this.sourcePreview.revealFootnote(raw, ids)) return;
      const heading = headingForFragment(this.analyzeDocument(0, raw).headings, ids);
      if (heading) this.sourcePreview.revealHeading(heading.index);
      return;
    }
    if (revealFootnote(this.view?.dom, ids)) return;
    if (this.mode === "source") {
      const footnotes = ids.flatMap(id => footnoteForFragment(id) ?? []);
      if (footnotes.length) {
        const spans = parseCanonicalSource(raw).opaqueSpans;
        for (const { form, label } of footnotes) {
          const marker = `[^${label}]${form === "block" ? ":" : ""}`;
          const span = spans.find(item => item.kind === "footnote" && item.form === form &&
            raw.startsWith(marker, item.sourceStart));
          if (span) {
            this.selectSourceRange(raw, { anchor: span.sourceStart, head: span.sourceStart });
            return;
          }
        }
      }
    }
    const heading = headingForFragment(this.analyzeDocument(0, raw).headings, ids);
    if (!heading) return;
    if (this.mode === "source") this.selectSourceRange(raw, { anchor: heading.start, head: heading.start });
    else this.navigateToHeading(raw, heading);
  }

  analyzeDocument(revision: number, raw = this.getText()): DocumentAnalysis {
    const accepted = this.session.captureProtectedRanges(raw);
    return analyzeDocument({ raw, revision }, { excludedRanges: accepted.ranges });
  }
  getText(): string {
    return this.session.currentRaw;
  }

  get searchText(): string {
    return (this.mode === "source" ? this.session.draft?.raw : undefined) ?? this.session.currentRaw;
  }

  get outlineText(): string {
    return this.sourcePreviewOpen ? this.searchText : this.getText();
  }

  captureImageOwnership(): CanonicalImageOwnership {
    return this.session.captureImageOwnership();
  }

  search(query: string, revision: number, options: SearchOptions = {}): RuntimeSearchResult {
    const raw = this.searchText;
    const result = this.mode === "visual"
      ? searchVisualText(indexVisualText(this.session.semanticDocument), revision, query, options)
      : searchSource({ raw, revision }, query, options);
    return captureRuntimeSearchResult(result, this.searchIdentity, raw, this.session.version);
  }

  navigateVisualSearch(raw: string, result: SourceSearchResult, request: VisualSearchNavigation): SourceNavigationResult<VisualSearchLocation> {
    const view = this.view;
    if (!view || this.composing || this.session.draftDirty || this.status.unresolved) {
      return { ok: false, message: "当前输入尚未稳定，不能定位查找结果" };
    }
    if (!ownsRuntimeSearchResult(result, this.searchIdentity, this.session.currentRaw, this.session.version)) {
      return { ok: false, message: "查找结果已过期" };
    }
    if (raw !== this.session.currentRaw) return { ok: false, message: "文档已变化，请重新查找" };
    this.foldInlineLink(view);
    const index = indexVisualText(view.state.doc);
    const current = this.search(result.query, result.source.revision,
      { caseSensitive: result.caseSensitive, maxResults: result.maxResults < 10_000 ? result.maxResults : undefined });
    if (!sameSearchResult(current, result)) return { ok: false, message: "查找结果已过期" };
    const location = locateVisualMatch(index, current, view.state.selection, request);
    if (!location) return { ok: false, message: "当前查询没有可定位的匹配" };
    const selection = TextSelection.create(view.state.doc, location.anchor, location.head);
    view.dispatch(view.state.tr.setSelection(selection).scrollIntoView().setMeta("addToHistory", false));
    return view.state.selection.eq(selection)
      ? { ok: true, value: location }
      : { ok: false, message: "该结果无法安全映射到当前原文" };
  }

  prepareBlockMathSaveAs(rewrites: readonly ManagedImageRewrite[] = []):
    SourceNavigationResult<{ raw: string; draftVersion: number; imageURIs: readonly string[] }> | undefined {
    const source = this.blockSource;
    if (!source || !("range" in source) || !this.session.draftDirty) return;
    const preview = source.previewForSaveAs(rewrites);
    return preview === undefined
      ? { ok: false, message: "当前公式草稿无法安全另存，已保留草稿" }
      : { ok: true, value: { ...preview, draftVersion: this.blockMathDraftVersion } };
  }

  stageBlockMathSaveAs(raw: string, draftVersion: number, rewrites: readonly ManagedImageRewrite[] = []):
    ((adopted: boolean) => boolean) | undefined {
    const source = this.blockSource;
    if (!source || !("range" in source) || draftVersion !== this.blockMathDraftVersion ||
        source.previewForSaveAs(rewrites)?.raw !== raw) return;
    const release = source.holdForSaveAs();
    if (!release) return;
    let pending = true;
    return adopted => {
      if (!pending) return false;
      pending = false;
      release();
      return adopted && this.blockSource === source && draftVersion === this.blockMathDraftVersion &&
        source.applyForSaveAs(rewrites);
    };
  }

  snapshotText(): SourceNavigationResult<string> {
    if (this.composing || !this.session.saveEligible) {
      const reason = this.session.draftDirty
        ? "源码草稿尚未提交"
        : this.session.issues[0]?.message ??
          this.session.unresolvedIntent?.description ??
          "当前输入尚未形成可安全保存的原文";
      return { ok: false, message: reason };
    }
    return { ok: true, value: this.session.currentRaw };
  }

  applyImageDescriptors(values: readonly ImageResourceDescriptor[]): void {
    this.imageResources.replace(values);
  }

  private clipboardImageProof?: { view: EditorView; state: EditorState; selection: RawSelection; valid: boolean };

  clipboardImageTarget(verify: boolean): object | undefined {
    const view = this.focusedVisualView;
    if (!view || this.tableDialog || this.options.allowsBlockMathEditing?.() === false) return;
    const { state } = view;
    const { rawSelection: selection } = this.session;
    let proof = this.clipboardImageProof;
    if (proof?.view !== view || proof.state !== state || proof.selection !== selection) {
      proof = { view, state, selection, valid: this.session.hasClipboardImagePosition() };
      this.clipboardImageProof = proof;
    }
    return proof.valid && (!verify || this.session.canInsertClipboardImage()) ? proof : undefined;
  }

  insertImage(value: ManagedImageInsertion, requireClipboardProof = false): boolean {
    if (this.blockSourceOpen || this.mode !== "visual" ||
        !this.session.insertImage(value, requireClipboardProof)) return false;
    this.view?.updateState(this.session.state);
    return true;
  }

  rewriteManagedImages(values: readonly ManagedImageRewrite[]): boolean {
    if (this.blockSourceOpen || this.mode !== "visual" || !this.session.rewriteManagedImages(values)) return false;
    this.view?.updateState(this.session.state);
    return true;
  }

  replaceVisualSearch(raw: string, result: SourceSearchResult, kind: "replace-one" | "replace-all", replacement: string): SourceNavigationResult<{ changed: boolean; replacedCount: number }> {
    const view = this.view;
    if (!view || this.composing || !this.session.saveEligible || this.session.draft) {
      return { ok: false, message: "当前输入尚未稳定，不能执行可视替换" };
    }
    if (!ownsRuntimeSearchResult(result, this.searchIdentity, this.session.currentRaw, this.session.version)) {
      return { ok: false, message: "查找结果已过期" };
    }
    if (raw !== this.session.currentRaw) return { ok: false, message: "文档已变化，请重新查找" };
    this.foldInlineLink(view);
    const index = indexVisualText(view.state.doc);
    const displayed = this.search(result.query, result.source.revision, {
      caseSensitive: result.caseSensitive, maxResults: result.maxResults < 10_000 ? result.maxResults : undefined,
    });
    if (!sameSearchResult(displayed, result)) return { ok: false, message: "查找结果已过期" };
    const complete = searchVisualText(index, result.source.revision, result.query, { caseSensitive: result.caseSensitive });
    if (complete.truncated) return { ok: false, message: "完整匹配达到安全上限，整批未应用" };
    const mappedTargets = mapVisualMatches(index, complete);
    const locations = complete.matches.map((match, matchIndex) => ({
      match,
      location: locateVisualMatch(index, complete, {anchor:0,head:0}, {kind:"index",matchIndex}, mappedTargets)!,
    })).filter(item => kind === "replace-all" ||
      (item.location.anchor === view.state.selection.from && item.location.head === view.state.selection.to));
    if (kind === "replace-one" && locations.length !== 1) {
      return { ok: false, message: "请先选择一个完整的查找结果" };
    }
    const applied = this.session.replaceVisualText(raw, locations.map(item => ({
      from: item.location.anchor, to: item.location.head, expected: item.match.text, insert: replacement,
    })));
    if (applied.ok && applied.value.changed) {
      view.updateState(this.session.state);
      this.notifyChange("document");
    }
    return applied;
  }

  prepareMenuCompositionCancellation(): boolean {
    if (this.blockSource) {
      return "prepareMenuCompositionCancellation" in this.blockSource &&
        this.blockSource.prepareMenuCompositionCancellation();
    }
    if (this.sourceKernel) return this.sourceKernel.prepareMenuCompositionCancellation();
    if (this.compositionPhase !== "active" || !this.view?.hasFocus()) return false;
    this.menuCompositionCancellation = "requested";
    return true;
  }

  whenCompositionStable(): Promise<boolean> {
    if (!this.composing) return Promise.resolve(true);
    if (this.compositionPhase === "settling" && !this.view?.composing) this.scheduleCompositionSettlement();
    return new Promise(resolve => {
      const waiter = {
        resolve,
        timer: this.ownerWindow.setTimeout(() => {
          this.stabilityWaiters.delete(waiter);
          resolve(false);
        }, COMPOSITION_STABILITY_TIMEOUT_MS),
      };
      this.stabilityWaiters.add(waiter);
    });
  }

  openBlockSource(): boolean {
    return this.openScopedSource();
  }

  private openScopedSource(formula?: InlineMathTarget,
    footnote?: { referencePos: number; definitionPos: number; bodyStart: number },
    authorize?: () => Promise<boolean>): boolean {
    const view = this.view;
    if (!view || this.auxiliaryInputFocused || this.composing || view.composing || this.tableDialog) return false;
    const permissionGeneration = this.options.documentEditingPermissionGeneration?.();
    const canEditFormula = () => view.editable && this.options.allowsBlockMathEditing?.() !== false &&
      permissionGeneration === this.options.documentEditingPermissionGeneration?.();
    if (formula && !canEditFormula()) return false;
    const raw = this.session.currentRaw;
    const version = this.session.version;
    const block = captureSourceBlock(raw, this.session.state, formula, footnote?.definitionPos);
    if (!block || !this.session.beginSource()) return false;
    const owner = {};
    try {
      const initial = footnote
        ? { anchor: footnote.bodyStart, head: footnote.bodyStart, affinity: "right" as const }
        : this.session.rawSelection;
      this.blockSource = mountBlockSourceEditor(this.parent, block, initial, {
        composition: active => this.setQueryComposition(owner, active),
        authorize,
        draft: (candidate, selection) => {
          this.session.updateDraft(candidate, selection);
          this.onChange(this.status, "status");
        },
        apply: (candidate, selection) => {
          if (this.view !== view || this.composing || this.session.currentRaw !== raw ||
              this.session.version !== version || (formula && !canEditFormula()) ||
              (footnote && this.options.allowsBlockMathEditing?.() === false)) return false;
          if (!this.session.updateDraft(candidate, selection) || !this.session.applySource()) return false;
          this.headingEntry.clear();
          this.closeBlockSource();
          this.notifyChange(raw === candidate ? "status" : "document");
          return true;
        },
        cancel: () => { this.cancelSourceDraft(); },
      });
    } catch (error) {
      this.session.cancelSource();
      throw error;
    }
    if (footnote) {
      this.blockSourceReturnFocus = () => {
        const reference = view.nodeDOM(footnote.referencePos) as HTMLElement | null;
        const button = reference?.querySelector<HTMLButtonElement>(".footnote-reference button");
        button?.scrollIntoView?.({ block: "nearest" });
        button?.focus({ preventScroll: true });
      };
    }
    this.blockSource.focus();
    this.onChange(this.status, "status");
    return true;
  }

  private openBlockMath(range: BlockMathSource, committed = false): boolean {
    const view = this.view;
    const canEdit = () => this.options.allowsBlockMathEditing?.() !== false;
    if (!canEdit() || !view?.editable || this.auxiliaryInputFocused || this.composing || view.composing ||
        this.tableDialog || this.session.issues.length) return false;
    const raw = this.session.currentRaw;
    const version = this.session.version;
    const doc = this.session.state.doc;
    if (!this.session.beginSource()) return false;
    this.blockMathDraftVersion++;
    const owner = {};
    const selection = { ...this.session.rawSelection };
    const isCurrent = (): boolean => this.blockSource === source && this.view === view &&
      !this.composing && !view.composing && this.session.currentRaw === raw &&
      this.session.version === version && this.session.state.doc === doc;
    const finish = (candidate: string, caret: number, pos: number, focusEditor: boolean, mathPos?: number,
      persistedImages?: readonly ManagedImageRewrite[]) => {
      const changed = candidate !== raw;
      const previousDraft = this.session.draft;
      const accepted = changed
        ? this.session.updateDraft(candidate, { anchor: caret, head: caret, affinity: "right" }) &&
          this.session.applySource(persistedImages)
        : this.session.cancelSource();
      if (!accepted) {
        if (previousDraft) this.session.updateDraft(previousDraft.raw, previousDraft.selection);
        return false;
      }
      const state = this.session.state;
      const boundary = state.doc.resolve(pos);
      const next = Selection.findFrom(boundary, 1, true) ??
        (mathPos === undefined ? Selection.findFrom(boundary, -1, true) : null);
      if (next) this.session.dispatch(state.tr.setSelection(next).setMeta("addToHistory", false));
      else if (mathPos !== undefined) this.session.selectBlockMath(mathPos);
      this.closeBlockSource(focusEditor);
      this.notifyChange(changed ? "document" : "status");
      return true;
    };
    const plan = (candidate: string, rewrites: readonly ManagedImageRewrite[]) => {
      if (!isCurrent() || !isWellFormed(candidate) || /\r(?!\n)/.test(candidate)) return;
      const match = matchBlockMathSource(candidate, range, raw.length);
      if (!match) return;
      if (!rewrites.length) return { raw: candidate, match, imageURIs: undefined };
      const result = this.session.previewManagedImageRewrites(candidate, range, rewrites);
      if (!result) return;
      const updated = result.parsed.ranges.find(item => item.start === match.start + result.formulaShift &&
        item.end === match.end + result.formulaShift);
      if (updated?.kind !== "protected_block" || result.parsed.doc.nodeAt(updated.pos)?.attrs.kind !== "math") return;
      return { ...result, match: updated };
    };
    const source = mountBlockMathEditor(this.parent.ownerDocument, raw, range, {
      canEdit,
      previewSaveAs: (candidate, rewrites) => {
        const prepared = plan(candidate, rewrites);
        if (prepared) return { raw: prepared.raw,
          imageURIs: prepared.imageURIs ?? this.session.captureImageOwnership().imageURIs };
      },
      draft: candidate => {
        if (candidate !== this.session.draft?.raw) this.blockMathDraftVersion++;
        this.session.updateDraft(candidate, selection);
        this.onChange(this.status, "status");
      },
      apply: (candidate, focusEditor, rewrites) => {
        const prepared = plan(candidate, rewrites);
        if (!prepared) return false;
        const { match } = prepared;
        return finish(prepared.raw, match.end, match.pos + match.size, focusEditor, match.pos, rewrites);
      },
      remove: committed ? () => {
        if (!isCurrent()) return false;
        const deletion = planBlockMathDeletion(raw, range);
        if (typeof deletion === "string") return deletion;
        return !!deletion && finish(deletion.candidate, deletion.caret, deletion.pos, true);
      } : undefined,
      cancel: () => { if (isCurrent()) this.cancelSourceDraft(); },
      composition: active => this.setQueryComposition(owner, active),
    });
    this.blockSource = source;
    view.updateState(this.session.state);
    source.focus();
    this.onChange(this.status, "status");
    return true;
  }

  private blockMathDecorations(): Decoration[] {
    const source = this.blockSource;
    if (!source || !("range" in source)) return [];
    const { pos, size } = source.range;
    const widget = Decoration.widget(pos + size, source.element, { side: -1, stopEvent: () => true });
    return size ? [Decoration.node(pos, pos + size, { class: "block-math-source-hidden" }), widget] : [widget];
  }

  private closeBlockSource(focusEditor = true): void {
    const source = this.blockSource;
    const returnFocus = this.blockSourceReturnFocus;
    this.blockSource = undefined;
    this.blockSourceReturnFocus = undefined;
    source?.destroy();
    this.view?.updateState(this.session.state);
    if (focusEditor) {
      this.view?.focus();
      returnFocus?.();
    }
  }

  enterSourceMode(): boolean {
    if (this.blockSourceOpen || this.composing || !this.session.beginSource()) return false;
    this.headingEntry.clear();
    this.renderSource();
    this.onChange(this.status, "status");
    return true;
  }

  ignoreUnresolvedIntent(): boolean {
    if (this.mode !== "visual" || this.blockSourceOpen || this.composing ||
        this.session.draft !== null || this.session.unresolvedIntent === null) return false;
    this.session.unresolvedIntent = null;
    this.onChange(this.status, "status");
    return true;
  }

  applySourceDraft(): boolean {
    if (this.blockSource) return this.blockSource.apply();
    const kernel = this.sourceKernel;
    const area = this.textArea;
    if (!kernel || !area || kernel.composing) return false;
    const draftRaw = kernel.getText();
    const selection = readRawSelection(
      draftRaw,
      area.value,
      area.selectionStart,
      area.selectionEnd,
      area.selectionDirection,
    );
    if (!selection.ok) return false;
    this.session.updateDraft(draftRaw, { ...selection.value, affinity: "right" });
    const before = this.session.currentRaw;
    if (!this.session.applySource()) return false;
    this.technicalReturn = undefined;
    this.session.beginSource();
    kernel.setText(this.session.currentRaw);
    this.resetSourceDraftHistory();
    this.sourcePreview?.update(this.session.currentRaw);
    this.applySourceSelection(this.session.currentRaw, this.session.rawSelection);
    this.notifyChange(before === this.session.currentRaw ? "status" : "document");
    return true;
  }

  cancelSourceDraft(): boolean {
    if (this.blockSource) {
      if (this.composing || !this.session.cancelSource()) return false;
      this.closeBlockSource();
      this.onChange(this.status, "status");
      return true;
    }
    const area = this.textArea;
    const kernel = this.sourceKernel;
    if (!area || !kernel || this.composing) return false;
    const back = this.technicalReturn;
    if (back && (back.raw !== this.session.currentRaw || back.revision !== this.session.version ||
        back.epoch !== this.session.epoch || this.destroyed)) return false;
    if (back) {
      this.session.state = this.session.state.apply(this.session.state.tr.setSelection(
        back.visual));
      this.session.setSourceSelection(back.selection.anchor, back.selection.head, back.selection.affinity);
      this.technicalReturn = undefined;
    } else if (kernel.getText() === this.session.currentRaw) {
      const selection = readRawSelection(
        this.session.currentRaw,
        area.value,
        area.selectionStart,
        area.selectionEnd,
        area.selectionDirection,
      );
      if (!selection.ok || !this.session.setSourceSelection(
        selection.value.anchor,
        selection.value.head,
        "right",
      )) return false;
    }
    if (!this.session.cancelSource()) return false;
    this.renderVisual();
    this.onChange(this.status, "status");
    return true;
  }

  getSourceSelection(raw: string): SourceNavigationResult<DirectedSelection> {
    const area = this.textArea;
    if (!area || this.composing) {
      return { ok: false, message: this.composing
        ? "请先完成中文输入，再定位查找结果"
        : "可视编辑模式暂不支持原文范围定位" };
    }
    if (this.searchText !== raw) return { ok: false, message: "文档已变化，请等待查找刷新" };
    return readRawSelection(
      raw,
      area.value,
      area.selectionStart,
      area.selectionEnd,
      area.selectionDirection,
    );
  }

  selectSourceRange(raw: string, selection: DirectedSelection): SourceNavigationResult {
    const area = this.textArea;
    if (!area || this.composing) {
      return { ok: false, message: this.composing
        ? "请先完成中文输入，再定位查找结果"
        : "可视编辑模式暂不支持原文范围定位" };
    }
    if (this.searchText !== raw) return { ok: false, message: "文档已变化，请等待查找刷新" };
    const mapped = mapRawRangeToTextarea(raw, area.value, {
      from: Math.min(selection.anchor, selection.head),
      to: Math.max(selection.anchor, selection.head),
    });
    if (!mapped.ok) return mapped;
    area.setSelectionRange(
      mapped.value.start,
      mapped.value.end,
      selection.anchor > selection.head ? "backward" : "forward",
    );
    revealTextareaOffset(area, mapped.value.start);
    return { ok: true, value: undefined };
  }

  applySourceReplacement(plan: SourceReplacementPlan): SourceNavigationResult<{
    readonly changed: boolean;
    readonly replacedCount: number;
  }> {
    const area = this.textArea;
    if (!area || this.composing) return { ok: false, message: "当前不能执行原文替换" };
    if (this.session.draftDirty) return { ok: false, message: "请先提交或取消源码草稿" };
    const validation = validateSourceReplacementPlan(plan, this.session.currentRaw, area.value);
    if (!validation.ok) return validation;
    if (!plan.changed) return { ok: true, value: { changed: false, replacedCount: 0 } };
    const currentSelection = this.getSourceSelection(this.session.currentRaw);
    if (!currentSelection.ok || !this.session.setSourceSelection(
      currentSelection.value.anchor,
      currentSelection.value.head,
      "right",
    )) {
      return { ok: false, message: "当前原文选区无效" };
    }
    const before = this.session.currentRaw;
    if (!this.session.updateDraft(plan.resultRaw, { ...plan.selection, affinity: "right" }) ||
        !this.session.applySource()) {
      return { ok: false, message: this.session.diagnostic || "无法应用原文替换" };
    }
    this.session.beginSource();
    this.sourceKernel?.setText(this.session.currentRaw);
    this.resetSourceDraftHistory();
    this.sourcePreview?.update(this.session.currentRaw);
    this.applySourceSelection(plan.resultRaw, plan.selection);
    this.notifyChange(before === this.session.currentRaw ? "status" : "document");
    return { ok: true, value: { changed: true, replacedCount: plan.replacedCount } };
  }

  markSaved(text: string): void {
    this.session.markSaved(text);
    this.onChange(this.status, "status");
  }

  private get focusedVisualView(): EditorView | undefined {
    const view = this.focusedVisualViewForProof;
    if (view && this.session.unresolvedIntent === null) return view;
  }

  private get focusedVisualViewForProof(): EditorView | undefined {
    const view = this.view;
    if (!view?.editable || !view.hasFocus() || view.composing || this.composing ||
        this.auxiliaryInputFocused || this.session.draft) return;
    // 原生命令到达时 selectionchange 可能仍在等待处理，必须核对当前 DOM 和 PM 选区。
    const live = this.ownerWindow.getSelection();
    if (!live?.anchorNode || !live.focusNode ||
        !view.dom.contains(live.anchorNode) || !view.dom.contains(live.focusNode)) return;
    const { anchor, head } = view.state.selection;
    if (view.posAtDOM(live.anchorNode, live.anchorOffset) === anchor &&
        view.posAtDOM(live.focusNode, live.focusOffset) === head && this.session.canProveDocumentChange) return view;
  }

  private readonly proveFormat: FormatProof = transaction =>
    !this.composing && !this.view?.composing && this.session.canApplyFormat(transaction);
  private provenFormats?: { state: EditorState; hasUnresolvedIntent: boolean; commands: VisualFormatCommand[] };

  availableVisualFormats(verifySource = true): VisualFormatCommand[] {
    const view = this.focusedVisualViewForProof;
    if (!view) return [];
    const { state } = view;
    const hasUnresolvedIntent = this.session.unresolvedIntent !== null;
    if (this.provenFormats?.state === state && this.provenFormats.hasUnresolvedIntent === hasUnresolvedIntent) {
      return this.provenFormats.commands;
    }
    if (!verifySource) return [];
    let exactSelection: boolean | undefined;
    const proveListFormat: FormatProof = transaction =>
      (exactSelection ??= this.session.hasExactVisualSelection()) && this.proveFormat(transaction);
    const commands = VISUAL_FORMAT_COMMANDS.filter(command => command === "formatClearInline"
      ? !!this.clearInlineFormat(view)
      : withFormatProof(visualFormats[command], isListFormatCommand(command) ? proveListFormat : this.proveFormat)(state, undefined, view));
    this.provenFormats = { state, hasUnresolvedIntent, commands };
    return commands;
  }

  applyVisualFormat(command: VisualFormatCommand): boolean {
    const view = this.focusedVisualViewForProof;
    if (!view || (isListFormatCommand(command) && !this.session.hasExactVisualSelection())) return false;
    if (command === "formatClearInline") return this.clearInlineFormat(view)?.() ?? false;
    const before = view.state;
    return withFormatProof(visualFormats[command], this.proveFormat)(before, view.dispatch, view) &&
      view.state !== before;
  }

  private linkRemovalProof?: { state: EditorState; version: number; selection: RawSelection; apply?: () => boolean };

  private clearInlineFormat(view: EditorView): (() => boolean) | undefined {
    if (this.tableDialog || this.options.allowsInlineEditing?.() === false) return;
    const { state } = view;
    if (state.selection.empty) {
      const marks = state.storedMarks;
      if (!marks?.length || !this.session.saveEligible) return;
      const remaining = marks.filter(mark => !clearableInlineMarks.some(name => name === mark.type.name));
      if (remaining.length === marks.length || !this.session.hasExactVisualSelection()) return;
      const transaction = state.tr.setStoredMarks(remaining);
      return () => {
        view.dispatch(transaction);
        return view.state !== state;
      };
    }
    const apply = this.session.captureClearInlineFormat();
    if (apply) return () => {
      if (!apply()) return false;
      view.updateState(this.session.state);
      this.notifyChange("document");
      return true;
    };
  }

  private linkRemoval(view: EditorView): (() => boolean) | undefined {
    if (this.tableDialog || this.options.allowsInlineEditing?.() === false) return;
    const { state } = view;
    const { version, rawSelection: selection } = this.session;
    const proof = this.linkRemovalProof;
    if (proof?.state === state && proof.version === version && proof.selection === selection) return proof.apply;
    const expanded = this.session.projection.expandedLink;
    if (expanded) return expanded.owner ? () => {
      if (view.state !== state || this.session.version !== version || !this.foldInlineLink(view, "label")) return false;
      return this.linkRemoval(view)?.() ?? false;
    } : undefined;
    const link = state.schema.marks.link;
    let apply: (() => boolean) | undefined;
    if (state.selection.empty && link.isInSet(state.storedMarks ?? [])) {
      const removeStoredLink = withFormatProof(unsetLink, this.proveFormat);
      if (this.session.hasExactVisualSelection() && removeStoredLink(state)) {
        apply = () => removeStoredLink(state, view.dispatch, view) && view.state !== state;
      }
    } else if (state.selection.empty || state.doc.rangeHasMark(state.selection.from, state.selection.to, link)) {
      const removeDocumentLinks = this.session.captureLinkRemoval();
      if (removeDocumentLinks) apply = () => {
        if (!removeDocumentLinks()) return false;
        view.updateState(this.session.state);
        this.notifyChange("document");
        return true;
      };
    }
    this.linkRemovalProof = { state, version, selection, apply };
    return apply;
  }

  get taskListActive(): boolean {
    const selection = this.focusedVisualView?.state.selection;
    if (!selection) return false;
    const depth = selectedListItemDepth(selection);
    return depth > 0 && selection.$from.node(depth).attrs.task === true && this.session.hasExactVisualSelection();
  }

  private provenMathInsertion?: {
    state: EditorState; version: number; selection: RawSelection; range: BlockMathSource | undefined;
  };

  private mathInsertionTarget(view: EditorView, verify: boolean): BlockMathSource | undefined {
    if (this.tableDialog || this.options.allowsBlockMathEditing?.() === false) return;
    const { state } = view;
    const { version, rawSelection } = this.session;
    const previous = this.provenMathInsertion;
    if (previous?.state === state && previous.version === version &&
        previous.selection === rawSelection) return previous.range;
    if (!verify) return;
    const range = this.session.captureBlockMathInsertion();
    this.provenMathInsertion = { state, version, selection: rawSelection, range };
    return range;
  }

  private provenInlineMathInsertion?: {
    state: EditorState; version: number; selection: RawSelection; target: InlineMathTarget | undefined;
  };

  private inlineMathInsertionTarget(view: EditorView, verify: boolean): InlineMathTarget | undefined {
    if (this.tableDialog || this.session.issues.length || this.options.allowsBlockMathEditing?.() === false) return;
    const { state } = view;
    const { version, rawSelection } = this.session;
    const selection = state.selection;
    const node = state.doc.nodeAt(selection.from);
    const selectsFormula = node?.type.name === "protected_inline" && node.attrs.kind === "inline_math" &&
      selection.to === selection.from + node.nodeSize;
    if (!selectsFormula) {
      if (!(selection instanceof TextSelection)) return;
      const live = this.ownerWindow.getSelection();
      const protectedEndpoint = (node: Node | null | undefined) => {
        const element = node?.nodeType === Node.ELEMENT_NODE ? node as Element : node?.parentElement;
        return element?.closest("code, a, .protected-inline, .protected-block");
      };
      if (protectedEndpoint(live?.anchorNode) || protectedEndpoint(live?.focusNode)) return;
    }
    const previous = this.provenInlineMathInsertion;
    if (previous?.state === state && previous.version === version && previous.selection === rawSelection) {
      return previous.target;
    }
    if (!verify || !this.session.hasExactVisualSelection()) return;
    let target: InlineMathTarget | undefined;
    if (selectsFormula) {
      const range = this.technicalRange(selection.from, node);
      if (range?.sourceStart === Math.min(rawSelection.anchor, rawSelection.head) &&
          range.sourceEnd === Math.max(rawSelection.anchor, rawSelection.head)) {
        target = { pos: selection.from, size: node.nodeSize, start: range.sourceStart, end: range.sourceEnd };
      }
    } else {
      const plan = planDraftInlineMath(this.session.currentRaw, rawSelection);
      target = plan?.target;
    }
    this.provenInlineMathInsertion = { state, version, selection: rawSelection, target };
    return target;
  }

  private readonly blockInsertionProofs = new Map<"insertHorizontalRule" | "insertMermaid" | "insertFootnote", {
    state: EditorState; version: number; selection: RawSelection;
    plan: ReturnType<SourceAuthoritySession["captureHorizontalRuleInsertion"]>;
  }>();

  private blockInsertionPlan(view: EditorView, command: "insertHorizontalRule" | "insertMermaid" | "insertFootnote", verify: boolean) {
    // The native permission update carries the document's write access.
    if (this.tableDialog || this.options.allowsBlockMathEditing?.() === false) return;
    if (command === "insertFootnote") {
      const selection = this.ownerWindow.getSelection();
      const { $anchor, $head } = view.state.selection;
      const invalidEndpoint = (node: Node | null | undefined, endpoint: typeof $anchor): boolean => {
        const element = node?.nodeType === Node.ELEMENT_NODE ? node as Element : node?.parentElement;
        if (element?.closest("a, code, table, .protected-inline, .protected-block")) return true;
        // WebKit may report a caret from inside an atom at its parent boundary.
        // An ordinary text node on one side gives that boundary clear ownership.
        return node?.nodeType !== Node.TEXT_NODE &&
          (endpoint.nodeBefore?.type.name === "protected_inline" || endpoint.nodeAfter?.type.name === "protected_inline");
      };
      if (invalidEndpoint(selection?.anchorNode, $anchor) || invalidEndpoint(selection?.focusNode, $head)) return;
    }
    const { state } = view;
    const { version, rawSelection } = this.session;
    const previous = this.blockInsertionProofs.get(command);
    if (previous?.state === state && previous.version === version &&
        previous.selection === rawSelection) return previous.plan;
    if (!verify) return;
    const plan = command === "insertFootnote" ? this.session.captureFootnoteInsertion()
      : command === "insertMermaid" ? this.session.captureMermaidInsertion()
      : this.session.captureHorizontalRuleInsertion();
    this.blockInsertionProofs.set(command, { state, version, selection: rawSelection, plan });
    return plan;
  }

  availableVisualInsertions(verifyMathBlock: boolean, verifyHorizontalRule: boolean, verifyMermaid: boolean,
    verifyFootnote: boolean, verifyInlineMath: boolean): VisualInsertionCommand[] {
    const view = this.focusedVisualView;
    if (!view) return [];
    const commands: VisualInsertionCommand[] = [];
    if (this.options.onLinkRequest && this.linkEditTarget(view.state) !== undefined) commands.push("insertLink");
    if (this.linkRemoval(view)) commands.push("removeLink");
    if (insertCodeBlock(view.state)) commands.push("insertCodeBlock");
    if (this.inlineMathInsertionTarget(view, verifyInlineMath)) commands.push("insertInlineMath");
    if (this.mathInsertionTarget(view, verifyMathBlock)) commands.push("insertMathBlock");
    if (this.blockInsertionPlan(view, "insertHorizontalRule", verifyHorizontalRule)) commands.push("insertHorizontalRule");
    if (this.blockInsertionPlan(view, "insertMermaid", verifyMermaid)) commands.push("insertMermaid");
    if (this.blockInsertionPlan(view, "insertFootnote", verifyFootnote)) commands.push("insertFootnote");
    return commands;
  }

  requestVisualInlineMath(authorize?: () => Promise<boolean>): boolean {
    const view = this.focusedVisualView;
    const target = view && this.inlineMathInsertionTarget(view, false);
    return !!target && this.openScopedSource(target, undefined, authorize);
  }

  applyVisualInsertion(command: Exclude<VisualInsertionCommand, "insertFootnote" | "insertInlineMath">,
    clipboard?: ClipboardLinkPrefill): boolean {
    const view = this.focusedVisualView;
    if (!view) return false;
    const before = view.state;
    if (command === "insertLink") return this.requestLink(before, clipboard);
    if (command === "removeLink") return this.linkRemoval(view)?.() ?? false;
    if (command === "insertMathBlock") {
      const range = this.mathInsertionTarget(view, true);
      return !!range && this.openBlockMath(range);
    }
    if (command === "insertHorizontalRule" || command === "insertMermaid") {
      const plan = this.blockInsertionPlan(view, command, true);
      if (!plan || !this.session.applyBlockInsertion(plan)) return false;
      this.blockInsertionProofs.clear();
      view.updateState(this.session.state);
      this.notifyChange("document");
      return true;
    }
    return insertCodeBlock(before, view.dispatch, view) && view.state !== before;
  }

  captureAuthorizedFootnoteInsertion(): (() => boolean) | undefined {
    if (this.mode === "source") return this.captureSourceDraftInsertion("insertFootnote");
    const view = this.focusedVisualView;
    const plan = view && this.blockInsertionPlan(view, "insertFootnote", false);
    const target = plan?.footnote;
    if (!view || !plan || !target) return;
    return () => {
      if (this.focusedVisualView !== view || this.blockInsertionPlan(view, "insertFootnote", false) !== plan ||
          !this.session.applyBlockInsertion(plan)) return false;
      this.blockInsertionProofs.clear();
      this.headingEntry.clear();
      this.footnoteReturn = undefined;
      view.updateState(this.session.state);
      this.openScopedSource(undefined, target);
      this.notifyChange("document");
      return true;
    };
  }

  private tableProofVersion = 0;
  private provenTableCommands?: { state: EditorState; commands: TableMenuCommand[]; version: number };

  get visualTableProofVersion(): number | undefined {
    const proof = this.provenTableCommands;
    return proof && proof.state === this.view?.state ? proof.version : undefined;
  }

  invalidateVisualTableProof(): void { this.provenTableCommands = undefined; }

  private visualTableTarget(view: EditorView) {
    const cell = selectedTableCell(view.state);
    return cell && this.session.hasExactVisualSelection() ? cell : null;
  }

  availableVisualTableCommands(verifySelection: boolean): TableMenuCommand[] {
    if (!verifySelection && this.provenTableCommands?.state !== this.view?.state) return [];
    const view = this.focusedVisualViewForProof;
    if (!view) return [];
    if (this.provenTableCommands?.state === view.state) return this.provenTableCommands.commands;
    if (!verifySelection) return [];
    const cell = this.visualTableTarget(view);
    const commands: TableMenuCommand[] = [];
    if (cell) {
      const { tablePos, rowIndex, columnIndex } = cell;
      const prove = this.session.tableCommandProof(tablePos);
      for (const command of TABLE_EDITOR_COMMANDS) {
        if (command === "tableFormat") {
          if (this.session.captureTableFormatting(tablePos)) commands.push(command);
          continue;
        }
        const transaction = tableCommandTransaction(view.state, tablePos, TABLE_MENU_COMMANDS[command], { rowIndex, columnIndex });
        if (transaction && prove(transaction)) commands.push(command);
      }
    }
    this.provenTableCommands = { state: view.state, commands, version: ++this.tableProofVersion };
    return commands;
  }

  applyVisualTableCommand(command: TableMenuCommand): boolean {
    const view = this.focusedVisualViewForProof;
    const cell = view && this.visualTableTarget(view);
    if (!view || !cell || command === "tableFormat") return false;
    const { tablePos, rowIndex, columnIndex } = cell;
    return applyTableCommand(view, tablePos, TABLE_MENU_COMMANDS[command], { rowIndex, columnIndex },
      transaction => this.session.prepareTableCommand(transaction));
  }

  captureAuthorizedTableCommand(command: TableMenuCommand): (() => boolean) | undefined {
    const view = this.focusedVisualViewForProof;
    const cell = view && this.visualTableTarget(view);
    if (!view || !cell) return;
    const { tablePos, rowIndex, columnIndex } = cell;
    const transaction = command === "tableFormat" ? null :
      tableCommandTransaction(view.state, tablePos, TABLE_MENU_COMMANDS[command], { rowIndex, columnIndex });
    const apply = command === "tableFormat" ? this.session.captureTableFormatting(tablePos) :
      transaction && this.session.captureTableAlignment(transaction);
    if (!apply) return;
    return () => {
      if (this.focusedVisualViewForProof !== view || !apply()) return false;
      view.updateState(this.session.state);
      this.notifyChange("document");
      return true;
    };
  }

  private tableDialog?: () => void;

  get sourceTableDialogOpen(): boolean { return this.mode === "source" && this.tableDialog !== undefined; }

  requestSourceTable(confirmInsertion: ConfirmTableInsertion): boolean {
    const proof = this.sourceDraftInsertionProofs.get("insertTable");
    const target = this.sourceDraftTarget();
    const area = this.textArea;
    if (!proof?.plan || !target || !area || this.tableDialog ||
        !sameDraftTarget(proof.target, target)) return false;
    const revision = this.session.status.revision;
    this.openingSourcePanel = true;
    try {
      this.tableDialog = openTableSizeDialog(this.parent, {
        title: "插入表格", initial: DEFAULT_TABLE_SIZE, confirmInsertion,
        isCurrent: () => !this.destroyed && this.textArea === area &&
          this.session.status.revision === revision &&
          sameDraftTarget(this.sourceDraftTarget(false), target),
        apply: size => {
          const plan = size.columns === DEFAULT_TABLE_SIZE.columns && size.rows === DEFAULT_TABLE_SIZE.rows
            ? proof.plan : planDraftTable(target.raw, target.selection, size);
          return !!plan && this.applySourceDraftEdit(target, plan);
        },
        closed: restoreFocus => {
          this.tableDialog = undefined;
          this.invalidateSourceCommandTarget();
          if (restoreFocus) area.focus({ preventScroll: true });
          if (!this.destroyed) this.onChange(this.status, "status");
        },
      });
    } finally {
      this.openingSourcePanel = false;
    }
    return true;
  }

  requestTableInsertion(confirmInsertion?: ConfirmTableInsertion): boolean {
    const view = this.view;
    if (!view || this.blockSourceOpen || this.composing || this.mode !== "visual" || !view.editable ||
        this.tableDialog || this.options.allowsBlockMathEditing?.() === false) return false;
    const binding = view.state;
    this.tableDialog = openTableSizeDialog(this.parent, {
      title: "插入表格", initial: DEFAULT_TABLE_SIZE, confirmInsertion,
      isCurrent: () => !this.destroyed && this.mode === "visual" && this.view === view &&
        view.state === binding && view.editable && !this.blockSourceOpen && !this.composing,
      apply: size => this.insertTable(size),
      closed: restoreFocus => {
        this.tableDialog = undefined;
        if (restoreFocus && !view.isDestroyed) view.focus();
      },
    });
    return true;
  }

  insertTable(size?: TableSize): boolean {
    return !this.blockSourceOpen && !this.composing && this.view ? insertDefaultTable(this.view, size) : false;
  }

  undo(): boolean {
    if (this.blockSourceOpen || this.composing) return false;
    if (this.sourceDraftPast.length) return this.restoreSourceDraft(this.sourceDraftPast, this.sourceDraftFuture);
    if (!this.session.undo()) return false;
    this.technicalReturn = undefined;
    this.footnoteReturn = undefined;
    this.publishedLogicalRevision = this.session.status.revision;
    this.renderCurrentMode();
    return true;
  }

  redo(): boolean {
    if (this.blockSourceOpen || this.composing) return false;
    if (this.sourceDraftFuture.length) return this.restoreSourceDraft(this.sourceDraftFuture, this.sourceDraftPast);
    if (!this.session.redo()) return false;
    this.technicalReturn = undefined;
    this.footnoteReturn = undefined;
    this.publishedLogicalRevision = this.session.status.revision;
    this.renderCurrentMode();
    return true;
  }

  applyLinkEdit(
    binding: LinkEditBinding,
    attrs: LinkAttrs | null,
    fromClipboard = false,
  ): SourceNavigationResult<{ readonly changed: boolean }> {
    const view = this.view;
    const selection = this.session.rawSelection;
    const visualSelection = this.session.state.selection;
    if (!view || this.blockSourceOpen || this.composing || this.session.currentRaw !== binding.raw ||
        this.session.version !== binding.revision || this.session.epoch !== binding.epoch ||
        selection.anchor !== binding.selection.anchor || selection.head !== binding.selection.head ||
        selection.affinity !== binding.selection.affinity ||
        visualSelection.anchor !== binding.visualSelection.anchor ||
        visualSelection.head !== binding.visualSelection.head) {
      return { ok: false, message: "链接编辑请求已过期，请重新执行 Mod-K" };
    }

    let normalized: { href: string; title: string | null } | null = null;
    try {
      normalized = attrs
        ? normalizedLinkAttrs(attrs) as { href: string; title: string | null }
        : null;
    } catch (error) {
      return { ok: false, message: error instanceof Error ? error.message : "链接属性无效" };
    }
    const current = binding.target
      ? { href: binding.target.href, title: binding.target.title }
      : this.linkAttrs(this.session.state);
    if ((!normalized && !current) || (normalized && current &&
        normalized.href === current.href && (normalized.title ?? null) === (current.title ?? null))) {
      return { ok: true, value: { changed: false } };
    }

    const before = this.session.currentRaw;
    if (fromClipboard && normalized && !binding.target) {
      if (!this.session.applyClipboardLinkCreation(normalized)) {
        return { ok: false, message: "链接地址或标题无法安全写入当前选区" };
      }
      view.updateState(this.session.state);
      this.notifyChange("document");
      return { ok: true, value: { changed: true } };
    }
    if (binding.target) {
      if (fromClipboard && normalized) {
        const href = normalizeMarkdownLink(normalized.href);
        if (!href) return { ok: false, message: "链接地址无效" };
        normalized = { ...normalized, href };
      }
      if (!this.session.applyLinkOwnerEdit(binding.target, normalized)) {
        return { ok: false, message: this.session.diagnostic || "无法安全应用链接编辑" };
      }
      view.updateState(this.session.state);
      this.notifyChange(before === this.session.currentRaw ? "status" : "document");
      return { ok: true, value: { changed: before !== this.session.currentRaw } };
    }
    const handled = (normalized ? setLink(normalized) : unsetLink)(
      view.state, transaction => view.dispatch(transaction),
    );
    if (!handled || this.session.unresolvedIntent) {
      return { ok: false, message: this.session.diagnostic || "无法安全应用链接编辑" };
    }
    return { ok: true, value: { changed: before !== this.session.currentRaw } };
  }

  navigateRawRange(raw: string, selection: DirectedSelection): SourceNavigationResult {
    if (this.mode === "source") return this.selectSourceRange(raw, selection);
    if (this.composing || this.session.draftDirty || this.status.unresolved || raw !== this.session.currentRaw) {
      return { ok: false, message: "输入或文档已变化，无法定位" };
    }
    const parsed = parseCanonicalSource(raw);
    if (!parsed.doc.eq(this.session.state.doc)) return { ok: false, message: "请在源码中定位该结果" };
    const built = buildSourceLedger(raw, parsed.doc, parsed.ranges, parsed.tokenEvidence);
    if (!built.ok) return { ok: false, message: "请在源码中定位该结果" };
    const mapped = sourceToVisual(built.ledger, selection.anchor, selection.head);
    if (!mapped.ok || mapped.snapped.length ||
        this.session.state.doc.textBetween(mapped.anchor, mapped.head) !== raw.slice(selection.anchor, selection.head)) {
      return { ok: false, message: "该范围包含受保护内容或Markdown语法，请选择源码定位" };
    }
    this.view?.dispatch(this.view.state.tr.setSelection(
      TextSelection.create(this.view.state.doc, mapped.anchor, mapped.head)
    ).scrollIntoView().setMeta("addToHistory", false));
    this.view?.focus();
    return { ok: true, value: undefined };
  }

  navigateToHeading(raw: string, target: HeadingNavigationTarget): HeadingNavigationResult {
    if (this.blockSourceOpen) return { ok: false, message: "请先处理当前块的源码草稿" };
    if (this.composing) return { ok: false, message: "请先完成中文输入，再定位标题" };
    if (this.outlineText !== raw) return { ok: false, message: "文档已变化，请等待大纲刷新" };
    const analyzed = this.analyzeDocument(0, raw).headings;
    if (!sameHeading(analyzed[target.index], target)) {
      return { ok: false, message: "大纲快照已过期，无法定位标题" };
    }
    if (this.mode === "source") {
      if (raw !== this.searchText) return { ok: false, message: "源码草稿已变化，请先提交或取消草稿" };
      const offset = rawOffsetToTextareaOffset(raw, target.start);
      if (offset === undefined || !this.textArea) {
        return { ok: false, message: "标题原文范围无效，无法定位" };
      }
      this.textArea.focus();
      this.textArea.setSelectionRange(offset, offset);
      revealTextareaOffset(this.textArea, offset);
      return { ok: true };
    }
    if (this.view) this.foldInlineLink(this.view);
    const headings: Array<{ level: number; text: string; position: number }> = [];
    this.session.state.doc.descendants((node, position) => {
      if (node.type.name === "heading") {
        headings.push({ level: Number(node.attrs.level), text: node.textContent, position });
      }
    });
    if (headings.length !== analyzed.length || headings.some((heading, index) =>
      heading.level !== analyzed[index]?.level || heading.text !== analyzed[index]?.text
    )) {
      return { ok: false, message: "当前编辑视图与原文大纲不一致，无法安全定位" };
    }
    const heading = headings[target.index];
    if (!heading) return { ok: false, message: "目标标题不存在" };
    this.session.dispatch(
      this.session.state.tr
        .setSelection(TextSelection.create(this.session.state.doc, heading.position + 1))
        .setMeta("addToHistory", false)
        .scrollIntoView(),
    );
    this.view?.updateState(this.session.state);
    this.view?.focus();
    return { ok: true };
  }

  focus(): void {
    if (this.blockSource) this.blockSource.focus();
    else if (this.mode === "source") this.sourceKernel?.focus();
    else this.view?.focus();
  }

  destroy(): void {
    this.destroyed = true;
    this.headingEntry.clear();
    this.technicalReturn = undefined;
    this.footnoteReturn = undefined;
    this.cancelCompositionQuietTimer();
    this.resolveStabilityWaiters(false);
    this.destroySurface();
  }

  private renderCurrentMode(): void {
    if (this.mode === "source") {
      this.resetSourceDraftHistory();
      this.session.beginSource();
      this.sourceKernel?.setText(this.session.currentRaw);
      this.sourcePreview?.update(this.session.currentRaw);
      this.applySourceSelection(this.session.currentRaw, this.session.rawSelection);
    } else {
      const active = this.parent.ownerDocument.activeElement;
      const hadFocus = this.view?.hasFocus() ||
        (this.view?.dom.contains(active) && active?.closest(".footnote-reference"));
      this.renderVisual();
      if (hadFocus) this.view?.focus();
    }
  }

  private canCreateLink(state: EditorState): boolean {
    const { selection, storedMarks, schema } = state;
    if (!(selection instanceof TextSelection)) return false;
    const link = schema.marks.link;
    const blocksLinkCreation = (mark: Mark) =>
      mark.type === schema.marks.code || (mark.type !== link && mark.type.excludes(link));
    if (selection.empty) {
      return selection.$from.parent.type.allowsMarkType(link) &&
        !(storedMarks ?? selection.$from.marks()).some(blocksLinkCreation);
    }
    let applicable = false;
    state.doc.nodesBetween(selection.from, selection.to, (node, _pos, parent) => {
      if (node.isText && parent?.type.allowsMarkType(link) &&
          !node.marks.some(blocksLinkCreation)) applicable = true;
      return !applicable;
    });
    return applicable;
  }

  private failedLinkProjection?: { raw: string; doc: PMNode; projection: SourceAuthoritySession["projection"] };

  private linkEditTarget(state: EditorState): SourceLinkOwner | null | undefined {
    if (this.composing || this.mode !== "visual" || state !== this.session.state ||
        !this.session.saveEligible) return undefined;

    const { currentRaw: raw, projection } = this.session;
    const { doc } = state;
    const failed = this.failedLinkProjection;
    if (failed?.raw === raw && failed.doc === doc && failed.projection === projection) return undefined;
    let owner: SourceLinkOwner | null;
    try {
      owner = this.session.linkOwnerAtSelection();
    } catch {
      // An explicit source commit can be saved without a proven visual link owner.
      this.failedLinkProjection = { raw, doc, projection };
      return undefined;
    }
    // An existing source owner can wrap an image without containing text.
    return owner ?? (!projection.expandedLink && this.canCreateLink(state) ? null : undefined);
  }

  private requestLink(state: EditorState, clipboard?: ClipboardLinkPrefill): boolean {
    if (!this.options.onLinkRequest) return false;
    if (this.view && state === this.session.state && this.session.projection.expandedLink?.owner &&
        this.foldInlineLink(this.view, "label")) state = this.session.state;
    const target = this.linkEditTarget(state);
    if (target === undefined) return false;
    this.options.onLinkRequest(Object.freeze({
      raw: this.session.currentRaw,
      revision: this.session.version,
      epoch: this.session.epoch,
      selection: Object.freeze({ ...this.session.rawSelection }),
      visualSelection: Object.freeze({
        anchor: state.selection.anchor,
        head: state.selection.head,
      }),
      attrs: target
        ? { href: target.href, title: target.title }
        : this.linkAttrs(state),
      target,
    }), clipboard);
    return true;
  }

  private linkAttrs(state: EditorState): LinkAttrs | null {
    const { from, to, empty } = state.selection;
    if (empty) {
      const mark = (state.storedMarks ?? state.selection.$from.marks())
        .find(candidate => candidate.type === state.schema.marks.link);
      return mark ? { href: String(mark.attrs.href), title: mark.attrs.title ?? null } : null;
    }
    let attrs: LinkAttrs | null | undefined;
    let sawText = false;
    state.doc.nodesBetween(from, to, node => {
      if (!node.isText) return;
      sawText = true;
      const mark = node.marks.find(candidate => candidate.type === state.schema.marks.link);
      const next = mark ? { href: String(mark.attrs.href), title: mark.attrs.title ?? null } : null;
      if (attrs === undefined) attrs = next;
      else if (!attrs || !next || attrs.href !== next.href ||
          (attrs.title ?? null) !== (next.title ?? null)) attrs = null;
    });
    return sawText ? attrs ?? null : null;
  }

  private canToggleInlineLink(view: EditorView): boolean {
    return view.editable && !view.composing && !this.composing && !this.blockSourceOpen &&
      this.options.allowsInlineEditing?.() !== false && this.options.allowsBlockMathEditing?.() !== false;
  }

  private foldInlineLink(view: EditorView, place: "selection" | "label" | "after" = "selection"): boolean {
    if (view.composing || this.composing || !this.session.collapseInlineLink(place)) return false;
    view.updateState(this.session.state);
    return true;
  }

  private settleInlineLinkSelection(): boolean {
    const link = this.session.projection.expandedLink;
    if (!link || this.composing || this.view?.composing) return false;
    const { selection } = this.session.state;
    if (this.foldLinkAfterComposition) {
      this.foldLinkAfterComposition = false;
      return this.session.collapseInlineLink("label");
    }
    return (!containsLinkPosition(link.visual, selection.from) ||
      !containsLinkPosition(link.visual, selection.to)) && this.session.collapseInlineLink();
  }

  private renderVisual(): void {
    this.destroySurface();
    this.parent.replaceChildren();
    let view: EditorView;
    let lastDispatchAccepted: boolean | undefined;
    let navigation: { direction: "left" | "right" | "vertical"; until: number } | undefined;
    let linkPress: MouseEvent | undefined;
    const codeBlockNodeView = createCodeBlockNodeViews({
      isComposing: () => this.composing || view?.composing === true,
      onQueryComposition: (owner, active) => this.setQueryComposition(owner, active),
      onQueryFocus: (owner, focused) => { if (focused) this.focusedQueries.add(owner); else this.focusedQueries.delete(owner); },
      applyLanguageChange: (getPos, expectedNode, nextLanguage) => {
        if (this.session.composing || view.composing) {
          return { ok: false, message: "请先完成中文输入，再选择代码语言。" };
        }
        const pos = getPos();
        if (pos === undefined) return { ok: false, message: "代码块已变化，请重试。" };
        const currentNode = view.state.doc.nodeAt(pos);
        if (!currentNode || currentNode.type !== expectedNode.type) {
          return { ok: false, message: "代码块已变化，请重试。" };
        }
        lastDispatchAccepted = undefined;
        view.dispatch(view.state.tr.setNodeMarkup(pos, undefined, {
          ...currentNode.attrs,
          language: nextLanguage,
        }));
        return lastDispatchAccepted
          ? { ok: true }
          : { ok: false, message: this.session.diagnostic || "无法安全修改代码语言。" };
      },
    });
    const codeDecorations = createCodeHighlightDecorations();
    const proveTableCommand = (transaction: Transaction) => this.session.prepareTableCommand(transaction);
    const tableNodeView = createTableNodeViews({
      isComposing: () => this.session.composing || view?.composing === true,
      prove: proveTableCommand,
    });
    const taskListItemNodeView = createTaskListItemNodeViews({
      isComposing: () => this.session.composing || view?.composing === true,
    });
    view = new EditorView(this.parent, {
      state: this.session.state,
      decorations: state => codeDecorations(state).add(state.doc, [
        ...contextToolDecorations(state), ...this.headingEntry.decorations(state), ...this.blockMathDecorations(),
        ...expandedLinkDecorations(this.session.projection.expandedLink),
      ]),
      nodeViews: {
        code_block: codeBlockNodeView,
        protected_block: (node, _view, getPos) => this.technicalNode(node, getPos),
        protected_inline: (node, _view, getPos) => this.technicalNode(node, getPos),
        image: createImageNodeViews(
          this.imageResources,
          this.options.onImageAccessRequest,
          (getPos, expectedNode, attrs) => {
            if (this.session.composing || view.composing) {
              return { ok: false, message: "请先完成中文输入，再修改图片描述。" };
            }
            const pos = getPos();
            if (pos === undefined) return { ok: false, message: "图片已变化，请重试。" };
            const currentNode = view.state.doc.nodeAt(pos);
            if (!currentNode || !currentNode.eq(expectedNode)) {
              return { ok: false, message: "图片已变化，请重试。" };
            }
            lastDispatchAccepted = undefined;
            view.dispatch(view.state.tr.setNodeMarkup(pos, undefined, {
              ...currentNode.attrs,
              ...attrs,
            }));
            return lastDispatchAccepted
              ? { ok: true }
              : { ok: false, message: this.session.diagnostic || "无法安全修改图片描述。" };
          },
          () => this.session.composing || view.composing,
        ),
        table: tableNodeView,
        list_item: taskListItemNodeView,
      },
      handleDOMEvents: {
        mousedown: (activeView, event) => {
          navigation = undefined;
          if (event.isTrusted && event.button === 0 && this.canToggleInlineLink(activeView) &&
              !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey) {
            linkPress = event;
            this.ownerWindow.addEventListener("mouseup", () => {
              this.ownerWindow.setTimeout(() => {
                if (linkPress !== event || this.view !== activeView) return;
                linkPress = undefined;
                if (this.settleInlineLinkSelection()) activeView.updateState(this.session.state);
              });
            }, { once: true, capture: true });
          }
          if (this.blockSourceOpen || this.composing || activeView.composing ||
              !handleTableCanvasMouseDown(activeView, event, proveTableCommand)) return false;
          event.preventDefault();
          return true;
        },
        click: (activeView, event) => {
          if (!linkPress || !event.isTrusted || !this.canToggleInlineLink(activeView) ||
              event.button !== 0 || event.detail !== 1 || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey ||
              !this.ownerWindow.getSelection()?.isCollapsed) return false;
          const hit = inlineLinkClickPosition(activeView, event);
          if (hit && this.session.expandInlineLink(hit.position, "point", hit.inside)) {
            linkPress = undefined;
            event.preventDefault();
            activeView.updateState(this.session.state);
            return true;
          }
          return false;
        },
        focusout: (_activeView, event) => {
          const target = event.relatedTarget;
          if (this.session.projection.expandedLink && (!(target instanceof Node) || !view.dom.contains(target))) {
            if (this.composing || view.composing) this.foldLinkAfterComposition = true;
            else this.foldInlineLink(view, "label");
          }
          return false;
        },
        input: (_view, event) => {
          const input = event as InputEvent;
          this.pendingCompositionConfirmation = this.compositionPhase === "settling" &&
            ((input.inputType === "insertCompositionText" && input.isComposing) ||
              (input.inputType === "insertText" && !input.isComposing)) && input.data !== null
            ? { doc: this.session.state.doc, version: this.session.version, data: input.data, composition: input.isComposing } : undefined;
          return false;
        },
        keydown: (activeView, event) => {
          navigation = undefined;
          const link = this.session.projection.expandedLink;
          if (link && this.canToggleInlineLink(activeView) && !event.isComposing && event.keyCode !== 229) {
            if (event.key === "Escape" && this.foldInlineLink(activeView, "label")) {
              event.preventDefault();
              return true;
            }
            if (event.key === "Enter" && !event.altKey && !event.ctrlKey) {
              const inTable = !!selectedTableCell(activeView.state);
              this.foldInlineLink(activeView, "after");
              if (!inTable) {
                event.preventDefault();
                return true;
              }
            }
            const selection = activeView.state.selection;
            if (event.key === "Tab" || (selection.empty &&
                ((event.key === "Backspace" && selection.head === link.visual.from) ||
                 (event.key === "Delete" && selection.head === link.visual.to)))) {
              this.foldInlineLink(activeView);
            }
          }
          if (event.key === "Enter" && !event.shiftKey && !event.metaKey && !event.altKey && !event.ctrlKey &&
              !event.isComposing && event.keyCode !== 229 && !this.composing && !activeView.composing) {
            const entry = this.session.captureBlockMathEntry();
            if (entry && this.openBlockMath(entry)) {
              event.preventDefault();
              return true;
            }
            const raw = this.session.currentRaw;
            if (!this.blockSourceOpen && this.session.enterAfterTerminalMath()) {
              activeView.updateState(this.session.state);
              this.notifyChange(raw === this.session.currentRaw ? "status" : "document");
              event.preventDefault();
              return true;
            }
          }
          if (!this.session.projection.expandedLink && !this.blockSourceOpen && !this.composing && !activeView.composing &&
              eligiblePairKey(event) && this.handleVisualPair(activeView,
                event.shiftKey && event.key === "Tab" ? "Shift+Tab" : event.key)) {
            event.preventDefault();
            return true;
          }
          if (event.key === "F5" && !event.isComposing && event.keyCode !== 229 && this.openBlockSource()) {
            event.preventDefault();
            return true;
          }
          if (event.key === "F10" && event.altKey && !event.isComposing &&
              !this.session.composing && !activeView.composing && focusContextToolbar(activeView)) {
            event.preventDefault();
            return true;
          }
          if (event.key !== "Tab" || event.isComposing || this.session.composing || activeView.composing) return false;
          if (!handleTableTab(activeView, event.shiftKey)) return false;
          event.preventDefault();
          return true;
        },
      },
      handleTextInput: (activeView, _from, _to, _text, transaction) => {
        if (!this.session.projection.expandedLink) return false;
        activeView.dispatch(transaction());
        return true;
      },
      handlePaste: (activeView, event) => {
        if (!this.session.projection.expandedLink || !this.canToggleInlineLink(activeView)) return false;
        const text = event.clipboardData?.getData("text/plain");
        if (text && !/[\r\n]/.test(text)) activeView.dispatch(activeView.state.tr.insertText(text));
        return true;
      },
      handleKeyDown: (activeView, event) => {
        if (activeView.composing || this.session.composing || event.isComposing || event.keyCode === 229) return false;
        if (this.canToggleInlineLink(activeView) && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey &&
            ["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End"].includes(event.key)) {
          navigation = { direction: event.key === "ArrowLeft" ? "left" : event.key === "ArrowRight" ? "right" : "vertical",
            until: this.ownerWindow.performance.now() + 100 };
        }
        if (!this.blockSourceOpen && !this.composing && handleTableCellKey(activeView, event, proveTableCommand)) return true;
        const modifier = event.metaKey || event.ctrlKey;
        if (!modifier || event.altKey) return false;
        const key = event.key.toLowerCase();
        const redoRequested = (key === "z" && event.shiftKey) || (key === "y" && !event.shiftKey);
        const undoRequested = key === "z" && !event.shiftKey;
        if (!undoRequested && !redoRequested) return false;
        const changed = redoRequested ? this.redo() : this.undo();
        if (changed) this.onChange(this.status, "document");
        return changed;
      },
      dispatchTransaction: (incoming) => {
        if (this.blockSourceOpen) return;
        if (incoming.docChanged && this.session.projection.expandedLink &&
            this.options.allowsBlockMathEditing?.() === false) {
          if (!this.foldInlineLink(view)) view.updateState(this.session.state);
          return;
        }
        let transaction = incoming;
        const compositionID = transaction.getMeta("composition");
        const pending = this.pendingCompositionConfirmation;
        const step = transaction.steps[0]?.toJSON() as { slice?: { content?: Array<{ text?: string }> } } | undefined;
        const pendingMatches = pending?.doc === transaction.before && pending.version === this.session.version;
        const ordinaryInput = pendingMatches && !pending.composition;
        const continuesOwner = pendingMatches && pending.composition &&
          (step?.slice?.content ?? []).map(node => node.text ?? '').join('') === pending.data &&
          (this.session.projection.expandedLink || this.session.continuesCompositionOwner(transaction));
        if (transaction.docChanged) this.pendingCompositionConfirmation = undefined;
        if (transaction.docChanged && !continuesOwner && this.compositionPhase === "settling" &&
            (ordinaryInput || compositionID === undefined ||
              (this.compositionID !== undefined && compositionID !== this.compositionID))) {
          const receipt = this.session.captureCompositionContinuation(transaction);
          this.settleComposition(true);
          if (receipt && transaction.before !== this.session.state.doc) {
            transaction = this.session.resumeCompositionContinuation(receipt) ?? transaction;
          }
        }
        if (this.compositionPhase !== "idle" && compositionID !== undefined &&
            this.compositionID === undefined) {
          this.compositionID = compositionID;
        }
        if (transaction.selectionSet || transaction.docChanged) this.footnoteReturn = undefined;
        const before = this.session.currentRaw;
        const beforeState = this.session.state;
        const beforeIntent = this.session.unresolvedIntent;
        const updateHeadingEntry = this.headingEntry.capture(beforeState, before,
          this.session.rawSelection.anchor, transaction);
        const accepted = this.session.dispatch(transaction);
        if (accepted) updateHeadingEntry?.(this.session.state, this.session.currentRaw, this.session.composing);
        if (accepted && transaction.selectionSet && !transaction.docChanged &&
            !transaction.selection.eq(beforeState.selection)) {
          const intent = navigation;
          navigation = undefined;
          if (intent && this.ownerWindow.performance.now() <= intent.until && this.canToggleInlineLink(view) &&
              !transaction.getMeta("pointer") && this.session.state.selection.empty) {
            this.session.expandInlineLink(this.session.state.selection.head, intent.direction);
          }
        }
        if (accepted && !linkPress) this.settleInlineLinkSelection();
        lastDispatchAccepted = accepted;
        view.updateState(this.session.state);
        if (accepted && this.compositionPhase === "settling" &&
            (continuesOwner || (compositionID !== undefined && compositionID === this.compositionID))) {
          this.scheduleCompositionSettlement();
        }
        if (this.session.composing) return;
        if (!accepted) {
          if (beforeIntent !== this.session.unresolvedIntent) this.onChange(this.status, "status");
          return;
        }
        if (before === this.session.currentRaw) {
          if (beforeState.doc !== this.session.state.doc) this.onChange(this.status, "status");
          return;
        }
        if (this.session.status.revision > this.publishedLogicalRevision) {
          this.publishedLogicalRevision = this.session.status.revision;
          this.onChange(this.status, "document");
        } else {
          this.onChange(this.status, "status");
        }
      },
    });
    this.view = view;
    view.dom.id = "editor";
    view.dom.setAttribute("aria-label", "Markdown editor");
    view.dom.setAttribute("aria-keyshortcuts", "Alt+F10");
    view.dom.addEventListener("click", event => {
      if ((this.session.composing || view.composing) &&
          (event.target as Element | null)?.closest?.(".footnote-reference, .footnote-back")) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    }, true);
    view.dom.addEventListener("compositionstart", this.handleCompositionStart);
    view.dom.addEventListener("compositionend", this.handleCompositionEnd);
  }

  private handleVisualPair(view: EditorView, key: string): boolean {
    const { state } = view;
    const { $from, $to, from, to, anchor, head, empty } = state.selection;
    const parent = $from.parent;
    if (!$from.sameParent($to) || !parent.isTextblock || parent.type.spec.code ||
        $from.marks().some(mark => mark.type.spec.code)) return false;
    const before = parent.textBetween(0, $from.parentOffset, "", "\uFFFC");
    const after = parent.textBetween($to.parentOffset, parent.content.size, "", "\uFFFC");
    const action = autoPairAction(key, before, after, !empty);
    if (!action) return false;
    const tr = state.tr;
    if (action.kind === "skip") {
      const selection = TextSelection.create(state.doc, from + action.direction);
      view.dispatch(tr.setSelection(selection).setMeta("addToHistory", false));
      return view.state.selection.eq(selection);
    }
    const edits = action.kind === "delete"
      ? [{ from: from - 1, to: from + 1, insert: "", expected: before.at(-1)! + after[0] }]
      : empty
        ? [{ from, to, insert: action.open + action.close }]
        : [{ from: to, to, insert: action.close }, { from, to: from, insert: action.open }];
    for (const edit of edits) tr.insertText(edit.insert, edit.from, edit.to);
    const delta = action.kind === "delete" ? -1 : 1;
    tr.setSelection(TextSelection.create(tr.doc, anchor + delta, head + delta));
    if (!this.session.applyAutoPair(tr, edits)) return false;
    this.headingEntry.clear();
    this.footnoteReturn = undefined;
    view.updateState(this.session.state);
    this.notifyChange("document");
    return true;
  }

  /** Match the complete canonical projection before pairing accepted opaque owners. */
  private technicalRange(pos: number | undefined, expected: PMNode) {
    if (pos === undefined || !this.session.state.doc.nodeAt(pos)?.eq(expected)) return undefined;
    const parsed = parseCanonicalSource(this.session.currentRaw);
    if (!parsed.doc.eq(this.session.state.doc)) return undefined;
    const nodes: Array<{ node: PMNode; pos: number }> = [];
    parsed.doc.descendants((node, position) => {
      if (node.type.name === "protected_block" || node.type.name === "protected_inline") {
        nodes.push({ node, pos: position });
      }
    });
    if (nodes.length !== parsed.opaqueSpans.length || nodes.some(({ node }, index) =>
      node.attrs.raw !== parsed.opaqueSpans[index].raw || node.attrs.kind !== parsed.opaqueSpans[index].kind)) return undefined;
    const index = nodes.findIndex(item => item.pos === pos);
    return index < 0 ? undefined : parsed.opaqueSpans[index];
  }

  private technicalNode(node: PMNode, getPos: () => number | undefined) {
    let dom: HTMLElement;
    const current = () => !this.destroyed && this.mode === "visual" && dom.isConnected &&
      !this.composing && !this.view?.composing && !!this.technicalRange(getPos(), node);
    const edit = () => {
      if (!current()) {
        if (dom.isConnected && !this.destroyed && this.mode === "visual" && !this.composing) {
          let status = dom.querySelector<HTMLElement>(".technical-target-status");
          if (!status) {
            status = document.createElement("p");
            status.className = "technical-target-status technical-preview-error";
            status.setAttribute("role", "status");
            dom.append(status);
          }
          status.textContent = "无法确认当前原文位置，请重新打开源码。原文已保留。";
        }
        return;
      }
      const range = this.technicalRange(getPos(), node)!;
      const raw = this.session.currentRaw;
      const revision = this.session.version;
      const epoch = this.session.epoch;
      const back = { raw, revision, epoch, selection: { ...this.session.rawSelection },
        visual: this.session.state.selection };
      if (!this.enterSourceMode()) return;
      const selected = this.selectSourceRange(raw, { anchor: range.sourceStart, head: range.sourceEnd });
      if (!selected.ok) { this.cancelSourceDraft(); return; }
      this.technicalReturn = back;
      this.textArea?.focus();
    };
    const navigate = (element: HTMLElement, toDefinition: boolean) => {
      if (!current()) return;
      if (!toDefinition) {
        const back = this.footnoteReturn;
        if (!back || back.definition !== element || !back.valid() || !back.source.isConnected) return;
        back.source.scrollIntoView?.({ block: "center" });
        back.source.querySelector<HTMLButtonElement>("button")?.focus({ preventScroll: true });
        this.footnoteReturn = undefined;
        return;
      }
      const candidates = [...this.parent.querySelectorAll<HTMLElement>(".footnote-definition")]
        .filter(item => item.dataset.footnoteLabel === element.dataset.footnoteLabel);
      if (candidates.length !== 1) return;
      const definition = candidates[0];
      const selection = { ...this.session.rawSelection };
      const raw = this.session.currentRaw;
      const revision = this.session.version;
      const epoch = this.session.epoch;
      const valid = () => current() && raw === this.session.currentRaw &&
        revision === this.session.version && epoch === this.session.epoch && this.session.rawSelection.anchor === selection.anchor &&
        this.session.rawSelection.head === selection.head && this.session.rawSelection.affinity === selection.affinity;
      this.footnoteReturn = { source: element, definition, valid };
      definition.scrollIntoView?.({ block: "center" });
      definition.querySelector<HTMLButtonElement>(".footnote-back")?.focus({ preventScroll: true });
    };
    if (node.type.name === "protected_inline") {
      dom = document.createElement("span");
      dom.className = "protected-inline";
      dom.setAttribute("contenteditable", "false");
      // Preserve the existing serialization/clipboard DOM contract, never use
      // these presentation attributes to resolve a source owner.
      dom.dataset.inkoraRaw = node.attrs.raw;
      dom.dataset.inkoraKind = node.attrs.kind;
      dom.title = "只读原文片段；请在源码中修改";
      const reference = node.attrs.kind === "footnote" ? footnoteReference(node.attrs.raw, { navigate }) : undefined;
      if (node.attrs.kind === "inline_math") {
        const formula = document.createElement("button");
        formula.type = "button";
        formula.setAttribute("aria-label", `编辑行内公式 ${node.attrs.raw}`);
        renderInlineMath(formula, node.attrs.raw);
        formula.addEventListener("pointerdown", event => event.preventDefault());
        formula.addEventListener("click", event => {
          event.stopPropagation();
          const pos = getPos();
          const range = this.technicalRange(pos, node);
          if (pos !== undefined && range) {
            this.openScopedSource({ pos, size: node.nodeSize, start: range.sourceStart, end: range.sourceEnd });
          }
        });
        dom.append(formula);
      } else if (reference) dom.append(reference);
      else dom.textContent = node.attrs.raw;
    } else {
      const mathContent = this.session.captureMathContent(getPos(), node.attrs.raw);
      const pos = getPos();
      const topLevelMath = !this.session.issues.length && mathContent !== undefined && pos !== undefined &&
        this.session.state.doc.resolve(pos).depth === 0 && /^[ \t]*\$\$\r?\n/.test(node.attrs.raw);
      const editMath = topLevelMath ? () => {
        if (!current()) return;
        const currentPos = getPos()!;
        const range = this.technicalRange(currentPos, node)!;
        this.openBlockMath({
          start: range.sourceStart, end: range.sourceEnd, pos: currentPos, size: node.nodeSize,
        }, true);
      } : undefined;
      dom = protectedPreview(node.attrs.raw, node.attrs.kind, mathContent,
        ["math", "footnote"].includes(node.attrs.kind) ? { edit, editMath, navigate } : undefined);
    }
    return { dom, ignoreMutation: (mutation: { type: string }) => mutation.type !== "selection",
      stopEvent: (event: Event) => !!(event.target as Element | null)?.closest?.("button") };
  }

  private renderSource(): void {
    this.destroySurface();
    this.parent.replaceChildren();
    const area = document.createElement("textarea");
    area.id = "editor";
    area.autocapitalize = "off";
    area.autocomplete = "off";
    area.spellcheck = false;
    area.setAttribute("aria-label", "Markdown source draft");
    this.parent.append(area);
    const kernel = new TextAreaEditorKernel(area);
    kernel.setText(this.session.draft?.raw ?? this.session.currentRaw);
    area.addEventListener("blur", () => {
      // The panel takes focus from the bound textarea during this exact handoff.
      if (this.openingSourcePanel) {
        this.sourceDraftInsertionProofs.clear();
        this.sourceDraftInlineProofs.clear();
        this.sourceBlockFormatProof = undefined;
      } else this.invalidateSourceCommandTarget();
    });
    const selectionAt = (raw: string) => this.readSourceTextareaSelection(raw, area);
    const syncSelection = () => {
      const draft = this.session.draft;
      if (!draft) return;
      const selection = selectionAt(draft.raw);
      if (!selection.ok) return;
      this.session.updateDraft(draft.raw, { ...selection.value, affinity: "right" });
    };
    for (const event of ["keydown", "beforeinput", "compositionstart"]) {
      area.addEventListener(event, syncSelection);
    }
    for (const event of ["select", "selectionchange"]) {
      area.addEventListener(event, () => this.observeTextareaSelection(area));
    }
    area.addEventListener("keydown", event => {
      if (kernel.composingOrSettling || event.isComposing || event.keyCode === 229 ||
          event.altKey || (!event.metaKey && !event.ctrlKey) || event.key.toLowerCase() !== "z") return;
      const before = this.session.currentRaw;
      const changed = event.shiftKey ? this.redo() : this.undo();
      if (changed) {
        event.preventDefault();
        if (before !== this.session.currentRaw) this.notifyChange("document");
      }
    });
    kernel.onChange((text) => {
      const draft = this.session.draft;
      if (draft && draft.raw !== text) {
        this.sourceDraftPast.push(draft);
        this.sourceDraftFuture.length = 0;
        this.invalidateSourceCommandTarget();
      }
      const selection = selectionAt(text);
      const rawSelection = selection.ok
        ? { ...selection.value, affinity: "right" as const }
        : { anchor: text.length, head: text.length, affinity: "right" as const };
      this.session.updateDraft(text, rawSelection);
      this.sourcePreview?.update(text);
      this.onChange(this.status, "status");
    });
    installSourceAutoPair(area, kernel, () => {
      syncSelection();
      this.onChange(this.status, "status");
    });
    let settlingTimer: number | undefined;
    const publishAfterSettling = () => {
      if (this.sourceKernel !== kernel || kernel.composing) return;
      const remaining = kernel.compositionSettlingMilliseconds;
      if (remaining > 0) {
        settlingTimer = this.ownerWindow.setTimeout(publishAfterSettling, Math.ceil(remaining));
        return;
      }
      this.onChange(this.status, "status");
    };
    const unsubscribeComposition = kernel.onCompositionChange(composing => {
      this.ownerWindow.clearTimeout(settlingTimer);
      if (composing) {
        this.invalidateSourceCommandTarget();
        this.sourcePreview?.pause();
      }
      else {
        this.sourcePreview?.update(kernel.getText(), true);
        this.resolveStabilityWaiters(true);
        publishAfterSettling();
      }
    });
    this.sourceCompositionUnsubscribe = () => {
      unsubscribeComposition();
      this.ownerWindow.clearTimeout(settlingTimer);
    };
    this.textArea = area;
    this.sourceKernel = kernel;
    const selection = this.session.draft?.selection ?? this.session.rawSelection;
    this.applySourceSelection(this.session.draft?.raw ?? this.session.currentRaw, selection);
  }

  private resetSourceDraftHistory(): void {
    this.sourceDraftPast.length = 0;
    this.sourceDraftFuture.length = 0;
    this.invalidateSourceCommandTarget();
  }

  private restoreSourceDraft(from: SourceDraftSnapshot[], to: SourceDraftSnapshot[]): boolean {
    const current = this.session.draft;
    const draft = from.at(-1);
    if (!current || !draft || !this.sourceKernel) return false;
    const selection = this.sourceDraftTarget(false)?.selection ?? current.selection;
    if (!this.session.updateDraft(draft.raw, draft.selection)) return false;
    from.pop();
    to.push({ raw: current.raw, selection });
    this.invalidateSourceCommandTarget();
    this.sourceKernel.setText(draft.raw);
    this.applySourceSelection(draft.raw, draft.selection);
    this.sourcePreview?.update(draft.raw, true);
    this.onChange(this.status, "status");
    return true;
  }

  private applySourceSelection(raw: string, selection: DirectedSelection): void {
    const area = this.textArea;
    if (!area) return;
    const mapped = mapRawRangeToTextarea(raw, area.value, {
      from: Math.min(selection.anchor, selection.head),
      to: Math.max(selection.anchor, selection.head),
    });
    if (!mapped.ok) return;
    area.setSelectionRange(
      mapped.value.start,
      mapped.value.end,
      selection.anchor > selection.head ? "backward" : "forward",
    );
  }

  private destroySurface(): void {
    this.foldLinkAfterComposition = false;
    this.sourceTextareaSelection = undefined;
    this.draftInlineContext = undefined;
    this.linkRemovalProof = undefined;
    this.resetSourceDraftHistory();
    this.sourcePreview?.destroy();
    this.sourcePreview = undefined;
    this.blockSource?.destroy();
    this.blockSource = undefined;
    this.blockSourceReturnFocus = undefined;
    this.tableDialog?.();
    this.sourceCompositionUnsubscribe?.();
    this.sourceCompositionUnsubscribe = undefined;
    if (this.view) {
      this.invalidateVisualTableProof();
      this.view.dom.removeEventListener("compositionstart", this.handleCompositionStart);
      this.view.dom.removeEventListener("compositionend", this.handleCompositionEnd);
      this.view.destroy();
      this.view = undefined;
    }
    this.textArea?.remove();
    this.textArea = undefined;
    this.sourceKernel = undefined;
  }

  private readonly handleCompositionStart = (): void => {
    if (this.compositionPhase === "settling") {
      this.settleComposition(true);
      if (this.session.composing) return;
    }
    this.cancelCompositionQuietTimer();
    this.pendingCompositionConfirmation = undefined;
    this.compositionPhase = "active";
    this.menuCompositionCancellation = "idle";
    this.compositionID = undefined;
    this.session.startComposition();
  };

  private readonly handleCompositionEnd = (event: CompositionEvent): void => {
    if (this.compositionPhase !== "active") return;
    this.menuCompositionCancellation = this.menuCompositionCancellation === "requested" && event.data === ""
      ? "ended" : "idle";
    this.compositionPhase = "settling";
    this.scheduleCompositionSettlement();
  };

  private scheduleCompositionSettlement(): void {
    this.cancelCompositionQuietTimer();
    // prosemirror-view exposes `composing`, but deliberately does not expose
    // its pending DOM observer. A quiet window, reset by each accepted final
    // transaction, is the public seam that covers its microtask/20ms cleanup
    // without calling private domObserver APIs.
    this.compositionQuietTimer = this.ownerWindow.setTimeout(
      () => this.settleComposition(),
      COMPOSITION_QUIET_WINDOW_MS,
    );
  }

  private settleComposition(force = false): void {
    if (this.compositionPhase === "idle") return;
    if (!force && this.view?.composing) {
      this.scheduleCompositionSettlement();
      return;
    }
    this.cancelCompositionQuietTimer();
    const beforeState = this.session.state;
    const ended = this.menuCompositionCancellation === "ended"
      ? this.session.cancelComposition() : this.session.endComposition();
    if (!ended) {
      this.onChange(this.status, "status");
      this.resolveStabilityWaiters(false);
      return;
    }
    this.compositionPhase = "idle";
    this.menuCompositionCancellation = "idle";
    this.compositionID = undefined;
    this.headingEntry.canonicalized(beforeState, this.session.state, this.session.currentRaw);
    if (!force) this.settleInlineLinkSelection();
    this.view?.updateState(this.session.state);
    if (this.session.status.revision > this.publishedLogicalRevision) {
      this.publishedLogicalRevision = this.session.status.revision;
      this.onChange(this.status, "document");
    } else {
      // A canceled/no-op session still changes command eligibility once idle.
      this.onChange(this.status, "status");
    }
    this.resolveStabilityWaiters(true);
  }

  private notifyChange(kind: RuntimeChangeKind): void {
    if (kind === "document") {
      this.publishedLogicalRevision = this.session.status.revision;
    }
    this.onChange(this.status, kind);
  }

  private cancelCompositionQuietTimer(): void {
    if (this.compositionQuietTimer !== undefined) {
      this.ownerWindow.clearTimeout(this.compositionQuietTimer);
      this.compositionQuietTimer = undefined;
    }
  }

  private resolveStabilityWaiters(stable: boolean): void {
    for (const waiter of this.stabilityWaiters) {
      this.ownerWindow.clearTimeout(waiter.timer);
      waiter.resolve(stable);
    }
    this.stabilityWaiters.clear();
  }
}

const COMPOSITION_QUIET_WINDOW_MS = 24;
const COMPOSITION_STABILITY_TIMEOUT_MS = 120;

let anonymousRuntimeSearchIdentity = 0;

function captureSearchIdentity(
  identity: EditorRuntimeOptions["searchIdentity"],
): { readonly documentID: string; readonly epoch: number } {
  if (identity) return { documentID: identity.documentID, epoch: identity.epoch };
  anonymousRuntimeSearchIdentity += 1;
  return { documentID: `runtime-${anonymousRuntimeSearchIdentity}`, epoch: 0 };
}

function captureRuntimeSearchResult(
  result: SourceSearchResult,
  identity: { readonly documentID: string; readonly epoch: number },
  raw: string,
  contentVersion = 0,
): RuntimeSearchResult {
  return {
    ...result,
    runtimeBinding: {
      documentID: identity.documentID,
      revision: result.source.revision,
      epoch: identity.epoch,
      raw,
      contentVersion,
    },
  };
}

function ownsRuntimeSearchResult(
  result: SourceSearchResult,
  identity: { readonly documentID: string; readonly epoch: number },
  raw: string,
  contentVersion: number,
): boolean {
  const binding = (result as Partial<RuntimeSearchResult>).runtimeBinding;
  return binding !== undefined && binding.documentID === identity.documentID &&
    binding.epoch === identity.epoch && binding.revision === result.source.revision &&
    binding.raw === raw && binding.contentVersion === contentVersion;
}

// EOL-003: keep exact bytes independent of textarea's LF normalization.
class ReadOnlyEditorRuntime implements EditorRuntime {
  readonly mode = "read_only" as const;
  readonly sourceNavigation = true;
  readonly sourceReplacement = false;
  readonly sourceCompositionSettling = false;
  private readonly textArea: HTMLTextAreaElement;
  private linkContext?: ReturnType<typeof sourceDraftInlineContext>;
  get status(): EditorRuntimeStatus {
    return {
      dirty: false,
      canUndo: false,
      canRedo: false,
      draftDirty: false,
      hasUnresolvedIntent: false,
      unresolved: false,
      saveEligible: true,
    };
  }
  get directedSelection(): { selectionAnchor: number; selectionHead: number } {
    return {
      selectionAnchor: this.textArea.selectionStart,
      selectionHead: this.textArea.selectionEnd,
    };
  }
  readonly composing = false;
  private readonly searchIdentity: { readonly documentID: string; readonly epoch: number };

  applyImageDescriptors(_values: readonly ImageResourceDescriptor[]): void {}
  insertImage(_value: ManagedImageInsertion): boolean { return false; }
  rewriteManagedImages(_values: readonly ManagedImageRewrite[]): boolean { return false; }

  captureImageOwnership(): CanonicalImageOwnership {
    const imageURIs: string[] = [];
    const semanticCopy = this.text.replace(/\r(?!\n)/g, "\n");
    parseCanonicalSource(semanticCopy).doc.descendants(node => {
      if (node.type.name === "image" && typeof node.attrs.href === "string" && node.attrs.href) {
        imageURIs.push(node.attrs.href);
      }
    });
    return { raw: this.text, imageURIs };
  }

  constructor(
    parent: HTMLElement,
    private readonly text: string,
    options: EditorRuntimeOptions,
  ) {
    this.searchIdentity = captureSearchIdentity(options.searchIdentity);
    this.textArea = document.createElement("textarea");
    this.textArea.id = "editor";
    this.textArea.readOnly = true;
    this.textArea.setAttribute("aria-label", "Markdown source (read only: bare CR)");
    this.textArea.value = text;
    parent.append(this.textArea);
  }

  analyzeDocument(revision: number): DocumentAnalysis {
    return analyzeDocument({ raw: this.text, revision });
  }
  getText(): string { return this.text; }
  get searchText(): string { return this.text; }
  get outlineText(): string { return this.text; }

  search(query: string, revision: number, options: SearchOptions = {}): RuntimeSearchResult {
    return captureRuntimeSearchResult(
      searchSource({ raw: this.text, revision }, query, options),
      this.searchIdentity,
      this.text,
    );
  }
  navigateVisualSearch(_raw: string, _result: SourceSearchResult, _request: VisualSearchNavigation): SourceNavigationResult<VisualSearchLocation> {
    return { ok: false, message: "当前文档采用原文导航" };
  }
  replaceVisualSearch(_raw: string, _result: SourceSearchResult, _kind: "replace-one" | "replace-all", _replacement: string): SourceNavigationResult<{ changed: boolean; replacedCount: number }> {
    return { ok: false, message: "只读文档不能执行替换" };
  }
  insertTable(): boolean { return false; }
  requestTableInsertion(): boolean { return false; }
  availableVisualFormats(): VisualFormatCommand[] { return []; }
  applyVisualFormat(): boolean { return false; }
  availableVisualInsertions(): VisualInsertionCommand[] { return []; }
  applyVisualInsertion(): boolean { return false; }
  availableVisualTableCommands(): TableMenuCommand[] { return []; }
  applyVisualTableCommand(): boolean { return false; }
  get blockSourceOpen(): boolean { return false; }
  openBlockSource(): boolean { return false; }
  get sourcePreviewOpen(): boolean { return false; }
  toggleSourcePreview(): boolean { return false; }
  enterSourceMode(): boolean { return true; }
  ignoreUnresolvedIntent(): boolean { return false; }
  applySourceDraft(): boolean { return false; }
  cancelSourceDraft(): boolean { return false; }
  snapshotText(): SourceNavigationResult<string> { return { ok: true, value: this.text }; }
  get auxiliaryInputFocused(): boolean { return false; }
  get sourceTableDialogOpen(): boolean { return false; }
  prepareMenuCompositionCancellation(): boolean { return false; }
  whenCompositionStable(): Promise<boolean> { return Promise.resolve(true); }
  getSourceSelection(raw: string): SourceNavigationResult<DirectedSelection> {
    if (this.text !== raw) return { ok: false, message: "文档已变化，请等待查找刷新" };
    return readRawSelection(
      raw,
      this.textArea.value,
      this.textArea.selectionStart,
      this.textArea.selectionEnd,
      this.textArea.selectionDirection,
    );
  }
  selectSourceRange(raw: string, selection: DirectedSelection): SourceNavigationResult {
    if (this.text !== raw) return { ok: false, message: "文档已变化，请等待查找刷新" };
    const from = Math.min(selection.anchor, selection.head);
    const to = Math.max(selection.anchor, selection.head);
    const mapped = mapRawRangeToTextarea(raw, this.textArea.value, { from, to });
    if (!mapped.ok) return mapped;
    this.textArea.setSelectionRange(
      mapped.value.start,
      mapped.value.end,
      selection.anchor > selection.head ? "backward" : "forward",
    );
    revealTextareaOffset(this.textArea, mapped.value.start);
    return { ok: true, value: undefined };
  }
  applySourceReplacement(_plan: SourceReplacementPlan): SourceNavigationResult<never> {
    return { ok: false, message: "裸 CR 文档为只读，不能替换" };
  }
  markSaved(_text: string): void {}
  undo(): boolean { return false; }
  redo(): boolean { return false; }
  applyLinkEdit(
    _binding: LinkEditBinding,
    _attrs: LinkAttrs | null,
  ): SourceNavigationResult<never> {
    return { ok: false, message: "只读文档不能编辑链接" };
  }
  navigateRawRange(raw: string, selection: DirectedSelection): SourceNavigationResult {
    return this.selectSourceRange(raw, selection);
  }

  sourceLinkAtPoint(event: MouseEvent, target: Element): string | undefined {
    if (target !== this.textArea) return;
    const offset = textareaOffsetAtPoint(this.textArea, event.clientX, event.clientY);
    if (offset === undefined) return;
    // Match the textarea's normalized EOLs and keep the read-only raw intact.
    this.linkContext ??= sourceDraftInlineContext(this.textArea.value);
    return sourceLinkHref(this.linkContext, { anchor: offset, head: offset });
  }

  navigateLinkFragment(href: string): void {
    const heading = headingForFragment(this.analyzeDocument(0).headings, fragmentIDs(href));
    if (heading) this.navigateToHeading(this.text, heading);
  }

  navigateToHeading(raw: string, target: HeadingNavigationTarget): HeadingNavigationResult {
    if (this.text !== raw) return { ok: false, message: "文档已变化，请等待大纲刷新" };
    const analyzed = analyzeDocument({ raw, revision: 0 }).headings;
    if (!sameHeading(analyzed[target.index], target) || this.textArea.value !== textareaProjection(raw)) {
      return { ok: false, message: "原文与只读视图映射不一致，无法安全定位" };
    }
    const offset = rawOffsetToTextareaOffset(raw, target.start);
    if (offset === undefined || offset > this.textArea.value.length) {
      return { ok: false, message: "标题原文范围无效，无法定位" };
    }
    this.textArea.focus();
    this.textArea.setSelectionRange(offset, offset);
    revealTextareaOffset(this.textArea, offset);
    return { ok: true };
  }
  focus(): void { this.textArea.focus(); }
  destroy(): void { this.textArea.remove(); }
}

export function createEditorRuntime(
  parent: HTMLElement,
  text: string,
  onChange: RuntimeChangeListener,
  options: EditorRuntimeOptions = {},
): EditorRuntime {
  parent.replaceChildren();
  const endings = classifyLineEndings(text);
  if (endings === "bare_cr") return new ReadOnlyEditorRuntime(parent, text, options);
  return new SourceAuthorityEditorRuntime(parent, text, onChange, options);
}
