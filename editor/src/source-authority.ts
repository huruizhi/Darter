import { Fragment, Node as PMNode, Slice } from 'prosemirror-model';
import { EditorState, NodeSelection, Selection, TextSelection, Transaction } from 'prosemirror-state';
import { nextFootnoteLabel, normalizeMarkdownLink, parse, schema, type Issue, type Range } from "./source-document";
import { sourceDraftLinkContext, sourceDraftLinkPlan } from "./source-draft-link";
import { destinationToken, planOwnedLinkPatches } from "./source-link-patches";
import { clearableInlineMarks, planVisualClearInline } from "./source-draft-inline";
import {
  buildSourceLedger,
  sourceToVisual,
  visualToSource,
  type LedgerSpan,
  type SourceLinkOwner,
  type SourceLedger,
  type SourceRange,
} from "./source-ledger";
import { applyNativePatches, planNativeTransaction, taskShortcutSourceRange, type NativePatch, type NativePlan, type NativeAnchor } from "./source-transaction";
import { eolForLine, mapRawOffset, RejectedNativeEdit, topLevelBlockContentEnd, type NativePlacement } from './native-source-edit';
import { createInkoraProjectionState, type EditorStateOptions } from "./editor-session";
import { listGapProjection, sameListContent } from "./list-gap-projection";
import { isWellFormed } from "./source-replacement";
import type { VisualTextEdit } from "./visual-search";
import { escapeEditableText, planVisualReplacementPatch, renderAutolinkLabel } from "./visual-replacement";
import { tableCommandAlignment, type TableCommandMeta } from "./table-commands";
import { referenceDefinitions, type EffectiveReferences } from "./reference-context";
import { imageDestinationSources } from "./source-token-provenance";
import { planBlockMathInsertion, type BlockMathSource } from "./block-math-source";
import { horizontalRuleCandidates } from "./horizontal-rule-source";
import { DEFAULT_MERMAID_SOURCE } from "./mermaid-preview";
import { planTableFormatting } from "./table-source-format";
import { headingStepMeta, rememberTaskPairClosure, rememberTaskShortcutUndo, taskShortcutInput, taskShortcutInputMeta, taskShortcutUndo, taskShortcutUndoMeta } from "./block-editing";
import { isHeadingStepCommand } from "./bridge";
import { sourceDraftBlockFormatTarget, type SourceBlockFormatPlan } from "./source-draft-block-format";
import { canExpandLink, containsLinkPosition, proveExpandedLink, type ExpandedLink } from './inline-link-entry';

export type Affinity = 'left' | 'right';
export type RawSelection = { anchor: number; head: number; affinity: Affinity };
export type ProjectionAnchor = { visual: number; raw: number; reason: string };
type CompositionHeadingOwner = {
  raw: string; doc: PMNode; version: number; epoch: number; composition: number;
  pos: number; rawFrom: number; bodyFrom: number; bodyTo: number; prefix: string;
};
export type ProjectionAudit = {
  kind: 'exact' | 'anchored';
  compositionOwner?: CompositionHeadingOwner;
  expandedLink?: ExpandedLink;
  tableEscapeCaret?: number;
  reason: string;
  anchors: ProjectionAnchor[];
  provenance: string[];
};
export type SourceDraft = { raw: string; selection: RawSelection };
export type ManagedImageInsertion = {
  assetID?: string;
  uri: string;
  alt: string;
  title: string | null;
};

function canonicalImageURIs(doc: PMNode): string[] {
  const imageURIs: string[] = [];
  doc.descendants(node => {
    if (node.type.name === 'image' && typeof node.attrs.href === 'string' && node.attrs.href) {
      imageURIs.push(node.attrs.href);
    }
  });
  return imageURIs;
}

export function confirmedSavedImageOwners(raw: string): string[] | undefined {
  const parsed = parse(raw);
  return parsed.issues.length ? undefined : canonicalImageURIs(parsed.doc);
}
export type ManagedImageRewrite = { assetID: string; from: string; to: string };
export type CanonicalImageOwnership = {
  readonly raw: string;
  readonly imageURIs: readonly string[];
};

type Snapshot = {
  raw: string;
  pendingMathFence: number | undefined;
  state: EditorState;
  rawSelection: RawSelection;
  projection: ProjectionAudit;
  issues: Issue[];
  managedImageOwners: Map<string, string>;
  sourceCommit: SourceCommit | null;
};

type SourceCommit = {
  // Content-state provenance, not a mode flag. The immutable document and raw
  // travel together in history; a new epoch cannot reuse the author's receipt.
  readonly raw: string;
  readonly doc: PMNode;
  readonly epoch: number;
};

type CompositionGroup = {
  id: unknown;
  before: Snapshot;
  past: Snapshot[];
  future: Snapshot[];
  diagnostic: string;
  unresolvedIntent: SourceAuthoritySession['unresolvedIntent'];
  continuesTableEscape?: boolean;
};

type ProjectionContext = {
  ledger: SourceLedger;
  ranges: Range[];
  parsedDoc: PMNode;
};

type SourceEditProof = {
  readonly state: EditorState;
  readonly version: number;
  readonly selection: RawSelection;
  readonly trial: SourceAuthoritySession;
  readonly footnote?: { referencePos: number; definitionPos: number; bodyStart: number };
};

function semanticWhitespaceShadow(raw: string): {
  shadow: string;
  shadowToRaw: number[];
  removed: Array<{ start: number; end: number }>;
} {
  let shadow = '';
  const shadowToRaw = [0];
  const removed: Array<{ start: number; end: number }> = [];
  for (let index = 0; index < raw.length; index++) {
    const singleBeforeEol = raw[index] === ' '
      && raw[index - 1] !== ' '
      && (raw[index + 1] === '\n' || (raw[index + 1] === '\r' && raw[index + 2] === '\n'));
    if (singleBeforeEol) {
      removed.push({ start: index, end: index + 1 });
      continue;
    }
    shadow += raw[index];
    shadowToRaw.push(index + 1);
  }
  return { shadow, shadowToRaw, removed };
}

function baseLedger(raw: string, parsed: ReturnType<typeof parse>): SourceLedger {
  const direct = buildSourceLedger(raw, parsed.doc, parsed.ranges, parsed.tokenEvidence);
  if (direct.ok) return direct.ledger;
  const shadow = semanticWhitespaceShadow(raw);
  if (!shadow.removed.length) throw Error(`投影账本失败：${direct.reason}`);
  const shadowParsed = parse(shadow.shadow, undefined, parsed.tokenEvidence.inheritedReferences);
  if (!shadowParsed.doc.eq(parsed.doc)) throw Error(`投影账本失败：${direct.reason}`);
  const fallback = buildSourceLedger(shadow.shadow, shadowParsed.doc, shadowParsed.ranges, shadowParsed.tokenEvidence);
  if (!fallback.ok) throw Error(`投影账本失败：${fallback.reason}`);
  const translated = fallback.ledger.spans.map(span => ({
    ...span,
    sourceStart: shadow.shadowToRaw[span.sourceStart] ?? raw.length,
    sourceEnd: shadow.shadowToRaw[span.sourceEnd] ?? raw.length,
  }));
  const removed: LedgerSpan[] = shadow.removed.map(range => ({
    sourceStart: range.start,
    sourceEnd: range.end,
    role: 'gap',
    syntax: 'legal-single-trailing-space',
    visible: false,
    detail: 'CommonMark 语义隐藏；字节仍由当前原文权威持有',
  }));
  const translateRange = (range: SourceRange): SourceRange => ({
    from: shadow.shadowToRaw[range.from] ?? raw.length,
    to: shadow.shadowToRaw[range.to] ?? raw.length,
  });
  return {
    ...fallback.ledger,
    sourceLength: raw.length,
    spans: [...translated, ...removed],
    blocks: fallback.ledger.blocks.map((block, index) => ({
      ...block,
      range: parsed.ranges[index] ?? block.range,
      spans: block.spans.map(span => translated[fallback.ledger.spans.indexOf(span)] ?? span),
    })),
    links: fallback.ledger.links.map(link => ({
      ...link,
      source: translateRange(link.source),
      labelSource: translateRange(link.labelSource),
      labelMarkupSource: translateRange(link.labelMarkupSource),
      hrefSource: link.hrefSource ? translateRange(link.hrefSource) : undefined,
      titleSource: link.titleSource ? translateRange(link.titleSource) : undefined,
      titleSeparatorSource: link.titleSeparatorSource
        ? translateRange(link.titleSeparatorSource)
        : undefined,
      trailingSource: link.trailingSource ? translateRange(link.trailingSource) : undefined,
      definition: link.definition ? {
        source: translateRange(link.definition.source),
        hrefSource: translateRange(link.definition.hrefSource),
        destinationSource: link.definition.destinationSource
          ? translateRange(link.definition.destinationSource) : undefined,
        titleSource: link.definition.titleSource
          ? translateRange(link.definition.titleSource)
          : undefined,
        titleSeparatorSource: link.definition.titleSeparatorSource
          ? translateRange(link.definition.titleSeparatorSource)
          : undefined,
      } : undefined,
    })),
    diagnostics: [...fallback.ledger.diagnostics, {
      code: 'legal_single_trailing_space_projection',
      message: '以显式 shadow→raw 边界表审计 CommonMark 隐藏的单尾随空格',
    }],
  };
}

/** Preserve source-identical paragraphs with hidden edge spaces or an uncompleted bullet. */
function literalParagraphProjection(raw: string, parsed: ReturnType<typeof parse>, doc: PMNode): ProjectionContext | null {
  if (parsed.issues.length) return null;
  const emptyTail = doc.childCount === parsed.doc.childCount + 1 &&
    doc.lastChild?.type.name === 'paragraph' && doc.lastChild.content.size === 0 && /(?:\r?\n){2}$/.test(raw);
  if (parsed.doc.childCount !== doc.childCount && !emptyTail) return null;
  const firstLineStart = raw.startsWith('\uFEFF') ? 1 : 0;
  const firstEol = /\r\n|\n/.exec(raw);
  const ranges = parsed.ranges.length ? [...parsed.ranges] :
    /^ *(?:\r?\n[ \r\n]*)?$/.test(raw.slice(firstLineStart))
      ? [{ start: firstLineStart, end: firstEol?.index ?? raw.length,
        pos: 0, size: parsed.doc.firstChild!.nodeSize, kind: 'paragraph' }] : [];
  if (emptyTail) ranges.push({ start: raw.length, end: raw.length,
    pos: parsed.doc.content.size, size: 2, kind: 'paragraph' });
  if (ranges.length !== doc.childCount) return null;
  let pendingBullets = 0;
  const changed: Array<{ from: number; to: number; pos: number; text: string }> = [];
  const positions: number[] = [];
  let pos = 0;
  for (let index = 0; index < doc.childCount; index++) {
    const after = doc.child(index), range = ranges[index];
    positions.push(pos);
    if (index === parsed.doc.childCount) { pos += after.nodeSize; continue; }
    const before = parsed.doc.child(index);
    if (!before.eq(after)) {
      const pendingBullet = before.type.name === 'bullet_list' && before.childCount === 1 &&
        before.firstChild?.type.name === 'list_item' && before.firstChild.childCount === 1 &&
        before.firstChild.firstChild?.type.name === 'paragraph' && before.firstChild.firstChild.content.size === 0 &&
        after.type.name === 'paragraph' && /^[+*-]$/.test(after.textContent) && before.attrs.bullet === after.textContent;
      if (pendingBullet) pendingBullets++;
      if (after.type.name !== 'paragraph' || after.childCount !== 1 || !after.firstChild?.isText || after.firstChild.marks.length ||
          (!pendingBullet && (before.type.name !== 'paragraph' || before.childCount > 1 ||
          (before.firstChild && (!before.firstChild.isText || before.firstChild.marks.length))))) return null;
      const text = after.textContent;
      const literalEnd = pendingBullet ? range.start + text.length : range.end;
      if (raw.slice(range.start, literalEnd) !== text ||
          (pendingBullet && !/^(?:\r?\n)*$/.test(raw.slice(literalEnd, range.end))) || (!pendingBullet &&
          (text.replace(/^ +| +$/g, '') !== before.textContent || !/^ | $/.test(text)))) return null;
      changed.push({ from: range.start, to: literalEnd, pos, text });
    }
    pos += after.nodeSize;
  }
  if (!changed.length || (emptyTail && !pendingBullets)) return null;
  const base = baseLedger(raw, parsed);
  const shift = (visual: number) => {
    const index = ranges.findIndex(range => visual >= range.pos && visual < range.pos + range.size);
    return index < 0 ? visual + doc.content.size - parsed.doc.content.size : visual + positions[index] - ranges[index].pos;
  };
  const spans = base.spans.filter(span => !changed.some(item => span.sourceStart < item.to && span.sourceEnd > item.from))
    .map(span => ({ ...span, visualStart: span.visualStart === undefined ? undefined : shift(span.visualStart),
      visualEnd: span.visualEnd === undefined ? undefined : shift(span.visualEnd) }));
  for (const item of changed) {
    for (let index = 0; index < item.text.length; index++) spans.push({
      sourceStart: item.from + index, sourceEnd: item.from + index + 1,
      role: 'text', syntax: 'literal-paragraph-whitespace', visible: true,
      text: item.text[index], visualStart: item.pos + 1 + index, visualEnd: item.pos + 2 + index,
    });
  }
  if (emptyTail) spans.push({ sourceStart: raw.length, sourceEnd: raw.length,
    visualStart: positions.at(-1)! + 1, visualEnd: positions.at(-1)! + 1,
    role: 'insertion-anchor', syntax: 'literal-list-next-paragraph', visible: true, text: '' });
  const mappedRanges = ranges.map((range, index) => ({ ...range,
    end: changed.find(item => item.from === range.start)?.to ?? range.end,
    pos: positions[index], size: doc.child(index).nodeSize, kind: doc.child(index).type.name }));
  return { parsedDoc: parsed.doc, ranges: mappedRanges, ledger: { ...base, docSize: doc.content.size, spans,
    blocks: base.blocks.map((block, index) => ({ ...block, range: mappedRanges[index],
      spans: spans.filter(span => span.sourceStart >= block.range.start && span.sourceEnd <= block.range.end) })),
    links: base.links.map(link => ({ ...link, visual: { from: shift(link.visual.from), to: shift(link.visual.to) } })),
  } };
}

/** Preserve the accepted inline Fragment and expose only its source-owned trailing spaces. */
function ownerTrailingWhitespaceProjection(raw: string, parsed: ReturnType<typeof parse>, doc: PMNode): ProjectionContext | null {
  if (parsed.issues.length || parsed.doc.childCount !== doc.childCount || parsed.doc.eq(doc)) return null;
  const base = baseLedger(raw, parsed);
  const changed: Array<{ from: number; to: number; oldPos: number; pos: number; beforeSize: number; afterSize: number; text: string }> = [];
  const pair = (before: PMNode, after: PMNode, oldPos: number, pos: number): boolean => {
    if (before.eq(after)) return true;
    if (!before.sameMarkup(after)) return false;
    if (before.isTextblock) {
      const extra = after.content.size - before.content.size;
      const tail = extra > 0 ? after.textBetween(before.content.size, after.content.size) : '';
      if (!['paragraph', 'heading'].includes(before.type.name) || !/^ +$/.test(tail) ||
          !after.content.eq(before.content.append(Fragment.from(schema.text(tail))))) return false;
      const bodyEnd = oldPos + 1 + before.content.size;
      const last = base.spans.filter(span => span.visible && span.visualEnd === bodyEnd && span.text !== undefined)
        .sort((left, right) => right.sourceEnd - left.sourceEnd)[0];
      const owner = parsed.ranges.find(range => oldPos >= range.pos && oldPos + before.nodeSize <= range.pos + range.size);
      if (!last || !owner) return false;
      let from = last.sourceEnd;
      // Walk only accepted inline closing/tail ownership, never source text search.
      while (from < owner.end) {
        const closing = base.spans.filter(span => !span.visible && span.sourceStart === from && span.sourceEnd > from &&
          ['delimiter', 'href', 'title', 'reference-label'].includes(span.role));
        if (closing.length !== 1) break;
        from = closing[0].sourceEnd;
      }
      const to = from + tail.length;
      const hidden = base.spans.filter(span => !span.visible && span.sourceStart <= from && span.sourceEnd >= to &&
        ['block-suffix', 'gap'].includes(span.role));
      if (to > owner.end || raw.slice(from, to) !== tail || hidden.length !== 1) return false;
      changed.push({ from, to, oldPos, pos: pos + 1 + before.content.size,
        beforeSize: before.nodeSize, afterSize: after.nodeSize, text: tail });
      return true;
    }
    if (!['doc', 'bullet_list', 'ordered_list', 'list_item', 'blockquote'].includes(before.type.name) || before.childCount !== after.childCount) return false;
    let oldOffset = before.type.name === 'doc' ? 0 : oldPos + 1;
    let offset = after.type.name === 'doc' ? 0 : pos + 1;
    for (let index = 0; index < before.childCount; index++) {
      if (!pair(before.child(index), after.child(index), oldOffset, offset)) return false;
      oldOffset += before.child(index).nodeSize;
      offset += after.child(index).nodeSize;
    }
    return true;
  };
  if (!pair(parsed.doc, doc, 0, 0) || !changed.length) return null;
  const shift = (visual: number) => visual + changed.reduce((delta, item) =>
    delta + (visual >= item.oldPos + item.beforeSize ? item.afterSize - item.beforeSize : 0), 0);
  const spans = base.spans.flatMap(span => {
    let parts = [span];
    for (const item of changed) parts = parts.flatMap(part => {
      if (part.sourceStart >= item.to || part.sourceEnd <= item.from) return [part];
      return [part.sourceStart < item.from ? { ...part, sourceEnd: item.from } : undefined,
        part.sourceEnd > item.to ? { ...part, sourceStart: item.to } : undefined].filter((value): value is LedgerSpan => !!value);
    });
    return parts;
  }).map(span => ({ ...span, visualStart: span.visualStart === undefined ? undefined : shift(span.visualStart),
    visualEnd: span.visualEnd === undefined ? undefined : shift(span.visualEnd) }));
  for (const item of changed) for (let index = 0; index < item.text.length; index++) spans.push({
    sourceStart: item.from + index, sourceEnd: item.from + index + 1, role: 'text',
    syntax: 'literal-owner-trailing-whitespace', visible: true, text: item.text[index],
    visualStart: item.pos + index, visualEnd: item.pos + 1 + index,
  });
  let pos = 0;
  const ranges = parsed.ranges.map((range, index) => {
    const mapped = { ...range, pos, size: doc.child(index).nodeSize };
    pos += mapped.size;
    return mapped;
  });
  return { parsedDoc: parsed.doc, ranges, ledger: { ...base, docSize: doc.content.size, spans,
    blocks: base.blocks.map((block, index) => ({ ...block, range: ranges[index],
      spans: spans.filter(span => span.sourceStart >= block.range.start && span.sourceEnd <= block.range.end) })),
    links: base.links.map(link => ({ ...link, visual: { from: shift(link.visual.from), to: shift(link.visual.to) } })),
  } };
}

const segmenter = new Intl.Segmenter(undefined, { granularity: 'grapheme' });

function cloneSelection(value: RawSelection): RawSelection {
  return { ...value };
}

function cloneProjection(value: ProjectionAudit): ProjectionAudit {
  return {
    ...value,
    anchors: value.anchors.map(anchor => ({ ...anchor })),
    provenance: [...value.provenance],
  };
}

function markdownImage(value: ManagedImageInsertion): string {
  if (!value.uri || /[\u0000-\u0020<>]/.test(value.uri) || /%(?![0-9A-Fa-f]{2})/.test(value.uri)) {
    throw Error('图片 URI 必须是已按 UTF-8 百分号编码的安全相对 URI 或受控草稿 URI');
  }
  if (/[\r\n]/.test(value.alt) || (value.title !== null && /[\r\n]/.test(value.title))) {
    throw Error('图片 alt/title 不能包含换行');
  }
  const alt = value.alt.replace(/([\\\]])/g, '\\$1');
  const title = value.title === null ? '' : ` "${value.title.replace(/([\\"])/g, '\\$1')}"`;
  return `![${alt}](${value.uri}${title})`;
}

function eolAt(raw: string, offset: number): '\n' | '\r\n' {
  const after = raw.slice(offset).match(/\r\n|\n/);
  if (after) return after[0] as '\n' | '\r\n';
  const before = [...raw.matchAll(/\r\n|\n/g)].at(-1)?.[0];
  return (before ?? '\n') as '\n' | '\r\n';
}

function isStandaloneMathFence(raw: string, start: number): boolean {
  return (start === 0 || raw[start - 1] === '\n' || (start === 1 && raw[0] === '\uFEFF')) &&
    raw.slice(start, start + 2) === '$$' &&
    (start + 2 === raw.length || raw[start + 2] === '\n' || raw.slice(start + 2, start + 4) === '\r\n');
}

function normalizeProjectionText(text: string): string {
  // A single ordinary space immediately before a logical line end is a legal
  // source byte but is absent from CommonMark semantics. Two spaces are not
  // removed: they are a hardbreak and must cause semantic reprojection.
  return text.replace(/(^|[^ ]) (?=\n|$)/g, '$1');
}

function comparableNode(node: PMNode): PMNode | null {
  if (node.isText) {
    const text = normalizeProjectionText(node.text ?? '');
    return text ? schema.text(text, node.marks) : null;
  }
  if (node.isLeaf) return node;
  const children: PMNode[] = [];
  node.forEach(child => {
    const normalized = comparableNode(child);
    if (normalized) children.push(normalized);
  });
  if (node.type.name === 'paragraph' && children.length === 0) return null;
  return node.type.create(node.attrs, children, node.marks);
}

function comparableDoc(doc: PMNode): PMNode {
  const children: PMNode[] = [];
  doc.forEach(child => {
    const normalized = comparableNode(child);
    if (normalized) children.push(normalized);
  });
  if (!children.length) children.push(schema.nodes.paragraph.create());
  return schema.topNodeType.createChecked(null, children);
}

function containingVisualRange(ranges: readonly Range[], from: number, to: number): number {
  // Earliest end that can own both endpoints. Shared boundaries retain the
  // preceding block for a zero-width span, as in a forward traversal.
  let low = 0, high = ranges.length;
  while (low < high) {
    const middle = Math.floor((low + high) / 2);
    const range = ranges[middle];
    if (range.pos + range.size < to) low = middle + 1;
    else high = middle;
  }
  const range = ranges[low];
  return range && range.pos <= from ? low : -1;
}

function nodeCount(doc: PMNode, type: string): number {
  let count = 0;
  doc.descendants(node => { if (node.type.name === type) count++; });
  return count;
}

/** Completing [] hides its newly accepted task marker; prove the new label caret. */
function completedTaskMarkerCaret(beforeRaw: string, beforeDoc: PMNode, ledger: SourceLedger,
  plan: NativePlan, parsed: ReturnType<typeof parse>, target: PMNode): number | undefined {
  if (plan.kind !== 'text' || plan.patches.length !== 1 || parsed.issues.length ||
      ledger.sourceLength !== beforeRaw.length || ledger.docSize !== beforeDoc.content.size) return;
  const patch = plan.patches[0];
  if (patch.from !== patch.to || !/^[ xX]$/.test(patch.insert) ||
      beforeRaw.slice(patch.from - 1, patch.from + 1) !== '[]') return;
  const left = ledger.spans.filter(span => span.visible && span.role === 'text' &&
    span.sourceStart === patch.from - 1 && span.sourceEnd === patch.from && span.text === '[');
  const right = ledger.spans.filter(span => span.visible && span.role === 'text' &&
    span.sourceStart === patch.from && span.sourceEnd === patch.from + 1 && span.text === ']');
  if (left.length !== 1 || right.length !== 1 || left[0].visualEnd === undefined ||
      left[0].visualEnd !== right[0].visualStart) return;
  const point = left[0].visualEnd;
  const resolved = beforeDoc.resolve(point);
  if (resolved.parent.type.name !== 'paragraph' || resolved.parentOffset !== 1 ||
      resolved.depth < 2 || resolved.index(-1) !== 0 || resolved.node(-1).type.name !== 'list_item' ||
      resolved.node(-1).attrs.task ||
      !EditorState.create({ doc: beforeDoc }).tr.insertText(patch.insert, point).doc.eq(target)) return;
  const itemPos = resolved.before(resolved.depth - 1);
  const item = target.nodeAt(itemPos), paragraph = item?.firstChild;
  const visualPrefix = /^\[[ xX]\](?:[\t ]+|$)/.exec(paragraph?.textContent ?? '')?.[0];
  const rawPrefix = /^\[[ xX]\](?:[\t ]+|(?=\r?\n|$))/.exec(plan.candidate.slice(patch.from - 1))?.[0];
  if (!item || item.attrs.task || !paragraph || !visualPrefix || !rawPrefix ||
      !paragraph.firstChild?.isText || paragraph.firstChild.marks.length ||
      paragraph.firstChild.text!.length < visualPrefix.length) return;
  const content = item.content.replaceChild(0, paragraph.copy(paragraph.content.cut(visualPrefix.length)));
  const task = item.type.create({ ...item.attrs, task: true, checked: patch.insert !== ' ', stateChar: patch.insert }, content, item.marks);
  const expected = EditorState.create({ doc: target }).tr.replaceWith(itemPos, itemPos + item.nodeSize, task).doc;
  if (!expected.eq(parsed.doc)) return;
  const nextLedger = baseLedger(plan.candidate, parsed);
  const label = itemPos + 2;
  const endpoint = visualToSource(nextLedger, label, label, { collapsedAffinity: 'right' });
  if (!endpoint.ok || endpoint.snapped.length || endpoint.head < patch.from - 1 + rawPrefix.length) return;
  const mapped = sourceToVisual(nextLedger, endpoint.head, endpoint.head, { collapsedAffinity: 'right' });
  return mapped.ok && !mapped.snapped.length && mapped.anchor === label ? endpoint.head : undefined;
}

function semanticReprojectionProof(beforeRaw: string, beforeDoc: PMNode, projection: ProjectionAudit, plan: NativePlan, parsedDoc: PMNode, targetDoc: PMNode): string | null {
  if (!['text', 'empty-text', 'projection-sync'].includes(plan.kind) || plan.patches.length !== 1) return null;
  const patch = plan.patches[0];

  if (patch.from !== patch.to) {
    // One ordinary Backspace can expose an empty bare ATX marker. Prove the
    // exact deleted plain body and the single resulting block-type change.
    if (patch.insert !== '' || patch.to <= patch.from || plan.kind !== 'text') return null;
    const beforeParsed = parse(beforeRaw);
    if (!beforeParsed.doc.eq(beforeDoc)) return null;
    const index = beforeParsed.ranges.findIndex(range => range.kind === 'paragraph' &&
      range.start < patch.from && range.end === patch.to);
    if (index < 0) return null;
    const range = beforeParsed.ranges[index];
    const marker = beforeRaw.slice(range.start, patch.from);
    const beforeNode = beforeDoc.child(index), targetNode = targetDoc.child(index);
    if (!/^#{1,6}$/.test(marker) || beforeRaw[patch.from] === '#' || beforeNode.childCount !== 1 || !beforeNode.firstChild?.isText ||
        beforeNode.firstChild.marks.length || beforeNode.textContent !== beforeRaw.slice(range.start, range.end) ||
        targetNode.type.name !== 'paragraph' || targetNode.textContent !== marker ||
        targetDoc.childCount !== beforeDoc.childCount) return null;
    const expected: PMNode[] = [];
    targetDoc.forEach((node, _offset, childIndex) => expected.push(childIndex === index
      ? schema.nodes.heading.create({ level: marker.length, style: 'atx' }) : node));
    return schema.topNodeType.createChecked(null, expected).eq(parsedDoc)
      ? 'semantic-contract: deleting the complete plain body exposes one empty bare ATX heading' : null;
  }

  const eofEolStart = beforeRaw.endsWith('\r\n') ? beforeRaw.length - 2
    : beforeRaw.endsWith('\n') ? beforeRaw.length - 1 : -1;
  const continuesAcceptedRawEof = patch.from === beforeRaw.length
    && patch.insert.length > 0
    && !/[\r\n]/.test(patch.insert)
    && eofEolStart >= 0
    && projection.anchors.some(anchor => anchor.raw === patch.from)
    && parse(beforeRaw.slice(0, eofEolStart) + patch.insert).doc.eq(targetDoc);
  if (continuesAcceptedRawEof) {
    const eol = beforeRaw.slice(eofEolStart);
    return `semantic-contract: accepted raw EOF anchor reveals ${JSON.stringify(eol)} as an internal semantic break`;
  }

  const rawLineStart = patch.from === 0 ? 0 : beforeRaw.lastIndexOf('\n', patch.from - 1) + 1;
  const rawLineEndMatch = /\r\n|\n/.exec(beforeRaw.slice(patch.from));
  const rawLineEnd = rawLineEndMatch ? patch.from + rawLineEndMatch.index : beforeRaw.length;
  const activatesAtxOnEmptyLine = /^#{1,6}$/.test(patch.insert)
    && patch.from === rawLineStart
    && patch.from === rawLineEnd
    && nodeCount(parsedDoc, 'heading') === nodeCount(beforeDoc, 'heading') + 1
    && nodeCount(targetDoc, 'heading') === nodeCount(beforeDoc, 'heading');
  if (activatesAtxOnEmptyLine) return `semantic-contract: ${patch.insert.length}-level ATX heading activation on an empty raw line`;

  const activatesHardbreak = patch.insert === ' '
    && beforeRaw[patch.from - 1] === ' '
    && beforeRaw[patch.from - 2] !== ' '
    && /^(?:\r\n|\n|$)/.test(beforeRaw.slice(patch.from))
    && nodeCount(parsedDoc, 'hard_break') === nodeCount(beforeDoc, 'hard_break') + 1
    && nodeCount(targetDoc, 'hard_break') === nodeCount(beforeDoc, 'hard_break');
  if (activatesHardbreak) return 'semantic-contract: second trailing space activates one hardbreak';

  const exposesHiddenSingleSpace = patch.insert.length > 0
    && !/[\r\n]/.test(patch.insert)
    && beforeRaw[patch.from - 1] === ' '
    && beforeRaw[patch.from - 2] !== ' '
    && /^(?:\r\n|\n|$)/.test(beforeRaw.slice(patch.from))
    && comparableDoc(parse(beforeRaw).doc).eq(comparableDoc(beforeDoc));
  if (exposesHiddenSingleSpace) return 'semantic-contract: inserted text exposes one source-owned hidden trailing space';

  const materializesAnchoredEmptyLine = patch.insert.length > 0
    && !/[\r\n]/.test(patch.insert)
    && /(?:\r\n|\n)$/.test(beforeRaw.slice(0, patch.from))
    && /^(?:\r\n|\n)/.test(beforeRaw.slice(patch.from))
    && projection.anchors.some(anchor => anchor.raw === patch.from);
  if (materializesAnchoredEmptyLine) return 'semantic-contract: insertion at an audited raw anchor materializes an empty line';

  if (patch.insert === ' ') {
    const marker = beforeRaw.slice(rawLineStart, patch.from);
    const activatesEmptyAtxHeading = /^#{1,6}$/.test(marker)
      && patch.from === rawLineEnd
      && nodeCount(parsedDoc, 'heading') === nodeCount(beforeDoc, 'heading') + 1
      && nodeCount(targetDoc, 'heading') === nodeCount(beforeDoc, 'heading');
    if (activatesEmptyAtxHeading) return `semantic-contract: ${marker.length}-level empty ATX heading whitespace activation`;
  }
  // The source patch itself is already proven local, mapped and grapheme-safe.
  // A plain insertion may activate or deactivate Markdown syntax while the PM
  // transaction still describes the pre-insertion projection (input rules are
  // allowed to run only after the text event). In that case the parser result
  // is the derived projection of the accepted bytes, not a serializer escape
  // hatch. Unknown/ambiguous candidates never reach this branch because the
  // caller requires a clean parse before accepting the proof.
  return `source-authoritative local insertion: ${patch.from}..${patch.to} -> ${JSON.stringify(patch.insert)}`;
}

function implicitLinkReprojectionProof(
  raw: string, ledger: SourceLedger, plan: NativePlan,
  parsed: ReturnType<typeof parse>, targetDoc: PMNode, mapping: Transaction['mapping'],
): string | null {
  if (plan.kind !== 'text' || plan.patches.length !== 1) return null;
  const patch = plan.patches[0];
  if (/[\r\n]/.test(patch.insert)) return null;
  const owners = ledger.links.filter(owner => owner.kind === 'autolink'
    && raw[owner.source.from] !== '<'
    && patch.from >= owner.source.from && patch.to <= owner.source.to);
  if (owners.length !== 1) return null;
  const from = mapping.map(owners[0].visual.from, -1);
  const to = mapping.map(owners[0].visual.to, 1);
  const updated = baseLedger(plan.candidate, parsed);
  const links = updated.links.filter(owner => owner.visual.from < to && owner.visual.to > from);
  if (links.some(owner => owner.kind !== 'autolink' || plan.candidate[owner.source.from] === '<'
      || owner.visual.from < from || owner.visual.to > to)) return null;
  const withoutImplicitLink = (doc: PMNode): PMNode =>
    EditorState.create({ doc }).tr.removeMark(from, to, schema.marks.link).doc;
  if (!withoutImplicitLink(parsed.doc).eq(withoutImplicitLink(targetDoc))) return null;
  return 'semantic-contract: a mapped text edit changes only the derived bare-link mark in its audited owner';
}

function rawCodeUnitBoundaryError(raw: string, offset: number): string | null {
  if (!Number.isInteger(offset) || offset < 0 || offset > raw.length) return `原文位置 ${offset} 越界`;
  if (raw.startsWith('\uFEFF') && offset === 0) return 'BOM 前位置不是正文边界';
  if (offset > 0 && offset < raw.length && raw[offset - 1] === '\r' && raw[offset] === '\n') return 'CRLF 内部不是合法边界';
  if (offset > 0 && offset < raw.length) {
    const previous = raw.charCodeAt(offset - 1);
    const next = raw.charCodeAt(offset);
    if (previous >= 0xd800 && previous <= 0xdbff && next >= 0xdc00 && next <= 0xdfff) return 'surrogate pair 内部不是合法边界';
  }
  return null;
}

function rawBoundaryError(raw: string, offset: number, knownBoundaries?: Pick<ReadonlySet<number>, 'has'>): string | null {
  const structuralError = rawCodeUnitBoundaryError(raw, offset);
  if (structuralError) return structuralError;
  const boundaries = knownBoundaries ?? new Set<number>([0, raw.length]);
  if (!knownBoundaries) {
    const writable = boundaries as Set<number>;
    for (const part of segmenter.segment(raw)) {
      writable.add(part.index);
      writable.add(part.index + part.segment.length);
    }
  }
  if (!boundaries.has(offset)) return 'grapheme 内部不是合法边界';
  return null;
}

function dedupeAnchors(anchors: ProjectionAnchor[]): ProjectionAnchor[] {
  return anchors.filter((anchor, index, all) => all.findIndex(candidate =>
    candidate.visual === anchor.visual && candidate.raw === anchor.raw) === index);
}

function cloneRange(range: SourceRange): SourceRange {
  return { ...range };
}

function cloneLinkOwner(owner: SourceLinkOwner): SourceLinkOwner {
  return {
    ...owner,
    source: cloneRange(owner.source),
    labelSource: cloneRange(owner.labelSource),
    labelMarkupSource: cloneRange(owner.labelMarkupSource),
    visual: cloneRange(owner.visual),
    hrefSource: owner.hrefSource ? cloneRange(owner.hrefSource) : undefined,
    titleSource: owner.titleSource ? cloneRange(owner.titleSource) : undefined,
    titleSeparatorSource: owner.titleSeparatorSource
      ? cloneRange(owner.titleSeparatorSource)
      : undefined,
    trailingSource: owner.trailingSource ? cloneRange(owner.trailingSource) : undefined,
    definition: owner.definition ? {
      source: cloneRange(owner.definition.source),
      hrefSource: cloneRange(owner.definition.hrefSource),
      destinationSource: owner.definition.destinationSource
        ? cloneRange(owner.definition.destinationSource) : undefined,
      titleSource: owner.definition.titleSource
        ? cloneRange(owner.definition.titleSource)
        : undefined,
      titleSeparatorSource: owner.definition.titleSeparatorSource
        ? cloneRange(owner.definition.titleSeparatorSource)
        : undefined,
    } : undefined,
  };
}

function sameLinkOwner(left: SourceLinkOwner, right: SourceLinkOwner): boolean {
  return JSON.stringify(left) === JSON.stringify(right);
}

function sameExpandedRange(left: ExpandedLink, right: ExpandedLink): boolean {
  return left.visual.from === right.visual.from && left.visual.to === right.visual.to;
}

function sameSnapshot(a: Snapshot, b: Snapshot): boolean {
  // Selection changes during a canceled composition do not create an edit.
  return a.raw === b.raw && a.state.doc.eq(b.state.doc);
}

export class SourceAuthoritySession {
  currentRaw: string;
  savedRaw: string;
  state: EditorState;
  rawSelection: RawSelection;
  projection: ProjectionAudit;
  issues: Issue[];
  version = 0;
  private logicalRevision = 0;
  epoch = 1;
  past: Snapshot[] = [];
  future: Snapshot[] = [];
  draft: SourceDraft | null = null;
  diagnostic = '';
  unresolvedIntent: { description: string; raw?: string } | null = null;
  composing = false;
  private compositionEpoch = 0;
  private compositionSettlementError: string | null = null;
  private compositionStartRaw: string | undefined;
  private compositionGroup: CompositionGroup | null = null;
  private readonly options: EditorStateOptions;
  private readonly inheritedReferences?: EffectiveReferences;
  private preferredEol: '\r\n' | '\n';
  private managedImageOwners = new Map<string, string>();
  private persistedImageDestinations = new Map<string, string>();
  private sourceCommit: SourceCommit | null = null;
  // Parsing is a pure function of raw within this document epoch. Keep one
  // immutable result across validation/acceptance/ledger construction;
  // projection proofs still bind raw + PM doc identity + projection identity.
  private parsedSourceCache: { raw: string; marker: number | undefined; parsed: ReturnType<typeof parse> } | null = null;
  private baseLedgerCache: { raw: string; parsed: ReturnType<typeof parse>; ledger: SourceLedger } | null = null;
  private projectionContextCache: {
    raw: string;
    doc: PMNode;
    projection: ProjectionAudit;
    context: ProjectionContext;
  } | null = null;
  private pendingMathFence: number | undefined;

  private rawBoundaryCache: { raw: string; boundaries: Pick<ReadonlySet<number>, 'has'> } | null = null;
  private mathContentCache: { raw: string; doc: PMNode; values: Map<number, string> } | null = null;

  constructor(
    raw: string,
    options: EditorStateOptions = {},
    selection: RawSelection = { anchor: 0, head: 0, affinity: 'right' },
    inheritedReferences?: EffectiveReferences,
  ) {
    this.options = options;
    this.inheritedReferences = inheritedReferences;
    this.preferredEol = raw.match(/\r\n|\n/)?.[0] === '\r\n' ? '\r\n' : '\n';
    const parsed = this.parseSource(raw);
    this.currentRaw = raw;
    this.savedRaw = raw;
    this.state = createInkoraProjectionState(parsed.doc, this.options);
    this.issues = parsed.issues;
    this.projection = { kind: 'exact', reason: '由当前原文直接解析', anchors: [], provenance: [] };
    this.rawSelection = { anchor: raw.startsWith('\uFEFF') ? 1 : 0, head: raw.startsWith('\uFEFF') ? 1 : 0, affinity: 'right' };
    if (selection.anchor || selection.head || raw.length === 0) this.setRawSelection(selection.anchor, selection.head, selection.affinity);
  }

  get documentDirty(): boolean { return this.currentRaw !== this.savedRaw; }
  get draftDirty(): boolean { return !!this.draft && this.draft.raw !== this.currentRaw; }
  get status() {
    return {
      revision: this.logicalRevision,
      dirty: this.documentDirty,
      canUndo: this.past.length > 0,
      canRedo: this.future.length > 0,
      composing: this.composing,
    };
  }
  get saveEligible(): boolean {
    return this.unresolvedIntent === null && this.canProveDocumentChange;
  }
  // 未解决输入意图已回滚，后续编辑仍可基于当前原文和投影试算。
  get canProveDocumentChange(): boolean {
    if (this.composing || this.draftDirty || this.pendingMathFence !== undefined) return false;
    const source = this.sourceCommit;
    if (source && source.raw === this.currentRaw && source.doc === this.state.doc &&
        source.epoch === this.epoch) return true;
    return !this.issues.length && this.projectionIsAuditable();
  }
  get sourceAccessible(): boolean { return !this.composing; }

  private taskBracketPair?: { doc: PMNode; head: number };

  applyAutoPair(transaction: Transaction, edits: ReadonlyArray<{
    from: number; to: number; insert: string; expected?: string;
  }>): boolean {
    if (this.composing || this.draft || !this.saveEligible || transaction.before !== this.state.doc) return false;
    const before = this.snapshot();
    try {
      const patches = edits.map(edit => {
        const from = this.mapVisualEndpoint(edit.from, 'from');
        const to = this.mapVisualEndpoint(edit.to, 'to');
        if (from > to || (edit.from === edit.to && from !== to) ||
            (edit.expected !== undefined && this.currentRaw.slice(from, to) !== edit.expected)) {
          throw Error('配对位置无法唯一映射到原文');
        }
        return { from, to, insert: edit.insert };
      });
      const raw = applyNativePatches(this.currentRaw, patches);
      const parsed = this.parseSource(raw);
      if (parsed.issues.length || !parsed.doc.eq(transaction.doc)) return false;
      const target = this.state.apply(transaction);
      this.accept(raw, target, patches, before, 'markdown punctuation pair', undefined, transaction.mapping);
      this.taskBracketPair = edits.length === 1 && edits[0].from === edits[0].to && edits[0].insert === '[]'
        ? { doc: this.state.doc, head: this.state.selection.head } : undefined;
      this.logicalRevision++;
      return true;
    } catch {
      this.restore(before);
      return false;
    }
  }

  captureImageOwnership(): CanonicalImageOwnership {
    return { raw: this.currentRaw, imageURIs: canonicalImageURIs(this.state.doc) };
  }

  captureBlockMathInsertion(): BlockMathSource | undefined {
    return this.captureTopLevelInsertion((raw, parsed, pos, owner) =>
      planBlockMathInsertion(raw, parsed, pos, owner));
  }

  private captureTopLevelInsertion<T>(
    plan: (raw: string, parsed: ReturnType<typeof parse>, pos: number, owner?: Range) => T | undefined,
  ): T | undefined {
    if (this.issues.length) return;
    const { selection, doc } = this.state;
    const raw = this.currentRaw;
    try {
      if (!this.hasExactVisualSelection()) {
        // A newly loaded document still reports BOF before its first DOM
        // selection change. Prove the default caret against the syntax edge.
        const bof = raw.startsWith('\uFEFF') ? 1 : 0;
        if (this.rawSelection.anchor !== bof || this.rawSelection.head !== bof ||
            !selection.eq(Selection.atStart(doc)) ||
            this.syntaxAwareRawMap(bof, 'left').visual !== selection.head) return;
      }
      const parsed = this.parseSource(raw);
      if (!parsed.ranges.length) {
        if (doc.childCount === 1 && doc.firstChild?.type === schema.nodes.paragraph && !doc.firstChild.content.size) {
          return plan(raw, parsed, 0);
        }
        return;
      }
      const { $to } = selection;
      let touchedEnd = $to.pos;
      // A nonempty selection ending at the first caret of a block has
      // crossed its opening tokens without selecting content from it.
      if (!selection.empty) {
        for (let depth = $to.depth; depth > 0 && touchedEnd === $to.start(depth); depth--) {
          touchedEnd = $to.before(depth);
        }
      }
      const { ranges } = this.projectionContext();
      for (let index = ranges.length - 1; index >= 0; index--) {
        const range = ranges[index];
        const blockEnd = range.pos + range.size;
        if (blockEnd <= selection.from) break;
        if (selection.empty ? range.pos > touchedEnd : range.pos >= touchedEnd) continue;
        const owner = parsed.ranges[index];
        if (owner?.start !== range.start || owner.end !== range.end) continue;
        const insertion = plan(raw, parsed, blockEnd, owner);
        if (insertion) return insertion;
      }
    } catch {
      // 无法证明插入后仍是同一份可编辑投影。
      return;
    }
  }

  captureHorizontalRuleInsertion(): SourceEditProof | undefined {
    if (this.draft || !this.saveEligible) return;
    const insertion = this.captureTopLevelInsertion((raw, parsed, pos, owner) =>
      this.planHorizontalRule(raw, parsed, pos, owner ? pos : this.state.doc.content.size, owner));
    if (insertion) return insertion;

    return this.captureAfterAnchoredParagraph((raw, parsed, from, to, owner) =>
      this.planHorizontalRule(raw, parsed, from, to, owner));
  }

  private captureAfterAnchoredParagraph(
    plan: (raw: string, parsed: ReturnType<typeof parse>, from: number, to: number, owner: Range) => SourceEditProof | undefined,
  ): SourceEditProof | undefined {
    // The parser has no block for a projected empty paragraph. Its published
    // source anchor can prove the gap after the preceding real block.
    const { selection } = this.state;
    const { $head } = selection;
    const raw = this.currentRaw;
    const caret = this.rawSelection.head;
    if (!selection.empty || $head.depth !== 1 || $head.parent.type !== schema.nodes.paragraph ||
        $head.parent.content.size || this.rawSelection.anchor !== caret ||
        !this.projection.anchors.some(anchor => anchor.visual === selection.head && anchor.raw === caret) ||
        !this.hasExactVisualSelection()) return;
    const pos = $head.before(1);
    const boundary = this.projectionContext().ranges.find(range => range.pos + range.size === pos);
    if (!boundary) return;
    const parsed = this.parseSource(raw);
    const owner = parsed.ranges.find(range => range.start === boundary.start && range.end === boundary.end);
    if (!owner || caret < owner.end || /[^ \t\r\n]/.test(raw.slice(owner.end, caret))) return;
    return plan(raw, parsed, pos, pos + $head.parent.nodeSize, owner);
  }

  private planHorizontalRule(
    raw: string, parsed: ReturnType<typeof parse>, from: number, to: number, owner?: Range,
  ): SourceEditProof | undefined {
    const { state } = this;
    const rule = schema.nodes.horizontal_rule.create();
    const transaction = state.tr.replaceWith(from, to, rule);
    const boundary = from + rule.nodeSize;
    const next = Selection.findFrom(transaction.doc.resolve(boundary), 1, true);
    if (next && next.$head.before(1) === boundary && next.$head.parent.content.size &&
        !next.$head.parent.type.spec.code) {
      const plan = this.proveHorizontalRule(raw, parsed, transaction.setSelection(next), false, owner);
      if (plan) return plan;
    }
    // Use a separate paragraph when the next block has no proven body text
    // boundary. A syntax position may round-trip as a selection and still
    // insert text into a delimiter or other non-body content.
    transaction.insert(boundary, schema.nodes.paragraph.create());
    transaction.setSelection(TextSelection.create(transaction.doc, boundary + 1));
    return this.proveHorizontalRule(raw, parsed, transaction, true, owner);
  }

  private proveHorizontalRule(
    raw: string, parsed: ReturnType<typeof parse>, transaction: Transaction, needsParagraph: boolean, owner?: Range,
  ): SourceEditProof | undefined {
    const { state } = this;
    const canonicalPos = owner ? owner.pos + owner.size : 0;
    const target = state.apply(transaction);
    const comparableTarget = comparableDoc(target.doc);
    for (const { patch, ruleStart, ruleEnd, caret } of horizontalRuleCandidates(raw, owner, needsParagraph, this.preferredEol)) {
      const candidate = applyNativePatches(raw, [patch]);
      try {
        const trial = this.createEditTrial();
        const after = trial.parseSource(candidate);
        const inserted = after.ranges.find(range => range.start === ruleStart);
        if (after.issues.length || inserted?.kind !== 'horizontal_rule' ||
            inserted.end !== ruleEnd || inserted.pos !== canonicalPos ||
            !parsed.doc.content.cut(0, canonicalPos).eq(after.doc.content.cut(0, inserted.pos)) ||
            !parsed.doc.content.cut(owner ? canonicalPos : parsed.doc.content.size)
              .eq(after.doc.content.cut(inserted.pos + inserted.size)) ||
            !comparableDoc(after.doc).eq(comparableTarget)) continue;
        const placement = caret === undefined ? undefined : {
          sourceCaret: caret, sourceBoundary: { pmPos: target.selection.head, sourceOffset: caret },
        };
        trial.accept(candidate, target, [patch], trial.snapshot(),
          '菜单插入水平分隔线', caret, transaction.mapping, undefined, undefined, false, placement);
        if (!trial.saveEligible || !trial.hasExactVisualSelection()) continue;
        if (caret === undefined && !trial.provesRuleContinuation(after)) continue;
        return { state, version: this.version, selection: this.rawSelection, trial };
      } catch {
        // Try another separator or touched boundary if this projection fails.
      }
    }
  }

  private provesRuleContinuation(parsed: ReturnType<typeof parse>): boolean {
    const { $head } = this.state.selection;
    const { head, affinity } = this.rawSelection;
    const block = this.projectionContext().ledger.blocks.find(item => item.range.pos === $head.before(1));
    if (!block?.spans.some(span => span.visible && span.role === 'text' &&
        span.sourceEnd > span.sourceStart && span.visualStart === $head.pos && span.sourceStart === head)) return false;
    const { start, end, pos } = block.range;
    const owner = this.state.doc.nodeAt(pos);
    const raw = this.currentRaw.slice(start, end);
    const caret = head - start;
    // Use the ordinary text transaction on the same owner and source caret.
    // A reversible mapping alone cannot prove that whitespace won't enter syntax.
    const local = new SourceAuthoritySession(raw, {}, undefined, parsed.effectiveReferences);
    if (local.state.doc.childCount !== 1 || !owner?.eq(local.state.doc.firstChild!) ||
        !local.setRawSelection(caret, caret, affinity) || local.state.selection.head !== $head.pos - pos) return false;
    return ['续', ' ', '\u3000'].every(text => {
      const edit = local.state.tr.insertText(text);
      const result = local.provenDocumentChange(edit);
      return !!result && result.rawSelection.head === caret + text.length &&
        result.currentRaw === raw.slice(0, caret) + text + raw.slice(caret) &&
        (result.state.doc.eq(edit.doc) || (text === ' ' && result.state.doc.eq(local.state.doc)));
    });
  }

  captureMermaidInsertion(): SourceEditProof | undefined {
    if (this.draft || !this.saveEligible) return;
    const { selection } = this.state;
    if (selection.$head.parent.type.spec.code || (selection instanceof NodeSelection &&
        (selection.node.type.spec.code || selection.node.type === schema.nodes.protected_block))) return;
    return this.captureTopLevelInsertion((raw, parsed, pos, owner) =>
      this.planMermaid(raw, parsed, pos, owner ? pos : this.state.doc.content.size, owner)) ??
      this.captureAfterAnchoredParagraph((raw, parsed, from, to, owner) =>
        this.planMermaid(raw, parsed, from, to, owner));
  }

  private planMermaid(
    raw: string, parsed: ReturnType<typeof parse>, from: number, to: number, owner?: Range,
  ): SourceEditProof | undefined {
    if (owner?.kind === 'protected_block') return;
    const at = owner ? topLevelBlockContentEnd(raw, owner) : raw.startsWith('\uFEFF') ? 1 : 0;
    const rest = raw.slice(at);
    if (owner ? rest !== '' && !/^\r?\n/.test(rest) : /[^ \t\r\n]/.test(rest)) return;
    const eol = eolForLine(raw, at, this.preferredEol);
    const body = DEFAULT_MERMAID_SOURCE;
    const code = schema.nodes.code_block.create({ language: 'mermaid' }, schema.text(body));
    const prefix = owner ? eol.repeat(2) : '';
    const opening = '```mermaid' + eol;
    const sourceBody = body.replace('\n', eol);
    const suffix = /^[ \t]/.test(rest) ? eol : '';
    const patch = { from: at, to: at, insert: prefix + opening + sourceBody + eol + '```' + suffix };
    const candidate = applyNativePatches(raw, [patch]);
    const { state } = this;
    const transaction = state.tr.replaceWith(from, to, code);
    transaction.setSelection(TextSelection.create(transaction.doc, from + 1 + body.length)).scrollIntoView();
    const target = state.apply(transaction);
    try {
      const trial = this.createEditTrial();
      const after = trial.parseSource(candidate);
      const start = at + prefix.length;
      const caret = start + opening.length + sourceBody.length;
      const inserted = after.ranges.find(range => range.start === start);
      const canonicalPos = owner ? owner.pos + owner.size : 0;
      if (after.issues.length || inserted?.kind !== 'code_block' || inserted.pos !== canonicalPos ||
          inserted.end !== caret + eol.length + 3 ||
          !parsed.doc.content.cut(0, canonicalPos).eq(after.doc.content.cut(0, inserted.pos)) ||
          !parsed.doc.content.cut(owner ? canonicalPos : parsed.doc.content.size)
            .eq(after.doc.content.cut(inserted.pos + inserted.size)) ||
          !(after.doc.eq(target.doc) || comparableDoc(after.doc).eq(comparableDoc(target.doc)))) return;
      const placement = {
        sourceCaret: caret, sourceBoundary: { pmPos: target.selection.head, sourceOffset: caret },
      };
      trial.accept(candidate, target, [patch], trial.snapshot(),
        '菜单插入 Mermaid 图表', caret, transaction.mapping, undefined, undefined, false, placement);
      if (trial.saveEligible && trial.rawSelection.head === caret && trial.hasExactVisualSelection()) {
        return { state, version: this.version, selection: this.rawSelection, trial };
      }
    } catch {
      // A neighboring Markdown block or an unproven caret can reject this boundary.
    }
  }

  captureFootnoteInsertion(): SourceEditProof | undefined {
    if (this.composing || this.draft || !this.saveEligible) return;
    const { state, version, rawSelection: selection, currentRaw: raw } = this;
    const visual = state.selection;
    if (!(visual instanceof TextSelection) || visual.$to.depth !== 1 ||
        visual.$to.parent.type !== schema.nodes.paragraph) return;
    try {
      const parsed = this.parseSource(raw);
      if (parsed.issues.length || !parsed.doc.eq(state.doc)) return;
      const { ledger } = this.projectionContext();
      // The two sides of a visual caret can have different source offsets at
      // hidden Markdown syntax. A directed range supplies its own affinities.
      const mapped = visualToSource(ledger, visual.anchor, visual.head);
      if (!mapped.ok || mapped.anchor !== selection.anchor || mapped.head !== selection.head) return;
      const ordinaryEndpoint = (source: number, pos: number): boolean => {
        const endpoint = state.doc.resolve(pos);
        for (let depth = endpoint.depth; depth > 0; depth--) {
          const node = endpoint.node(depth);
          if (node.type.spec.code || node.type === schema.nodes.table) return false;
        }
        return ledger.spans.some(span => span.visible && span.role === 'text' &&
          ((span.sourceStart === source && span.visualStart === pos) ||
            (span.sourceEnd === source && span.visualEnd === pos))) &&
          !ledger.links.some(link => link.source.from < source && source < link.source.to) &&
          !parsed.opaqueSpans.some(span => span.sourceStart < source && source < span.sourceEnd);
      };
      if (!ordinaryEndpoint(mapped.anchor, visual.anchor) || !ordinaryEndpoint(mapped.head, visual.head)) return;

      const reference = `[^${nextFootnoteLabel(parsed.opaqueSpans)}]`;
      const definition = `${reference}: `;
      const at = Math.max(mapped.anchor, mapped.head);
      const end = raw.length;
      const eol = eolForLine(raw, end, this.preferredEol);
      const separator = /(?:^|\n)[ \t]*\r?\n$/.test(raw) ? '' :
        /\n[ \t]*$/.test(raw) ? eol : eol + eol;
      const append = separator + definition;
      const patches = at === end ? [{ from: at, to: at, insert: reference + append }] :
        [{ from: at, to: at, insert: reference }, { from: end, to: end, insert: append }];
      const candidate = applyNativePatches(raw, patches);
      const trial = this.createEditTrial();
      const after = trial.parseSource(candidate);
      const definitionStart = end + reference.length + separator.length;
      const acceptedDefinition = after.ranges.at(-1);
      if (after.issues.length || acceptedDefinition?.kind !== 'protected_block' ||
          acceptedDefinition.start !== definitionStart || acceptedDefinition.end !== candidate.length ||
          !after.opaqueSpans.some(span => span.kind === 'footnote' && span.form === 'inline' &&
            span.sourceStart === at && span.sourceEnd === at + reference.length && span.raw === reference)) return;

      const referencePos = visual.to;
      const referenceNode = after.doc.nodeAt(referencePos);
      const definitionNode = after.doc.lastChild;
      if (referenceNode?.type !== schema.nodes.protected_inline || referenceNode.attrs.raw !== reference ||
          definitionNode?.type !== schema.nodes.protected_block || definitionNode.attrs.kind !== 'footnote' ||
          definitionNode.attrs.raw !== definition) return;
      const transaction = state.tr.insert(referencePos, referenceNode);
      const definitionPos = transaction.doc.content.size;
      transaction.insert(definitionPos, definitionNode);
      if (acceptedDefinition.pos !== definitionPos || !transaction.doc.eq(after.doc)) return;
      transaction.setSelection(TextSelection.create(transaction.doc, visual.anchor, visual.head));
      const placement = { sourceCaret: at, sourceBoundary: { pmPos: referencePos, sourceOffset: at } };
      trial.accept(candidate, state.apply(transaction), patches, trial.snapshot(),
        '菜单插入脚注', undefined, transaction.mapping, undefined, undefined, false, placement);
      if (trial.saveEligible && trial.hasExactVisualSelection() &&
          trial.rawSelection.anchor === selection.anchor && trial.rawSelection.head === selection.head) {
        return { state, version, selection, trial, footnote: {
          referencePos, definitionPos, bodyStart: candidate.length,
        } };
      }
    } catch {
      // Endpoints or the terminal definition are not reproducible from source.
    }
  }

  applyBlockInsertion(plan: SourceEditProof): boolean {
    return this.applyProvenEdit(plan);
  }

  private applyProvenEdit(plan: SourceEditProof, { allowUnresolvedIntent = false } = {}): boolean {
    if (plan.state !== this.state || plan.version !== this.version || plan.selection !== this.rawSelection ||
        this.draft || !(allowUnresolvedIntent ? this.canProveDocumentChange : this.saveEligible)) return false;
    this.past.push(this.snapshot());
    this.future = [];
    this.restore(plan.trial.snapshot());
    this.parsedSourceCache = plan.trial.parsedSourceCache;
    this.baseLedgerCache = plan.trial.baseLedgerCache;
    const context = plan.trial.projectionContextCache;
    if (context?.projection === plan.trial.projection) {
      this.projectionContextCache = { ...context, projection: this.projection };
    }
    this.unresolvedIntent = null;
    this.diagnostic = '';
    this.version++;
    this.logicalRevision++;
    return true;
  }

  captureBlockMathEntry(): { start: number; end: number; pos: number; size: number } | undefined {
    const start = this.pendingMathFence;
    const { selection } = this.state;
    if (start === undefined || !selection.empty || this.rawSelection.head !== start + 2) return undefined;
    const range = this.parseSource(this.currentRaw).ranges.find(range => range.start === start && range.end === start + 2);
    if (range?.kind !== 'paragraph' || selection.head !== range.pos + range.size - 1) return undefined;
    return { start, end: range.end, pos: range.pos, size: range.size };
  }

  selectBlockMath(pos: number): boolean {
    const node = this.state.doc.nodeAt(pos);
    if (node?.type.name !== 'protected_block' || node.attrs.kind !== 'math' || this.issues.length) return false;
    const range = this.parseSource(this.currentRaw).ranges.find(item => item.pos === pos);
    if (!range || this.currentRaw.slice(range.start, range.end) !== node.attrs.raw) return false;
    const selection = NodeSelection.create(this.state.doc, pos);
    this.state = this.state.apply(this.state.tr.setSelection(selection));
    this.rawSelection = { anchor: range.start, head: range.end, affinity: 'right' };
    this.projection = { ...this.projection, anchors: dedupeAnchors([
      ...this.projection.anchors,
      { visual: selection.anchor, raw: range.start, reason: '块公式起始围栏' },
      { visual: selection.head, raw: range.end, reason: '块公式结束围栏' },
    ]) };
    return true;
  }

  enterAfterTerminalMath(): boolean {
    const { selection, doc } = this.state;
    if (!(selection instanceof NodeSelection) || selection.to !== doc.content.size ||
        selection.node.attrs.kind !== 'math' || selection.node.type.name !== 'protected_block' ||
        this.draft || !this.saveEligible) return false;
    const before = this.snapshot();
    const raw = this.currentRaw;
    const trailing = raw.match(/(?:\r?\n){1,2}$/)?.[0].match(/\n/g)?.length ?? 0;
    const insert = eolAt(raw, raw.length).repeat(2 - trailing);
    const patch = { from: raw.length, to: raw.length, insert };
    const transaction = this.state.tr.insert(selection.to, schema.nodes.paragraph.create());
    transaction.setSelection(TextSelection.create(transaction.doc, selection.to + 1));
    try {
      this.accept(raw + insert, this.state.apply(transaction), [patch], before,
        '文末块公式后的段落入口', raw.length + insert.length, transaction.mapping);
      if (insert) this.logicalRevision++;
      return true;
    } catch {
      this.restore(before);
      return false;
    }
  }

  /** Display-only content from the same canonical tokens; never a save source. */
  captureMathContent(position: number | undefined, expectedRaw: string): string | undefined {
    if (position === undefined) return undefined;
    const raw = this.currentRaw;
    const doc = this.state.doc;
    let cached = this.mathContentCache;
    if (!cached || cached.raw !== raw || cached.doc !== doc) {
      const tokens = this.parseSource(raw).tokenEvidence.tokens.filter(token =>
        token.type === 'inkora_protected_block' && token.meta?.inkoraOpaque === 'math');
      const values = new Map<number, string>();
      let index = 0;
      doc.descendants((node, pos) => {
        if (node.type.name !== 'protected_block' || node.attrs.kind !== 'math') return;
        const token = tokens[index++];
        if (token?.meta?.inkoraRule === 'SYN-D003' && !token.meta.inkoraIssue &&
            token.meta.inkoraRaw === node.attrs.raw && typeof token.meta.inkoraMathContent === 'string') {
          values.set(pos, token.meta.inkoraMathContent);
        }
      });
      this.mathContentCache = cached = { raw, doc, values };
    }
    if (doc.nodeAt(position)?.attrs.raw !== expectedRaw) return undefined;
    return cached.values.get(position);
  }

  captureProtectedRanges(raw = this.currentRaw): { raw: string; ranges: Array<{ start: number; end: number }> } {
    const parsed = this.parseSource(raw);
    const candidates = parsed.opaqueSpans.map(span => ({ start: span.sourceStart, end: span.sourceEnd }));
    candidates.sort((a, b) => a.start - b.start || a.end - b.end);
    const ranges: Array<{ start: number; end: number }> = [];
    for (const range of candidates) {
      const previous = ranges.at(-1);
      if (previous && range.start <= previous.end) previous.end = Math.max(previous.end, range.end);
      else ranges.push({ ...range });
    }
    return { raw, ranges };
  }

  private parseSource(raw: string): ReturnType<typeof parse> {
    const marker = this.pendingMathFence;
    if (this.parsedSourceCache?.raw === raw && this.parsedSourceCache.marker === marker) return this.parsedSourceCache.parsed;
    const parsed = parse(raw, marker, this.inheritedReferences);
    this.parsedSourceCache = { raw, marker, parsed };
    return parsed;
  }

  private resolvePendingMathFence(requireClean = false): void {
    if (this.pendingMathFence === undefined) return;
    const parsed = parse(this.currentRaw);
    if (requireClean && parsed.issues.length) return;
    this.pendingMathFence = undefined;
    const { anchor, head, affinity } = this.rawSelection;
    this.state = createInkoraProjectionState(parsed.doc, this.options);
    this.issues = parsed.issues;
    this.projection = { kind: 'exact', reason: '离开块公式输入行后重新解析', anchors: [], provenance: [] };
    if (!parsed.issues.length) this.setRawSelection(anchor, head, affinity);
    this.version++;
  }

  private snapshot(): Snapshot {
    return {
      raw: this.currentRaw,
      pendingMathFence: this.pendingMathFence,
      state: this.state,
      rawSelection: cloneSelection(this.rawSelection),
      projection: cloneProjection(this.projection),
      issues: this.issues.map(issue => ({ ...issue })),
      managedImageOwners: new Map(this.managedImageOwners),
      sourceCommit: this.sourceCommit,
    };
  }

  private boundaryError(raw: string, offset: number): string | null {
    let cached = this.rawBoundaryCache;
    if (!cached || cached.raw !== raw) {
      // Query ICU's boundary in the complete raw string. This is the same
      // grapheme segmentation as enumeration, without allocating one Set entry
      // per character for a handful of selection/anchor checks. No substring
      // window or ASCII approximation can truncate a combining/ZWJ sequence.
      const segments = segmenter.segment(raw);
      const boundaries = {
        has: (offset: number): boolean => offset === raw.length || segments.containing(offset)?.index === offset,
      };
      cached = { raw, boundaries };
      this.rawBoundaryCache = cached;
    }
    return rawBoundaryError(raw, offset, cached.boundaries);
  }

  private restore(snapshot: Snapshot): void {
    this.currentRaw = snapshot.raw;
    this.pendingMathFence = snapshot.pendingMathFence;
    this.state = snapshot.state;
    this.rawSelection = cloneSelection(snapshot.rawSelection);
    this.projection = cloneProjection(snapshot.projection);
    this.issues = snapshot.issues.map(issue => ({ ...issue }));
    this.managedImageOwners = new Map(snapshot.managedImageOwners);
    this.sourceCommit = snapshot.sourceCommit;
    this.draft = null;
  }

  private projectionContext(state = this.state, projection = this.projection): ProjectionContext {
    const raw = this.currentRaw;
    const cached = this.projectionContextCache;
    if (cached && cached.raw === raw && cached.doc === state.doc && cached.projection === projection) {
      return cached.context;
    }
    const remember = (context: ProjectionContext): ProjectionContext => {
      if (raw === this.currentRaw && state.doc === this.state.doc && projection === this.projection) {
        this.projectionContextCache = { raw, doc: state.doc, projection, context };
      }
      return context;
    };
    const parsed = this.parseSource(raw);
    if (projection.expandedLink) {
      const proof = proveExpandedLink(raw, parsed.doc, this.cachedBaseLedger(raw, parsed),
        projection.expandedLink.source, projection.expandedLink.visual.from);
      if (parsed.issues.length || !proof?.doc.eq(state.doc) ||
          !sameExpandedRange(proof.link, projection.expandedLink)) throw Error('展开链接不符合有界投影');
      return remember({ ledger: proof.ledger, ranges: parsed.ranges.map(proof.mapRange), parsedDoc: parsed.doc });
    }
    if (projection.compositionOwner) return remember(this.compositionOwnerContext(projection.compositionOwner, state));
    const literal = literalParagraphProjection(raw, parsed, state.doc)
      ?? ownerTrailingWhitespaceProjection(raw, parsed, state.doc);
    if (literal) return remember(literal);
    const base = this.cachedBaseLedger(raw, parsed);
    const listGap = listGapProjection(raw, parsed, state.doc, projection.anchors, base);
    if (listGap) return remember(listGap);
    if (parsed.doc.eq(state.doc)) {
      return remember({ ledger: base, ranges: parsed.ranges, parsedDoc: parsed.doc });
    }
    if (!comparableDoc(parsed.doc).eq(comparableDoc(state.doc))) {
      throw Error('当前 PM 投影与原文派生语义不满足有界投影关系');
    }

    const ranges: Range[] = [];
    const shifts: number[] = [];
    let targetIndex = 0;
    let targetPos = 0;
    for (let sourceIndex = 0; sourceIndex < parsed.doc.childCount; sourceIndex++) {
      const sourceBlock = parsed.doc.child(sourceIndex);
      const sourceComparable = comparableNode(sourceBlock);
      if (!sourceComparable) continue;
      let matched = false;
      while (targetIndex < state.doc.childCount) {
        const targetBlock = state.doc.child(targetIndex++);
        const pos = targetPos;
        targetPos += targetBlock.nodeSize;
        const targetComparable = comparableNode(targetBlock);
        if (!targetComparable) continue;
        if (!sourceComparable.eq(targetComparable)) throw Error(`第 ${sourceIndex + 1} 块投影不一致`);
        ranges.push({ ...parsed.ranges[sourceIndex], pos, size: targetBlock.nodeSize });
        shifts[sourceIndex] = pos - parsed.ranges[sourceIndex].pos;
        matched = true;
        break;
      }
      if (!matched) throw Error(`第 ${sourceIndex + 1} 块缺少 PM 投影`);
    }
    while (targetIndex < state.doc.childCount) {
      const target = state.doc.child(targetIndex++);
      targetPos += target.nodeSize;
      if (comparableNode(target)) throw Error('PM 投影有未归属结构');
    }

    const translatedSpans = base.spans.map(span => {
      if (!span.visible || span.visualStart === undefined || span.visualEnd === undefined) return { ...span };
      const sourceIndex = containingVisualRange(parsed.ranges, span.visualStart, span.visualEnd);
      if (sourceIndex < 0 || shifts[sourceIndex] === undefined) return { ...span };
      return { ...span, visualStart: span.visualStart + shifts[sourceIndex], visualEnd: span.visualEnd + shifts[sourceIndex] };
    });
    // Reuse the translated code-block spans when a writable paragraph is
    // projected at EOF, without scanning the entire ledger for each span.
    const translatedBySpan = new Map(base.spans.map((span, index) => [span, translatedSpans[index]]));
    const anchorSpans: LedgerSpan[] = projection.anchors.map(anchor => ({
      sourceStart: anchor.raw,
      sourceEnd: anchor.raw,
      role: 'insertion-anchor',
      syntax: 'source-authority-anchor',
      visible: true,
      text: '',
      visualStart: anchor.visual,
      visualEnd: anchor.visual,
      detail: anchor.reason,
    }));
    const ledger: SourceLedger = {
      ...base,
      docSize: state.doc.content.size,
      spans: [...translatedSpans, ...anchorSpans],
      blocks: base.blocks.map((block, index) => ({
        ...block,
        range: ranges[index] ?? block.range,
        spans: block.spans.map(span => translatedBySpan.get(span) ?? span),
      })),
      links: base.links.map(link => {
        const sourceIndex = containingVisualRange(parsed.ranges, link.visual.from, link.visual.to);
        const shift = sourceIndex < 0 ? undefined : shifts[sourceIndex];
        return shift === undefined
          ? { ...link }
          : { ...link, visual: { from: link.visual.from + shift, to: link.visual.to + shift } };
      }),
    };
    return remember({ ledger, ranges, parsedDoc: parsed.doc });
  }

  private cachedBaseLedger(raw: string, parsed: ReturnType<typeof parse>): SourceLedger {
    const cached = this.baseLedgerCache;
    if (cached?.raw === raw && cached.parsed === parsed) return cached.ledger;
    const ledger = baseLedger(raw, parsed);
    this.baseLedgerCache = { raw, parsed, ledger };
    return ledger;
  }

  private compositionOwnerContext(owner: CompositionHeadingOwner, state = this.state): ProjectionContext {
    if (!this.composing || owner.raw !== this.currentRaw || owner.doc !== state.doc ||
        owner.version !== this.version || owner.epoch !== this.epoch || owner.composition !== this.compositionEpoch) {
      throw Error('组合输入 owner 已过期');
    }
    const parsed = this.parseSource(owner.raw);
    const node = state.doc.nodeAt(owner.pos);
    const index = parsed.ranges.findIndex(range => range.start === owner.rawFrom && range.end === owner.bodyTo);
    const range = parsed.ranges[index];
    const canonical = index < 0 ? undefined : parsed.doc.child(index);
    const body = owner.raw.slice(owner.bodyFrom, owner.bodyTo);
    if (parsed.issues.length || !node || node.type.name !== 'heading' || node.childCount > 1 ||
        (node.firstChild && (!node.firstChild.isText || node.firstChild.marks.length)) || node.textContent !== body ||
        !canonical || canonical.type.name !== 'paragraph' || canonical.childCount !== 1 || canonical.firstChild!.marks.length ||
        canonical.textContent !== owner.prefix + body || owner.raw.slice(owner.rawFrom, owner.bodyFrom) !== owner.prefix ||
        parsed.doc.childCount !== state.doc.childCount) throw Error('组合输入 owner 的原文/正文/结构证明失败');
    let pos = 0;
    const ranges = parsed.ranges.map((item, itemIndex) => {
      const target = state.doc.child(itemIndex);
      if (itemIndex !== index && !target.eq(parsed.doc.child(itemIndex))) throw Error('组合输入跨越 owner');
      const mapped = { ...item, pos, size: target.nodeSize, kind: target.type.name };
      pos += target.nodeSize;
      return mapped;
    });
    if (ranges[index].pos !== owner.pos) throw Error('组合输入 owner 位置已变化');
    const base = baseLedger(owner.raw, parsed);
    const shift = (visual: number) => visual >= range.pos + range.size
      ? visual + node.nodeSize - canonical.nodeSize : visual;
    const spans = base.spans.filter(span => !(span.sourceStart < owner.bodyTo && span.sourceEnd > owner.rawFrom))
      .map(span => ({ ...span, visualStart: span.visualStart === undefined ? undefined : shift(span.visualStart),
        visualEnd: span.visualEnd === undefined ? undefined : shift(span.visualEnd) }));
    spans.push({ sourceStart: owner.rawFrom, sourceEnd: owner.bodyFrom, role: 'block-prefix',
      syntax: 'composition-atx-prefix', visible: false, visualStart: undefined, visualEnd: undefined });
    for (let index = 0; index < body.length; index++) spans.push({
      sourceStart: owner.bodyFrom + index, sourceEnd: owner.bodyFrom + index + 1, role: 'text',
      syntax: 'composition-atx-body', visible: true, text: body[index],
      visualStart: owner.pos + 1 + index, visualEnd: owner.pos + 2 + index,
    });
    return { parsedDoc: parsed.doc, ranges, ledger: { ...base, docSize: state.doc.content.size, spans,
      blocks: base.blocks.map((block, itemIndex) => ({ ...block, range: ranges[itemIndex],
        spans: spans.filter(span => span.sourceStart >= block.range.start && span.sourceEnd <= block.range.end) })),
      links: base.links.map(link => ({ ...link, visual: { from: shift(link.visual.from), to: shift(link.visual.to) } })),
    } };
  }

  private planCompositionOwner(plan: NativePlan, target: EditorState): CompositionHeadingOwner | undefined {
    if (!this.composing || !['text', 'empty-text'].includes(plan.kind) || plan.patches.length !== 1) return;
    const patch = plan.patches[0];
    if (/[\r\n]/.test(patch.insert)) return;
    let owner = this.projection.compositionOwner;
    if (owner) this.compositionOwnerContext(owner);
    else {
      const range = this.projectionContext().ranges.find(range => range.kind === 'heading' &&
        this.state.selection.from >= range.pos + 1 && this.state.selection.to <= range.pos + range.size - 1);
      const node = range && this.state.doc.nodeAt(range.pos);
      if (!range || !node || node.content.size || node.attrs.style !== 'atx') return;
      const prefix = this.currentRaw.slice(range.start, range.end);
      if (!/^ {0,3}#{1,6}$/.test(prefix)) return;
      owner = { raw: this.currentRaw, doc: this.state.doc, version: this.version, epoch: this.epoch,
        composition: this.compositionEpoch, pos: range.pos, rawFrom: range.start,
        bodyFrom: range.end, bodyTo: range.end, prefix };
    }
    if (patch.from < owner.bodyFrom || patch.to > owner.bodyTo) return;
    const next = { ...owner, raw: plan.candidate, doc: target.doc,
      bodyTo: owner.bodyTo + patch.insert.length - (patch.to - patch.from) };
    const priorRaw = this.currentRaw, priorState = this.state;
    try {
      this.currentRaw = next.raw;
      this.state = target;
      const parsed = this.parseSource(next.raw);
      if (next.bodyTo === next.bodyFrom && !parsed.issues.length && parsed.doc.eq(target.doc)) return next;
      this.compositionOwnerContext(next, target);
      return next;
    } catch { return; }
    finally { this.currentRaw = priorRaw; this.state = priorState; }
  }

  /** A late DOM confirmation may lose PM's composition tag but still belong to this proven owner. */
  continuesCompositionOwner(transaction: Transaction): boolean {
    if (!this.projection.compositionOwner || transaction.before !== this.state.doc || !transaction.docChanged) return false;
    const step = transaction.steps[0]?.toJSON() as { stepType?: string; slice?: { content?: Array<{ type?: string }> } };
    if (transaction.steps.length !== 1 || step?.stepType !== 'replace' ||
        step.slice?.content?.some(node => node.type !== 'text')) return false;
    try {
      const context = this.projectionContext();
      const plan = planNativeTransaction(this.currentRaw, this.state, context.ranges, transaction,
        (position, side = 'any') => this.mapVisualEndpoint(position, side), this.preferredEol, context.ledger);
      return !!this.planCompositionOwner(plan, this.state.apply(transaction));
    } catch { return false; }
  }

  captureCompositionContinuation(transaction: Transaction): { raw: string; epoch: number; version: number; owner: CompositionHeadingOwner; from: number; to: number; insert: string } | undefined {
    if (!this.continuesCompositionOwner(transaction)) return;
    const step = transaction.steps[0].toJSON() as { from: number; to: number; slice?: { content?: Array<{ text?: string }> } };
    return { raw: this.currentRaw, epoch: this.epoch, version: this.version, owner: this.projection.compositionOwner!, from: this.mapVisualEndpoint(step.from, 'from'),
      to: this.mapVisualEndpoint(step.to, 'to'), insert: (step.slice?.content ?? []).map(node => node.text ?? '').join('') };
  }

  resumeCompositionContinuation(receipt: { raw: string; epoch: number; version: number; owner: CompositionHeadingOwner; from: number; to: number; insert: string }): Transaction | undefined {
    if (this.composing || receipt.raw !== this.currentRaw || receipt.epoch !== this.epoch || receipt.version !== this.version ||
        receipt.owner.raw !== receipt.raw || receipt.owner.epoch !== receipt.epoch || receipt.owner.version !== receipt.version ||
        !this.parseSource(this.currentRaw).doc.eq(this.state.doc)) return;
    const from = this.syntaxAwareRawMap(receipt.from, 'right').visual;
    const to = this.syntaxAwareRawMap(receipt.to, 'left').visual;
    const transaction = this.state.tr.insertText(receipt.insert, from, to);
    const expected = receipt.raw.slice(0, receipt.from) + receipt.insert + receipt.raw.slice(receipt.to);
    return this.parseSource(expected).doc.eq(transaction.doc) ? transaction : undefined;
  }

  private projectionIsAuditable(): boolean {
    try { this.projectionContext(); return true; } catch { return false; }
  }

  private mapVisualEndpoint(position: number, side: 'from' | 'to' | 'any' = 'any', knownLedger?: SourceLedger): number {
    const link = this.projection.expandedLink;
    if (link && containsLinkPosition(link.visual, position)) {
      const offset = link.source.from + position - link.visual.from;
      if (!this.boundaryError(this.currentRaw, offset)) return offset;
    }
    const exact = this.projection.anchors.filter(anchor => anchor.visual === position);
    if (exact.length) {
      const offsets = [...new Set(exact.map(anchor => anchor.raw))];
      if (offsets.length === 1) return offsets[0];
      const selected = side === 'to' ? Math.min(...offsets) : Math.max(...offsets);
      return selected;
    }
    const ledger = knownLedger ?? this.projectionContext().ledger;
    const mapped = visualToSource(ledger, position, position, { collapsedAffinity: side === 'to' ? 'left' : 'right' });
    if (!mapped.ok) throw Error(mapped.reason);
    return mapped.anchor;
  }

  private syntaxAwareRawMap(offset: number, affinity: Affinity): { visual: number; note: string } {
    const { ledger } = this.projectionContext();
    const direct = sourceToVisual(ledger, offset, offset, { collapsedAffinity: affinity });
    if (direct.ok) return { visual: direct.anchor, note: direct.snapped.join('; ') || '精确 span 边界' };
    const hardbreak = ledger.spans.find(span => span.visible
      && span.syntax === 'hardbreak-spaces'
      && span.visualStart !== undefined
      && offset > span.sourceStart
      && offset < span.sourceEnd
      && /^ +$/.test(this.currentRaw.slice(span.sourceStart, offset))
      && /^\r?\n/.test(this.currentRaw.slice(offset, span.sourceEnd)));
    if (hardbreak?.visualStart !== undefined) {
      return { visual: hardbreak.visualStart, note: 'hardbreak marker 与 EOL 的显式原文边界' };
    }
    const block = ledger.blocks.find(item => offset >= item.range.start && offset <= item.range.end);
    const visible = block?.spans.filter((span): span is LedgerSpan & { visualStart: number; visualEnd: number } =>
      span.visible && span.visualStart !== undefined && span.visualEnd !== undefined) ?? [];
    const left = visible.filter(span => span.sourceEnd <= offset).sort((a, b) => b.sourceEnd - a.sourceEnd)[0];
    const right = visible.filter(span => span.sourceStart >= offset).sort((a, b) => a.sourceStart - b.sourceStart)[0];
    if (affinity === 'right' && left) {
      const between = ledger.spans.filter(span => !span.visible && span.sourceStart >= left.sourceEnd && span.sourceEnd <= offset);
      const covered = between.reduce((end, span) => Math.max(end, span.sourceEnd), left.sourceEnd);
      if (covered === offset || left.sourceEnd === offset) return { visual: left.visualEnd, note: `right affinity 经 ${between.map(s => s.syntax).join(',') || '相邻边界'} 绑定前一内容` };
    }
    if (affinity === 'left' && right) return { visual: right.visualStart, note: `left affinity 绑定后一内容 ${right.syntax}` };
    const adjacent = sourceToVisual(ledger, offset, offset, { collapsedAffinity: affinity, snap: 'adjacent-gap' });
    if (adjacent.ok) return { visual: adjacent.anchor, note: adjacent.snapped.join('; ') };
    throw Error(direct.reason);
  }

  expandInlineLink(position: number, entry: 'left' | 'right' | 'point' | 'vertical' = 'point', inside?: number): boolean {
    if (this.composing || this.draft || !this.saveEligible) return false;
    let before: Snapshot | undefined;
    try {
      const { ledger, parsedDoc } = this.projectionContext();
      const owners = ledger.links.filter(owner => canExpandLink(this.currentRaw, owner) &&
        containsLinkPosition(owner.visual, position) &&
        (inside === undefined || (owner.visual.from < inside && inside < owner.visual.to)) &&
        (entry !== 'right' || position < owner.visual.to) && (entry !== 'left' || position > owner.visual.from));
      if (owners.length !== 1) return false;
      const owner = owners[0];
      const active = this.projection.expandedLink;
      if (active?.source.from === owner.source.from) return false;
      if (!active && !parsedDoc.eq(this.state.doc)) return false;
      const raw = this.currentRaw;
      const mapped = visualToSource(ledger, position, position, { collapsedAffinity: 'right' });
      const offset = position === owner.visual.from ? (entry === 'right' ? owner.source.from : owner.labelSource.from)
        : position === owner.visual.to ? (entry === 'left' ? owner.source.to : owner.labelSource.to) : mapped.ok ? mapped.head : -1;
      if (!containsLinkPosition(owner.source, offset) || this.boundaryError(raw, offset)) return false;
      const parsed = this.parseSource(raw);
      const proof = proveExpandedLink(raw, parsed.doc, this.cachedBaseLedger(raw, parsed), owner.source);
      if (!proof) return false;
      const pos = proof.link.visual.from + offset - owner.source.from;
      before = this.snapshot();
      this.state = createInkoraProjectionState(proof.doc, this.options);
      this.state = this.state.apply(this.state.tr.setSelection(TextSelection.create(proof.doc, pos)));
      this.projection = { kind: 'anchored', expandedLink: proof.link, reason: '展开单个链接原文', anchors: [], provenance: [] };
      this.rawSelection = { anchor: offset, head: offset, affinity: 'right' };
      this.projectionContextCache = { raw, doc: this.state.doc, projection: this.projection,
        context: { ledger: proof.ledger, ranges: parsed.ranges.map(proof.mapRange), parsedDoc: parsed.doc } };
      return true;
    } catch {
      if (before) this.restore(before);
      return false;
    }
  }

  collapseInlineLink(place: 'selection' | 'label' | 'after' = 'selection'): boolean {
    const link = this.projection.expandedLink;
    if (!link || this.composing) return false;
    const before = this.snapshot();
    const parsed = this.parseSource(this.currentRaw);
    const caret = place === 'label' ? link.owner?.labelSource.to ?? link.source.to : link.source.to;
    const selection = place === 'selection' ? before.rawSelection : { anchor: caret, head: caret, affinity: 'right' as const };
    this.state = createInkoraProjectionState(parsed.doc, this.options);
    this.projection = { kind: 'exact', reason: '收起链接原文', anchors: [], provenance: [] };
    if (this.setRawSelection(selection.anchor, selection.head, selection.affinity)) return true;
    const label = link.owner?.labelSource;
    if (label) {
      const clamp = (offset: number) => containsLinkPosition(link.source, offset)
        ? Math.max(label.from, Math.min(label.to, offset)) : offset;
      if (this.setRawSelection(clamp(selection.anchor), clamp(selection.head), selection.affinity)) return true;
    }
    this.restore(before);
    return false;
  }

  get semanticDocument(): PMNode {
    return this.projection.expandedLink ? this.parseSource(this.currentRaw).doc : this.state.doc;
  }

  private acceptExpandedLinkEdit(transaction: Transaction, before: Snapshot): boolean {
    const link = before.projection.expandedLink!;
    const prefix = before.raw.slice(0, link.source.from);
    const suffix = before.raw.slice(link.source.to);
    let { to } = link.visual;
    let text = before.raw.slice(link.source.from, link.source.to);
    for (const step of transaction.steps) {
      const change = step.toJSON() as { stepType: string; from: number; to: number;
        slice?: { openStart?: number; openEnd?: number; content?: Array<{ type: string; text?: string; marks?: unknown[] }> } };
      if (change.stepType !== 'replace' || change.from < link.visual.from || change.to > to ||
          change.slice?.openStart || change.slice?.openEnd ||
          change.slice?.content?.some(node => node.type !== 'text' || node.marks?.length)) return false;
      const insert = change.slice?.content?.map(node => node.text).join('') ?? '';
      if (/[\r\n]/.test(insert) || !isWellFormed(insert)) return false;
      const fromIndex = change.from - link.visual.from;
      const toIndex = change.to - link.visual.from;
      const oldRaw = prefix + text + suffix;
      if (this.boundaryError(oldRaw, link.source.from + fromIndex) ||
          this.boundaryError(oldRaw, link.source.from + toIndex)) return false;
      text = text.slice(0, fromIndex) + insert + text.slice(toIndex);
      to += insert.length - (change.to - change.from);
    }
    const raw = prefix + text + suffix;
    const source = { from: link.source.from, to: link.source.from + text.length };
    const parsed = this.parseSource(raw);
    const proof = parsed.issues.length ? undefined : proveExpandedLink(raw, parsed.doc, this.cachedBaseLedger(raw, parsed), source, link.visual.from);
    let target = this.state.apply(transaction);
    if (proof && !this.composing && !proof.doc.eq(target.doc)) {
      const adjacent = [...link.adjacentAutolinks.map(range => ({
        from: transaction.mapping.map(range.from, range.from >= link.visual.to ? 1 : -1),
        to: transaction.mapping.map(range.to, range.to <= link.visual.from ? -1 : 1),
      })), ...proof.link.adjacentAutolinks];
      const marks = target.tr;
      for (const { from, to } of adjacent) {
        if (from >= to) continue;
        marks.removeMark(from, to, schema.marks.link);
        proof.doc.nodesBetween(from, to, (node, pos) => {
          const mark = schema.marks.link.isInSet(node.marks);
          if (node.isText && mark) marks.addMark(Math.max(from, pos), Math.min(to, pos + node.nodeSize), mark);
        });
      }
      if (marks.doc.eq(proof.doc)) target = target.apply(marks);
    }
    if (!proof?.doc.eq(target.doc) || proof.link.visual.from !== link.visual.from || proof.link.visual.to !== to) {
      if (!text && !this.composing && !parsed.issues.length && parsed.doc.eq(target.doc)) {
        this.accept(raw, target, [{ ...link.source, insert: '' }], before, '删除展开链接原文', source.from);
        return true;
      }
      throw new RejectedNativeEdit('链接原文编辑会改变展开范围以外的投影', raw);
    }
    this.currentRaw = raw;
    this.state = target;
    this.projection = { kind: 'anchored', expandedLink: proof.link, reason: '展开链接内的原文替换', anchors: [], provenance: [] };
    this.issues = parsed.issues;
    this.projectionContextCache = { raw, doc: target.doc, projection: this.projection,
      context: { ledger: proof.ledger, ranges: parsed.ranges.map(proof.mapRange), parsedDoc: parsed.doc } };
    this.rawSelection = this.updateSelectionFromState(target);
    if (raw !== before.raw) {
      if (!this.compositionGroup) { this.past.push(before); this.future = []; }
      this.version++;
    }
    this.unresolvedIntent = null;
    this.diagnostic = '';
    return true;
  }

  linkOwnerAtSelection(): SourceLinkOwner | null {
    const { ledger } = this.projectionContext();
    const visualAnchor = this.state.selection.anchor;
    const visualHead = this.state.selection.head;
    const visualFrom = Math.min(visualAnchor, visualHead);
    const visualTo = Math.max(visualAnchor, visualHead);
    const active = this.projection.expandedLink;
    if (active && containsLinkPosition(active.visual, visualFrom) && containsLinkPosition(active.visual, visualTo)) {
      return active.owner ? cloneLinkOwner(active.owner) : null;
    }
    let candidates: SourceLinkOwner[];
    if (visualFrom !== visualTo) {
      candidates = ledger.links.filter(link =>
        visualFrom >= link.visual.from && visualTo <= link.visual.to);
    } else {
      const strict = ledger.links.filter(link =>
        visualFrom > link.visual.from && visualFrom < link.visual.to);
      if (strict.length) candidates = strict;
      else {
        const raw = this.rawSelection.head;
        candidates = ledger.links.filter(link =>
          raw >= link.labelMarkupSource.from && raw <= link.labelMarkupSource.to &&
          visualFrom >= link.visual.from && visualFrom <= link.visual.to);
      }
    }
    return candidates.length === 1 ? cloneLinkOwner(candidates[0]) : null;
  }

  captureLinkRemoval(): (() => boolean) | undefined {
    if (this.composing || this.draft || !this.saveEligible) return;
    const { state, version, rawSelection: selection, currentRaw: raw } = this;
    const { from, to, empty } = state.selection;
    try {
      const owners = empty ? [this.linkOwnerAtSelection()].filter(owner => owner !== null)
        : this.projectionContext().ledger.links.filter(owner => owner.visual.from < to && from < owner.visual.to);
      if (!owners.length || !this.hasExactVisualSelection()) return;

      const patches: NativePatch[] = [];
      const transaction = state.tr;
      for (const owner of owners) {
        // Implicit links have no delimiters to delete while preserving the label bytes.
        if (owner.kind === 'autolink' && raw[owner.source.from] !== '<') continue;
        patches.push(...planOwnedLinkPatches(raw, owner, null));
        transaction.removeMark(owner.visual.from, owner.visual.to, schema.marks.link);
      }
      if (!patches.length || !transaction.docChanged) return;
      const candidate = applyNativePatches(raw, patches);
      const trial = this.createEditTrial();
      const parsed = trial.parseSource(candidate);
      if (parsed.issues.length || !parsed.doc.eq(transaction.doc)) return;
      trial.accept(candidate, state.apply(transaction), patches, trial.snapshot(),
        '移除链接定界符', undefined, transaction.mapping);
      if (!trial.hasExactVisualSelection()) return;
      return () => !this.composing && this.applyProvenEdit({ state, version, selection, trial });
    } catch {
      // Unproven owners or endpoints cannot offer a visual removal.
    }
  }

  captureClearInlineFormat(): (() => boolean) | undefined {
    if (this.draft || !this.canProveDocumentChange) return;
    const { state, version, rawSelection: selection, currentRaw: raw } = this;
    const { from, to, empty } = state.selection;
    if (empty) return;
    const transaction = state.tr;
    for (const mark of clearableInlineMarks) transaction.removeMark(from, to, schema.marks[mark]);
    if (!transaction.docChanged) return;
    let protectedSelection = false;
    state.doc.nodesBetween(from, to, node => {
      if (node.type.spec.code || /^(protected_inline|protected_block|inline_math|footnote_reference)$/.test(node.type.name)) {
        protectedSelection = true;
      }
    });
    if (protectedSelection || !this.hasExactVisualSelection()) return;
    try {
      const { ledger, parsedDoc } = this.projectionContext();
      if (!parsedDoc.eq(state.doc)) return;
      const plan = planVisualClearInline({ raw, doc: parsedDoc, ledger }, state.selection, transaction.doc);
      if (!plan) return;
      const trial = this.createEditTrial();
      trial.accept(plan.raw, state.apply(transaction), plan.patches, trial.snapshot(),
        '清除行内格式定界符', undefined, transaction.mapping);
      if (!trial.hasExactVisualSelection()) return;
      return () => this.applyProvenEdit({ state, version, selection, trial }, { allowUnresolvedIntent: true });
    } catch {
      // 未能证明定界符或有向选区时保留当前原文。
    }
  }

  applyClipboardLinkCreation(attrs: { href: string; title: string | null }): boolean {
    if (this.composing || this.draft || !this.saveEligible) return false;
    const { currentRaw: raw, state, version, rawSelection: selection } = this;
    const href = normalizeMarkdownLink(attrs.href);
    if (!href) return false;
    const { from, to, empty } = state.selection;
    const transaction = state.tr;
    if (empty) transaction.insertText(attrs.href);
    transaction.addMark(from, empty ? from + attrs.href.length : to,
      schema.marks.link.create({ href, title: attrs.title }));

    const plan = sourceDraftLinkPlan(sourceDraftLinkContext(raw), selection)?.(attrs);
    if (!plan) {
      // A formatted visual selection can still use the existing mark transaction.
      const trial = empty ? undefined : this.provenDocumentChange(transaction);
      return !!trial && this.applyProvenEdit({ state, version, selection, trial });
    }
    const rawFrom = Math.min(selection.anchor, selection.head);
    const patch = { from: rawFrom, to: Math.max(selection.anchor, selection.head), insert: plan.raw.slice(rawFrom, plan.caret) };
    const trial = this.createEditTrial();
    const target = state.apply(transaction);
    const caret = empty ? plan.caret : undefined;
    try {
      const parsed = trial.parseSource(plan.raw);
      if (parsed.issues.length || !parsed.doc.eq(target.doc)) return false;
      const link = trial.cachedBaseLedger(plan.raw, parsed).links.find(owner =>
        owner.kind === 'inline' && owner.source.from === rawFrom && owner.source.to === plan.caret &&
        owner.visual.from === from && owner.visual.to === (empty ? target.selection.head : to) &&
        owner.href === href && owner.title === attrs.title);
      if (!link) return false;
      // The closing parenthesis has no visible span at a paragraph boundary.
      // Bind the caret to the verified link end so subsequent typing stays outside the link.
      const placement = caret === undefined ? undefined : {
        sourceCaret: caret, sourceBoundary: { pmPos: link.visual.to, sourceOffset: link.source.to },
      };
      trial.accept(plan.raw, target, [patch], trial.snapshot(), '从剪贴板插入链接', caret, transaction.mapping,
        undefined, undefined, false, placement);
      if (empty) {
        if (trial.rawSelection.anchor !== caret || trial.rawSelection.head !== caret) return false;
      } else {
        // Replace selection aliases at the new delimiters with the visible label endpoints.
        trial.projection = { ...trial.projection, anchors: trial.projection.anchors.filter(anchor =>
          !(anchor.visual === link.visual.from && anchor.raw === link.source.from) &&
          !(anchor.visual === link.visual.to && anchor.raw === link.source.to)) };
        const label = link.labelMarkupSource;
        const forward = state.selection.anchor < state.selection.head;
        if (!trial.setRawSelection(forward ? label.from : label.to, forward ? label.to : label.from, selection.affinity) ||
            !trial.hasExactVisualSelection()) return false;
      }
      return trial.state.selection.eq(target.selection) && this.applyProvenEdit({ state, version, selection, trial });
    } catch {
      return false;
    }
  }

  applyLinkOwnerEdit(
    expected: SourceLinkOwner,
    attrs: { href: string; title: string | null } | null,
  ): boolean {
    if (this.composing) return this.guard('link_edit');
    const current = this.linkOwnerAtSelection();
    if (!current || !sameLinkOwner(current, expected)) {
      this.diagnostic = '链接 owner 或选区已变化，请重新执行 Mod-K';
      return false;
    }
    const patches = planOwnedLinkPatches(this.currentRaw, current, attrs);
    const candidate = applyNativePatches(this.currentRaw, patches);
    if (candidate === this.currentRaw) return true;
    const before = this.snapshot();
    const selection = cloneSelection(this.rawSelection);
    const forward = selection.anchor <= selection.head;
    let mappedSelection: RawSelection = {
      anchor: mapRawOffset(
        selection.anchor,
        patches,
        selection.anchor === selection.head
          ? (selection.affinity === 'right' ? 1 : -1)
          : (forward ? -1 : 1),
      ),
      head: mapRawOffset(
        selection.head,
        patches,
        selection.anchor === selection.head
          ? (selection.affinity === 'right' ? 1 : -1)
          : (forward ? 1 : -1),
      ),
      affinity: selection.affinity,
    };
    try {
      const parsed = this.parseSource(candidate);
      if (parsed.issues.length) throw Error(parsed.issues[0].message);
      if (current.kind === 'autolink') {
        const expectedDoc = attrs
          ? before.state.tr.addMark(current.visual.from, current.visual.to, schema.marks.link.create(attrs)).doc
          : before.state.tr.removeMark(current.visual.from, current.visual.to, schema.marks.link).doc;
        if (!parsed.doc.eq(expectedDoc)) throw Error('自动链接属性更新改变了请求之外的投影');
        const ledger = baseLedger(candidate, parsed);
        const updatedOwners = attrs ? ledger.links.filter(owner => owner.visual.from === current.visual.from
          && owner.visual.to === current.visual.to && owner.href === attrs.href && owner.title === attrs.title) : [];
        if (attrs && updatedOwners.length !== 1) throw Error('自动链接转换后没有唯一的字段归属');
        const endpoint = (visual: number): number => {
          const owner = updatedOwners[0];
          if (owner && visual === current.visual.from) return owner.labelMarkupSource.from;
          if (owner && visual === current.visual.to) return owner.labelMarkupSource.to;
          const mapped = visualToSource(ledger, visual, visual, { collapsedAffinity: selection.affinity });
          if (!mapped.ok) throw Error(mapped.reason);
          return mapped.anchor;
        };
        mappedSelection = { anchor: endpoint(before.state.selection.anchor),
          head: endpoint(before.state.selection.head), affinity: selection.affinity };
      }
      this.currentRaw = candidate;
      this.state = createInkoraProjectionState(parsed.doc, this.options);
      this.issues = parsed.issues;
      this.projection = {
        kind: 'exact',
        reason: 'source-ledger owner 链接编辑',
        anchors: [],
        provenance: patches.map(patch =>
          `${patch.from}..${patch.to} -> ${JSON.stringify(patch.insert)}`),
      };
      this.rawSelection = mappedSelection;
      if (!this.setRawSelection(
        mappedSelection.anchor,
        mappedSelection.head,
        mappedSelection.affinity,
      )) throw Error(`链接编辑后的选区无法恢复：${this.diagnostic}`);
      const acceptedOwner = this.linkOwnerAtSelection();
      if (attrs) {
        if (!acceptedOwner || acceptedOwner.href !== attrs.href ||
            acceptedOwner.title !== attrs.title) {
          throw Error('链接编辑后的 source-ledger owner 与请求属性不一致');
        }
      } else if (acceptedOwner) {
        throw Error('移除链接后选区仍由 link owner 持有');
      }
      this.past.push(before);
      this.future = [];
      this.version++;
      this.logicalRevision++;
      this.unresolvedIntent = null;
      this.diagnostic = '';
      return true;
    } catch (error) {
      this.restore(before);
      this.diagnostic = error instanceof Error ? error.message : String(error);
      return false;
    }
  }

  setRawSelection(anchor: number, head = anchor, affinity: Affinity = 'right'): boolean {
    const anchorError = this.boundaryError(this.currentRaw, anchor);
    const headError = this.boundaryError(this.currentRaw, head);
    if (anchorError || headError) {
      this.diagnostic = anchorError ?? headError ?? '非法原文边界';
      return false;
    }
    try {
      const mappedAnchor = this.syntaxAwareRawMap(anchor, anchor === head ? affinity : anchor > head ? 'right' : 'left');
      const mappedHead = anchor === head
        ? mappedAnchor
        : this.syntaxAwareRawMap(head, anchor > head ? 'left' : 'right');
      const selection = TextSelection.create(this.state.doc, mappedAnchor.visual, mappedHead.visual);
      this.state = this.state.apply(this.state.tr.setSelection(selection));
      this.rawSelection = { anchor, head, affinity };
      this.projection = {
        ...this.projection,
        anchors: dedupeAnchors([
          ...this.projection.anchors,
          { visual: selection.anchor, raw: anchor, reason: mappedAnchor.note },
          { visual: selection.head, raw: head, reason: mappedHead.note },
        ]),
      };
      this.diagnostic = '';
      return true;
    } catch (error) {
      this.diagnostic = error instanceof Error ? error.message : String(error);
      return false;
    }
  }

  setSourceSelection(anchor: number, head = anchor, affinity: Affinity = 'right'): boolean {
    const anchorError = this.boundaryError(this.currentRaw, anchor);
    const headError = this.boundaryError(this.currentRaw, head);
    if (anchorError || headError) {
      this.diagnostic = anchorError ?? headError ?? '非法原文边界';
      return false;
    }
    this.rawSelection = { anchor, head, affinity };
    this.diagnostic = '';
    return true;
  }

  private updateSelectionFromState(state: EditorState): RawSelection {
    const anchor = this.mapVisualEndpoint(state.selection.anchor, state.selection.anchor === state.selection.head ? 'any' : state.selection.anchor < state.selection.head ? 'from' : 'to');
    const head = this.mapVisualEndpoint(state.selection.head, state.selection.anchor === state.selection.head ? 'any' : state.selection.anchor < state.selection.head ? 'to' : 'from');
    return { anchor, head, affinity: this.rawSelection.affinity };
  }

  hasExactVisualSelection(): boolean {
    try {
      const { ledger } = this.projectionContext();
      const { anchor, head, affinity } = this.rawSelection;
      const mapped = sourceToVisual(ledger, anchor, head, { collapsedAffinity: affinity });
      return mapped.ok && mapped.anchor === this.state.selection.anchor && mapped.head === this.state.selection.head;
    } catch { return false; }
  }

  private beginCompositionGroup(id: unknown): void {
    if (this.compositionGroup?.id === id) return;
    this.finishComposition();
    this.compositionGroup = {
      id,
      before: this.snapshot(),
      past: [...this.past],
      future: [...this.future],
      diagnostic: this.diagnostic,
      unresolvedIntent: this.unresolvedIntent,
    };
  }

  private compactComposition(): void {
    const group = this.compositionGroup;
    if (!group) return;
    const current = this.snapshot();
    if (sameSnapshot(current, group.before)) {
      this.past = [...group.past];
      this.future = [...group.future];
    } else {
      this.past = group.continuesTableEscape ? [...group.past] : [...group.past, group.before];
      this.future = [];
    }
  }

  finishComposition(): void {
    if (!this.compositionGroup) return;
    this.compactComposition();
    this.compositionGroup = null;
  }

  startComposition(): void {
    this.compositionEpoch++;
    this.composing = true;
    this.compositionStartRaw = this.currentRaw;
  }

  beginComposition(): void {
    this.startComposition();
  }

  cancelComposition(): boolean {
    const group = this.compositionGroup;
    if (group) {
      this.restore(group.before);
      this.past = group.past;
      this.future = group.future;
      this.diagnostic = group.diagnostic;
      this.unresolvedIntent = group.unresolvedIntent;
      this.compositionGroup = null;
      this.version++;
    }
    return this.endComposition();
  }

  endComposition(): boolean {
    if (this.projection.compositionOwner) {
      const before = this.snapshot();
      try {
        this.compositionOwnerContext(this.projection.compositionOwner);
        const parsed = this.parseSource(this.currentRaw);
        const selection = cloneSelection(this.rawSelection);
        this.state = createInkoraProjectionState(parsed.doc, this.options);
        this.projection = { kind: 'exact', reason: '组合输入稳定后派生 canonical 投影', anchors: [], provenance: [] };
        if (!this.setRawSelection(selection.anchor, selection.head, selection.affinity)) throw Error(this.diagnostic);
      } catch (error) {
        this.restore(before);
        this.diagnostic = `组合输入结算失败，候选和原文已保留，再次保存可重试：${error instanceof Error ? error.message : String(error)}`;
        this.compositionSettlementError = this.diagnostic;
        this.unresolvedIntent ??= { description: this.diagnostic, raw: before.raw };
        return false;
      }
    }
    if (this.compositionSettlementError && this.unresolvedIntent?.description === this.compositionSettlementError) {
      this.unresolvedIntent = null;
      this.diagnostic = '';
    }
    this.compositionSettlementError = null;
    const changed = this.compositionStartRaw !== undefined &&
      this.compositionStartRaw !== this.currentRaw;
    this.composing = false;
    this.compositionStartRaw = undefined;
    if (!this.compositionGroup) {
      if (changed) this.logicalRevision++;
      return true;
    }
    this.compactComposition();
    this.finishComposition();
    if (changed) this.logicalRevision++;
    return true;
  }

  private accept(raw: string, target: EditorState, patches: NativePatch[], before: Snapshot, reason: string, sourceCaret?: number, mapping?: Transaction['mapping'], compositionOwner?: CompositionHeadingOwner, sourceBoundary?: NativeAnchor, consumedPrefix = false, placement?: NativePlacement, selectionProof?: 'list' | RawSelection): void {
    const keepListSelection = selectionProof === 'list';
    const headingSelection = typeof selectionProof === 'object' ? selectionProof : undefined;
    const parsed = this.parseSource(raw);
    const needsAnchorReproof = mapping && this.projection.anchors.some(anchor =>
      patches.some(patch => patch.from < anchor.raw && anchor.raw < patch.to));
    let exactTargetLedger = needsAnchorReproof && !parsed.issues.length && parsed.doc.eq(target.doc)
      ? this.cachedBaseLedger(raw, parsed)
      : undefined;
    this.currentRaw = raw;
    this.issues = parsed.issues;
    const mappedAnchors = this.projection.anchors.flatMap(anchor => {
      const visualResult = mapping?.mapResult(anchor.visual, -1);
      const visual = visualResult?.pos ?? anchor.visual;
      // A whole-node replacement can collapse text anchors onto its wrapper boundary.
      if (visualResult?.deletedAcross && !target.doc.resolve(visual).parent.isTextblock) return [];
      if (placement?.sourceBoundary && visualResult?.deletedAcross) {
        const oldCaret = before.state.doc.resolve(anchor.visual);
        // A bound edit publishes the surviving insertion point. An anchor
        // inside a removed empty paragraph must not become a wrapper anchor.
        if (oldCaret.parent.type.name === 'paragraph' && oldCaret.parent.content.size === 0) return [];
      }
      let mappedRaw = mapRawOffset(anchor.raw, patches, keepListSelection ? 1 : -1);
      let rebound = false;
      if (exactTargetLedger && !visualResult?.deletedAcross &&
          patches.some(patch => patch.from < anchor.raw && anchor.raw < patch.to)) {
        const proven = visualToSource(exactTargetLedger, visual, visual, {
          collapsedAffinity: before.rawSelection.affinity,
        });
        if (!proven.ok) throw Error(`owner 改写后的 anchor 无法重证：${proven.reason}`);
        mappedRaw = sourceCaret !== undefined && target.selection.empty &&
          visual === target.selection.head ? sourceCaret : proven.head;
        rebound = true;
      }
      return [{
        visual,
        raw: mappedRaw,
        reason: rebound ? `${anchor.reason}；owner 改写后按目标 ledger 重证` :
          visualResult?.deletedAcross ? `${anchor.reason}；替换跨越旧 anchor，绑定左边界` : anchor.reason,
      }];
    });
    const published = placement?.sourceBoundary;
    if (published) {
      // A contract's newly created insertion point replaces former caret aliases
      // at that visual position. Legacy syntax-affinity anchors remain unchanged.
      for (let index = mappedAnchors.length - 1; index >= 0; index--) {
        if (mappedAnchors[index].visual === published.pmPos && mappedAnchors[index].raw !== published.sourceOffset) mappedAnchors.splice(index, 1);
      }
      mappedAnchors.push({ visual: published.pmPos, raw: published.sourceOffset, reason: published.reason ?? reason });
    } else if (sourceBoundary) mappedAnchors.push({ visual: sourceBoundary.pmPos, raw: sourceBoundary.sourceOffset, reason: sourceBoundary.reason ?? '已接受inline关闭语法后的空白起点' });
    // A consumed list marker has no remaining visual character boundary.
    // The same parse's empty-item insertion span proves the new label caret.
    if (parsed.doc.eq(target.doc) && consumedPrefix && sourceCaret !== undefined && target.selection.empty) {
      const emptyItem = this.cachedBaseLedger(raw, parsed).spans.some(span => span.role === 'insertion-anchor' &&
        span.syntax === 'empty-list-item' && span.sourceStart === sourceCaret && span.sourceEnd === sourceCaret &&
        span.visualStart === target.selection.head && span.visualEnd === target.selection.head);
      if (emptyItem) for (let index = mappedAnchors.length - 1; index >= 0; index--) {
        if (mappedAnchors[index].visual === target.selection.head && mappedAnchors[index].raw !== sourceCaret) mappedAnchors.splice(index, 1);
      }
    }
    const oldAnchorCount = mappedAnchors.length;
    const step = target.selection;
    if (sourceCaret !== undefined) mappedAnchors.push({ visual: step.head, raw: sourceCaret, reason });
    const validatedAnchors: ProjectionAnchor[] = [];
    for (const [index, anchor] of mappedAnchors.entries()) {
      if (anchor.visual < 0 || anchor.visual > target.doc.content.size) throw Error(`投影 anchor 的 PM 位置 ${anchor.visual} 越界`);
      const boundaryError = this.boundaryError(raw, anchor.raw);
      if (boundaryError) {
        // A text edit can merge two old graphemes. Retire only a former
        // boundary proven to be inside the same new visible raw/PM unit.
        // Never snap BOM/CRLF/surrogate boundaries or the new caret anchor.
        if (index < oldAnchorCount && !rawCodeUnitBoundaryError(raw, anchor.raw) &&
            !parsed.issues.length && parsed.doc.eq(target.doc)) {
          exactTargetLedger ??= this.cachedBaseLedger(raw, parsed);
          if (exactTargetLedger.spans.some(span =>
            span.visible && span.visualStart !== undefined && span.visualEnd !== undefined &&
            span.sourceStart < anchor.raw && anchor.raw < span.sourceEnd &&
            span.visualStart < anchor.visual && anchor.visual < span.visualEnd)) continue;
        }
        throw Error(`投影 anchor 映射失败：${boundaryError}`);
      }
      validatedAnchors.push(anchor);
    }

    if (parsed.issues.length) {
      this.state = createInkoraProjectionState(parsed.doc, this.options);
      this.rawSelection = { anchor: Math.min(raw.length, sourceCaret ?? patches.at(-1)?.from ?? 0), head: Math.min(raw.length, sourceCaret ?? patches.at(-1)?.from ?? 0), affinity: 'right' };
      this.projection = { kind: 'exact', reason: '含混原文的保守保护投影', anchors: [], provenance: parsed.issues.map(issue => issue.message) };
    } else if (parsed.doc.eq(target.doc)) {
      this.state = target;
      this.projection = { kind: 'exact', reason: '当前原文与 PM 投影精确一致', anchors: dedupeAnchors(validatedAnchors), provenance: [reason] };
      try {
        if (keepListSelection) {
          const { anchor, head, affinity } = before.rawSelection;
          if (!this.setRawSelection(mapRawOffset(anchor, patches, 1), mapRawOffset(head, patches, 1), affinity) ||
              !this.state.selection.eq(target.selection) || !this.hasExactVisualSelection()) {
            throw Error('列表格式修改后的有向选区无法准确映射');
          }
        } else if (!headingSelection) this.rawSelection = this.updateSelectionFromState(this.state);
      } catch (error) {
        if (sourceCaret === undefined) throw error;
        this.rawSelection = { anchor: sourceCaret, head: sourceCaret, affinity: 'right' };
        if (!this.setRawSelection(sourceCaret, sourceCaret, 'right')) {
          throw Error(`接受后原文 ${sourceCaret} 映射失败：${this.diagnostic}`);
        }
      }
    } else {
      this.state = target;
      this.projection = { kind: 'anchored', compositionOwner, reason, anchors: dedupeAnchors(validatedAnchors), provenance: [reason, ...patches.map(patch => `${patch.from}..${patch.to} -> ${JSON.stringify(patch.insert)}`)] };
      this.projectionContext();
      if (!headingSelection) this.rawSelection = this.updateSelectionFromState(this.state);
    }
    if (headingSelection && (!this.setRawSelection(headingSelection.anchor, headingSelection.head, headingSelection.affinity) ||
        !this.state.selection.eq(target.selection) || !this.hasExactVisualSelection())) {
      throw Error('标题升降后的有向选区无法准确映射');
    }
    if (!this.compositionGroup) { this.past.push(before); this.future = []; }
    if (this.projection.compositionOwner) this.projection = { ...this.projection,
      compositionOwner: { ...this.projection.compositionOwner, version: this.version + 1 } };
    this.version++;
    this.unresolvedIntent = null;
    this.diagnostic = '';
  }

  canApplyFormat(transaction: Transaction): boolean {
    if (transaction.docChanged) return this.provesDocumentChange(transaction);
    if (this.draft || !this.saveEligible || transaction.before !== this.state.doc) return false;
    return transaction.storedMarksSet;
  }

  tableCommandProof(tablePos: number): (transaction: Transaction) => boolean {
    const full = (transaction: Transaction) => this.provesDocumentChange(transaction);
    if (this.issues.length) return full;
    const state = this.state;
    const before = state.doc.nodeAt(tablePos);
    const { ranges, parsedDoc } = this.projectionContext();
    const range = ranges.find(owner => owner.pos === tablePos && owner.kind === 'table');
    if (!range || before?.type.name !== 'table' || !parsedDoc.eq(state.doc)) return full;

    const raw = this.currentRaw;
    const prefix = raw.slice(Math.max(0, range.start - 4), range.start);
    const suffix = raw.slice(range.end, range.end + 4);
    const eol = /^(?:\r\n|\n)/.exec(suffix)?.[0] ?? '';
    const first = range.start === (raw.startsWith('\uFEFF') ? 1 : 0);
    if ((!first && !/(?:\r\n|\n){2}$/.test(prefix)) ||
        (range.end + eol.length !== raw.length && !/^(?:\r\n|\n){2}/.test(suffix))) return full;

    // 局部表格保留末行自己的换行。引用使用整篇解析已决定的值，
    // 表外定义的原文范围仍由整篇账本持有。
    const tableRaw = raw.slice(range.start, range.end) + eol;
    const anchors: ProjectionAnchor[] = [];
    for (const anchor of this.projection.anchors) {
      const inSource = anchor.raw >= range.start && anchor.raw <= range.end;
      const inProjection = anchor.visual >= tablePos && anchor.visual <= tablePos + before.nodeSize;
      if (inSource !== inProjection) return full;
      if (inSource) anchors.push({ ...anchor, raw: anchor.raw - range.start, visual: anchor.visual - tablePos });
    }
    const { anchor, head, affinity } = this.rawSelection;
    const local = new SourceAuthoritySession(tableRaw, {}, {
      anchor: anchor - range.start, head: head - range.start, affinity,
    }, this.parseSource(raw).effectiveReferences);
    const isolated = local.state.doc.firstChild;
    if (local.state.doc.childCount !== 1 || !isolated?.eq(before) || local.parseSource(tableRaw).tokenEvidence.references.length ||
        local.state.selection.anchor !== state.selection.anchor - tablePos ||
        local.state.selection.head !== state.selection.head - tablePos) return full;
    local.projection = { ...local.projection, anchors: dedupeAnchors([...local.projection.anchors, ...anchors]) };

    return transaction => {
      const meta = transaction.getMeta('inkoraTableCommand') as TableCommandMeta | undefined;
      const replacement = transaction.doc.nodeAt(tablePos);
      const anchor = transaction.selection.anchor - tablePos;
      const head = transaction.selection.head - tablePos;
      if (!meta || meta.tablePos !== tablePos || meta.type === 'delete_table' ||
          this.state !== state || transaction.before !== state.doc ||
          replacement?.type !== before.type || Math.min(anchor, head) < 1 ||
          Math.max(anchor, head) >= replacement.nodeSize) return full(transaction);
      const candidate = local.state.tr;
      const alignment = tableCommandAlignment(meta.type);
      if (alignment?.allColumns) {
        for (const step of transaction.steps) {
          const change = step.toJSON();
          const position = change.pos - tablePos;
          if (change.stepType !== 'attr' || change.attr !== 'alignment' || change.value !== alignment.alignment ||
              !Number.isInteger(position) || position <= 0 || position >= before.nodeSize) return full(transaction);
          const cell = candidate.doc.nodeAt(position);
          if (cell?.type.name !== 'table_cell' && cell?.type.name !== 'table_header') return full(transaction);
          candidate.setNodeAttribute(position, 'alignment', alignment.alignment);
        }
      } else {
        const step = transaction.steps[0]?.toJSON();
        if (transaction.steps.length !== 1 || step?.stepType !== 'replace' ||
            step.from !== tablePos || step.to !== tablePos + before.nodeSize) return full(transaction);
        candidate.replaceWith(0, isolated.nodeSize, replacement);
      }
      candidate.setSelection(TextSelection.create(candidate.doc, anchor, head))
        .setMeta('inkoraTableCommand', { ...meta, tablePos: 0 });
      const proved = local.provenDocumentChange(candidate);
      // 前面存在其他块时，缩进表头可能被前面的列表接管。即使
      // 该候选独立解析为表格，也需要在完整上下文重新核对。
      if (proved && (first || !/^[\t ]/.test(proved.currentRaw)) &&
          !proved.parseSource(proved.currentRaw).tokenEvidence.references.length) return true;
      return full(transaction);
    };
  }

  provesDocumentChange(transaction: Transaction): boolean {
    return this.provenDocumentChange(transaction) !== undefined;
  }

  prepareTableCommand(transaction: Transaction): boolean {
    const proof = this.provenDocumentChange(transaction);
    if (!proof) return false;
    // 紧随的提交复用同一原文候选的解析和基础账本。
    this.parsedSourceCache = proof.parsedSourceCache;
    this.baseLedgerCache = proof.baseLedgerCache;
    return true;
  }

  captureTableAlignment(transaction: Transaction): (() => boolean) | undefined {
    const trial = this.provenDocumentChange(transaction);
    if (!trial) return;
    const plan = { state: this.state, version: this.version, selection: this.rawSelection, trial };
    return () => this.applyProvenEdit(plan, { allowUnresolvedIntent: true });
  }

  captureTableFormatting(tablePos: number): (() => boolean) | undefined {
    if (this.draft || !this.canProveDocumentChange) return;
    const { state, version, rawSelection: selection, currentRaw: raw } = this;
    try {
      const before = this.parseSource(raw);
      if (before.issues.length || !before.doc.eq(state.doc)) return;
      const tablePositions: number[] = [];
      before.doc.descendants((node, pos) => {
        if (node.type.name === 'table') tablePositions.push(pos);
      });
      const index = tablePositions.indexOf(tablePos);
      const tables = before.tokenEvidence.tokens.filter(token => token.type === 'table_open');
      if (index < 0 || tables.length !== tablePositions.length) return;
      const table = tables[index];
      const patches = planTableFormatting(raw, table);
      if (!patches?.length || patches.some(patch => before.opaqueSpans.some(span =>
        patch.from < span.sourceEnd && span.sourceStart < patch.to))) return;
      const candidate = applyNativePatches(raw, patches);
      const trial = this.createEditTrial();
      const after = trial.parseSource(candidate);
      if (after.issues.length || !after.doc.eq(state.doc)) return;
      const formattedTables = after.tokenEvidence.tokens.filter(token => token.type === 'table_open');
      const formatted = formattedTables[index];
      if (formattedTables.length !== tables.length || !formatted?.map || !table.map ||
          formatted.map[0] !== table.map[0] || formatted.map[1] !== table.map[1] ||
          planTableFormatting(candidate, formatted)?.length !== 0) return;
      // The projection is unchanged. Commit only the source patches and
      // rebuild the position evidence against that same directed selection.
      // An insertion between adjacent pipes moves the canonical empty-cell
      // anchor to the end of the new padding. Retire affected raw aliases so
      // the candidate ledger proves both endpoints, including empty cells.
      trial.projection = { ...trial.projection, anchors: trial.projection.anchors.filter(anchor =>
        !patches.some(patch => patch.from <= anchor.raw && anchor.raw <= patch.to)) };
      const transaction = state.tr;
      trial.accept(candidate, state.apply(transaction), patches, trial.snapshot(),
        '菜单格式化表格', undefined, transaction.mapping);
      if (!trial.hasExactVisualSelection()) return;
      return () => this.applyProvenEdit({ state, version, selection, trial }, { allowUnresolvedIntent: true });
    } catch {
      // Ambiguous row ownership or selection mapping leaves the menu disabled.
    }
  }

  private provenDocumentChange(transaction: Transaction): SourceAuthoritySession | undefined {
    if (!transaction.docChanged || this.draft || !this.canProveDocumentChange || transaction.before !== this.state.doc) return;
    // 在隔离会话验证同一个事务，失败的原文候选及历史只留在该会话。
    const trial = this.createEditTrial();
    if (trial.dispatchTransaction(transaction) && trial.currentRaw !== this.currentRaw && trial.saveEligible) return trial;
  }

  private createEditTrial(): SourceAuthoritySession {
    const trial = new SourceAuthoritySession('', this.options, undefined, this.inheritedReferences);
    trial.restore(this.snapshot());
    trial.epoch = this.epoch;
    trial.version = this.version;
    trial.preferredEol = this.preferredEol;
    trial.parsedSourceCache = this.parsedSourceCache;
    trial.baseLedgerCache = this.baseLedgerCache;
    const context = this.projectionContextCache;
    if (context?.projection === this.projection) {
      trial.projectionContextCache = { ...context, projection: trial.projection };
    }
    return trial;
  }

  dispatch(transaction: Transaction): boolean {
    const undoShortcut = transaction.getMeta(taskShortcutUndoMeta);
    if (undoShortcut !== undefined) {
      return !transaction.docChanged && transaction.before === this.state.doc &&
        undoShortcut === taskShortcutUndo(this.state) &&
        undoShortcut.before === this.past.at(-1)?.state.doc && this.undo();
    }
    const before = this.currentRaw;
    const accepted = this.dispatchTransaction(transaction);
    if (accepted && before !== this.currentRaw && !this.composing) {
      // A composition-tagged transaction outside an active UI composition is
      // a new logical edit, not permission to reopen an already published
      // composition group.
      this.finishComposition();
      this.logicalRevision++;
    }
    return accepted;
  }

  private dispatchTransaction(transaction: Transaction): boolean {
    if (transaction.before !== this.state.doc) {
      this.diagnostic = '过期事务：事务基线不是当前投影';
      this.unresolvedIntent = { description: this.diagnostic };
      return false;
    }
    const compositionId = transaction.getMeta('composition');
    // Selection-only transactions do not start or seal an input history unit.
    if (transaction.docChanged) {
      if (this.composing) this.beginCompositionGroup(`ui-${this.compositionEpoch}`);
      else if (compositionId !== undefined) this.beginCompositionGroup(compositionId);
      else this.finishComposition();
    }
    if (!transaction.docChanged) {
      try {
        const rawSelection = this.updateSelectionFromState(this.state.apply(transaction));
        this.state = this.state.apply(transaction);
        this.rawSelection = rawSelection;
        this.projection = {
          ...this.projection,
          anchors: dedupeAnchors([
            ...this.projection.anchors,
            { visual: this.state.selection.anchor, raw: rawSelection.anchor, reason: '真实 PM 选区移动' },
            { visual: this.state.selection.head, raw: rawSelection.head, reason: '真实 PM 选区移动' },
          ]),
        };
        const marker = this.pendingMathFence;
        if (marker !== undefined && !this.composing &&
            (Math.min(rawSelection.anchor, rawSelection.head) < marker ||
              Math.max(rawSelection.anchor, rawSelection.head) > marker + 2 ||
              this.state.selection.$head.parent.textContent !== '$$')) {
          this.resolvePendingMathFence(true);
        }
        if (compositionId !== undefined) this.compactComposition();
        return true;
      } catch (error) {
        this.diagnostic = error instanceof Error ? error.message : String(error);
        return false;
      }
    }

    const before = this.snapshot();
    const taskBracketPair = this.taskBracketPair;
    this.taskBracketPair = undefined;
    let attemptedRaw: string | undefined;
    try {
      if (before.projection.expandedLink) {
        if (!this.acceptExpandedLinkEdit(transaction, before)) return false;
        if (compositionId !== undefined) this.compactComposition();
        return true;
      }
      if (transaction.getMeta(taskShortcutInputMeta) !== undefined && (this.composing || compositionId !== undefined)) {
        throw Error('组合输入期间不能转换任务快捷标记');
      }
      // D fragments are read-only in the visual projection, including a
      // selection covering the whole atom. Only an explicit source commit
      // authorizes removing/changing their raw bytes (GATE-002/GATE-004).
      this.state.doc.descendants((node, pos) => {
        if (!['protected_inline', 'protected_block'].includes(node.type.name)) return;
        const mapped = transaction.mapping.mapResult(pos, 1);
        const after = transaction.doc.nodeAt(mapped.pos);
        if (mapped.deleted || after?.type !== node.type ||
            after.attrs.raw !== node.attrs.raw || after.attrs.kind !== node.attrs.kind) {
          throw Error('保护片段只读；完整删除或改写必须在源码中显式提交');
        }
      });
      let tr = transaction;
      const context = this.projectionContext();
      const shortcut = taskShortcutInput(tr);
      if (shortcut && !taskShortcutSourceRange(this.currentRaw, context.ledger, shortcut)) {
        // Escapes and entities may display the same brackets. In that case
        // retain the typed space as a normal edit at the original caret.
        tr = this.state.tr.insertText(' ', shortcut.to);
      }
      const step = tr.steps[0]?.toJSON() as { stepType?: string; from?: number; to?: number; slice?: { content?: Array<{ text?: string }> } } | undefined;
      const insert = step?.stepType === 'replace' && !(step.slice?.content ?? []).some(node => node.text === undefined)
        ? (step.slice?.content ?? []).map(node => node.text ?? '').join('') : '';
      if (step?.from !== undefined && step.from === step.to && /^ +$/.test(insert)) {
        tr = tr.removeMark(step.from, step.from + insert.length);
      }
      const headingStep = tr.getMeta(headingStepMeta);
      let heading: SourceBlockFormatPlan | undefined;
      if (isHeadingStepCommand(headingStep) && this.canProveDocumentChange) {
        const { anchor, head } = this.state.selection;
        const mapped = visualToSource(context.ledger, anchor, head, { collapsedAffinity: before.rawSelection.affinity });
        if (mapped.ok) {
          const reverse = sourceToVisual(context.ledger, mapped.anchor, mapped.head, { collapsedAffinity: before.rawSelection.affinity });
          if (reverse.ok && reverse.anchor === anchor && reverse.head === head) {
            heading = sourceDraftBlockFormatTarget(this.currentRaw, mapped)?.plan(headingStep);
          }
        }
      }
      const headingDoc = heading && this.parseSource(heading.raw).doc;
      const { $head } = tr.selection;
      const leavesEmptyParagraph = headingStep === "formatDecreaseHeading" && tr.selection.empty &&
        $head.parent.type === schema.nodes.paragraph && $head.parent.content.size === 0;
      if (headingStep && (!headingDoc || !(headingDoc.eq(tr.doc) ||
          leavesEmptyParagraph && headingDoc.eq(tr.doc.replace($head.before(), $head.after(), Slice.empty))))) {
        throw Error('标题升降无法保持当前原文或有向选区');
      }
      const caret = heading && tr.selection.empty ? heading.selection.head : undefined;
      const plan: NativePlan = heading ? {
        candidate: heading.raw, patches: heading.patches, kind: 'heading-level',
        ...(caret === undefined ? {} : {
          resolvePlacement: (target: EditorState) => ({
            sourceCaret: caret, sourceBoundary: { pmPos: target.selection.head, sourceOffset: caret },
          }),
        }),
      }
        : planNativeTransaction(this.currentRaw, this.state, context.ranges, tr,
        (position, side = 'any') => {
          try {
            return this.mapVisualEndpoint(position, side);
          } catch (error) {
            throw Error(`事务 PM ${position}/${side} 映射失败：${error instanceof Error ? error.message : String(error)}`);
          }
        }, this.preferredEol, context.ledger,
        this.rawSelection.anchor === this.rawSelection.head ? this.rawSelection.head : undefined,
        this.pendingMathFence === undefined ? raw => this.parseSource(raw) : undefined, this.projection.tableEscapeCaret);
      attemptedRaw = plan.candidate;
      let target = this.state.apply(tr);
      const placement = plan.resolvePlacement?.(target);
      let sourceCaret = placement?.sourceCaret ?? plan.sourceCaret;
      // Only a text replacement proves that the resulting caret belongs at
      // the end of inserted source. Attribute/format patches can be far from
      // the unchanged selection (for example a task marker before its label).
      const textReplacement = step?.stepType === 'replace' &&
        !(step.slice?.content ?? []).some(node => node.text === undefined);
      if (!placement && sourceCaret === undefined && plan.patches.length === 1 && textReplacement) {
        sourceCaret = plan.patches[0].from + plan.patches[0].insert.length;
      }
      const marker = this.pendingMathFence;
      const markerAfterEdit = marker === undefined ? undefined : mapRawOffset(marker, plan.patches, 1);
      if (markerAfterEdit !== undefined && isStandaloneMathFence(plan.candidate, markerAfterEdit)) {
        this.pendingMathFence = markerAfterEdit;
      } else {
        this.pendingMathFence = undefined;
        const head = target.selection.$head;
        if (!this.composing && (insert === '$' || insert === '$$') && textReplacement && sourceCaret !== undefined &&
            head.depth === 1 && head.parent.type.name === 'paragraph' &&
            head.parent.textContent === '$$' && head.parentOffset === 2 &&
            isStandaloneMathFence(plan.candidate, sourceCaret - 2)) {
          this.pendingMathFence = sourceCaret - 2;
        }
      }
      const parsed = this.parseSource(plan.candidate);
      if (plan.kind === 'list-format' && !parsed.doc.eq(target.doc)) {
        // Numbering and tightness come from the unchanged Markdown markers
        // and spacing. The planner has already proved the moved item tree.
        const layout = target.tr;
        parsed.doc.descendants((node, pos) => {
          if (['bullet_list', 'ordered_list'].includes(node.type.name) && !node.sameMarkup(layout.doc.nodeAt(pos)!)) {
            layout.setNodeMarkup(pos, undefined, node.attrs);
          }
        });
        const { anchor, head } = target.selection;
        target = target.apply(layout.setSelection(TextSelection.create(layout.doc, anchor, head)));
      }
      const completedTaskCaret = !placement && !this.composing
        ? completedTaskMarkerCaret(before.raw, before.state.doc, context.ledger, plan, parsed, target.doc)
        : undefined;
      sourceCaret = completedTaskCaret ?? sourceCaret;
      const compositionOwner = this.planCompositionOwner(plan, target);
      if (this.projection.compositionOwner && !compositionOwner && !parsed.doc.eq(target.doc)) throw Error('组合输入事务超出已证明 owner');
      // Empty ATX delimiter whitespace belongs to the source prefix, never to
      // an editable body. Finish that projection before a native IME opens a
      // marked range; trimming its first candidate would invalidate that range.
      const emptyAtxPrefix = !this.composing && plan.kind === 'text' && plan.patches.length === 1 &&
        /^ +$/.test(plan.patches[0].insert) && parsed.doc.childCount === target.doc.childCount &&
        parsed.doc.content.content.some((node, index) => node.type.name === 'heading' &&
          node.attrs.style === 'atx' && node.content.size === 0 &&
          node.sameMarkup(target.doc.child(index)) && /^ +$/.test(target.doc.child(index).textContent) &&
          parsed.doc.content.content.every((other, sibling) => sibling === index || other.eq(target.doc.child(sibling))));
      let listGap: ProjectionContext | null = null;
      if (!parsed.issues.length && (target.doc.childCount >= parsed.doc.childCount + 2 ||
          (target.doc.content.size > parsed.doc.content.size && target.selection.$head.depth > 1 &&
            target.selection.$head.node(-1).type.name === 'blockquote' && target.selection.$head.parent.content.size === 0))) {
        const gapAnchors = this.projection.anchors.map(anchor => ({ visual: tr.mapping.map(anchor.visual, -1),
          raw: mapRawOffset(anchor.raw, plan.patches, -1) }));
        if (sourceCaret !== undefined) gapAnchors.push({ visual: target.selection.head, raw: sourceCaret });
        listGap = listGapProjection(plan.candidate, parsed, target.doc, gapAnchors, baseLedger(plan.candidate, parsed));
      }
      if (!compositionOwner && !listGap && !parsed.issues.length && !parsed.doc.eq(target.doc) &&
          (emptyAtxPrefix || (!literalParagraphProjection(plan.candidate, parsed, target.doc) &&
          !ownerTrailingWhitespaceProjection(plan.candidate, parsed, target.doc) && !comparableDoc(parsed.doc).eq(comparableDoc(target.doc))))) {
        const proof = (!this.composing && plan.kind === 'list-join' && sameListContent(parsed.doc, target.doc)
          ? 'semantic-contract: joined list spacing follows the exact parser-derived tightness' : null)
          ?? implicitLinkReprojectionProof(before.raw, context.ledger, plan, parsed, target.doc, tr.mapping)
          ?? semanticReprojectionProof(before.raw, before.state.doc, before.projection, plan, parsed.doc, target.doc);
        if (!proof) throw Error('parser 与 PM 事务的语义差异没有共享字节/意图契约，已原子拒绝');
        const semanticCaret = sourceCaret ?? plan.patches.at(-1)!.from + plan.patches.at(-1)!.insert.length;
        this.currentRaw = plan.candidate;
        this.state = createInkoraProjectionState(parsed.doc, this.options);
        this.projection = {
          kind: 'exact',
          reason: `有界语义投影更新：${plan.kind}`,
          anchors: [],
          provenance: [proof, ...plan.patches.map(patch => `${patch.from}..${patch.to} -> ${JSON.stringify(patch.insert)}`)],
        };
        this.issues = parsed.issues;
        this.rawSelection = { anchor: semanticCaret, head: semanticCaret, affinity: 'right' };
        if (!this.setRawSelection(semanticCaret, semanticCaret, 'right')) throw Error(this.diagnostic);
        if (completedTaskCaret !== undefined && taskBracketPair?.doc === before.state.doc &&
            before.state.selection.empty && taskBracketPair.head === before.state.selection.head) {
          rememberTaskPairClosure(this.state);
        }
        if (!this.compositionGroup) { this.past.push(before); this.future = []; }
        this.version++;
        this.unresolvedIntent = null;
        this.diagnostic = '';
        if (compositionId !== undefined) this.compactComposition();
        return true;
      }
      const selectionProof = heading ? { ...heading.selection, affinity: before.rawSelection.affinity }
        : plan.kind === 'list-format' && !placement ? 'list' : undefined;
      this.accept(plan.candidate, target, plan.patches, before, `PM ${plan.kind}`, sourceCaret, tr.mapping, compositionOwner,
        plan.sourceBoundary, plan.kind === 'projection-sync', placement, selectionProof);
      if (taskShortcutInput(tr)) rememberTaskShortcutUndo(this.state, tr);
      if (plan.kind === 'table-escape' && sourceCaret !== undefined) {
        this.projection = { ...this.projection, tableEscapeCaret: target.selection.head };
      } else if (plan.continuesTableEscape) {
        // The first text in the new paragraph shares the escape's undo unit.
        if (this.compositionGroup) this.compositionGroup.continuesTableEscape = true;
        else this.past.pop();
      }
      if (compositionId !== undefined) this.compactComposition();
      return true;
    } catch (error) {
      this.restore(before);
      this.diagnostic = error instanceof Error ? error.message : String(error);
      this.unresolvedIntent = { description: this.diagnostic,
        raw: error instanceof RejectedNativeEdit ? error.candidate : attemptedRaw };
      if (compositionId !== undefined) this.compactComposition();
      return false;
    }
  }

  replaceVisualText(raw: string, edits: readonly VisualTextEdit[]):
    { ok: true; value: { changed: boolean; replacedCount: number } } |
    { ok: false; message: string } {
    if (raw !== this.currentRaw || !this.saveEligible || this.draft) {
      return { ok: false, message: '文档或输入状态已变化，请重新查找' };
    }
    const before = this.snapshot();
    try {
      const ordered = [...edits].sort((a, b) => b.from - a.from);
      const patches: NativePatch[] = [];
      let replacedCount = 0;
      const { ledger } = this.projectionContext();
      const autolinkGroups = new Map<number, {
        owner: SourceLedger['links'][number];
        labelPatches: NativePatch[];
        emitted: Set<NativePatch>;
      }>();
      const boundaries = new Set<number>([0, raw.length]);
      for (const part of segmenter.segment(raw)) {
        boundaries.add(part.index);
        boundaries.add(part.index + part.segment.length);
      }
      let transaction = this.state.tr;
      let previousVisualFrom = this.state.doc.content.size + 1;
      const selectedEdit = edits.find(edit =>
        Math.min(this.state.selection.anchor, this.state.selection.head) === edit.from &&
        Math.max(this.state.selection.anchor, this.state.selection.head) === edit.to);
      let previousFrom = this.state.doc.content.size + 1;
      for (const edit of ordered) {
        if (!Number.isInteger(edit.from) || !Number.isInteger(edit.to) || edit.from < 0 ||
            edit.to <= edit.from || edit.to > previousFrom || edit.to > this.state.doc.content.size ||
            !isWellFormed(edit.insert) || /\r(?!\n)/.test(edit.insert)) {
          throw Error('替换范围、顺序或Unicode无效，整批未应用');
        }
        previousFrom = edit.from;
        const expected = this.state.doc.textBetween(edit.from, edit.to, '', node =>
          node.type.name === 'hard_break' ? '\n' : node.textContent);
        if (expected !== edit.expected) throw Error('替换目标已变化，整批未应用');
        if (edit.insert === expected) continue;
        replacedCount++;
        const from = this.mapVisualEndpoint(edit.from, 'from', ledger);
        const to = this.mapVisualEndpoint(edit.to, 'to', ledger);
        if (from > to || rawBoundaryError(raw, from, boundaries) || rawBoundaryError(raw, to, boundaries)) {
          throw Error('替换目标没有安全原文边界，整批未应用');
        }
        const start = this.state.doc.resolve(edit.from);
        const marks = start.nodeAfter?.marks ?? start.marks();
        const owned = planVisualReplacementPatch(raw, ledger, edit, from, to, marks);
        if (owned.visualTo > previousVisualFrom ||
            this.state.doc.textBetween(edit.to, owned.visualTo, '') !==
              owned.visualInsert.slice(edit.insert.length)) {
          throw Error('替换owner的可视范围重叠或与原文不一致，整批未应用');
        }
        previousVisualFrom = owned.visualFrom;
        transaction = transaction.replaceWith(owned.visualFrom, owned.visualTo,
          owned.visualInsert ? schema.text(owned.visualInsert, owned.marks) : []);
        const eol = raw.slice(from).match(/\r\n|\n/)?.[0] ?? this.preferredEol;
        const patch = { from: owned.from, to: owned.to, insert: owned.insert.replace(/\r\n|\n/g, eol) };
        patches.push(patch);
        const autolink = ledger.links.find(owner => owner.kind === 'autolink' &&
          edit.from >= owner.visual.from && edit.to <= owner.visual.to);
        if (autolink) {
          let group = autolinkGroups.get(autolink.source.from);
          if (!group) {
            group = { owner: autolink, labelPatches: [], emitted: new Set() };
            autolinkGroups.set(autolink.source.from, group);
          }
          group.labelPatches.push({
            from: from - autolink.labelMarkupSource.from,
            to: to - autolink.labelMarkupSource.from,
            insert: edit.insert,
          });
          group.emitted.add(patch);
        }
      }
      if (!patches.length) return { ok: true, value: { changed: false, replacedCount: 0 } };
      for (const { owner, labelPatches, emitted } of autolinkGroups.values()) {
        if (labelPatches.length < 2) continue;
        const label = applyNativePatches(
          raw.slice(owner.labelMarkupSource.from, owner.labelMarkupSource.to), labelPatches,
        );
        for (let index = patches.length - 1; index >= 0; index--) {
          if (emitted.has(patches[index]!)) patches.splice(index, 1);
        }
        patches.push({ from: owner.source.from, to: owner.source.to,
          insert: renderAutolinkLabel(raw, owner, label) });
      }
      // A code owner may contain several matches. Rebuild only its exact raw
      // span once, retaining untouched body bytes while growing delimiters.
      const codeOpens = ledger.spans.filter(span => span.syntax === 'code-open');
      for (const open of codeOpens) {
        const close = ledger.spans.filter(span => span.syntax === 'code-close' && span.sourceStart >= open.sourceEnd)
          .sort((a, b) => a.sourceStart - b.sourceStart)[0];
        if (!close) throw Error('行内代码缺少闭合原文owner');
        const contained = patches.filter(patch => patch.from >= open.sourceEnd && patch.to <= close.sourceStart);
        if (!contained.length) continue;
        let inner = applyNativePatches(raw.slice(open.sourceEnd, close.sourceStart), contained.map(patch => ({
          ...patch, from: patch.from - open.sourceEnd, to: patch.to - open.sourceEnd,
        })));
        const hasPadding = ledger.spans.some(span => span.syntax === 'code-padding' &&
          span.sourceStart === open.sourceEnd && span.sourceEnd === open.sourceEnd + 1);
        if (hasPadding && !/[^ ]/.test(inner.slice(1, -1))) inner = inner.slice(1, -1);
        else if (!hasPadding && (inner.startsWith('`') || inner.endsWith('`') ||
          (inner.startsWith(' ') && inner.endsWith(' ') && /[^ ]/.test(inner)))) inner = ` ${inner} `;
        const runs = [...inner.matchAll(/`+/g)].map(match => match[0].length);
        const delimiter = '`'.repeat(Math.max(open.sourceEnd - open.sourceStart, ...runs.map(width => width + 1)));
        for (let i = patches.length - 1; i >= 0; i--) {
          if (contained.includes(patches[i])) patches.splice(i, 1);
        }
        patches.push({ from: open.sourceStart, to: close.sourceEnd,
          insert: inner.length ? `${delimiter}${inner}${delimiter}` : '' });
      }
      patches.sort((a, b) => b.from - a.from || b.to - a.to);
      for (let index = 1; index < patches.length; index++) {
        if (patches[index].to > patches[index - 1].from) throw Error('原文owner范围重叠，整批未应用');
      }
      const candidate = applyNativePatches(raw, patches);
      if (selectedEdit) {
        transaction = transaction.setSelection(TextSelection.create(
          transaction.doc,
          transaction.mapping.map(selectedEdit.from, -1) + selectedEdit.insert.length,
        ));
      }
      const target = this.state.apply(transaction);
      const parsed = this.parseSource(candidate);
      if (parsed.issues.length || !parsed.doc.eq(target.doc)) {
        throw Error('替换候选与可视意图不一致，整批未应用');
      }
      let sourceCaret: number | undefined;
      if (selectedEdit) {
        const acceptedSelection = visualToSource(
          baseLedger(candidate, parsed),
          target.selection.head,
          target.selection.head,
          { collapsedAffinity: 'left' },
        );
        if (!acceptedSelection.ok) {
          throw Error(`替换后的光标没有安全原文位置：${acceptedSelection.reason}`);
        }
        sourceCaret = acceptedSelection.head;
      }
      this.finishComposition();
      this.accept(candidate, target, patches, before, '整批可视文字替换', sourceCaret, transaction.mapping);
      this.logicalRevision++;
      return { ok: true, value: { changed: true, replacedCount } };
    } catch (error) {
      this.restore(before);
      return { ok: false, message: error instanceof Error ? error.message : String(error) };
    }
  }

  nativeType(text: string, compositionId?: unknown): boolean {
    let tr = this.state.tr.insertText(text);
    if (compositionId !== undefined) tr = tr.setMeta('composition', compositionId);
    return this.dispatch(tr);
  }

  nativeReplace(from: number, to: number, text: string, compositionId?: unknown): boolean {
    let tr = this.state.tr.insertText(text, from, to);
    if (compositionId !== undefined) tr = tr.setMeta('composition', compositionId);
    return this.dispatch(tr);
  }

  nativeEnter(): boolean {
    if (this.composing) return this.guard('Enter');
    this.finishComposition();
    const caret = this.rawSelection.head;
    const eol = eolAt(this.currentRaw, caret);
    const insert = eol + eol;
    const before = this.snapshot();
    const raw = this.currentRaw.slice(0, caret) + insert + this.currentRaw.slice(caret);
    const transaction = this.state.tr.split(this.state.selection.from);
    const target = this.state.apply(transaction);
    try {
      this.accept(raw, target, [{ from: caret, to: caret, insert }], before, '真实 EditorView Enter 拆段', caret + insert.length, transaction.mapping);
      this.logicalRevision++;
      return true;
    } catch (error) {
      this.restore(before);
      this.diagnostic = error instanceof Error ? error.message : String(error);
      this.unresolvedIntent = { description: this.diagnostic, raw: insert };
      return false;
    }
  }

  nativeBackspace(): boolean {
    if (this.composing) return this.guard('Backspace');
    this.finishComposition();
    if (!this.state.selection.empty) return this.nativeType('');
    const caret = this.rawSelection.head;
    if (caret <= (this.currentRaw.startsWith('\uFEFF') ? 1 : 0)) return false;
    let from = caret - 1;
    if (from > 0 && this.currentRaw[from] === '\n' && this.currentRaw[from - 1] === '\r') from--;
    const part = [...segmenter.segment(this.currentRaw.slice(0, caret))].at(-1);
    if (part) from = part.index;
    const before = this.snapshot();
    const raw = this.currentRaw.slice(0, from) + this.currentRaw.slice(caret);
    const parsed = this.parseSource(raw);
    this.currentRaw = raw;
    this.state = createInkoraProjectionState(parsed.doc, this.options);
    this.issues = parsed.issues;
    this.projection = { kind: 'exact', reason: '真实 Backspace 原文边界删除', anchors: [], provenance: [`${from}..${caret}`] };
    this.rawSelection = { anchor: from, head: from, affinity: 'right' };
    if (!this.setRawSelection(from, from, 'right')) { this.restore(before); return false; }
    this.past.push(before); this.future = []; this.version++;
    this.logicalRevision++;
    this.unresolvedIntent = null; this.diagnostic = '';
    return true;
  }

  hasClipboardImagePosition(): boolean {
    const { selection } = this.state;
    return this.saveEligible && !this.draft && selection instanceof TextSelection &&
      selection.$from.sameParent(selection.$to) &&
      selection.$from.parent.type.contentMatch.matchType(schema.nodes.image) !== null;
  }

  canInsertClipboardImage(): boolean {
    const probe = { uri: 'darter-draft://asset/clipboard-image', alt: '', title: null };
    try {
      const { from, to } = this.rawImageReplacement();
      const raw = this.currentRaw.slice(0, from) + markdownImage(probe) + this.currentRaw.slice(to);
      return this.provesClipboardImage(probe, this.parseSource(raw));
    } catch { return false; }
  }

  private rawImageReplacement() {
    const { anchor, head } = this.rawSelection;
    return { from: Math.min(anchor, head), to: Math.max(anchor, head) };
  }

  private provesClipboardImage(value: ManagedImageInsertion, parsed: ReturnType<typeof parse>): boolean {
    const { selection } = this.state;
    if (parsed.issues.length || !this.hasClipboardImagePosition() || !this.hasExactVisualSelection()) return false;
    const node = schema.nodes.image.create({ href: value.uri, alt: value.alt, title: value.title });
    const parsedImage = parsed.doc.nodeAt(selection.from);
    if (parsedImage?.type !== schema.nodes.image) return false;
    // Source delimiters decide whether the image inherits a mark. Compare
    // the whole projection against replacing just the selected inline span.
    return parsed.doc.eq(this.state.tr.replaceSelectionWith(node.mark(parsedImage.marks), false).doc);
  }

  insertImage(value: ManagedImageInsertion, requireClipboardProof = false): boolean {
    if (this.composing) return this.guard('image_import');
    if (this.draftDirty || this.issues.length || this.unresolvedIntent) {
      this.diagnostic = '源码草稿、含混原文或未解决输入存在；图片已由原生保留但不能应用到当前原文';
      return false;
    }
    this.finishComposition();
    const before = this.snapshot();
    try {
      const image = markdownImage(value);
      const { from, to } = this.rawImageReplacement();
      const raw = this.currentRaw.slice(0, from) + image + this.currentRaw.slice(to);
      const parsed = this.parseSource(raw);
      if (parsed.issues.length) throw Error(parsed.issues[0].message);
      if (requireClipboardProof && !this.provesClipboardImage(value, parsed)) return false;
      this.currentRaw = raw;
      this.state = createInkoraProjectionState(parsed.doc, this.options);
      this.issues = [];
      this.projection = {
        kind: 'exact',
        reason: '原生确认资源后应用图片原文事务',
        anchors: [],
        provenance: [`managed image ${from}..${to} -> ${value.uri}`],
      };
      const caret = from + image.length;
      this.rawSelection = { anchor: caret, head: caret, affinity: 'right' };
      if (!this.setRawSelection(caret, caret, 'right')) throw Error(this.diagnostic);
      this.past.push(before);
      if (value.assetID) this.managedImageOwners.set(value.assetID, value.uri);
      this.future = [];
      this.version++;
      this.logicalRevision++;
      this.unresolvedIntent = null;
      this.diagnostic = '';
      return true;
    } catch (error) {
      this.restore(before);
      this.diagnostic = error instanceof Error ? error.message : String(error);
      return false;
    }
  }

  private planManagedImageRewrites(rewrites: readonly ManagedImageRewrite[]) {
    const patches: NativePatch[] = [];
    const acceptedOwners = new Map<string, string>();
    const seenAssets = new Set<string>();
    for (const rewrite of rewrites) {
      if (!rewrite.assetID || seenAssets.has(rewrite.assetID)) throw Error('图片保存映射包含重复 asset owner');
      seenAssets.add(rewrite.assetID);
      markdownImage({ uri: rewrite.to, alt: '', title: null });
      const currentOwner = this.managedImageOwners.get(rewrite.assetID) ?? rewrite.from;
      const hits: number[] = [];
      for (let at = this.currentRaw.indexOf(currentOwner); at >= 0;
        at = this.currentRaw.indexOf(currentOwner, at + currentOwner.length)) hits.push(at);
      if (hits.length !== 1) throw Error(`图片草稿 owner ${rewrite.assetID} 不是唯一当前原文引用`);
      let imageAtoms = 0;
      this.state.doc.descendants(node => {
        if (node.type.name === 'image' && node.attrs.href === currentOwner) imageAtoms++;
      });
      if (imageAtoms !== 1) {
        throw Error(`图片草稿 owner ${rewrite.assetID} 不再对应唯一图片 atom`);
      }
      const from = hits[0];
      if (this.currentRaw.slice(Math.max(0, from - 2), from) !== '](') {
        throw Error(`图片草稿 owner ${rewrite.assetID} 不在行内图片 destination 边界`);
      }
      acceptedOwners.set(rewrite.assetID, rewrite.to);
      if (currentOwner !== rewrite.to) {
        patches.push({ from, to: from + currentOwner.length, insert: rewrite.to });
      }
    }
    return { patches, acceptedOwners };
  }

  previewManagedImageRewrites(
    candidate: string, edited: { start: number; end: number }, rewrites: readonly ManagedImageRewrite[],
  ) {
    try {
      const { patches } = this.planManagedImageRewrites(rewrites);
      const formulaDelta = candidate.length - this.currentRaw.length;
      let formulaShift = 0;
      const mapped = patches.map(patch => {
        if (patch.to <= edited.start) {
          formulaShift += patch.insert.length - (patch.to - patch.from);
          return patch;
        }
        if (patch.from < edited.end) throw Error("公式范围与图片 owner 重叠");
        return { ...patch, from: patch.from + formulaDelta, to: patch.to + formulaDelta };
      });
      const raw = applyNativePatches(candidate, mapped);
      const parsed = parse(raw);
      if (parsed.issues.length) return;
      return { raw, parsed, formulaShift, imageURIs: canonicalImageURIs(parsed.doc) };
    } catch { return; }
  }

  private reconcileHistoryReferenceLinks(
    original: PMNode, updated: PMNode, canonical: Transaction, history: Transaction,
    references: ReadonlyMap<string, string>,
  ): void {
    const link = original.type.schema.marks.link;
    const linkedSpans = (doc: PMNode) => {
      const found: Array<{ pos: number; node: PMNode; mark: PMNode['marks'][number] }> = [];
      doc.descendants((node, pos) => {
        const mark = link.isInSet(node.marks);
        if (node.isInline && mark && references.has(mark.attrs.href)) found.push({ pos, node, mark });
      });
      return found;
    };
    const accepted = linkedSpans(original);
    const visible = canonical === history ? accepted : linkedSpans(history.before);
    let index = 0;
    let offset = 0;
    // Adjacent links can share a text node before the definition changes and
    // split after it. Align affected text units and intersect the actual spans.
    for (const before of accepted) {
      let consumed = 0;
      const target = link.create({ ...before.mark.attrs, href: references.get(before.mark.attrs.href) });
      while (consumed < before.node.nodeSize) {
        const peer = visible[index];
        if (!peer || !peer.mark.eq(before.mark)) throw Error('共享引用的历史投影不一致');
        const width = Math.min(before.node.nodeSize - consumed, peer.node.nodeSize - offset);
        const matches = before.node.isText && peer.node.isText
          ? before.node.text!.slice(consumed, consumed + width) === peer.node.text!.slice(offset, offset + width)
          : consumed === 0 && offset === 0 && before.node.eq(peer.node);
        if (!matches) throw Error('共享引用的历史投影不一致');

        const from = before.pos + consumed;
        const to = from + width;
        const historyOffset = peer.pos + offset - from;
        updated.nodesBetween(from, to, (node, pos) => {
          if (!node.isInline) return;
          const mark = link.isInSet(node.marks);
          if (mark?.eq(before.mark)) return;
          if (!mark?.eq(target)) throw Error('共享引用的原文路径与图片不一致');
          const start = Math.max(from, pos), end = Math.min(to, pos + node.nodeSize);
          canonical.removeMark(start, end, link).addMark(start, end, target);
          if (canonical !== history) {
            history.removeMark(start + historyOffset, end + historyOffset, link)
              .addMark(start + historyOffset, end + historyOffset, target);
          }
        });
        consumed += width;
        offset += width;
        if (offset === peer.node.nodeSize) { index++; offset = 0; }
      }
    }
    if (index !== visible.length || offset) throw Error('共享引用的历史投影不一致');
  }

  private rebasePersistedImages(snapshot: Snapshot): Snapshot {
    const destinations = this.persistedImageDestinations;
    if (!destinations.size) return snapshot;
    const rewriteImages = (transform: Transaction) => {
      let count = 0;
      transform.doc.descendants((node, pos) => {
        const href = node.type.name === 'image' ? destinations.get(node.attrs.href) : undefined;
        if (href !== undefined) {
          transform.setNodeAttribute(pos, 'href', href);
          count++;
        }
      });
      return count;
    };
    const transaction = snapshot.state.tr;
    const count = rewriteImages(transaction);
    if (!count) return snapshot;

    const original = parse(snapshot.raw, snapshot.pendingMathFence, this.inheritedReferences,
      { imageHistoryTargets: new Set(destinations.keys()) });
    const owners = imageDestinationSources(snapshot.raw, original.tokenEvidence.tokens);
    if (owners.length !== count) throw Error('图片历史的图片原文与投影不一致');
    const definitions = new Map<string, ReturnType<typeof referenceDefinitions>[number]>();
    const references = new Map<string, string>();
    const patchesByStart = new Map<number, NativePatch>();
    for (const { href, destination } of owners) {
      const target = destinations.get(href);
      if (target === undefined) throw Error('图片历史含未知管理路径');
      let range: SourceRange;
      if ('referenceKey' in destination) {
        if (!definitions.size) {
          for (const definition of referenceDefinitions(snapshot.raw, original.tokenEvidence.references)) {
            if (!definitions.has(definition.key)) definitions.set(definition.key, definition);
          }
        }
        const definition = definitions.get(destination.referenceKey);
        if (!definition || definition.href !== href) throw Error('图片引用缺少准确的源文件定义');
        references.set(href, target);
        range = definition.destination;
      } else {
        range = destination;
      }
      const patch = { ...range, insert: destinationToken(snapshot.raw, range, target) };
      const existing = patchesByStart.get(range.from);
      if (existing && (existing.to !== patch.to || existing.insert !== patch.insert)) {
        throw Error('图片历史含冲突的原文路径');
      }
      patchesByStart.set(range.from, patch);
    }

    const patches = [...patchesByStart.values()];
    const raw = applyNativePatches(snapshot.raw, patches);
    const mapOffset = (offset: number, side: -1 | 1 = -1) => mapRawOffset(offset, patches, side);
    const pendingMathFence = snapshot.pendingMathFence === undefined
      ? undefined : mapOffset(snapshot.pendingMathFence);
    const parsed = parse(raw, pendingMathFence, this.inheritedReferences);
    const wasExact = original.doc.eq(snapshot.state.doc);
    const canonical = wasExact ? transaction : EditorState.create({ doc: original.doc }).tr;
    if (!wasExact && rewriteImages(canonical) !== count) throw Error('图片历史的图片原文与投影不一致');

    if (references.size) this.reconcileHistoryReferenceLinks(original.doc, parsed.doc, canonical, transaction, references);
    if (!parsed.doc.eq(canonical.doc)) throw Error('更换图片历史路径改变了原文结构');

    const state = snapshot.state.apply(transaction);
    const { anchor, head, affinity } = snapshot.rawSelection;
    const anchorSide = anchor === head ? (affinity === 'left' ? -1 : 1) : anchor < head ? -1 : 1;
    const mappedAnchor = mapOffset(anchor, anchorSide);
    const mappedHead = anchor === head ? mappedAnchor : mapOffset(head, anchorSide === -1 ? 1 : -1);
    const managedImageOwners = new Map(snapshot.managedImageOwners);
    for (const [assetID, uri] of managedImageOwners) {
      const target = destinations.get(uri);
      if (target !== undefined) managedImageOwners.set(assetID, target);
    }
    const sourceCommit = snapshot.sourceCommit;
    return {
      ...snapshot,
      raw, state, pendingMathFence, managedImageOwners,
      projection: { ...snapshot.projection, anchors: snapshot.projection.anchors.map(anchor => ({
        ...anchor, raw: mapOffset(anchor.raw),
      })) },
      issues: parsed.issues,
      rawSelection: { anchor: mappedAnchor, head: mappedHead, affinity },
      sourceCommit: sourceCommit?.raw === snapshot.raw && sourceCommit.doc === snapshot.state.doc
        ? { ...sourceCommit, raw, doc: state.doc } : sourceCommit,
    };
  }

  rewriteManagedImages(rewrites: readonly ManagedImageRewrite[]): boolean {
    if (this.composing) return this.guard('image_save_prepare');
    if (!rewrites.length || this.draftDirty || this.issues.length || this.unresolvedIntent) {
      this.diagnostic = '当前源码草稿、含混原文或未解决输入阻止图片保存路径准备';
      return false;
    }
    this.finishComposition();
    const before = this.snapshot();
    try {
      const { patches, acceptedOwners } = this.planManagedImageRewrites(rewrites);
      if (!patches.length) {
        for (const [assetID, owner] of acceptedOwners) this.managedImageOwners.set(assetID, owner);
        this.diagnostic = '';
        return true;
      }
      const raw = applyNativePatches(this.currentRaw, patches);
      const parsed = this.parseSource(raw);
      if (parsed.issues.length) throw Error(parsed.issues[0].message);
      const mappedAnchor = mapRawOffset(this.rawSelection.anchor, patches, -1);
      const mappedHead = mapRawOffset(this.rawSelection.head, patches, 1);
      this.currentRaw = raw;
      this.state = createInkoraProjectionState(parsed.doc, this.options);
      this.issues = [];
      this.projection = {
        kind: 'exact',
        reason: '首次保存前图片 owner 路径准备事务',
        anchors: [],
        provenance: patches.map(patch => `${patch.from}..${patch.to} -> ${patch.insert}`),
      };
      this.rawSelection = { anchor: mappedAnchor, head: mappedHead, affinity: this.rawSelection.affinity };
      if (!this.setRawSelection(mappedAnchor, mappedHead, this.rawSelection.affinity)) {
        throw Error(this.diagnostic);
      }
      this.past.push(before);
      for (const [assetID, owner] of acceptedOwners) this.managedImageOwners.set(assetID, owner);
      this.future = [];
      this.version++;
      this.logicalRevision++;
      this.unresolvedIntent = null;
      this.diagnostic = '';
      return true;
    } catch (error) {
      this.restore(before);
      this.diagnostic = error instanceof Error ? error.message : String(error);
      return false;
    }
  }

  private guard(command: string): false {
    this.diagnostic = `composition 期间拒绝 ${command}；内容、选区、历史与版本未改变`;
    return false;
  }

  beginSource(): boolean {
    if (this.composing) return this.guard('source_enter');
    this.finishComposition();
    if (this.draft) return true;
    const selection = cloneSelection(this.rawSelection);
    if (this.projection.expandedLink && !this.collapseInlineLink()) return false;
    this.draft = { raw: this.currentRaw, selection };
    return true;
  }

  updateDraft(raw: string, selection = this.draft?.selection): boolean {
    if (!this.draft || !selection) return false;
    this.draft = { raw, selection: cloneSelection(selection) };
    return true;
  }

  cancelSource(): boolean {
    if (this.composing) return this.guard('source_cancel');
    if (!this.draft) return true;
    this.draft = null;
    return true;
  }

  private recordSourceCommit(): void {
    this.sourceCommit = { raw: this.currentRaw, doc: this.state.doc, epoch: this.epoch };
  }

  applySource(persistedImages: readonly ManagedImageRewrite[] = []): boolean {
    if (this.composing) return this.guard('source_apply');
    if (!this.draft) return false;
    const draft = this.draft;
    if (!isWellFormed(draft.raw)) {
      this.diagnostic = '源码草稿含无效 Unicode，无法无损编码为 UTF-8；草稿已保留';
      return false;
    }
    if (/\r(?!\n)/.test(draft.raw)) {
      this.diagnostic = '源码草稿含 bare CR，须先显式转换换行；草稿已保留';
      return false;
    }
    if (draft.raw === this.currentRaw) {
      this.resolvePendingMathFence();
      this.recordSourceCommit();
      this.draft = null;
      return true;
    }
    const anchorError = this.boundaryError(draft.raw, draft.selection.anchor);
    const headError = this.boundaryError(draft.raw, draft.selection.head);
    if (anchorError || headError) { this.diagnostic = anchorError ?? headError ?? '非法源码选区'; return false; }
    const before = this.snapshot();
    try {
      this.pendingMathFence = undefined;
      const parsed = this.parseSource(draft.raw);
      const firstEol = draft.raw.match(/\r\n|\n/)?.[0];
      if (firstEol) this.preferredEol = firstEol === '\r\n' ? '\r\n' : '\n';
      this.currentRaw = draft.raw;
      this.state = createInkoraProjectionState(parsed.doc, this.options);
      this.issues = parsed.issues;
      this.projection = { kind: 'exact', reason: '主动源码提交后重新建立投影', anchors: [], provenance: ['source apply'] };
      this.rawSelection = cloneSelection(draft.selection);
      this.draft = null;
      if (!parsed.issues.length && !this.setRawSelection(
        draft.selection.anchor,
        draft.selection.head,
        draft.selection.affinity,
      )) {
        // 源码模式可以接受保护片段内部的精确原文选区；该选区没有可视
        // 对应时保留原文位置，回到可视模式后使用可信投影默认选区。
        this.rawSelection = cloneSelection(draft.selection);
        this.diagnostic = '';
      }
      this.past.push(before);
      this.future = []; this.version++;
      for (const { assetID, from, to } of persistedImages) {
        this.managedImageOwners.set(assetID, to);
        if (from !== to) this.persistedImageDestinations.set(from, to);
      }
      this.logicalRevision++;
      this.recordSourceCommit();
      this.unresolvedIntent = null; this.diagnostic = '';
      return true;
    } catch (error) {
      this.restore(before);
      this.draft = draft;
      this.diagnostic = error instanceof Error ? error.message : String(error);
      return false;
    }
  }

  saveMemory(): boolean {
    if (this.composing) return this.guard('save');
    this.finishComposition();
    if (!this.saveEligible) { this.diagnostic ||= '当前投影、草稿或未解决意图不具备保存资格'; return false; }
    this.savedRaw = this.currentRaw;
    return true;
  }

  markSaved(raw: string): void {
    this.savedRaw = raw;
  }

  private restoreHistory(snapshot: Snapshot): boolean {
    try {
      // Resource publication survives undo. Rebase only the entry being
      // restored so a save does not parse the entire retained history.
      this.restore(this.rebasePersistedImages(snapshot));
      return true;
    } catch (error) {
      this.diagnostic = error instanceof Error ? error.message : String(error);
      return false;
    }
  }

  undo(): boolean {
    if (this.composing) return this.guard('undo');
    if (this.draftDirty) { this.diagnostic = '源码草稿尚未提交，拒绝 Undo；草稿、原文、历史与选区保持不变'; return false; }
    this.finishComposition();
    const previous = this.past.at(-1);
    if (!previous) return false;
    const current = this.snapshot();
    if (!this.restoreHistory(previous)) return false;
    this.past.pop(); this.future.push(current);
    this.version++; this.unresolvedIntent = null; this.diagnostic = '';
    this.logicalRevision++;
    return true;
  }

  redo(): boolean {
    if (this.composing) return this.guard('redo');
    if (this.draftDirty) { this.diagnostic = '源码草稿尚未提交，拒绝 Redo；草稿、原文、历史与选区保持不变'; return false; }
    this.finishComposition();
    const next = this.future.at(-1);
    if (!next) return false;
    const current = this.snapshot();
    if (!this.restoreHistory(next)) return false;
    this.future.pop(); this.past.push(current);
    this.version++; this.unresolvedIntent = null; this.diagnostic = '';
    this.logicalRevision++;
    return true;
  }

  reopen(raw: string, selection?: RawSelection): boolean {
    if (this.composing) return this.guard('reset');
    this.finishComposition();
    this.pendingMathFence = undefined;
    // Equal bytes in a new document epoch cannot reuse the old PM identity:
    // transactions retained by an old view must fail the baseline guard.
    this.parsedSourceCache = null;
    this.projectionContextCache = null;
    this.rawBoundaryCache = null;
    const parsed = this.parseSource(raw);
    this.currentRaw = raw; this.savedRaw = raw;
    this.sourceCommit = null;
    this.managedImageOwners.clear();
    this.persistedImageDestinations.clear();
    this.preferredEol = raw.match(/\r\n|\n/)?.[0] === '\r\n' ? '\r\n' : '\n';
    this.state = createInkoraProjectionState(parsed.doc, this.options); this.issues = parsed.issues;
    this.projection = { kind: 'exact', reason: 'scratch UTF-8 重开新 epoch', anchors: [], provenance: ['new epoch'] };
    this.past = []; this.future = []; this.draft = null; this.unresolvedIntent = null; this.diagnostic = '';
    this.version = 0; this.epoch++;
    this.logicalRevision = 0;
    const start = raw.startsWith('\uFEFF') ? 1 : 0;
    this.rawSelection = { anchor: start, head: start, affinity: 'right' };
    return selection ? this.setRawSelection(selection.anchor, selection.head, selection.affinity) : true;
  }

  semanticBreak(): 'softbreak' | 'hardbreak' | 'none' {
    let hard = false;
    this.state.doc.descendants(node => { if (node.type.name === 'hard_break') hard = true; });
    if (hard) return 'hardbreak';
    return this.state.doc.textContent.includes('\n') ? 'softbreak' : 'none';
  }

  stateReport(): Record<string, unknown> {
    return {
      epoch: this.epoch,
      currentRaw: this.currentRaw,
      savedRaw: this.savedRaw,
      projection: this.projection,
      rawSelection: this.rawSelection,
      visualSelection: this.state.selection.toJSON(),
      version: this.version,
      undo: this.past.length,
      redo: this.future.length,
      documentDirty: this.documentDirty,
      draftDirty: this.draftDirty,
      saveEligible: this.saveEligible,
      sourceAccessible: this.sourceAccessible,
      issues: this.issues,
      unresolvedIntent: this.unresolvedIntent,
      diagnostic: this.diagnostic,
      composing: this.composing,
      semanticBreak: this.semanticBreak(),
    };
  }
}

export { applyNativePatches, rawBoundaryError };
