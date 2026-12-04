import { Fragment, type Node as PMNode } from "prosemirror-model";
import { EditorState, TextSelection, type Transaction } from "prosemirror-state";
import { indentListItem, outdentListItem, selectedListItemDepth, steppedHeadingLevel, toggleTaskList } from "./block-editing";
import { isHeadingStepCommand, type SourceBlockFormatCommand } from "./bridge";
import { applyNativePatches, eolForLine, topLevelBlockContentEnd, type NativePatch, type SourcePosition } from "./native-source-edit";
import { sameListContent } from "./list-gap-projection";
import { parseWithTextblockEvidence as parseFormatSource, schema } from "./source-document";
import { buildSourceLedger, sourceToVisual, visualToSource } from "./source-ledger";
import { isWellFormed } from "./source-replacement";
import type { DirectedSelection } from "./source-search";
import { lineTable, type AcceptedListMarker } from "./source-token-provenance";
import { planNativeTransaction } from "./source-transaction";

export type SourceBlockFormatPlan = { raw: string; selection: DirectedSelection; patches: NativePatch[] };
type Lines = ReturnType<typeof lineTable>;
type BlockFormatTarget = {
  level?: number;
  plan: (command: SourceBlockFormatCommand) => SourceBlockFormatPlan | undefined;
  taskListActive: boolean;
};
const listCommands = { formatTaskList: toggleTaskList, formatIndentList: indentListItem, formatOutdentList: outdentListItem };
const headingLevels = {
  formatParagraph: 0, formatHeading1: 1, formatHeading2: 2, formatHeading3: 3, formatHeading4: 4,
  formatHeading5: 5, formatHeading6: 6,
} as const;
type ParsedDraft = ReturnType<typeof parseFormatSource>;
type BlockFormatPatch = NativePatch & { keepCaretBefore?: boolean };

function listVariants(item: PMNode, ordered: boolean) {
  if (ordered) return ["1.", "1)"].map(marker => ({
    marker, node: schema.nodes.ordered_list.create({ delimiter: marker[1] }, item),
  }));
  return ["-", "+", "*"].map(marker => ({ marker, node: schema.nodes.bullet_list.create({ bullet: marker }, item) }));
}

function blankBlockCandidates(command: SourceBlockFormatCommand) {
  const paragraph = schema.nodes.paragraph.create();
  switch (command) {
    case "formatBulletList": case "formatOrderedList": case "formatTaskList": {
      const task = command === "formatTaskList";
      const item = schema.nodes.list_item.create({ task }, paragraph);
      return listVariants(item, command === "formatOrderedList").map(({ marker, node }) => ({
        insert: marker + (task ? " [ ] " : " "), node,
      }));
    }
    case "formatQuote": return [{ insert: "> ", node: schema.nodes.blockquote.create(null, paragraph) }];
    case "formatParagraph": case "formatIndentList": case "formatOutdentList": return [];
    default: {
      const level = isHeadingStepCommand(command) ? steppedHeadingLevel(0, command) : headingLevels[command];
      if (level === undefined) return [];
      return [{ insert: "#".repeat(level) + " ", node: schema.nodes.heading.create({ level }) }];
    }
  }
}

function blankBlockFormat(raw: string, selection: DirectedSelection, parsed: ParsedDraft, line: Lines[number]) {
  const at = line.contentEnd;
  const index = parsed.ranges.filter(range => range.end < line.start).length;
  if (parsed.ranges.some(range => range.start <= at && line.start <= range.end)) return;
  return {
    level: 0,
    taskListActive: false,
    plan(command: SourceBlockFormatCommand): SourceBlockFormatPlan | undefined {
      try {
        for (const { insert, node } of blankBlockCandidates(command)) {
          const patches = [{ from: at, to: at, insert }];
          const candidate = applyNativePatches(raw, patches);
          const after = parseFormatSource(candidate);
          if (after.issues.length || after.ranges.length !== parsed.ranges.length + 1 || !after.doc.child(index).eq(node) ||
              !buildSourceLedger(candidate, after.doc, after.ranges, after.tokenEvidence).ok) continue;
          if (!parsed.ranges.every((range, i) => {
            const nextIndex = i < index ? i : i + 1;
            const delta = i < index ? 0 : insert.length;
            const next = after.ranges[nextIndex];
            return next.start === range.start + delta && next.end === range.end + delta && parsed.doc.child(i).eq(after.doc.child(nextIndex));
          })) continue;
          const caret = at + insert.length;
          return { raw: candidate, selection: { ...selection, anchor: caret, head: caret }, patches };
        }
      } catch {
        // A syntactically ambiguous blank line cannot host a new block.
      }
    },
  };
}

function lineBodyStart(line: Lines[number]): number {
  // Lists are handled with accepted marker evidence; this prefix preserves quote nesting.
  return line.start + /^(?:\uFEFF)?(?: {0,3}>[\t ]?)*[\t ]*/.exec(line.text)![0].length;
}

function quotePrefix(line: Lines[number]): string {
  return /^(?:\uFEFF)?((?: {0,3}>[\t ]?)+)/.exec(line.text)?.[1] ?? "";
}

function headingPatches(raw: string, ownedLines: Lines, block: PMNode, level: number, headingStep: boolean): BlockFormatPatch[] | undefined {
  const first = ownedLines[0];
  const start = lineBodyStart(first);
  const tail = raw.slice(start, first.contentEnd);
  const hashes = "#".repeat(level);
  if (block.type === schema.nodes.paragraph) {
    if (!level) return;
    if (ownedLines.length > 1) {
      if (level > 2) return;
      const last = ownedLines.at(-1)!;
      const at = last.contentEnd;
      const underline = level === 1 ? "===" : "---";
      return [{ from: at, to: at, insert: eolForLine(raw, at) + quotePrefix(first) + underline, keepCaretBefore: true }];
    }
    return [{ from: start, to: start, insert: hashes + (tail ? " " : "") }];
  }
  if (block.attrs.level === level) return;
  if (block.attrs.style === "setext") {
    const last = ownedLines.at(-1)!;
    const underlineStart = lineBodyStart(last);
    const underline = /^(=+|-+)[\t ]*$/.exec(raw.slice(underlineStart, last.contentEnd));
    if (!underline) return;
    const underlineEnd = underlineStart + underline[1].length;
    if (level === 1 || level === 2) {
      return [{ from: underlineStart, to: underlineEnd, insert: (level === 1 ? "=" : "-").repeat(underline[1].length) }];
    }
    if (level && ownedLines.length !== 2) return;
    // An underline-only final line has no padding or EOL to retain. Remove
    // its leading EOL too so that an unterminated file stays unterminated.
    const atUnterminatedEnd = underlineEnd === raw.length && underlineStart === last.start;
    const from = atUnterminatedEnd ? ownedLines.at(-2)!.contentEnd : underlineStart;
    const removal = { from, to: underlineEnd, insert: "" };
    return level ? [{ from: start, to: start, insert: hashes + " " }, removal] : [removal];
  }
  const opening = /^(#{1,6})([\t ]*|$)/.exec(tail);
  if (!opening || opening[1].length !== block.attrs.level) return;
  if (level) {
    const insert = headingStep && tail === opening[1] ? hashes + " " : hashes;
    return [{ from: start, to: start + opening[1].length, insert }];
  }
  const afterOpening = opening[0].length;
  if (!block.content.size) {
    const closing = /^#+(?=[\t ]*$)/.exec(tail.slice(afterOpening));
    const to = start + (closing ? afterOpening + closing[0].length : opening[1].length);
    return [{ from: start, to, insert: "" }];
  }
  const patches = [{ from: start, to: start + afterOpening, insert: "" }];
  const closing = /[\t ]+#+(?=[\t ]*$)/.exec(tail);
  if (closing && closing.index >= opening[0].length) {
    const closeStart = start + closing.index;
    patches.push({ from: closeStart, to: closeStart + closing[0].length, insert: "" });
  }
  return patches;
}

function headingBoundaryEscape(raw: string, line: Lines[number], block: PMNode, level: number,
  patches: BlockFormatPatch[]): BlockFormatPatch | undefined {
  let offset: number | undefined;
  if (level && (block.type === schema.nodes.paragraph || block.attrs.style === "setext" && level > 2)) {
    // A literal final hash run would become ATX closing syntax.
    const start = lineBodyStart(line);
    const closing = /(?:^|[\t ])(#+)[\t ]*$/.exec(raw.slice(start, line.contentEnd));
    if (closing) offset = start + closing.index + closing[0].indexOf("#");
  } else if (!level && block.attrs.style === "atx" && block.content.size > 0) {
    // Removing the ATX prefix can expose punctuation as a new block marker.
    const start = patches[0].to;
    const tail = raw.slice(start, patches[1]?.from ?? line.contentEnd);
    const ordered = /^\d{1,9}(?=[.)](?:[\t ]|$))/.exec(tail);
    if (ordered) offset = start + ordered[0].length;
    else if (/^[#>+*`~_\[-]/.test(tail)) offset = start;
  }
  if (offset !== undefined) return { from: offset, to: offset, insert: "\\", keepCaretBefore: true };
}

function offsetAfterPatches(offset: number, patches: readonly NativePatch[], affinity: "left" | "right"): number {
  let delta = 0;
  for (const { from, to, insert } of patches) {
    if (offset < from || (offset === from && affinity === "left")) break;
    if (offset < to || (offset === from && from === to)) return from + delta + insert.length;
    delta += insert.length - (to - from);
  }
  return offset + delta;
}

export function sourceDraftBlockFormatTarget(raw: string, selection: DirectedSelection): BlockFormatTarget | undefined {
  if (!isWellFormed(raw) || /\r(?!\n)/.test(raw)) return;
  const bom = raw.startsWith("\uFEFF") ? 1 : 0;
  const from = Math.max(bom, Math.min(selection.anchor, selection.head));
  const to = Math.max(bom, selection.anchor, selection.head);
  const collapsed = from === to;
  const touches = (start: number, end: number) => collapsed ? start <= from && from <= end : start < to && from < end;
  try {
    const parsed = parseFormatSource(raw);
    if (parsed.issues.length || parsed.opaqueSpans.some(span => touches(span.sourceStart, span.sourceEnd))) return;
    const ownerIndex = parsed.ranges.findIndex(range => range.start <= from && to <= topLevelBlockContentEnd(raw, range));
    const built = buildSourceLedger(raw, parsed.doc, parsed.ranges, parsed.tokenEvidence);
    if (!built.ok) return;
    const { ledger } = built;
    const lines = lineTable(raw);
    const { tokens, references } = parsed.tokenEvidence;
    const excludedLines = [
      ...tokens.flatMap(token => token.map && ["table_open", "code_block", "fence"].includes(token.type) ? [token.map] : []),
      ...references.map(ref => [ref.startLine, ref.endLine]),
    ].map(([start, end]) => ({ start: lines[start].start, end: lines[end - 1].contentEnd }));
    if (excludedLines.some(span => touches(span.start, span.end))) return;
    if (ownerIndex < 0) {
      const line = lines.find(line => line.start <= from && from <= line.contentEnd);
      if (collapsed && line && /^(?:\uFEFF)? {0,3}$/.test(line.text)) return blankBlockFormat(raw, selection, parsed, line);
      return;
    }
    const ownerSpans = ledger.blocks[ownerIndex].spans;
    function textBoundary(offset: number): number {
      offset = Math.max(bom, offset);
      const hidden = ownerSpans.find(span => span.sourceStart <= offset && offset <= span.sourceEnd &&
        (span.role === "block-prefix" || span.role === "block-suffix"));
      if (hidden?.role === "block-suffix") return hidden.sourceStart;
      if (hidden) {
        const line = lines.find(line => line.start <= offset && offset <= line.contentEnd)!;
        return ownerSpans.reduce((end, span) => span.role === "block-prefix" &&
          span.sourceStart >= line.start && span.sourceEnd <= line.contentEnd ? Math.max(end, span.sourceEnd) : end, hidden.sourceEnd);
      }
      const underline = tokens.find(token => token.type === "heading_open" && token.map &&
        (token.markup === "-" || token.markup === "=") &&
        lines[token.map[1] - 1].start <= offset && offset <= lines[token.map[1] - 1].contentEnd);
      if (underline?.map) {
        const end = lines[underline.map[1] - 2].contentEnd;
        const last = ownerSpans.filter(span => span.visible && span.sourceEnd <= end).at(-1);
        if (last) return last.sourceEnd;
      }
      return offset;
    }
    const mapped = sourceToVisual(ledger, textBoundary(selection.anchor), textBoundary(selection.head),
      { collapsedAffinity: "right" });
    if (!mapped.ok || !parsed.doc.resolve(mapped.anchor).parent.inlineContent ||
        !parsed.doc.resolve(mapped.head).parent.inlineContent) return;
    const state = EditorState.create({ doc: parsed.doc, selection: TextSelection.create(parsed.doc, mapped.anchor, mapped.head) });
    const { $from, $to } = state.selection;
    const block = $from.sameParent($to) ? $from.parent : undefined;
    const blockToken = block && tokens.find(token => token.map &&
      token.type === `${block.type.name}_open` && lines[token.map[0]].start <= from &&
      to <= lines[token.map[1] - 1].contentEnd);
    const blockLines = blockToken?.map && lines.slice(...blockToken.map);
    const depth = selectedListItemDepth(state.selection);
    const position: SourcePosition = (at, side) => {
      const point = visualToSource(ledger, at, at, { collapsedAffinity: side === "to" ? "left" : "right" });
      if (!point.ok) throw Error(point.reason);
      return point.head;
    };

    function prove(patches: BlockFormatPatch[], matches: (after: ParsedDraft) => boolean): SourceBlockFormatPlan | undefined {
      patches.sort((a, b) => a.from - b.from);
      const owner = parsed.ranges[ownerIndex];
      if (!patches.length || patches.some((patch, index) => patch.from < owner.start || patch.to > owner.end ||
        (index > 0 && patches[index - 1].to > patch.from) ||
        excludedLines.some(span => patch.from === patch.to ? patch.from >= span.start && patch.from <= span.end :
          patch.from < span.end && patch.to > span.start) ||
        parsed.opaqueSpans.some(span => patch.from < span.sourceEnd && patch.to > span.sourceStart))) return;
      const candidate = applyNativePatches(raw, patches);
      if (candidate === raw) return;
      const after = parseFormatSource(candidate);
      if (after.issues.length || !matches(after) || !buildSourceLedger(candidate, after.doc, after.ranges, after.tokenEvidence).ok) return;
      if (after.opaqueSpans.length !== parsed.opaqueSpans.length || parsed.opaqueSpans.some((span, index) => {
        const next = after.opaqueSpans[index];
        return next.kind !== span.kind || next.raw !== span.raw ||
          next.sourceStart !== offsetAfterPatches(span.sourceStart, patches, "right") ||
          next.sourceEnd !== offsetAfterPatches(span.sourceEnd, patches, "left");
      })) return;
      const trailing = after.ranges.length - parsed.ranges.length;
      if (!parsed.ranges.every((range, index) => {
        if (index === ownerIndex) return true;
        const nextIndex = index > ownerIndex ? index + trailing : index;
        const next = after.ranges[nextIndex];
        return next?.start === offsetAfterPatches(range.start, patches, "right") &&
          next.end === offsetAfterPatches(range.end, patches, "left") && parsed.doc.child(index).eq(after.doc.child(nextIndex));
      })) return;
      const mapEndpoint = (offset: number, other: number) => offsetAfterPatches(offset, patches,
        offset > other || patches.some(patch => patch.from === offset && patch.keepCaretBefore) ? "left" : "right");
      const anchor = mapEndpoint(selection.anchor, selection.head);
      const head = mapEndpoint(selection.head, selection.anchor);
      return { raw: candidate, selection: { ...selection, anchor, head }, patches };
    }

    function replaceBlock(replacement: PMNode): PMNode | undefined {
      if (!$from.node(-1).canReplace($from.index(-1), $from.index(-1) + 1, Fragment.from(replacement))) return;
      return state.tr.replaceWith($from.before(), $from.after(), replacement).doc;
    }

    function convertList(ordered: boolean, task = false): SourceBlockFormatPlan | undefined {
      const listType = ordered ? schema.nodes.ordered_list : schema.nodes.bullet_list;
      if (!depth) {
        if (block?.type !== schema.nodes.paragraph || !blockLines) return;
        const item = schema.nodes.list_item.create({ task }, block);
        const start = lineBodyStart(blockLines[0]);
        for (const { marker, node } of listVariants(item, ordered)) {
          const expected = replaceBlock(node);
          if (!expected) return;
          const insert = marker + (task ? " [ ] " : " ");
          const plan = prove([{ from: start, to: start, insert }], after => sameListContent(after.doc, expected));
          if (plan) return plan;
        }
        return;
      }
      const oldList = $from.node(depth - 1);
      if (oldList.type === listType) return;
      const item = $from.node(depth);
      const modelItems: PMNode[] = [];
      parsed.doc.descendants(node => { if (node.type === schema.nodes.list_item) modelItems.push(node); });
      const itemTokens = tokens.filter(token => token.type === "list_item_open");
      if (itemTokens.length !== modelItems.length) return;
      const token = itemTokens[modelItems.indexOf(item)];
      const source = token?.meta?.inkoraListMarker as AcceptedListMarker | undefined;
      if (!token?.map || !source) return;
      const line = lines[token.map[0]];
      const start = line.start + source.column + (line.start === 0 ? bom : 0);
      const previousMarker = token.info + token.markup;
      if (!raw.startsWith(previousMarker, start)) return;
      const itemIndex = $from.index(depth - 1);
      const preceding = itemIndex > 0 ? [oldList.copy(Fragment.from(oldList.children.slice(0, itemIndex)))] : [];
      const following: PMNode[] = [];
      if (itemIndex + 1 < oldList.childCount) {
        const attrs = { ...oldList.attrs };
        const next = itemTokens[modelItems.indexOf(oldList.child(itemIndex + 1))];
        if (oldList.type === schema.nodes.ordered_list) attrs.order = Number(next?.info) || 1;
        following.push(oldList.type.create(attrs, oldList.children.slice(itemIndex + 1)));
      }
      const delta = (ordered ? 2 : 1) - previousMarker.length;
      const continuation = lines.slice(token.map[0] + 1, token.map[1]).flatMap(line => {
        const prefix = /^(?:[\t ]*>[\t ]?)*/.exec(line.text)![0];
        const indentation = /^ */.exec(line.text.slice(prefix.length))![0].length;
        if (!delta || indentation < Math.max(source.bodyIndent, -delta) || !/[^\t ]/.test(line.text.slice(prefix.length))) return [];
        const from = line.start + prefix.length;
        return [{ from, to: from + Math.max(-delta, 0), insert: " ".repeat(Math.max(delta, 0)) }];
      });
      for (const { marker, node } of listVariants(item, ordered)) {
        const replacement = [...preceding, node, ...following];
        const expected = state.tr.replaceWith($from.before(depth - 1), $from.after(depth - 1), replacement).doc;
        const matches = (after: ParsedDraft) => sameListContent(after.doc, expected);
        const patch = { from: start, to: start + previousMarker.length, insert: marker };
        const result = prove([patch], matches) ?? (continuation.length ? prove([patch, ...continuation], matches) : undefined);
        if (result) return result;
      }
    }

    const currentLevel = block?.type === schema.nodes.heading ? Number(block.attrs.level) :
      block?.type === schema.nodes.paragraph ? 0 : undefined;
    return {
      level: currentLevel === 0 && depth ? undefined : currentLevel,
      taskListActive: depth > 0 && state.selection.$from.node(depth).attrs.task === true,
      plan(command: SourceBlockFormatCommand): SourceBlockFormatPlan | undefined {
        try {
          if (command === "formatBulletList" || command === "formatOrderedList") return convertList(command === "formatOrderedList");
          if (command === "formatTaskList" && !depth) return convertList(false, true);
          if (command === "formatQuote") {
            if (!block || !blockLines) return;
            const expected = replaceBlock(schema.nodes.blockquote.createChecked(null, block));
            const patches = blockLines.map(line => {
              const start = lineBodyStart(line);
              return { from: start, to: start, insert: "> " };
            });
            if (expected) return prove(patches, after => after.doc.eq(expected));
            return;
          }
          if (command !== "formatTaskList" && command !== "formatIndentList" && command !== "formatOutdentList") {
            if (!block || !blockLines) return;
            const stepping = isHeadingStepCommand(command);
            const level = stepping ? steppedHeadingLevel(currentLevel, command) : headingLevels[command];
            if (level === undefined) return;
            const patches = headingPatches(raw, blockLines, block, level, stepping);
            if (!patches) return;
            const setext = block.attrs.style === "setext" || block.type === schema.nodes.paragraph && blockLines.length > 1;
            const style = setext && level <= 2 ? "setext" : "atx";
            const replacement = level ? schema.nodes.heading.create({ level, style }, block.content) :
              schema.nodes.paragraph.create(null, block.content);
            const expected = replaceBlock(replacement);
            if (!expected) return;
            const matches = (after: ParsedDraft) => after.doc.eq(expected);
            const direct = prove(patches, matches);
            if (direct) return direct;
            const line = blockLines[0];
            const escape = stepping && headingBoundaryEscape(raw, line, block, level, patches);
            const escaped = escape && [...patches, escape];
            const withEscape = escaped ? prove(escaped, matches) : undefined;
            if (withEscape || level || block.attrs.style !== "atx") return withEscape;
            if (!block.content.size) {
              const withoutEmpty = state.tr.delete($from.before(), $from.after()).doc;
              return prove(patches, after => after.doc.eq(withoutEmpty));
            }
            // ATX headings can interrupt paragraphs on either side. Add only
            // the separators needed to keep the surrounding blocks distinct.
            const quote = quotePrefix(line);
            const eol = eolForLine(raw, line.contentEnd);
            const trailing = { from: line.contentEnd, to: line.contentEnd, insert: eol + quote, keepCaretBefore: true };
            const hasTrailingLine = line.end > line.contentEnd;
            for (const delimiters of escaped ? [patches, escaped] : [patches]) {
              const afterOnly = hasTrailingLine ? prove([...delimiters, trailing], matches) : undefined;
              if (afterOnly || !stepping) return afterOnly;
              const [opening, ...rest] = delimiters;
              const leading = { from: line.start, to: line.start, insert: quote + eol };
              const before = line.start === opening.from
                ? [{ ...opening, insert: leading.insert + opening.insert }, ...rest]
                : [leading, ...delimiters];
              const separated = prove(before, matches) ?? (hasTrailingLine ? prove([...before, trailing], matches) : undefined);
              if (separated) return separated;
            }
            return;
          }
          let transaction: Transaction | undefined;
          listCommands[command](state, tr => { transaction = tr; });
          if (!transaction) return;
          // The existing list planner proves its candidate against the same semantic transaction.
          const native = planNativeTransaction(raw, state, parsed.ranges, transaction, position, undefined, ledger,
            undefined, parseFormatSource);
          const expected = transaction.doc;
          return prove(native.patches, after => command === "formatTaskList"
            ? after.doc.eq(expected) : sameListContent(after.doc, expected, { useSourceMarkers: true }));
        } catch {
          // A command may be representable in the model but unsafe in this exact source spelling.
        }
      },
    };
  } catch {
    // The draft has no canonical block and ledger proof.
  }
}
