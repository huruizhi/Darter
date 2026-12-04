import type { Node as PMNode } from "prosemirror-model";
import { EditorState } from "prosemirror-state";
import { parse, schema } from "./source-document";
import { buildSourceLedger, sourceToVisual, visualToSource, type LedgerBlock, type SourceRange } from "./source-ledger";
import { isWellFormed } from "./source-replacement";
import type { DirectedSelection } from "./source-search";
import { escapeEditableText } from "./visual-replacement";

const inlineFormats = {
  formatBold: { mark: "strong", delimiter: "**" },
  formatItalic: { mark: "em", delimiter: "*" },
  formatStrike: { mark: "strike", delimiter: "~~" },
  formatInlineCode: { mark: "code", delimiter: "`" },
} as const;

export type SourceInlineFormat = keyof typeof inlineFormats;
export type SourceDraftInlineCommand = SourceInlineFormat | "removeLink";
export const sourceDraftInlineCommands: readonly SourceDraftInlineCommand[] = [
  ...Object.keys(inlineFormats) as SourceInlineFormat[], "removeLink",
];

export function isSourceDraftInlineCommand(command: string): command is SourceDraftInlineCommand {
  return command === "removeLink" || Object.hasOwn(inlineFormats, command);
}

export function sourceDraftInlineContext(raw: string) {
  if (!isWellFormed(raw) || /\r(?!\n)/.test(raw)) return;
  try {
    const parsed = parse(raw);
    if (parsed.issues.length) return;
    const built = buildSourceLedger(raw, parsed.doc, parsed.ranges, parsed.tokenEvidence);
    if (built.ok) return { raw, doc: parsed.doc, ledger: built.ledger };
  } catch {
    // A draft without a canonical projection has no safe inline target.
  }
}

export type SourceDraftInlineContext = NonNullable<ReturnType<typeof sourceDraftInlineContext>>;
export type SourceInlineMark = typeof inlineFormats[SourceInlineFormat]["mark"] | "link";
export type SourceDraftInlinePlan = { raw: string; selection: DirectedSelection };

function proveInlineDraft(
  before: SourceDraftInlineContext, block: LedgerBlock, raw: string, expected: PMNode, visualSelection: DirectedSelection,
): SourceDraftInlinePlan | undefined {
  const candidate = sourceDraftInlineContext(raw);
  if (!candidate || !candidate.doc.eq(expected) || candidate.ledger.blocks.length !== before.ledger.blocks.length) return;
  const delta = raw.length - before.raw.length;
  const editedIndex = before.ledger.blocks.indexOf(block);
  const sameRanges = before.ledger.blocks.every(({ range }, index) => {
    const next = candidate.ledger.blocks[index].range;
    return next.kind === range.kind && next.pos === range.pos && next.size === range.size &&
      next.start === range.start + (index > editedIndex ? delta : 0) &&
      next.end === range.end + (index >= editedIndex ? delta : 0);
  });
  if (!sameRanges) return;
  const selection = visualToSource(candidate.ledger, visualSelection.anchor, visualSelection.head, {
    collapsedAffinity: "right",
  });
  if (selection.ok) return { raw, selection: { anchor: selection.anchor, head: selection.head } };
}

function directed(selection: DirectedSelection, from: number, to: number): DirectedSelection {
  return selection.anchor <= selection.head ? { ...selection, anchor: from, head: to }
    : { ...selection, anchor: to, head: from };
}

type InlineMarkSource = {
  source: SourceRange;
  content: SourceRange;
};

export function sourceDraftInlineMarks(
  context: SourceDraftInlineContext, block: LedgerBlock, mark: SourceInlineMark,
): InlineMarkSource[] {
  if (mark === "link") {
    return context.ledger.links.filter(({ kind, source }) => kind === "inline" &&
      block.range.start <= source.from && source.to <= block.range.end)
      .map(({ source, labelMarkupSource }) => ({ source, content: labelMarkupSource }));
  }
  const openers: SourceRange[] = [];
  const marks: InlineMarkSource[] = [];
  for (const span of block.spans) {
    if (span.syntax === `${mark}-open`) {
      openers.push({ from: span.sourceStart, to: span.sourceEnd });
    } else if (span.syntax === `${mark}-close`) {
      const open = openers.pop();
      if (open) {
        marks.push({ source: { from: open.from, to: span.sourceEnd },
          content: { from: open.to, to: span.sourceStart } });
      }
    }
  }
  return marks.sort((a, b) => a.source.from - b.source.from);
}

function tableCellAt(doc: PMNode, pos: number): boolean {
  const $pos = doc.resolve(pos);
  for (let depth = $pos.depth; depth > 0; depth--) {
    const { type } = $pos.node(depth);
    if (type === schema.nodes.table_cell || type === schema.nodes.table_header) return true;
  }
  return false;
}

function projectedContent(block: LedgerBlock, { from, to }: SourceRange) {
  const visible = block.spans.filter(span => span.visualStart !== undefined && span.visualEnd !== undefined &&
    span.sourceStart < span.sourceEnd && from <= span.sourceStart && span.sourceEnd <= to);
  const first = visible[0];
  const last = visible.at(-1);
  if (first?.visualStart === undefined || last?.visualEnd === undefined) return;
  return { from: first.visualStart, to: last.visualEnd, rawFrom: first.sourceStart, rawTo: last.sourceEnd };
}

function unwrapMark(
  context: SourceDraftInlineContext, block: LedgerBlock, mark: SourceInlineMark, owner: InlineMarkSource,
  owners: readonly InlineMarkSource[], selection: DirectedSelection,
): SourceDraftInlinePlan | undefined {
  const { raw, doc, ledger } = context;
  const { source, content } = owner;
  if (block.spans.some(span => span.role === "protected" &&
      span.sourceStart < source.to && source.from < span.sourceEnd)) return;
  const projected = projectedContent(block, content);
  if (!projected) return;
  const { from, to, rawFrom, rawTo } = projected;
  const $from = doc.resolve(from);
  if (!$from.sameParent(doc.resolve(to)) || !$from.parent.isTextblock || $from.parent.type.spec.code) return;
  const clamp = (offset: number) => Math.min(rawTo, Math.max(rawFrom, offset));
  const selected = sourceToVisual(ledger, clamp(selection.anchor), clamp(selection.head));
  if (!selected.ok || selected.anchor < from || selected.anchor > to || selected.head < from || selected.head > to) return;
  const markType = schema.marks[mark];
  const transaction = EditorState.create({ doc }).tr.removeMark(from, to, markType);
  if (!transaction.docChanged) return;
  // PM collapses repeated marks of the same type. The inner source owner
  // still carries its mark after removing the outer delimiters.
  for (const nested of owners) {
    if (nested.source.from < content.from || nested.source.to > content.to) continue;
    const inner = projectedContent(block, nested.content);
    if (inner) transaction.addMark(inner.from, inner.to, markType.create());
  }
  const payload = mark === "code" ? raw.slice(rawFrom, rawTo) : raw.slice(content.from, content.to);
  const prefix = raw.slice(0, source.from);
  const suffix = raw.slice(source.to);
  const plan = proveInlineDraft(context, block, prefix + payload + suffix, transaction.doc, selected);
  if (plan || mark !== "code" || /[\r\n]/.test(payload)) return plan;
  // Literal code punctuation can become Markdown when exposed. Preserve its
  // visible text with Markdown escapes only when removal alone changes it.
  const text = doc.textBetween(from, to);
  return proveInlineDraft(context, block, prefix + escapeEditableText(text) + suffix, transaction.doc, selected);
}

function codeMarkup(text: string, tableCell: boolean): string {
  const runs = new Set(Array.from(text.matchAll(/`+/g), match => match[0].length));
  let width = 1;
  while (runs.has(width)) width++;
  const delimiter = "`".repeat(width);
  const padding = /^`|`$/.test(text) || (text.startsWith(" ") && text.endsWith(" ")) ? " " : "";
  const payload = tableCell ? text.replaceAll("|", "\\|") : text;
  return delimiter + padding + payload + padding + delimiter;
}

export function planSourceDraftInline(
  context: SourceDraftInlineContext | undefined, selection: DirectedSelection, command: SourceDraftInlineCommand,
): SourceDraftInlinePlan | undefined {
  if (!context) return;
  const { raw, doc, ledger } = context;
  const from = Math.min(selection.anchor, selection.head);
  const to = Math.max(selection.anchor, selection.head);
  if (!Number.isSafeInteger(from) || !Number.isSafeInteger(to) || from < 0 || to > raw.length) return;
  const block = ledger.blocks.find(({ range }) => range.start <= from && to <= range.end);
  if (!block) return;
  const mark = command === "removeLink" ? "link" : inlineFormats[command].mark;
  const owners = sourceDraftInlineMarks(context, block, mark);
  const owner = owners.find(({ source }) => from === to ? source.from < from && from < source.to
    : source.from <= from && to <= source.to);
  if (owner) return unwrapMark(context, block, mark, owner, owners, selection);
  if (from === to || command === "removeLink") return;
  const spelling = raw.slice(from, to);
  if (!spelling.trim() || /[\r\n]/.test(spelling) ||
      block.spans.some(span => span.sourceStart < to && from < span.sourceEnd &&
        span.role !== "text" && span.role !== "link-label")) return;
  const mapped = sourceToVisual(ledger, from, to);
  if (!mapped.ok || mapped.anchor >= mapped.head) return;
  const $from = doc.resolve(mapped.anchor);
  if (!$from.sameParent(doc.resolve(mapped.head)) || !$from.parent.isTextblock || $from.parent.type.spec.code ||
      !$from.parent.type.allowsMarkType(schema.marks[mark])) return;
  const transaction = EditorState.create({ doc }).tr.addMark(mapped.anchor, mapped.head, schema.marks[mark].create());
  if (!transaction.docChanged) return;
  const delimiter = inlineFormats[command].delimiter;
  const markup = mark === "code" ? codeMarkup(doc.textBetween(mapped.anchor, mapped.head), tableCellAt(doc, mapped.anchor))
    : delimiter + spelling + delimiter;
  const candidate = raw.slice(0, from) + markup + raw.slice(to);
  return proveInlineDraft(context, block, candidate, transaction.doc,
    directed(selection, mapped.anchor, mapped.head));
}
