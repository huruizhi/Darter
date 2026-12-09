import { Fragment, Slice, type Node as PMNode } from 'prosemirror-model';
import { Decoration, type EditorView } from 'prosemirror-view';
import type { Range } from './source-document';
import type { LedgerSpan, SourceLedger, SourceLinkOwner, SourceRange } from './source-ledger';

export type ExpandedLink = {
  source: SourceRange;
  visual: SourceRange;
  owner?: SourceLinkOwner;
  adjacentAutolinks: SourceRange[];
};
const graphemes = new Intl.Segmenter(undefined, { granularity: 'grapheme' });

export function canExpandLink(raw: string, owner: SourceLinkOwner): boolean {
  return owner.kind !== 'autolink' || raw[owner.source.from] === '<';
}

export function containsLinkPosition(range: SourceRange, pos: number): boolean {
  return range.from <= pos && pos <= range.to;
}

export function proveExpandedLink(raw: string, canonical: PMNode, base: SourceLedger,
  source: SourceRange, previousStart?: number) {
  const { from, to } = source;
  const text = raw.slice(from, to);
  if (!text || /[\r\n]/.test(text)) return;
  const overlaps = (start: number, end: number) => start < to && from < end;
  const owned = base.spans.filter(span => span.sourceStart < span.sourceEnd && overlaps(span.sourceStart, span.sourceEnd));
  let covered = from;
  for (const span of owned) {
    if (span.sourceStart !== covered || span.sourceEnd > to) return;
    covered = span.sourceEnd;
  }
  if (covered !== to) return;

  const visible = owned.filter(span => span.visible && span.visualStart !== undefined && span.visualEnd !== undefined);
  // An empty label has syntax spans but no visible label or link owner. In
  // that case reuse the established position and verify the entire candidate
  // document against the actual transaction at the caller.
  const emptyLabel = owned[0]?.syntax === 'link-label-open' && owned[1]?.syntax === 'link-label-close' &&
    owned.every(span => span.owner === owned[0].owner);
  const left = visible[0]?.visualStart ?? (emptyLabel ? previousStart : undefined);
  const right = visible.at(-1)?.visualEnd ?? left;
  if (left === undefined || right === undefined) return;
  let visualEnd = left;
  for (const span of visible) {
    if (span.visualStart !== visualEnd) return;
    visualEnd = span.visualEnd!;
  }
  const $left = canonical.resolve(left), $right = canonical.resolve(right);
  if (!$left.sameParent($right) || !$left.parent.isTextblock) return;
  let textOnly = true;
  canonical.nodesBetween(left, right, node => { if (node.isInline && !node.isText) textOnly = false; });
  if (!textOnly && previousStart === undefined) return;

  const doc = canonical.replace(left, right, new Slice(Fragment.from(canonical.type.schema.text(text)), 0, 0));
  const visual = { from: left, to: left + text.length };
  const delta = visual.to - right;
  const shift = (pos: number | undefined) => pos === undefined || pos < right ? pos : pos + delta;
  const originalOwner = base.links.find(link => link.source.from === from && link.source.to === to);
  const crossing = base.links.filter(link => overlaps(link.source.from, link.source.to) &&
    (link.source.from < from || link.source.to > to));
  // Removing a delimiter can expose a bare URL that resumes in adjacent text.
  // The adjacent text keeps the parser's mark and remains outside the edit.
  if (crossing.some(link => canExpandLink(raw, link))) return;
  const adjacentAutolinks = crossing.flatMap(link => [
    ...(link.visual.from < left ? [{ from: link.visual.from, to: left }] : []),
    ...(link.visual.to > right ? [{ from: visual.to, to: link.visual.to + delta }] : []),
  ]);
  const removed = new Set(owned);
  const shifted = new Map<LedgerSpan, LedgerSpan>();
  for (const span of base.spans) {
    if (removed.has(span)) continue;
    if (span.visible && span.visualStart !== undefined && span.visualEnd !== undefined &&
        span.visualStart < right && left < span.visualEnd) return;
    const after = span.sourceStart >= to && span.visualStart !== undefined && span.visualStart >= right;
    shifted.set(span, after ? { ...span, visualStart: shift(span.visualStart), visualEnd: shift(span.visualEnd) } : span);
  }
  const literal: LedgerSpan[] = Array.from(graphemes.segment(text), ({ segment, index }) => ({
    sourceStart: from + index, sourceEnd: from + index + segment.length,
    visualStart: left + index, visualEnd: left + index + segment.length,
    visible: true, role: 'text', syntax: 'expanded-link-source', text: segment,
  }));
  const bySource = (a: LedgerSpan, b: LedgerSpan) => a.sourceStart - b.sourceStart || a.sourceEnd - b.sourceEnd;
  const mapRange = (range: Range): Range => range.pos >= right ? { ...range, pos: range.pos + delta }
    : range.pos + range.size >= right ? { ...range, size: range.size + delta } : range;
  const owner = originalOwner && { ...originalOwner, visual };
  const links = base.links.filter(link => !overlaps(link.source.from, link.source.to)).map(link =>
    link.visual.from < right ? link : { ...link, visual: { from: link.visual.from + delta, to: link.visual.to + delta } });
  if (owner) links.push(owner);
  const ledger: SourceLedger = {
    ...base, docSize: doc.content.size, links,
    spans: [...shifted.values(), ...literal].sort(bySource),
    blocks: base.blocks.map(block => {
      const spans = block.spans.flatMap(span => shifted.get(span) ?? []);
      if (block.range.start <= from && to <= block.range.end) spans.push(...literal);
      const range = mapRange(block.range);
      return { ...block, range, spans: spans.sort(bySource), visualText: doc.nodeAt(range.pos)?.textContent ?? block.visualText };
    }),
  };
  return { doc, ledger, mapRange, link: { source, visual, owner, adjacentAutolinks } satisfies ExpandedLink };
}

export function expandedLinkDecorations(link: ExpandedLink | undefined): Decoration[] {
  if (!link) return [];
  const { source, visual, owner } = link;
  const decorations = [Decoration.inline(visual.from, visual.to, { class: 'inkora-inline-link-expanded' })];
  if (!owner) return decorations;
  const add = (from: number, to: number, part: string) => {
    if (from < to) decorations.push(Decoration.inline(visual.from + from - source.from,
      visual.from + to - source.from, { class: `inkora-inline-link-${part}` }));
  };
  add(source.from, owner.labelMarkupSource.from, 'syntax');
  add(owner.labelMarkupSource.from, owner.labelMarkupSource.to, owner.kind === 'autolink' ? 'destination' : 'label');
  if (owner.labelMarkupSource.to < source.to - 1) {
    const destination = owner.hrefSource?.from ?? owner.labelMarkupSource.to + 2;
    add(owner.labelMarkupSource.to, destination, 'syntax');
    add(destination, source.to - 1, 'destination');
  }
  add(source.to - 1, source.to, 'syntax');
  return decorations;
}

export function inlineLinkClickPosition(view: EditorView, event: MouseEvent): { position: number; inside?: number } | undefined {
  const position = view.posAtCoords({ left: event.clientX, top: event.clientY })?.pos;
  if (position === undefined || !(event.target instanceof Element)) return;
  const anchor = event.target.closest('a[href]');
  if (anchor && view.dom.contains(anchor)) {
    const start = view.posAtDOM(anchor, 0);
    const end = view.posAtDOM(anchor, anchor.childNodes.length);
    return { position: Math.max(start, Math.min(position, end)), inside: (start + end) / 2 };
  }
  const edge = view.coordsAtPos(position);
  if (Math.abs(event.clientX - edge.left) <= 4 && event.clientY >= edge.top && event.clientY <= edge.bottom) return { position };
}
