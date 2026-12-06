import type { Node as PMNode } from 'prosemirror-model';
import type { parse, Range } from './source-document';
import type { SourceLedger } from './source-ledger';

type GapAnchor = { visual: number; raw: number };

function quotedGapParent(parsed: PMNode, projected: PMNode, anchors: readonly GapAnchor[]) {
  for (const anchor of anchors) {
    if (!Number.isInteger(anchor.visual) || anchor.visual < 0 || anchor.visual > projected.content.size) continue;
    const caret = projected.resolve(anchor.visual);
    if (caret.depth < 2 || caret.parent.type.name !== 'paragraph' || caret.parent.content.size !== 0) continue;
    let sourceParent = parsed;
    for (let depth = 1; depth < caret.depth; depth++) {
      const targetParent = caret.node(depth - 1);
      const index = caret.index(depth - 1);
      const quote = sourceParent.maybeChild(index);
      if (sourceParent.childCount !== targetParent.childCount || quote?.type.name !== 'blockquote' ||
          !quote.sameMarkup(caret.node(depth)) || sourceParent.content.content.some((sibling, at) =>
            at !== index && !sibling.eq(targetParent.child(at)))) break;
      sourceParent = quote;
      if (depth === caret.depth - 1 && caret.node(depth).childCount >= quote.childCount + 2) {
        return { sourceParent, targetParent: caret.node(depth), start: caret.start(depth), depth, owner: caret.index(0) };
      }
    }
  }
  return null;
}

/** A blank source line can temporarily separate two visual fragments of one list. */
export function listGapProjection(raw: string, parsed: ReturnType<typeof parse>, doc: PMNode,
  anchors: readonly GapAnchor[], base: SourceLedger): { parsedDoc: PMNode; ranges: Range[]; ledger: SourceLedger } | null {
  if (doc.content.size < parsed.doc.content.size + 4 || parsed.issues.length ||
      base.sourceLength !== raw.length || base.docSize !== parsed.doc.content.size) return null;
  const scope = doc.childCount >= parsed.doc.childCount + 2
    ? { sourceParent: parsed.doc, targetParent: doc, start: 0, depth: 0, owner: -1 }
    : quotedGapParent(parsed.doc, doc, anchors);
  if (!scope) return null;
  const { sourceParent, targetParent, start, depth, owner } = scope;
  const quotePrefix = `(?:[\\t ]{0,3}>[\\t ]?){${depth}}`;
  const quoteLine = new RegExp(`^${quotePrefix}[\\t ]*$`);
  const quoteGap = new RegExp(`^(?:\\r\\n|\\n)(?:${quotePrefix}[\\t ]*(?:\\r\\n|\\n))+$`);
  const positions: number[] = [];
  targetParent.forEach((_node, pos) => positions.push(start + pos));
  for (let index = 0; index < sourceParent.childCount; index++) {
    const merged = sourceParent.child(index), left = targetParent.maybeChild(index);
    if (!left || !['bullet_list', 'ordered_list'].includes(merged.type.name) || left.type !== merged.type) continue;
    let rightIndex = index + 1;
    while (targetParent.maybeChild(rightIndex)?.type.name === 'paragraph' && targetParent.child(rightIndex).content.size === 0) rightIndex++;
    const count = rightIndex - index - 1, right = targetParent.maybeChild(rightIndex);
    if (count < 1 || !right || right.type !== merged.type || targetParent.childCount !== sourceParent.childCount + count + 1) continue;
    const sameAttrs = (node: PMNode) => Object.keys(merged.attrs).every(key => key === 'tight' || node.attrs[key] === merged.attrs[key]);
    if (!sameAttrs(left) || !sameAttrs(right) || !left.childCount || !right.childCount ||
        !left.content.append(right.content).eq(merged.content)) continue;
    let siblingsMatch = true;
    sourceParent.forEach((node, _pos, sibling) => {
      if (sibling !== index && !node.eq(targetParent.child(sibling < index ? sibling : sibling + count + 1))) siblingsMatch = false;
    });
    if (!siblingsMatch || left.lastChild?.childCount !== 1 || left.lastChild.firstChild?.type.name !== 'paragraph' ||
        right.firstChild?.firstChild?.type.name !== 'paragraph') continue;
    const range = parsed.ranges[depth ? owner : index];
    if (!range || (depth === 0 && positions[index] !== range.pos)) continue;
    const split = positions[index] + 1 + left.content.size;
    const leftBody = split - left.lastChild.nodeSize + 2;
    const leftEnd = leftBody + left.lastChild.firstChild.content.size;
    const leftSpans = base.spans.filter(span => span.visible && span.visualStart !== undefined && span.visualStart >= leftBody && span.visualEnd === leftEnd);
    const rightSpans = base.spans.filter(span => span.visible && span.visualStart === split + 2);
    if (leftSpans.length < 1 || rightSpans.length < 1) continue;
    const lastSource = Math.max(...leftSpans.map(span => span.sourceEnd));
    const newline = raw.indexOf('\n', lastSource);
    if (newline < 0) continue;
    const from = raw[newline - 1] === '\r' ? newline - 1 : newline;
    const rightBody = Math.min(...rightSpans.map(span => span.sourceStart));
    const to = raw.lastIndexOf('\n', rightBody - 1) + 1;
    if (to <= from || (depth && (from < range.start || to > range.end)) ||
        !(depth ? quoteGap : /^[\t \r\n]+$/).test(raw.slice(from, to))) continue;
    const points: number[] = [];
    for (let offset = 0; offset < count; offset++) {
      const visual = positions[index + 1 + offset] + 1;
      const matches = [...new Set(anchors.filter(anchor => anchor.visual === visual && Number.isInteger(anchor.raw) &&
        anchor.raw > from && anchor.raw < to &&
        (depth ? quoteLine.test(raw.slice(raw.lastIndexOf('\n', anchor.raw - 1) + 1, anchor.raw)) : raw[anchor.raw - 1] === '\n') &&
        (raw[anchor.raw] === '\n' || raw.slice(anchor.raw, anchor.raw + 2) === '\r\n')).map(anchor => anchor.raw))];
      if (matches.length !== 1 || (points.length && matches[0] <= points.at(-1)!)) break;
      points.push(matches[0]);
    }
    if (points.length !== count) continue;
    const delta = count * 2 + 2;
    const shift = (pos: number) => pos >= split ? pos + delta : pos;
    const spans = base.spans.map(span => ({ ...span,
      visualStart: span.visualStart === undefined ? undefined : shift(span.visualStart),
      visualEnd: span.visualEnd === undefined ? undefined : shift(span.visualEnd) }));
    points.forEach((point, offset) => spans.push({ sourceStart: point, sourceEnd: point,
      role: 'insertion-anchor', syntax: 'list-gap-paragraph', visible: true, text: '',
      visualStart: positions[index + 1 + offset] + 1, visualEnd: positions[index + 1 + offset] + 1 }));
    const ranges: Range[] = parsed.ranges.flatMap((item, sibling) => {
      if (depth) return [{ ...item, pos: sibling > owner ? item.pos + delta : item.pos,
        size: sibling === owner ? item.size + delta : item.size }];
      if (sibling !== index) return [{ ...item, pos: sibling < index ? item.pos : item.pos + delta }];
      return [{ ...item, end: from, size: left.nodeSize },
        ...points.map((point, offset) => ({ start: point, end: point, pos: positions[index + 1 + offset], size: 2, kind: 'paragraph' })),
        { ...item, start: to, pos: positions[rightIndex], size: right.nodeSize }];
    });
    return { parsedDoc: parsed.doc, ranges, ledger: { ...base, docSize: doc.content.size, spans,
      blocks: ranges.map((item, child) => {
        const owned = spans.filter(span => span.sourceStart >= item.start && span.sourceEnd <= item.end);
        let inlineCount = 0;
        doc.child(child).descendants(node => { if (node.isTextblock && node.type.name !== 'code_block' && node.content.size) inlineCount++; });
        return { range: item, spans: owned, visualText: owned.filter(span => span.visible).map(span => span.text ?? '').join(''), inlineCount };
      }),
      links: base.links.map(link => ({ ...link, visual: { from: shift(link.visual.from), to: shift(link.visual.to) } })),
    } };
  }
  return null;
}

/** List spacing is parser-derived. Indentation may also retain the raw markers in a moved list. */
export function sameListContent(left: PMNode, right: PMNode, options?: { useSourceMarkers: true }): boolean {
  if (left.eq(right)) return true;
  if (left.type !== right.type || left.isText || right.isText || left.childCount !== right.childCount) return false;
  const markup = ['bullet_list', 'ordered_list'].includes(left.type.name)
    ? left.type.create(options?.useSourceMarkers ? right.attrs : { ...left.attrs, tight: right.attrs.tight },
      left.content, left.marks).sameMarkup(right)
    : left.sameMarkup(right);
  if (!markup) return false;
  for (let index = 0; index < left.childCount; index++) if (!sameListContent(left.child(index), right.child(index), options)) return false;
  return true;
}
