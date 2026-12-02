import { eolForLine, topLevelBlockContentEnd, type NativePatch } from "./native-source-edit";
import { parse, type Range } from "./source-document";
import { isWellFormed } from "./source-replacement";
import type { DirectedSelection } from "./source-search";

function leadingLineEnds(raw: string, start: number, limit: number): number[] {
  const ends: number[] = [];
  let cursor = start;
  while (ends.length < limit) {
    while (raw[cursor] === " " || raw[cursor] === "\t") cursor++;
    if (raw[cursor] === "\r" && raw[cursor + 1] === "\n") cursor++;
    if (raw[cursor] !== "\n") break;
    ends.push(++cursor);
  }
  return ends;
}

type RuleCandidate = {
  patch: NativePatch; ruleStart: number; ruleEnd: number; caret?: number; addedLines: number;
};

export function horizontalRuleCandidates(
  raw: string, owner: Range | undefined, needsParagraph: boolean, fallbackEol: "\r\n" | "\n",
): RuleCandidate[] {
  const bomEnd = raw.startsWith("\uFEFF") ? 1 : 0;
  const end = owner ? topLevelBlockContentEnd(raw, owner) : bomEnd;
  const rest = raw.slice(end);
  const startsWithEol = /^\r?\n/.test(rest);
  const hasFollowingSource = /[^ \t\r\n]/.test(rest);
  if (owner ? rest !== "" && !startsWithEol : hasFollowingSource) return [];
  const anchors = owner ? [end, ...leadingLineEnds(raw, end, 2)] : [end];
  // The new paragraph needs a writable caret line. A second separator after
  // that line keeps following source from joining it as the user types.
  const minAfter = needsParagraph ? (hasFollowingSource ? 4 : 2) : 0;
  const candidates: RuleCandidate[] = [];
  for (const [breaksBefore, at] of anchors.entries()) {
    const eol = eolForLine(raw, at, fallbackEol);
    const marker = at === bomEnd ? "***" : "---";
    const existingEnds = leadingLineEnds(raw, at, minAfter);
    const ownLine = at < raw.length && raw[at] !== "\n" && !raw.startsWith("\r\n", at) ? 1 : 0;
    const addAfter = Math.max(ownLine, minAfter - existingEnds.length);
    // A single EOL can be enough after a heading or rule. Reparse before
    // accepting it, since a paragraph can turn into a Setext heading.
    for (const minBefore of owner && breaksBefore < 2 ? [1, 2] : [0]) {
      const addBefore = Math.max(0, minBefore - breaksBefore);
      const prefix = eol.repeat(addBefore);
      const ruleStart = at + prefix.length;
      const ruleEnd = ruleStart + marker.length;
      const caret = minAfter === 0 ? undefined : addAfter >= 2
        ? ruleEnd + 2 * eol.length
        : ruleEnd + addAfter * eol.length + existingEnds[1 - addAfter] - at;
      candidates.push({ patch: { from: at, to: at, insert: prefix + marker + eol.repeat(addAfter) },
        ruleStart, ruleEnd, caret, addedLines: addBefore + addAfter });
    }
  }
  return candidates.sort((left, right) => left.addedLines - right.addedLines);
}

export function planDraftHorizontalRule(
  raw: string, selection: DirectedSelection,
): { raw: string; caret: number } | undefined {
  if (!isWellFormed(raw) || /\r(?!\n)/.test(raw)) return;
  try {
    const before = parse(raw);
    if (before.issues.length) return;
    const bomEnd = raw.startsWith("\uFEFF") ? 1 : 0;
    const to = Math.max(bomEnd, selection.anchor, selection.head);
    const empty = selection.anchor === selection.head;
    // A nonempty selection ending at the next block's first byte has not
    // touched that block. Whitespace gaps may use the preceding block.
    let ownerIndex = before.ranges.length - 1;
    while (ownerIndex >= 0 && before.ranges[ownerIndex]!.start > (empty ? to : to - 1)) ownerIndex--;
    const owner = before.ranges[ownerIndex];
    const end = owner ? topLevelBlockContentEnd(raw, owner) : bomEnd;
    if (/[^ \t\r\n]/.test(raw.slice(end, to))) return;

    const at = Math.max(end, to);
    const eol = eolForLine(raw, at);
    const atEmptyStart = raw.length === bomEnd;
    const beforeEnds = leadingLineEnds(raw, end, 2).filter(offset => offset <= at);
    const prefix = atEmptyStart ? "" : eol.repeat(Math.max(
      at > end && raw[at - 1] !== "\n" ? 1 : 0, 2 - beforeEnds.length,
    ));
    const marker = atEmptyStart ? "***" : "---";
    const ruleStart = at + prefix.length;
    const ruleEnd = ruleStart + marker.length;
    const minAfter = /[^ \t\r\n]/.test(raw.slice(at)) ? 4 : 2;
    const afterEnds = leadingLineEnds(raw, at, minAfter);
    const needsOwnLine = at < raw.length && raw[at] !== "\n" && !raw.startsWith("\r\n", at);
    const addAfter = Math.max(needsOwnLine ? 1 : 0, minAfter - afterEnds.length);
    const insertion = prefix + marker + eol.repeat(addAfter);
    const candidate = raw.slice(0, at) + insertion + raw.slice(at);
    const caret = addAfter >= 2 ? ruleEnd + 2 * eol.length
      : ruleEnd + addAfter * eol.length + afterEnds[1 - addAfter]! - at;

    const after = parse(candidate);
    const insertedIndex = ownerIndex + 1;
    const inserted = after.ranges[insertedIndex];
    if (after.issues.length || after.ranges.length !== before.ranges.length + 1 ||
        inserted?.kind !== "horizontal_rule" || inserted.start !== ruleStart || inserted.end !== ruleEnd) return;
    const unchanged = before.ranges.every((range, index) => {
      const next = after.ranges[index < insertedIndex ? index : index + 1]!;
      return next.start === range.start + (range.start >= at ? insertion.length : 0) &&
        before.doc.nodeAt(range.pos)!.eq(after.doc.nodeAt(next.pos)!);
    });
    if (unchanged) return { raw: candidate, caret };
  } catch {
    // Unattributed source cannot prove that the new rule has its own block.
  }
}
