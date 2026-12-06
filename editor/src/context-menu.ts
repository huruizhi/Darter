import type { ResolvedPos } from "prosemirror-model";
import { Selection, TextSelection } from "prosemirror-state";
import type { EditorView } from "prosemirror-view";
import { isMarkActive } from "./inline-formatting";
import { sourceToVisual } from "./source-ledger";
import { sourceDraftInlineMarks, type SourceDraftInlineContext } from "./source-draft-inline";
import { sourceLinkAtSelection } from "./source-draft-link";
import type { DirectedSelection } from "./source-search";
import { textareaOffsetAtPoint } from "./textarea-visibility";

const inlineMarks = [["bold", "strong"], ["italic", "em"], ["strike", "strike"], ["code", "code"]] as const;
type InlineMark = typeof inlineMarks[number][0];

export type ContextMenuDetails = {
  activeInlineMarks: InlineMark[];
  headingLevel: number;
  inBlockquote: boolean;
  inCodeBlock: boolean;
  taskListActive: boolean;
  linkHref?: string;
  canOpenBlockSource: boolean;
};

function blockDetails(position?: ResolvedPos) {
  let inBlockquote = false;
  let taskListActive = false;
  if (position) for (let depth = position.depth; depth > 0; depth--) {
    const node = position.node(depth);
    inBlockquote ||= node.type.name === "blockquote";
    taskListActive ||= node.type.name === "list_item" && node.attrs.task === true;
  }
  const parent = position?.parent;
  return {
    headingLevel: parent?.type.name === "heading" ? Number(parent.attrs.level) : 0,
    inBlockquote,
    inCodeBlock: parent?.type.name === "code_block",
    taskListActive,
  };
}

export function prepareVisualContextSelection(view: EditorView, event: MouseEvent): void {
  if (!view.hasFocus()) view.focus();
  const hit = view.posAtCoords({ left: event.clientX, top: event.clientY });
  if (!hit) return;
  const { selection, doc } = view.state;
  const live = view.dom.ownerDocument.getSelection();
  let existing = selection;
  if (selection instanceof TextSelection && live?.anchorNode && live.focusNode &&
      view.dom.contains(live.anchorNode) && view.dom.contains(live.focusNode)) {
    const anchor = doc.resolve(view.posAtDOM(live.anchorNode, live.anchorOffset));
    const head = doc.resolve(view.posAtDOM(live.focusNode, live.focusOffset));
    if (anchor.parent.inlineContent && head.parent.inlineContent) existing = new TextSelection(anchor, head);
  }
  const position = doc.resolve(hit.pos);
  const next = !existing.empty && hit.pos >= existing.from && hit.pos <= existing.to ? existing :
    position.parent.inlineContent ? new TextSelection(position) :
    Selection.findFrom(position, 1, true) ?? Selection.findFrom(position, -1, true);
  if (next && !next.eq(selection)) view.dispatch(view.state.tr.setSelection(next).setMeta("addToHistory", false));
}

export function prepareSourceContextSelection(area: HTMLTextAreaElement, event: MouseEvent): number | undefined {
  if (area.ownerDocument.activeElement !== area) area.focus({ preventScroll: true });
  const offset = textareaOffsetAtPoint(area, event.clientX, event.clientY);
  if (offset === undefined) return;
  const { selectionStart, selectionEnd } = area;
  if (selectionStart === selectionEnd || offset < selectionStart || offset > selectionEnd) {
    area.setSelectionRange(offset, offset);
  }
  return offset;
}

export function visualContextDetails(view: EditorView, target: Element, canOpenBlockSource: boolean): ContextMenuDetails {
  const { state } = view;
  const link = target.closest("a[href]");
  const active = state.storedMarks ?? state.selection.$head.marks();
  const linkHref = (link && view.dom.contains(link) ? link.getAttribute("href") : undefined) ??
    active.find(mark => mark.type === state.schema.marks.link)?.attrs.href;
  return {
    ...blockDetails(state.selection.$head),
    activeInlineMarks: inlineMarks.filter(([, mark]) => isMarkActive(state, state.schema.marks[mark])).map(([name]) => name),
    linkHref,
    canOpenBlockSource,
  };
}

export function sourceContextDetails(context: SourceDraftInlineContext | undefined, selection: DirectedSelection,
  hitSelection = selection): ContextMenuDetails {
  const activeInlineMarks: InlineMark[] = [];
  let details = blockDetails();
  if (context) {
    const { ledger, doc } = context;
    const mapped = sourceToVisual(ledger, selection.head, selection.head, { snap: "nearest" });
    if (mapped.ok) details = blockDetails(doc.resolve(mapped.head));
    const from = Math.min(selection.anchor, selection.head);
    const to = Math.max(selection.anchor, selection.head);
    for (const block of ledger.blocks) {
      if (to < block.range.start) break;
      if (block.range.end <= from) continue;
      if (block.range.kind === "code_block") details.inCodeBlock = true;
      for (const [name, mark] of inlineMarks) {
        if (activeInlineMarks.includes(name)) continue;
        if (sourceDraftInlineMarks(context, block, mark).some(({ content }) => from === to
          ? content.from <= from && from <= content.to : content.from < to && from < content.to)) activeInlineMarks.push(name);
      }
    }
  }
  return { ...details, activeInlineMarks, canOpenBlockSource: false,
    linkHref: sourceLinkAtSelection(context, hitSelection)?.href ?? sourceLinkAtSelection(context, selection)?.href };
}
