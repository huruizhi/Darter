import type { Node as PMNode } from "prosemirror-model";
import { DEFAULT_MERMAID_SOURCE } from "./mermaid-preview";
import { eolForLine, topLevelBlockContentEnd } from "./native-source-edit";
import { parse } from "./source-document";
import { buildSourceLedger } from "./source-ledger";
import { isWellFormed } from "./source-replacement";
import type { DirectedSelection } from "./source-search";
import { lineTable } from "./source-token-provenance";
import { DEFAULT_TABLE_SIZE, validTableSize, type TableSize } from "./table-commands";

type DraftBlock = { text: string; caret: number; matches: (node: PMNode) => boolean };
const draftBlockTypes = {
  code_block: "code_block",
  table: "table",
  math: "protected_block",
  mermaid: "code_block",
};

function planDraftBlock(
  raw: string, selection: DirectedSelection, kind: keyof typeof draftBlockTypes, create: (eol: string) => DraftBlock,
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
    const { tokens, references } = before.tokenEvidence;
    const closedMathFenceEnds = new Set<number>();
    if (kind === "math") {
      for (const token of tokens) {
        if (token.level === 0 && token.type === "inkora_protected_block" && token.meta.inkoraOpaque === "math") {
          closedMathFenceEnds.add(token.meta.inkoraAccepted.sourceEnd);
        }
      }
    }
    if (before.opaqueSpans.some(span => {
      const { sourceStart: start, sourceEnd: end } = span;
      // A formula insertion preserves a fully selected inline formula.
      if (kind === "math" && span.kind === "inline_math" && !empty && from <= start && end <= to) return false;
      if (span.form === "block" && span.kind === "math" && closedMathFenceEnds.has(end) &&
          (empty ? from === end : from <= start && end <= to)) return false;
      return touches(start, end);
    })) return;
    const lines = lineTable(raw);
    // Parser line ranges also cover code nested in a list or quote.
    const touchesCode = tokens.some(token => {
      if ((token.type !== "fence" && token.type !== "code_block") || !token.map) return false;
      const [startLine, nextLine] = token.map;
      const start = Math.max(bomEnd, lines[startLine].start);
      const end = lines[nextLine - 1].contentEnd;
      // A closed fence needs a distinct, parser-confirmed closing line.
      // A lone opening marker can also match the closing line's spelling.
      const closedFence = token.type === "fence" && nextLine > startLine + 1 && token.meta?.inkoraClosed === true;
      const outsideClosedFence = closedFence && empty && from === end && token.level === 0;
      // A whole-fence selection may stop just after the closing marker.
      const allowsWholeFence = kind === "table" || (token.level === 0 && (kind === "math" || kind === "mermaid"));
      const coversClosedFence = allowsWholeFence &&
        closedFence && from <= start && end <= to;
      return !outsideClosedFence && !coversClosedFence && touches(start, end);
    });
    if (touchesCode ||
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
    const block = create(eol);
    const rest = raw.slice(at);
    let suffix = "";
    if (/[^ \t\r\n]/.test(rest)) {
      if (!/^\r?\n/.test(rest)) suffix = eol + eol;
      else if (!/^\r?\n[ \t]*\r?\n/.test(rest)) suffix = eol;
    } else if (/^[ \t]/.test(rest)) {
      suffix = eol;
    }
    const insertion = prefix + block.text + suffix;
    const candidate = raw.slice(0, at) + insertion + rest;

    const after = parse(candidate);
    const insertedIndex = ownerIndex + 1;
    const inserted = after.ranges[insertedIndex];
    const start = at + prefix.length;
    if (after.issues.length || after.ranges.length !== before.ranges.length + 1 ||
        inserted?.kind !== draftBlockTypes[kind] || inserted.start !== start || inserted.end !== start + block.text.length) return;
    // The parser emits one top-level child per range, in the same order.
    // Compare by child index to avoid searching from the start for each range.
    if (!block.matches(after.doc.child(insertedIndex))) return;
    const unchanged = before.ranges.every((range, index) => {
      const nextIndex = index < insertedIndex ? index : index + 1;
      const next = after.ranges[nextIndex]!;
      return next.start === range.start + (range.start >= at ? insertion.length : 0) &&
        before.doc.child(index).eq(after.doc.child(nextIndex));
    });
    if (unchanged) return { raw: candidate, caret: start + block.caret };
  } catch {
    // An unattributed boundary cannot safely host a new block.
  }
}

export function planDraftCodeBlock(raw: string, selection: DirectedSelection) {
  return planDraftBlock(raw, selection, "code_block", eol => ({
    text: ["```", "", "```"].join(eol),
    caret: 3 + eol.length,
    matches: node => node.content.size === 0,
  }));
}

export function planDraftMermaid(raw: string, selection: DirectedSelection) {
  return planDraftBlock(raw, selection, "mermaid", eol => {
    const opening = "```mermaid" + eol;
    const body = DEFAULT_MERMAID_SOURCE.replaceAll("\n", eol);
    return {
      text: opening + body + eol + "```",
      caret: opening.length + body.length,
      matches: node => node.attrs.language === "mermaid" && node.textContent === DEFAULT_MERMAID_SOURCE,
    };
  });
}

export function planDraftMathBlock(raw: string, selection: DirectedSelection) {
  return planDraftBlock(raw, selection, "math", eol => ({
    text: ["$$", "", "$$"].join(eol),
    caret: 2 + eol.length,
    matches: node => node.attrs.kind === "math",
  }));
}

export function planDraftTable(
  raw: string, selection: DirectedSelection, size: TableSize = DEFAULT_TABLE_SIZE,
) {
  if (!validTableSize(size)) return;
  return planDraftBlock(raw, selection, "table", eol => {
    const blank = "|" + "  |".repeat(size.columns);
    const delimiter = "|" + " --- |".repeat(size.columns);
    return {
      text: [blank, delimiter, ...Array<string>(size.rows - 1).fill(blank)].join(eol),
      caret: 2,
      matches: node => {
        const head = node.firstChild;
        const body = node.maybeChild(1);
        return head?.firstChild?.childCount === size.columns && (body?.childCount ?? 0) === size.rows - 1 &&
          (body?.children.every(row => row.childCount === size.columns) ?? true);
      },
    };
  });
}
