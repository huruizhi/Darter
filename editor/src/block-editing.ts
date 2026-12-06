import { headingStartCommands } from './heading-start-edit';
import { emptyParagraphCommands } from './empty-paragraph-edit';
import {
  chainCommands,
  createParagraphNear,
  deleteSelection,
  exitCode,
  joinBackward,
  lift,
  liftEmptyBlock,
  newlineInCode,
  selectNodeBackward,
  setBlockType,
  splitBlockKeepMarks,
  wrapIn,
} from "prosemirror-commands";
import {
  InputRule,
  inputRules,
  textblockTypeInputRule,
  wrappingInputRule,
} from "prosemirror-inputrules";
import { keymap } from "prosemirror-keymap";
import {
  liftListItem,
  sinkListItem,
  splitListItem,
  wrapInList,
} from "prosemirror-schema-list";
import { Plugin, TextSelection, type EditorState, type Selection, type Transaction, type Command } from "prosemirror-state";
import type { Node as PMNode, ResolvedPos } from "prosemirror-model";
import type { EditorView } from "prosemirror-view";
import { withFormatProof, type FormatProof } from "./format-proof";
import type { HeadingStepCommand } from "./bridge";
import { inkoraSchema } from "./schema";

export function setHeading(level: number, style: "atx" | "setext" = "atx"): Command {
  if (!Number.isInteger(level) || level < 1 || level > 6) {
    throw new RangeError("Heading level must be an integer from 1 through 6");
  }
  const heading = inkoraSchema.nodes.heading;
  const attrs = { level, style };
  const hasLevel = (node: PMNode) => node.type === heading && node.attrs.level === level;
  return (state, dispatch) => {
    const { ranges } = state.selection;
    if (!dispatch) {
      return ranges.some(({ $from, $to }) => {
        let applicable = false;
        state.doc.nodesBetween($from.pos, $to.pos, (node, _pos, parent, index) => {
          if (applicable) return false;
          if (!node.isTextblock) return;
          applicable = !hasLevel(node) &&
            (node.type === heading || parent?.canReplaceWith(index, index + 1, heading) === true);
          return false;
        });
        return applicable;
      });
    }
    const tr = state.tr;
    for (const { $from, $to } of ranges) {
      // 同级标题沿用自己的属性，避免改写既有原文或生成空的历史项。
      tr.setBlockType(tr.mapping.map($from.pos), tr.mapping.map($to.pos), heading,
        node => hasLevel(node) ? node.attrs : attrs);
    }
    if (!tr.docChanged) return false;
    dispatch(tr.scrollIntoView());
    return true;
  };
}

export const setParagraph: Command = setBlockType(inkoraSchema.nodes.paragraph);

export function steppedHeadingLevel(level: number | undefined, command: HeadingStepCommand): number | undefined {
  if (level === undefined) return;
  if (command === "formatIncreaseHeading") return level === 0 ? 6 : level > 1 ? level - 1 : undefined;
  if (level !== 0) return level === 6 ? 0 : level + 1;
}

export const headingStepMeta = "inkoraHeadingStep";

export function stepHeading(command: HeadingStepCommand): Command {
  return (state, dispatch, view) => {
    const { selection } = state;
    const { $from, $to } = selection;
    if (!(selection instanceof TextSelection) || !$from.sameParent($to)) return false;
    const { parent } = $from;
    const { heading, paragraph } = state.schema.nodes;
    const current = parent.type === heading ? Number(parent.attrs.level) : parent.type === paragraph ? 0 : undefined;
    const level = steppedHeadingLevel(current, command);
    if (level === undefined) return false;
    const style = parent.attrs.style === "setext" && level <= 2 ? "setext" : "atx";
    const convert = level === 0 ? setParagraph : setHeading(level, style);
    return convert(state, dispatch && (transaction => dispatch(transaction.setMeta(headingStepMeta, command))), view);
  };
}

export function setCodeBlock(language: string | null = null): Command {
  return setBlockType(inkoraSchema.nodes.code_block, { language });
}

const setPlainCodeBlock = setCodeBlock();

export const insertCodeBlock: Command = (state, dispatch, view) => {
  const overlapsCodeBlock = state.selection.ranges.some(({ $from, $to }) => {
    let found = false;
    state.doc.nodesBetween($from.pos, $to.pos, node => {
      if (node.type === inkoraSchema.nodes.code_block) found = true;
      return !found;
    });
    return found;
  });
  // The generic converter would reset an existing fence's attributes.
  return !overlapsCodeBlock && setPlainCodeBlock(state, dispatch, view);
};

export const wrapBlockquote: Command = wrapIn(inkoraSchema.nodes.blockquote);
export const liftBlock: Command = lift;
export const wrapBulletList: Command = wrapInList(inkoraSchema.nodes.bullet_list, {
  bullet: "-",
  tight: true,
});
export const wrapOrderedList: Command = wrapInList(inkoraSchema.nodes.ordered_list, {
  order: 1,
  delimiter: ".",
  tight: true,
});

export function listItemDepth(position: ResolvedPos): number {
  for (let depth = position.depth; depth > 0; depth--) {
    if (position.node(depth).type === inkoraSchema.nodes.list_item) return depth;
  }
  return 0;
}

export function selectedListItemDepth({ $from, $to }: Selection): number {
  const depth = listItemDepth($from);
  return depth && depth === listItemDepth($to) && $from.before(depth) === $to.before(depth) ? depth : 0;
}

function joinDefaultBulletLists(tr: Transaction): void {
  const position = tr.selection.$from;
  const depth = listItemDepth(position);
  const isDefaultBulletList = (node: PMNode | null) =>
    node?.type === inkoraSchema.nodes.bullet_list && node.attrs.bullet === "-";
  const from = position.before(depth - 1);
  const to = position.after(depth - 1);
  // CommonMark merges adjacent lists with the same marker across blank lines.
  if (isDefaultBulletList(tr.doc.resolve(to).nodeAfter)) tr.join(to);
  if (isDefaultBulletList(tr.doc.resolve(from).nodeBefore)) tr.join(from);
}

export const toggleTaskList: Command = (state, dispatch, view) => {
  const { $from, $to } = state.selection;
  const depth = selectedListItemDepth(state.selection);
  if (depth) {
    const pos = $from.before(depth);
    dispatch?.(state.tr.setNodeAttribute(pos, "task", !$from.node(depth).attrs.task)
      .setNodeAttribute(pos, "checked", false).setNodeAttribute(pos, "stateChar", " ")
      .setMeta("inkoraFormatTaskList", true));
    return true;
  }
  if (!$from.sameParent($to) || $from.parent.type !== inkoraSchema.nodes.paragraph) return false;
  return wrapBulletList(state, dispatch && (tr => {
    const position = tr.selection.$from;
    const depth = listItemDepth(position);
    tr.setNodeAttribute(position.before(depth), "task", true);
    joinDefaultBulletLists(tr);
    dispatch(tr.setMeta("inkoraFormatTaskList", true));
  }), view);
};

const sinkItem = sinkListItem(inkoraSchema.nodes.list_item);
const liftItem = liftListItem(inkoraSchema.nodes.list_item);

function changeListIndent(direction: 'indent' | 'outdent', command: Command): Command {
  return (state, dispatch, view) => {
    const { $from } = state.selection;
    const depth = selectedListItemDepth(state.selection);
    if (!depth) return false;
    if (direction === 'outdent' && (depth < 3 || $from.node(depth - 2).type !== inkoraSchema.nodes.list_item)) return false;
    return command(state, dispatch && (tr => dispatch(tr.setMeta('inkoraFormatListIndent', direction))), view);
  };
}

export const indentListItem = changeListIndent('indent', sinkItem);
export const outdentListItem = changeListIndent('outdent', liftItem);

export const insertHorizontalRule: Command = (state, dispatch) => {
  const rule = inkoraSchema.nodes.horizontal_rule.create();
  if (dispatch) dispatch(state.tr.replaceSelectionWith(rule).scrollIntoView());
  return true;
};

const splitTaskListItem: Command = (state, dispatch, view) => {
  const resolved = state.selection.$from;
  for (let depth = resolved.depth; depth > 0; depth--) {
    const node = resolved.node(depth);
    if (node.type === inkoraSchema.nodes.list_item && node.attrs.task) {
      return splitListItem(inkoraSchema.nodes.list_item, {
        task: true,
        checked: false,
        stateChar: " ",
      })(state, dispatch, view);
    }
  }
  return false;
};

type EmptyListEnter = { doc: PMNode; head: number };
const listEnterSequences = new WeakMap<EditorView, EmptyListEnter>();
const taskPairClosures = new WeakSet<EditorState>();
const taskShortcutUndos = new WeakMap<EditorState, Transaction>();

export function rememberTaskPairClosure(state: EditorState): void {
  taskPairClosures.add(state);
}

export function rememberTaskShortcutUndo(state: EditorState, shortcut: Transaction): void {
  taskShortcutUndos.set(state, shortcut);
}

export const taskShortcutUndoMeta = "inkoraUndoTaskShortcut";

export function taskShortcutUndo(state: EditorState): Transaction | undefined {
  return taskShortcutUndos.get(state);
}

// Empty items split on the first Enter, and leave the list on the next
// consecutive Enter. Only the exact accepted document/caret can continue it.
const enterListItem: Command = (state, dispatch, view) => {
  const { $from, empty } = state.selection;
  if (view?.composing || $from.depth < 3 ||
      $from.parent.type !== inkoraSchema.nodes.paragraph ||
      $from.node(-1).type !== inkoraSchema.nodes.list_item) return false;
  const split = chainCommands(splitTaskListItem, splitListItem(inkoraSchema.nodes.list_item));
  if (!view || $from.node(-1).attrs.task) return split(state, dispatch, view);
  const last = listEnterSequences.get(view);
  const send = dispatch ? (tr: Transaction) => {
    dispatch(tr);
    const selected = view.state.selection;
    if (view.state.doc === tr.doc && selected.empty && selected.$from.depth >= 3 &&
        selected.$from.parent.type === inkoraSchema.nodes.paragraph && selected.$from.parent.content.size === 0 &&
        selected.$from.node(-1).type === inkoraSchema.nodes.list_item) {
      listEnterSequences.set(view, { doc: view.state.doc, head: selected.head });
    } else listEnterSequences.delete(view);
  } : undefined;
  const isEmpty = empty && $from.parent.content.size === 0;
  const consecutive = last?.doc === state.doc && last.head === state.selection.head;
  if (isEmpty && !consecutive && $from.index(-1) === 0 && $from.node(-1).childCount === 1) {
    const item = $from.node(-1);
    const types = [{ type: item.type, attrs: item.attrs },
      { type: $from.parent.type, attrs: $from.parent.attrs }];
    const tr = state.tr;
    try { tr.split($from.pos, 2, types); } catch { return false; }
    send?.(tr.scrollIntoView());
    return true;
  }
  if (isEmpty && consecutive) {
    return listBoundaryBackspace(state, send ? tr => send(tr.setMeta('inkoraListEnterExit', true)) : undefined, view);
  }
  return split(state, send, view);
};

const insertTabInCode: Command = (state, dispatch) => {
  if (state.selection.$from.parent.type !== inkoraSchema.nodes.code_block) {
    return false;
  }
  if (dispatch) dispatch(state.tr.insertText("\t").scrollIntoView());
  return true;
};

export const headingBoundaryBackspace = headingStartCommands.Backspace;

// The generic joinBackward first joins list-item wrappers into a tight item
// with two paragraphs, which has no exact Markdown representation. At the
// first paragraph boundary, lift one level before continuing backward.
export const listBoundaryBackspace: Command = (state, dispatch, view) => {
  const { $from, empty } = state.selection;
  if (empty && $from.parentOffset === 0 && $from.parent.type === inkoraSchema.nodes.paragraph &&
      ($from.parent.content.size > 0 || $from.index(-1) < $from.node(-1).childCount - 1) &&
      $from.index(-1) > 0 && !view?.composing &&
      ($from.depth === 1 || $from.node(-1).type === inkoraSchema.nodes.blockquote)) {
    const previous = $from.node(-1).child($from.index(-1) - 1);
    if ((previous.type === inkoraSchema.nodes.bullet_list || previous.type === inkoraSchema.nodes.ordered_list) &&
        previous.lastChild?.childCount === 1 && previous.lastChild.firstChild?.type === inkoraSchema.nodes.paragraph) {
      if (dispatch) {
        const joinAt = $from.before() - 3;
        const tr = state.tr.delete($from.before(), $from.after()).insert(joinAt, $from.parent.content);
        const boundary = tr.mapping.map($from.after(), 1);
        const adjacent = tr.doc.resolve(boundary);
        if (adjacent.nodeBefore && adjacent.nodeAfter && adjacent.nodeBefore.sameMarkup(adjacent.nodeAfter) &&
            [inkoraSchema.nodes.bullet_list, inkoraSchema.nodes.ordered_list].includes(adjacent.nodeBefore.type)) tr.join(boundary);
        tr.setSelection(TextSelection.create(tr.doc, joinAt));
        dispatch(tr.setMeta('inkoraParagraphAfterListJoin', true));
      }
      return true;
    }
  }
  if (!empty || $from.parentOffset !== 0 || $from.depth < 2 ||
      $from.parent.type !== inkoraSchema.nodes.paragraph ||
      $from.node(-1).type !== inkoraSchema.nodes.list_item ||
      $from.index(-1) !== 0 || view?.composing) return false;
  const listDepth = $from.depth - 2;
  const listStart = $from.before(listDepth);
  const listEnd = $from.after(listDepth);
  return liftListItem(inkoraSchema.nodes.list_item)(state, dispatch ? tr => {
    // Lifting can split a loose list into one-item lists. A sole paragraph
    // has no blank-separated sibling/block and is canonically tight.
    tr.doc.nodesBetween(tr.mapping.map(listStart, -1), tr.mapping.map(listEnd, 1), (node, pos) => {
      if (tr.doc.resolve(pos).depth === listDepth - 1 && (node.type === inkoraSchema.nodes.bullet_list || node.type === inkoraSchema.nodes.ordered_list) &&
          node.attrs.tight === false && node.childCount === 1 && node.firstChild?.childCount === 1 &&
          node.firstChild.firstChild?.type === inkoraSchema.nodes.paragraph) {
        tr.setNodeMarkup(pos, undefined, { ...node.attrs, tight: true });
      }
    });
    dispatch(tr.setMeta('inkoraListBoundaryLift', true));
  } : undefined, view);
};

const blockFormatBindings: Record<string, Command> = {
  "Mod-Alt-0": setParagraph,
  "Mod-Alt-1": setHeading(1),
  "Mod-Alt-2": setHeading(2),
  "Mod-Alt-3": setHeading(3),
  "Mod-Alt-4": setHeading(4),
  "Mod-Alt-5": setHeading(5),
  "Mod-Alt-6": setHeading(6),
  "Mod-Shift-7": wrapOrderedList,
  "Mod-Shift-8": wrapBulletList,
  "Mod-Shift-.": wrapBlockquote,
};

export const blockKeyBindings: Record<string, Command> = {
  Enter: chainCommands(
    newlineInCode,
    enterListItem,
    headingStartCommands.Enter,
    createParagraphNear,
    liftEmptyBlock,
    emptyParagraphCommands.Enter,
    splitBlockKeepMarks,
  ),
  "Mod-Enter": exitCode,
  Backspace: chainCommands(deleteSelection, headingBoundaryBackspace, emptyParagraphCommands.Backspace, listBoundaryBackspace, joinBackward, selectNodeBackward),
  Tab: chainCommands(
    insertTabInCode,
    sinkItem,
  ),
  "Shift-Tab": liftItem,
  ...blockFormatBindings,
  "Mod-Alt-c": insertCodeBlock,
};

export function createBlockKeymap(proveFormat?: FormatProof): Plugin {
  const commands = { ...blockKeyBindings };
  for (const [shortcut, command] of Object.entries(blockFormatBindings)) {
    commands[shortcut] = withFormatProof(command, proveFormat);
  }
  const bindings = keymap(commands);
  const reset = (view: EditorView) => { listEnterSequences.delete(view); return false; };
  const clearPairClosure = (view: EditorView) => { taskPairClosures.delete(view.state); return reset(view); };
  return new Plugin({
    ...bindings.spec,
    props: {
      handleKeyDown(view, event) {
        const paired = taskPairClosures.delete(view.state);
        if (!view.composing && !event.isComposing && event.keyCode !== 229 &&
            !event.metaKey && !event.altKey && !event.ctrlKey) {
          if (paired && event.key === "]") return true;
          const shortcut = event.key === "Backspace" && !event.shiftKey && taskShortcutUndo(view.state);
          if (shortcut) {
            view.dispatch(view.state.tr.setMeta(taskShortcutUndoMeta, shortcut));
            return true;
          }
        }
        if (event.key !== 'Enter' || event.shiftKey || event.altKey || event.metaKey || event.ctrlKey ||
            event.isComposing || view.composing) reset(view);
        return bindings.props.handleKeyDown?.call(bindings, view, event) ?? false;
      },
      handleDOMEvents: { pointerdown: clearPairClosure, mousedown: clearPairClosure, blur: clearPairClosure, compositionstart: clearPairClosure },
    },
    view: initialView => ({
      update(view) {
        const prior = listEnterSequences.get(view);
        if (prior && (prior.doc !== view.state.doc || !view.state.selection.empty || prior.head !== view.state.selection.head)) reset(view);
      },
      destroy() { reset(initialView); },
    }),
  });
}

const headingInputRule = textblockTypeInputRule(
  /^(#{1,6})\s$/,
  inkoraSchema.nodes.heading,
  (match) => ({ level: match[1].length }),
);

const blockquoteInputRule = wrappingInputRule(
  /^\s*>\s$/,
  inkoraSchema.nodes.blockquote,
);

const orderedListInputRule = wrappingInputRule(
  /^(\d+)\.\s$/,
  inkoraSchema.nodes.ordered_list,
  (match) => ({ order: Number(match[1]), delimiter: ".", tight: true }),
  (match, node) => node.childCount + node.attrs.order === Number(match[1]),
);

const bulletListInputRule = wrappingInputRule(
  /^\s*([-+*])\s$/,
  inkoraSchema.nodes.bullet_list,
  (match) => ({ bullet: match[1], tight: true }),
);

export const taskShortcutInputMeta = "inkoraTaskShortcutInput";
export const taskShortcutMarker = /^[\t ]*\[([ xX]?)\]$/;
export type TaskShortcutInput = {
  from: number;
  to: number;
  stateChar: string;
  kind: "paragraph" | "listItem";
  joined: boolean;
};

// Preserve the rule's original target even if another caller appends steps
// or substitutes its metadata before the source planner sees the transaction.
const taskShortcutTargets = new WeakMap<Transaction, {
  input: TaskShortcutInput; doc: PMNode; selection: Selection; stepCount: number;
}>();

export function taskShortcutInput(tr: Transaction): TaskShortcutInput | undefined {
  const target = taskShortcutTargets.get(tr);
  if (target && tr.getMeta(taskShortcutInputMeta) === target.input &&
      tr.doc === target.doc && tr.steps.length === target.stepCount && tr.selection.eq(target.selection)) return target.input;
}

const taskShortcutInputRule = new InputRule(
  /^[\t ]*\[([ xX]?)\] $/,
  (state, match, from, to) => {
    const $from = state.doc.resolve(from);
    const { paragraph, list_item, bullet_list, blockquote } = inkoraSchema.nodes;
    const marker = $from.parent.firstChild;
    // The final space must be brand new, rather than a composition replay
    // or a range replacement. Only plain text at the paragraph start qualifies.
    if ($from.parent.type !== paragraph || $from.parentOffset !== 0 ||
        to - from !== match[0].length - 1 ||
        marker?.isText !== true || marker.marks.length ||
        marker.text?.slice(0, to - from) !== match[0].slice(0, -1)) return null;
    const depth = listItemDepth($from);
    if (depth ? depth !== $from.depth - 1 || $from.index(-1) !== 0 || $from.node(depth).attrs.task
      : $from.depth !== 1 && $from.node(-1).type !== blockquote) return null;

    const stateChar = match[1] || " ";
    const attrs = { task: true, checked: stateChar.toLowerCase() === "x", stateChar };
    const suffix = state.doc.resolve(to).nodeAfter;
    // Existing whitespace becomes part of the hidden GFM separator.
    const separator = suffix?.isText && !suffix.marks.length ? /^[\t ]*/.exec(suffix.text!)![0].length : 0;
    const tr = state.tr.delete(from, to + separator);
    tr.setSelection(TextSelection.create(tr.doc, from));
    let joined = false;
    if (depth) {
      const item = $from.node(depth);
      tr.setNodeMarkup($from.before(depth), undefined, { ...item.attrs, ...attrs });
    } else {
      const point = tr.doc.resolve(from);
      const range = point.blockRange(point)!;
      tr.wrap(range, [{ type: bullet_list, attrs: { bullet: "-", tight: true } }, { type: list_item, attrs }]);
      const beforeJoin = tr.steps.length;
      joinDefaultBulletLists(tr);
      joined = tr.steps.length !== beforeJoin;
    }
    const input: TaskShortcutInput = Object.freeze({ from, to, stateChar, kind: depth ? "listItem" : "paragraph", joined });
    tr.setMeta(taskShortcutInputMeta, input);
    taskShortcutTargets.set(tr, { input, doc: tr.doc, selection: tr.selection, stepCount: tr.steps.length });
    return tr;
  },
  { inCodeMark: false },
);

const codeBlockInputRule = textblockTypeInputRule(
  /^```([A-Za-z0-9_-]+)?\s$/,
  inkoraSchema.nodes.code_block,
  (match) => ({
    language: match[1] ?? null,
    style: "fenced",
    fence: "```",
    closed: false,
  }),
);

const horizontalRuleInputRule = new InputRule(
  /^(?:---|___|\*\*\*)$/,
  (state, _match, start, end) =>
    state.tr.replaceWith(
      start - 1,
      end,
      inkoraSchema.nodes.horizontal_rule.create(),
    ),
);

export const blockInputRules = [
  headingInputRule,
  blockquoteInputRule,
  orderedListInputRule,
  bulletListInputRule,
  taskShortcutInputRule,
  codeBlockInputRule,
  horizontalRuleInputRule,
] as const;

export function createBlockInputRules(): Plugin {
  return inputRules({ rules: blockInputRules });
}
