import { EditorState } from "prosemirror-state";
import type { LinkAttrs } from "./inline-formatting";
import { normalizeMarkdownLink, parse, schema } from "./source-document";
import { buildSourceLedger, sourceToVisual } from "./source-ledger";
import type { DirectedSelection } from "./source-search";
import { escapeEditableText } from "./visual-replacement";

export function sourceDraftLinkContext(raw: string) {
  try {
    const parsed = parse(raw);
    if (parsed.issues.length) return;
    const built = buildSourceLedger(raw, parsed.doc, parsed.ranges, parsed.tokenEvidence);
    if (built.ok) return { raw, doc: parsed.doc, ledger: built.ledger };
  } catch {
    // Source that cannot be attributed to the canonical projection has no safe target.
  }
}

export type SourceDraftLinkPlan = (attrs: LinkAttrs) => { raw: string; caret: number } | undefined;

export function sourceDraftLinkPlan(
  context: ReturnType<typeof sourceDraftLinkContext>, selection: DirectedSelection,
): SourceDraftLinkPlan | undefined {
  if (!context) return;
  const { raw, doc, ledger } = context;
  const from = Math.min(selection.anchor, selection.head);
  const to = Math.max(selection.anchor, selection.head);
  const collapsed = from === to;
  if (ledger.links.some(({ source }) => from <= source.to && to >= source.from)) return;

  // Every selected byte must belong to plain inline text, including a complete
  // escape or entity. The ledger maps its decoded label to exact PM positions.
  const spans = ledger.spans.filter(span => collapsed
    ? span.sourceStart <= from && span.sourceEnd >= to
    : span.sourceStart < to && span.sourceEnd > from);
  if (collapsed ? !spans.some(span => span.role === "text" || span.role === "insertion-anchor")
    : spans.some(span => span.role !== "text")) return;
  const mapped = sourceToVisual(ledger, from, to);
  if (!mapped.ok) return;
  const $from = doc.resolve(mapped.anchor);
  if (!$from.sameParent(doc.resolve(mapped.head)) || !$from.parent.isTextblock || $from.parent.type.spec.code ||
      !($from.parent.type.allowsMarkType(schema.marks.link))) return;
  const selectedLabel = doc.textBetween(mapped.anchor, mapped.head);
  if (!collapsed && !selectedLabel) return;
  let tableCell = false;
  for (let depth = $from.depth; depth > 0; depth--) {
    const { type } = $from.node(depth);
    if (type === schema.nodes.table_cell || type === schema.nodes.table_header) {
      tableCell = true;
      break;
    }
  }

  return ({ href, title = null }) => {
    try {
      const destination = normalizeMarkdownLink(href);
      if (!destination) return;
      const label = collapsed ? href : selectedLabel;
      const titleMarkup = title === null ? "" : ` "${title.replace(/[\\"&]/g, "\\$&")}"`;
      // In a table the block parser owns pipe escaping, including pipes in the label.
      const labelMarkup = tableCell ? label.split("|").map(escapeEditableText).join("|") : escapeEditableText(label);
      const markup = `[${labelMarkup}](${href.replace(/[\\()&]/g, "\\$&")}${titleMarkup})`;
      const link = tableCell ? markup.replaceAll("|", "\\|") : markup;
      const candidate = raw.slice(0, from) + link + raw.slice(to);

      const transaction = EditorState.create({ doc }).tr;
      if (collapsed) transaction.insertText(label, mapped.anchor, mapped.head);
      transaction.addMark(mapped.anchor, mapped.anchor + label.length,
        schema.marks.link.create({ href: destination, title }));
      const parsed = parse(candidate);
      if (!parsed.issues.length && parsed.doc.eq(transaction.doc)) {
        return { raw: candidate, caret: from + link.length };
      }
    } catch {
      // Context or attributes can prevent the local edit from parsing as a link.
    }
  };
}
