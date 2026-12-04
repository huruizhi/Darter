import { toggleMark } from "prosemirror-commands";
import { InputRule, inputRules, undoInputRule } from "prosemirror-inputrules";
import { keymap } from "prosemirror-keymap";
import type { Attrs, MarkType } from "prosemirror-model";
import type { Command, EditorState, Plugin, Transaction } from "prosemirror-state";
import { withFormatProof, type FormatProof } from "./format-proof";
import { inkoraSchema } from "./schema";

export { undoInputRule };

export interface LinkAttrs {
  href: string;
  title?: string | null;
}

export type LinkRequest = (state: EditorState) => LinkAttrs | boolean | null;

export const toggleStrong: Command = toggleMark(inkoraSchema.marks.strong);
export const toggleEm: Command = toggleMark(inkoraSchema.marks.em);
export const toggleStrike: Command = toggleMark(inkoraSchema.marks.strike);
export const toggleCode: Command = toggleMark(inkoraSchema.marks.code);

export function normalizedLinkAttrs(attrs: LinkAttrs): Attrs {
  if (typeof attrs.href !== "string" || attrs.href.length === 0 ||
      /[\u0000-\u001f<>\s]/.test(attrs.href)) {
    throw new RangeError("Link href must be a non-empty safe Markdown destination");
  }
  if (attrs.title !== undefined && attrs.title !== null && typeof attrs.title !== "string") {
    throw new RangeError("Link title must be a string or null");
  }
  return { href: attrs.href, title: attrs.title ?? null };
}

export function setLink(attrs: LinkAttrs): Command {
  const mark = inkoraSchema.marks.link.create(normalizedLinkAttrs(attrs));
  return (state, dispatch) => {
    const { from, to, empty } = state.selection;
    if (!dispatch) return true;

    if (empty) {
      dispatch(state.tr.addStoredMark(mark));
    } else {
      dispatch(state.tr.removeMark(from, to, inkoraSchema.marks.link).addMark(from, to, mark));
    }
    return true;
  };
}

export const unsetLink: Command = (state, dispatch) => {
  const { from, to, empty } = state.selection;
  if (!isMarkActive(state, inkoraSchema.marks.link)) return false;
  if (!dispatch) return true;

  if (empty) {
    dispatch(state.tr.removeStoredMark(inkoraSchema.marks.link));
  } else {
    dispatch(state.tr.removeMark(from, to, inkoraSchema.marks.link));
  }
  return true;
};

export function isMarkActive(state: EditorState, markType: MarkType): boolean {
  const { from, to, empty } = state.selection;
  if (empty) {
    const marks = state.storedMarks ?? state.selection.$from.marks();
    return marks.some((mark) => mark.type === markType);
  }
  return state.doc.rangeHasMark(from, to, markType);
}

export function inlineKeyBindings(requestLink?: LinkRequest, proveFormat?: FormatProof,
  removeLink = withFormatProof(unsetLink, proveFormat), clearInline?: Command): Record<string, Command> {
  return {
    "Mod-b": withFormatProof(toggleStrong, proveFormat),
    "Mod-i": withFormatProof(toggleEm, proveFormat),
    "Mod-Shift-x": withFormatProof(toggleStrike, proveFormat),
    "Mod-e": withFormatProof(toggleCode, proveFormat),
    ...(clearInline ? { "Mod-\\": clearInline } : {}),
    "Mod-k": (state, dispatch) => {
      const result = requestLink?.(state);
      if (result === true) return true;
      return result && typeof result === "object" ? setLink(result)(state, dispatch) : false;
    },
    "Mod-Shift-k": removeLink,
    Backspace: undoInputRule,
  };
}

export function createInlineKeymap(
  requestLink?: LinkRequest, proveFormat?: FormatProof, removeLink?: Command, clearInline?: Command,
): Plugin {
  return keymap(inlineKeyBindings(requestLink, proveFormat, removeLink, clearInline));
}

function markInputRule(
  expression: RegExp,
  markType: MarkType,
  attrs?: (match: RegExpMatchArray) => Attrs,
): InputRule {
  return new InputRule(
    expression,
    (state, match, start, end): Transaction | null => {
      const markup = match[1];
      const content = match[2];
      if (!markup || content === undefined) return null;

      const markupOffset = match[0].lastIndexOf(markup);
      const markupStart = start + markupOffset;
      const mark = markType.create(attrs?.(match));
      return state.tr.replaceWith(
        markupStart,
        end,
        state.schema.text(content, [mark]),
      );
    },
    { inCodeMark: false },
  );
}

export const inlineInputRules = [
  markInputRule(/(?:^|\s)(\*\*([^*\n]+)\*\*)$/, inkoraSchema.marks.strong),
  markInputRule(/(?:^|\s)(__([^_\n]+)__)$/, inkoraSchema.marks.strong),
  markInputRule(/(?:^|\s)(~~([^~\n]+)~~)$/, inkoraSchema.marks.strike),
  markInputRule(/(?:^|\s)(`([^`\n]+)`)$/, inkoraSchema.marks.code),
  markInputRule(/(?:^|\s)(\*([^*\n]+)\*)$/, inkoraSchema.marks.em),
  markInputRule(/(?:^|\s)(_([^_\n]+)_)$/, inkoraSchema.marks.em),
  markInputRule(
    /(?:^|\s)(\[([^\]\n]+)\]\(([^\s)]+)(?:\s+"([^"\n]*)")?\))$/,
    inkoraSchema.marks.link,
    (match) => ({ href: match[3], title: match[4] ?? null }),
  ),
] as const;

export function createInlineInputRules(): Plugin {
  return inputRules({ rules: inlineInputRules });
}
