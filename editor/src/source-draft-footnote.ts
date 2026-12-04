import { EditorState } from "prosemirror-state";
import { eolForLine, topLevelBlockContentEnd } from "./native-source-edit";
import { nextFootnoteLabel, parse, schema } from "./source-document";
import { buildSourceLedger, sourceToVisual } from "./source-ledger";
import { isWellFormed } from "./source-replacement";
import type { DirectedSelection } from "./source-search";
import { lineTable } from "./source-token-provenance";

export function planDraftFootnote(raw: string, selection: DirectedSelection) {
  if (!isWellFormed(raw) || /\r(?!\n)/.test(raw)) return;
  try {
    const before = parse(raw);
    if (before.issues.length) return;
    const bomEnd = raw.startsWith("\uFEFF") ? 1 : 0;
    const from = Math.min(selection.anchor, selection.head);
    const to = Math.max(selection.anchor, selection.head);
    if (from < bomEnd || to > raw.length) return;
    const ownerIndex = before.ranges.findIndex(range => range.start <= from && to <= range.end);
    const owner = before.ranges[ownerIndex];
    let paragraphIndex = ownerIndex;
    let paragraphPos = owner?.pos ?? 0;
    let end: number;
    let referencePos: number;
    let leadingBreak = "";
    let lineStart = to;
    if (owner) {
      if (owner.kind !== "paragraph") return;
      const built = buildSourceLedger(raw, before.doc, before.ranges, before.tokenEvidence);
      if (!built.ok) return;
      const { ledger } = built;
      const endpointIsText = (offset: number) => ledger.blocks[ownerIndex].spans.some(span =>
        span.visible && span.role === "text" && (span.sourceStart === offset || span.sourceEnd === offset));
      const touches = (start: number, end: number) => from < end && start < to;
      if (!endpointIsText(from) || !endpointIsText(to) ||
          ledger.links.some(link => touches(link.source.from, link.source.to)) ||
          ledger.blocks[ownerIndex].spans.some(span =>
            (span.role === "code-text" || span.syntax.startsWith("code-") || span.role === "image-alt") &&
            touches(span.sourceStart, span.sourceEnd)) ||
          before.opaqueSpans.some(span => touches(span.sourceStart, span.sourceEnd))) return;
      const mapped = sourceToVisual(ledger, from, to);
      if (!mapped.ok || !before.doc.resolve(mapped.anchor).sameParent(before.doc.resolve(mapped.head))) return;
      end = topLevelBlockContentEnd(raw, owner);
      referencePos = mapped.head;
    } else {
      // A physical blank line can become a paragraph only outside existing
      // blocks and hidden reference definitions.
      const lines = lineTable(raw);
      const lineIndex = lines.findIndex(line => line.start <= from && to <= line.contentEnd);
      const line = lines[lineIndex];
      if (!line || /[^ \t]/.test(line.text.replace(/^\uFEFF/, "")) ||
          before.ranges.some(range => range.start <= line.contentEnd && range.end >= line.start) ||
          before.tokenEvidence.references.some(ref => ref.startLine <= lineIndex && lineIndex < ref.endLine)) return;
      lineStart = Math.max(bomEnd, line.start);
      end = line.contentEnd;
      paragraphIndex = before.ranges.filter(range => range.end < lineStart).length;
      paragraphPos = before.ranges[paragraphIndex]?.pos ?? (before.ranges.length ? before.doc.content.size : 0);
      referencePos = paragraphPos + 1;
      if (lines[lineIndex - 1]?.text.trim()) leadingBreak = eolForLine(raw, end);
    }

    const reference = `[^${nextFootnoteLabel(before.opaqueSpans)}]`;
    const definition = `${reference}: `;
    const eol = eolForLine(raw, end);
    const rest = raw.slice(end);
    const suffix = /[^ \t\r\n]/.test(rest) && !/^\r?\n[ \t]*\r?\n/.test(rest) ? eol : "";
    const referenceStart = to + leadingBreak.length;
    const definitionStart = end + leadingBreak.length + reference.length + 2 * eol.length;
    const caret = definitionStart + definition.length;
    const candidate = raw.slice(0, lineStart) + leadingBreak + raw.slice(lineStart, to) +
      reference + raw.slice(to, end) + eol + eol + definition + suffix + rest;

    const after = parse(candidate);
    const definitionIndex = paragraphIndex + 1;
    const range = after.ranges[definitionIndex];
    const insertedReference = after.doc.nodeAt(referencePos);
    if (after.issues.length || range?.kind !== "protected_block" ||
        range.start !== definitionStart || range.end !== caret ||
        insertedReference?.type !== schema.nodes.protected_inline ||
        insertedReference.attrs.kind !== "footnote" || insertedReference.attrs.raw !== reference ||
        !after.opaqueSpans.some(span => span.kind === "footnote" && span.form === "inline" &&
          span.sourceStart === referenceStart && span.sourceEnd === referenceStart + reference.length)) return;
    const insertedDefinition = after.doc.child(definitionIndex);
    if (insertedDefinition.attrs.kind !== "footnote" || insertedDefinition.attrs.raw !== definition) return;

    const addedParagraph = !owner && before.ranges.length > 0;
    const expected = EditorState.create({ doc: before.doc }).tr;
    if (addedParagraph) expected.insert(paragraphPos, schema.nodes.paragraph.create(null, insertedReference));
    else expected.insert(referencePos, insertedReference);
    const definitionPos = paragraphPos + expected.doc.child(paragraphIndex).nodeSize;
    expected.insert(definitionPos, insertedDefinition);
    const addedBlocks = addedParagraph ? 2 : 1;
    const insertedLength = candidate.length - raw.length;
    const unchangedRanges = before.ranges.every((range, index) => {
      if (index === ownerIndex) return true;
      const shifted = range.start > end;
      const next = after.ranges[index + (shifted ? addedBlocks : 0)];
      const shift = shifted ? insertedLength : 0;
      return next?.start === range.start + shift && next.end === range.end + shift;
    });
    if (unchangedRanges && expected.doc.eq(after.doc)) return { raw: candidate, caret };
  } catch {
    // Unattributed source or a changed projection cannot safely host a footnote.
  }
}
