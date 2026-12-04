import type { Node as PMNode } from "prosemirror-model";
import { EditorState } from "prosemirror-state";
import { gfmAutolinks } from "./gfm-autolinks";
import { applyNativePatches, type NativePatch } from "./native-source-edit";
import { parse, schema } from "./source-document";
import { buildSourceLedger, sourceToVisual, visualToSource, type LedgerBlock, type SourceLinkOwner, type SourceRange } from "./source-ledger";
import { rawOffsetToTextareaOffset } from "./source-navigation";
import { isWellFormed } from "./source-replacement";
import type { DirectedSelection } from "./source-search";
import { escapeEditableText, renderAutolinkLabel } from "./visual-replacement";

const inlineFormats = {
  formatBold: { mark: "strong", delimiter: "**" },
  formatItalic: { mark: "em", delimiter: "*" },
  formatStrike: { mark: "strike", delimiter: "~~" },
  formatInlineCode: { mark: "code", delimiter: "`" },
} as const;

export type SourceInlineFormat = keyof typeof inlineFormats;
export type SourceDraftInlineCommand = SourceInlineFormat | "removeLink" | "formatClearInline";
export const sourceDraftInlineCommands: readonly SourceDraftInlineCommand[] = [
  ...Object.keys(inlineFormats) as SourceInlineFormat[], "removeLink", "formatClearInline",
];

export function isSourceDraftInlineCommand(command: string): command is SourceDraftInlineCommand {
  return sourceDraftInlineCommands.some(candidate => candidate === command);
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
export const clearableInlineMarks: readonly SourceInlineMark[] = ["strong", "em", "strike", "code", "link"];
export type SourceDraftInlinePlan = { raw: string; selection: DirectedSelection };

function proveInlineDraft(
  before: SourceDraftInlineContext, patch: NativePatch, expected: PMNode, visualSelection: DirectedSelection,
): SourceDraftInlinePlan | undefined {
  const candidate = proveInlineCandidate(before, expected, [patch]);
  if (!candidate) return;
  const selection = visualToSource(candidate.ledger, visualSelection.anchor, visualSelection.head, {
    collapsedAffinity: "right",
  });
  if (selection.ok) return { raw: candidate.raw, selection: { anchor: selection.anchor, head: selection.head } };
}

function directed(selection: DirectedSelection, from: number, to: number): DirectedSelection {
  return selection.anchor <= selection.head ? { ...selection, anchor: from, head: to }
    : { ...selection, anchor: to, head: from };
}

type InlineMarkSource = {
  source: SourceRange;
  content: SourceRange;
  link?: SourceLinkOwner;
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
  const patch = { ...source, insert: payload };
  const plan = proveInlineDraft(context, patch, transaction.doc, selected);
  if (plan || mark !== "code" || /[\r\n]/.test(payload)) return plan;
  // Literal code punctuation can become Markdown when exposed. Preserve its
  // visible text with Markdown escapes only when removal alone changes it.
  const text = doc.textBetween(from, to);
  return proveInlineDraft(context, { ...patch, insert: escapeEditableText(text) }, transaction.doc, selected);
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

function overlaps(range: SourceRange, from: number, to: number): boolean {
  return range.from < to && from < range.to;
}

function clearInlineOwners(
  context: SourceDraftInlineContext, blocks: readonly LedgerBlock[], mode: "draft" | "visual",
) {
  return blocks.flatMap(block => clearableInlineMarks.flatMap(mark => {
    const owners: InlineMarkSource[] = mark === "link" && mode === "visual" ? context.ledger.links.filter(({ source }) =>
      block.range.start <= source.from && source.to <= block.range.end)
      .map(link => ({ source: link.source, content: link.labelMarkupSource, link }))
      : sourceDraftInlineMarks(context, block, mark);
    return owners.flatMap(owner => {
      const projection = projectedContent(block, owner.content);
      if (!projection) return [];
      const label = mark === "code" ? { from: projection.rawFrom, to: projection.rawTo } : owner.content;
      return [{ source: owner.source, link: owner.link, label, mark, projection }];
    });
  }));
}

function proveInlineCandidate(
  before: SourceDraftInlineContext, expected: PMNode, patches: readonly NativePatch[],
): SourceDraftInlineContext | undefined {
  if (!patches.length) return;
  // At a shared start, replace old bytes before inserting a split delimiter.
  const ordered = [...patches].sort((a, b) => a.from - b.from || a.to - b.to);
  if (ordered.some((patch, index) => index > 0 && ordered[index - 1].to > patch.from)) return;
  let delta = 0;
  let patchIndex = 0;
  const candidate = sourceDraftInlineContext(applyNativePatches(before.raw, [...ordered].reverse()));
  if (!candidate || !candidate.doc.eq(expected) || before.ledger.blocks.length !== candidate.ledger.blocks.length) return;
  const rangesMatch = before.ledger.blocks.every(({ range }, index) => {
    const start = range.start + delta;
    while (patchIndex < ordered.length && ordered[patchIndex].from < range.end) {
      const patch = ordered[patchIndex++];
      if (patch.from < range.start || patch.to > range.end) return false;
      delta += patch.insert.length - (patch.to - patch.from);
    }
    const next = candidate.ledger.blocks[index].range;
    return next.kind === range.kind && next.pos === range.pos && next.size === range.size &&
      next.start === start && next.end === range.end + delta;
  });
  if (rangesMatch && patchIndex === ordered.length) return candidate;
}

function codeTextEscapes(raw: string, { from, to }: SourceRange): NativePatch[] {
  const patches: NativePatch[] = [];
  let offset = from;
  for (const char of raw.slice(from, to)) {
    const insert = escapeEditableText(char);
    if (insert !== char) patches.push({ from: offset, to: offset + char.length, insert });
    offset += char.length;
  }
  return patches;
}

function exposedLinkEscapes(raw: string, { from, to }: SourceRange): NativePatch[] {
  const label = raw.slice(from, to);
  return gfmAutolinks(label).map(link => {
    const text = label.slice(link.from, link.to);
    const delimiter = /^www\./i.test(text) ? 3 : text.indexOf(text.includes(":") ? ":" : "@");
    const offset = from + link.from + delimiter;
    return { from: offset, to: offset + 1, insert: "\\" + raw[offset] };
  });
}

export function planVisualClearInline(
  context: SourceDraftInlineContext, selection: DirectedSelection, expected: PMNode,
): { raw: string; patches: NativePatch[] } | undefined {
  const { raw, ledger } = context;
  const from = Math.min(selection.anchor, selection.head);
  const to = Math.max(selection.anchor, selection.head);
  const mapped = visualToSource(ledger, from, to);
  if (from === to || !mapped.ok || ledger.spans.some(span => span.role === "protected" &&
      overlaps({ from: mapped.anchor, to: mapped.head }, span.sourceStart, span.sourceEnd))) return;
  const owners = clearInlineOwners(context, ledger.blocks.filter(({ range }) =>
    range.pos < to && from < range.pos + range.size), "visual")
    .filter(({ projection }) => overlaps(projection, from, to)).sort((a, b) => a.source.from - b.source.from);
  // The first candidate keeps the original syntax around both edges.
  // The second permits the minimal spelling changes needed to prove a split.
  for (const adjustSyntax of [false, true]) {
    const patches: NativePatch[] = [];
    const closing: string[] = [];
    const opening: string[] = [];
    for (const { mark, source, label, projection, link } of owners) {
      const keepLeft = projection.from < from;
      const keepRight = projection.to > to;
      const cleared = { from: keepLeft ? mapped.anchor : label.from, to: keepRight ? mapped.head : label.to };
      if (link?.kind === "autolink" && (keepLeft || keepRight)) {
        const left = keepLeft ? renderAutolinkLabel(raw, link, raw.slice(label.from, mapped.anchor)) : "";
        const right = keepRight ? renderAutolinkLabel(raw, link, raw.slice(mapped.head, label.to)) : "";
        patches.push({ ...source, insert: left + escapeEditableText(raw.slice(cleared.from, cleared.to)) + right });
        continue;
      }
      const originalOpen = raw.slice(source.from, label.from);
      const originalClose = raw.slice(label.to, source.to);
      const open = adjustSyntax && mark !== "link" ? originalOpen.replaceAll("_", "*") : originalOpen;
      let close = adjustSyntax && mark !== "link" ? originalClose.replaceAll("_", "*") : originalClose;
      if (adjustSyntax && link?.kind === "reference" && (originalClose === "]" || originalClose === "][]")) {
        // A shortcut/collapsed reference derives its key from the original
        // label. Retain that key explicitly after splitting its visible text.
        close = `][${raw.slice(label.from, label.to)}]`;
      }
      if (!keepLeft || open !== originalOpen) patches.push({ from: source.from, to: label.from, insert: keepLeft ? open : "" });
      if (!keepRight || close !== originalClose) patches.push({ from: label.to, to: source.to, insert: keepRight ? close : "" });
      if (keepLeft) closing.unshift(close);
      if (keepRight) opening.push(open);
      if (mark === "code" && adjustSyntax) patches.push(...codeTextEscapes(raw, cleared));
      if (mark === "link" && adjustSyntax) patches.push(...exposedLinkEscapes(raw, cleared));
    }
    if (closing.length) patches.push({ from: mapped.anchor, to: mapped.anchor, insert: closing.join("") });
    if (opening.length) patches.push({ from: mapped.head, to: mapped.head, insert: opening.join("") });
    const candidate = proveInlineCandidate(context, expected, patches);
    if (candidate) return { raw: candidate.raw, patches };
  }
}

function mapClearedOffset(offset: number, patches: readonly NativePatch[]): number {
  let delta = 0;
  for (const { from, to, insert } of patches) {
    if (offset <= from) break;
    if (offset < to) return from + delta;
    delta += insert.length - (to - from);
  }
  return offset + delta;
}

function planSourceDraftClear(
  context: SourceDraftInlineContext, selection: DirectedSelection, from: number, to: number,
): SourceDraftInlinePlan | undefined {
  const { raw, doc, ledger } = context;
  if (rawOffsetToTextareaOffset(raw, from) === undefined || rawOffsetToTextareaOffset(raw, to) === undefined) return;
  const selected = (range: SourceRange) => from === to ? range.from < from && from < range.to : overlaps(range, from, to);
  const blocks = ledger.blocks.filter(({ range }) => selected({ from: range.start, to: range.end }));
  if (blocks.some(block => block.range.kind === "code_block" || block.spans.some(span =>
      (span.role === "protected" || /^(fence-|indented-code-|code-(?:literal|line-ending|trailing-eol)$)/.test(span.syntax)) &&
      selected({ from: span.sourceStart, to: span.sourceEnd })))) return;
  const owners = clearInlineOwners(context, blocks, "draft");
  const touched = owners.filter(({ source }) => selected(source));
  if (!touched.length || touched.some(({ source }) => ledger.spans.some(span => span.role === "protected" &&
      overlaps(source, span.sourceStart, span.sourceEnd)))) return;
  const transaction = EditorState.create({ doc }).tr;
  const patches: NativePatch[] = [];
  const codeEscapes: NativePatch[] = [];
  const linkEscapes: NativePatch[] = [];
  for (const { source, label, mark, projection } of touched) {
    transaction.removeMark(projection.from, projection.to, schema.marks[mark]);
    patches.push({ from: source.from, to: label.from, insert: "" }, { from: label.to, to: source.to, insert: "" });
    if (mark === "code") codeEscapes.push(...codeTextEscapes(raw, label));
    if (mark === "link") linkEscapes.push(...exposedLinkEscapes(raw, label));
  }
  // An unselected nested owner can carry the same PM mark as a removed wrapper.
  for (const owner of owners) {
    if (!touched.includes(owner) && owner.mark !== "link" && touched.some(({ mark, projection }) =>
        mark === owner.mark && overlaps(projection, owner.projection.from, owner.projection.to))) {
      transaction.addMark(owner.projection.from, owner.projection.to, schema.marks[owner.mark].create());
    }
  }
  const candidates = [patches];
  if (codeEscapes.length) candidates.push([...patches, ...codeEscapes]);
  if (linkEscapes.length) candidates.push([...patches, ...codeEscapes, ...linkEscapes]);
  for (const edits of candidates) {
    const candidate = proveInlineCandidate(context, transaction.doc, edits);
    if (!candidate) continue;
    const ordered = [...edits].sort((a, b) => a.from - b.from);
    const anchor = mapClearedOffset(selection.anchor, ordered);
    const head = mapClearedOffset(selection.head, ordered);
    if (rawOffsetToTextareaOffset(candidate.raw, anchor) !== undefined &&
        rawOffsetToTextareaOffset(candidate.raw, head) !== undefined) return { raw: candidate.raw, selection: { anchor, head } };
  }
}

export function planSourceDraftInline(
  context: SourceDraftInlineContext | undefined, selection: DirectedSelection, command: SourceDraftInlineCommand,
): SourceDraftInlinePlan | undefined {
  if (!context) return;
  const { raw, doc, ledger } = context;
  const from = Math.min(selection.anchor, selection.head);
  const to = Math.max(selection.anchor, selection.head);
  if (!Number.isSafeInteger(from) || !Number.isSafeInteger(to) || from < 0 || to > raw.length) return;
  if (command === "formatClearInline") return planSourceDraftClear(context, selection, from, to);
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
  return proveInlineDraft(context, { from, to, insert: markup }, transaction.doc,
    directed(selection, mapped.anchor, mapped.head));
}
