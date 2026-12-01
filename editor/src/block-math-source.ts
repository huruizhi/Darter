import type { Node as PMNode } from "prosemirror-model";
import { eolForLine } from "./native-source-edit";
import { parse, type Range } from "./source-document";

export interface BlockMathSource {
  readonly start: number;
  readonly end: number;
  readonly pos: number;
  readonly size: number;
  readonly insertion?: {
    readonly prefix: string;
    readonly suffix: string;
    readonly doc: PMNode;
    readonly from: number;
    readonly to: number;
  };
}

export function planBlockMathInsertion(
  raw: string, parsed: ReturnType<typeof parse>, pos: number, owner?: Range,
): BlockMathSource | undefined {
  let start = owner?.end ?? (raw.startsWith("\uFEFF") ? 1 : 0);
  // Some container ranges own trailing blank lines. The formula goes before
  // that separator, leaving every existing blank line in the original suffix.
  if (owner) {
    const blankLines = /(?:\r?\n[ \t]*)+$/.exec(raw.slice(owner.start, owner.end))?.[0];
    start -= blankLines?.length ?? 0;
  }
  const rest = raw.slice(start);
  if (owner ? rest !== "" && !/^\r?\n/.test(rest) : !/^[ \t\r\n]*$/.test(rest)) return;
  const eol = eolForLine(raw, start);
  const prefix = owner ? eol.repeat(2) : "";
  const suffix = owner
    ? /[^ \t\r\n]/.test(rest) && !/^\r?\n[ \t]*\r?\n/.test(rest) ? eol : ""
    : /^[ \t]+/.test(rest) ? eol : "";
  const canonicalEnd = owner ? owner.pos + owner.size : 0;
  const range: BlockMathSource = {
    start, end: start, pos, size: owner ? 0 : parsed.doc.firstChild!.nodeSize,
    insertion: { prefix, suffix, doc: parsed.doc, from: canonicalEnd,
      to: owner ? canonicalEnd : parsed.doc.content.size },
  };
  const formula = ["$$", "", "$$"].join(eol);
  const candidate = raw.slice(0, start) + prefix + formula + suffix + rest;
  if (matchBlockMathSource(candidate, range, raw.length)) return range;
}

function parseMathCandidate(candidate: string): ReturnType<typeof parse> | undefined {
  try {
    const parsed = parse(candidate);
    if (!parsed.issues.length) return parsed;
  } catch {
    return;
  }
}

export function matchBlockMathSource(candidate: string, range: BlockMathSource, originalLength: number): Range | undefined {
  const parsed = parseMathCandidate(candidate);
  if (parsed) return matchMathRange(parsed, range, candidate.length - originalLength);
}

function matchMathRange(parsed: ReturnType<typeof parse>, range: BlockMathSource, change: number): Range | undefined {
  const { insertion } = range;
  const start = range.start + (insertion?.prefix.length ?? 0);
  const end = range.end + change - (insertion?.suffix.length ?? 0);
  const match = parsed.ranges.find(item => item.start === start && item.end === end);
  if (match?.kind !== "protected_block" || parsed.doc.nodeAt(match.pos)?.attrs.kind !== "math") return;
  if (insertion) {
    const { doc, from, to } = insertion;
    if (!doc.content.cut(0, from).eq(parsed.doc.content.cut(0, match.pos)) ||
        !doc.content.cut(to).eq(parsed.doc.content.cut(match.pos + match.size))) return;
  }
  return match;
}

export function planBlockMathDeletion(
  raw: string, range: BlockMathSource,
): { candidate: string; caret: number; pos: number } | string | undefined {
  const before = parseMathCandidate(raw);
  if (!before) return;
  const owner = matchMathRange(before, range, 0);
  if (!owner || owner.pos !== range.pos || owner.size !== range.size) return;

  // Use one adjacent separator. Recheck the remaining blocks before removing
  // it, since joining the neighbors can change their Markdown interpretation.
  const leading = /(?:\r\n|\n){1,2}$/.exec(raw.slice(Math.max(0, owner.start - 4), owner.start))?.[0];
  const trailing = /^(?:\r\n|\n){1,2}/.exec(raw.slice(owner.end, owner.end + 4))?.[0];
  const start = owner.pos ? owner.start - (leading?.length ?? 0) : owner.start;
  // A document's last line ending belongs to the file unless it separates
  // this formula from another block.
  const end = !owner.pos && before.ranges.length > 1
    ? owner.end + (trailing?.length ?? 0) : owner.end;
  for (const [from, to] of [[start, end], [owner.start, owner.end]]) {
    const candidate = raw.slice(0, from) + raw.slice(to);
    const after = parseMathCandidate(candidate);
    if (!after) continue;
    const remaining = after.ranges.length ? after.doc.content : after.doc.content.cut(0, 0);
    if (before.doc.content.cut(0, owner.pos).eq(remaining.cut(0, owner.pos)) &&
        before.doc.content.cut(owner.pos + owner.size).eq(remaining.cut(owner.pos))) {
      return { candidate, caret: from, pos: owner.pos };
    }
  }
  return "删除会改变相邻 Markdown 块的结构，当前公式已保留。";
}
