import { eolForLine, topLevelBlockContentEnd } from "./native-source-edit";
import { parse } from "./source-document";
import { buildSourceLedger } from "./source-ledger";
import { isWellFormed } from "./source-replacement";
import type { DirectedSelection } from "./source-search";
import { lineTable } from "./source-token-provenance";

export function planDraftCodeBlock(
  raw: string, selection: DirectedSelection,
): { raw: string; caret: number } | undefined {
  if (!isWellFormed(raw) || /\r(?!\n)/.test(raw)) return;
  try {
    const before = parse(raw);
    if (before.issues.length) return;
    const bomEnd = raw.startsWith("\uFEFF") ? 1 : 0;
    const from = Math.max(bomEnd, Math.min(selection.anchor, selection.head));
    const to = Math.max(bomEnd, selection.anchor, selection.head);
    const empty = from === to;
    const touches = (start: number, end: number) => empty
      ? start <= from && from <= end : start < to && from < end;
    if (before.opaqueSpans.some(span => touches(span.sourceStart, span.sourceEnd))) return;
    const { tokens, references } = before.tokenEvidence;
    const lines = lineTable(raw);
    // Parser line ranges also cover code nested in a list or quote.
    if (tokens.some(token => (token.type === "fence" || token.type === "code_block") &&
        token.map && touches(lines[token.map[0]].start, lines[token.map[1] - 1].contentEnd)) ||
        references.some(ref => touches(lines[ref.startLine].start, lines[ref.endLine - 1].contentEnd))) return;
    if (tokens.some(token => token.children?.some(child => child.type === "code_inline"))) {
      const built = buildSourceLedger(raw, before.doc, before.ranges, before.tokenEvidence);
      if (!built.ok || built.ledger.spans.some(span => {
        if (span.role !== "code-text" && !span.syntax.startsWith("code-")) return false;
        if (empty && ((span.syntax === "code-open" && from === span.sourceStart) ||
          (span.syntax === "code-close" && from === span.sourceEnd))) return false;
        return touches(span.sourceStart, span.sourceEnd);
      })) return;
    }

    // The far endpoint of a nonempty selection excludes the next block's first byte.
    let ownerIndex = before.ranges.length - 1;
    while (ownerIndex >= 0 && before.ranges[ownerIndex]!.start > (empty ? to : to - 1)) ownerIndex--;
    const owner = before.ranges[ownerIndex];
    const end = owner ? topLevelBlockContentEnd(raw, owner) : bomEnd;
    const gap = raw.slice(end, to);
    if (/[^ \t\r\n]/.test(gap)) return;
    const at = Math.max(end, to);
    const eol = eolForLine(raw, at);
    const breaksBefore = gap.match(/\n/g)?.length ?? 0;
    const prefix = at === bomEnd ? "" : eol.repeat(Math.max(
      2 - breaksBefore, at > end && raw[at - 1] !== "\n" ? 1 : 0,
    ));
    const fence = "```";
    const block = fence + eol + eol + fence;
    const rest = raw.slice(at);
    let suffix = "";
    if (/[^ \t\r\n]/.test(rest)) {
      if (!/^\r?\n/.test(rest)) suffix = eol + eol;
      else if (!/^\r?\n[ \t]*\r?\n/.test(rest)) suffix = eol;
    } else if (/^[ \t]/.test(rest)) {
      suffix = eol;
    }
    const insertion = prefix + block + suffix;
    const candidate = raw.slice(0, at) + insertion + rest;

    const after = parse(candidate);
    const insertedIndex = ownerIndex + 1;
    const inserted = after.ranges[insertedIndex];
    const start = at + prefix.length;
    if (after.issues.length || after.ranges.length !== before.ranges.length + 1 ||
        inserted?.kind !== "code_block" || inserted.start !== start || inserted.end !== start + block.length ||
        after.doc.nodeAt(inserted.pos)?.content.size !== 0) return;
    const unchanged = before.ranges.every((range, index) => {
      const next = after.ranges[index < insertedIndex ? index : index + 1]!;
      return next.start === range.start + (range.start >= at ? insertion.length : 0) &&
        before.doc.nodeAt(range.pos)!.eq(after.doc.nodeAt(next.pos)!);
    });
    if (unchanged) return { raw: candidate, caret: start + fence.length + eol.length };
  } catch {
    // An unattributed boundary cannot safely host a new block.
  }
}
