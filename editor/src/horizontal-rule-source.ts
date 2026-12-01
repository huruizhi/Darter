import { eolForLine, type NativePatch } from "./native-source-edit";
import type { Range } from "./source-document";

// Scan only the owned trailing whitespace. Scanning forward for a suffix of
// blank lines would repeatedly visit long runs inside a closed code fence.
function blockContentEnd(raw: string, owner: Range): number {
  let end = owner.end;
  let cursor = end;
  while (cursor > owner.start) {
    while (cursor > owner.start && (raw[cursor - 1] === " " || raw[cursor - 1] === "\t")) cursor--;
    if (cursor === owner.start || raw[cursor - 1] !== "\n") break;
    cursor -= raw[cursor - 2] === "\r" ? 2 : 1;
    end = cursor;
  }
  return end;
}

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
  const end = owner ? blockContentEnd(raw, owner) : bomEnd;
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
