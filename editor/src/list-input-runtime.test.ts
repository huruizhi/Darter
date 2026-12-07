import { JSDOM } from 'jsdom';
import { TextSelection } from 'prosemirror-state';
import type { EditorView } from 'prosemirror-view';
import { afterEach, expect, it } from 'vitest';
import { buildSourceLedger, visualToSource } from './source-ledger';
import { blockKeyBindings, listBoundaryBackspace } from './block-editing';
import { parse } from './source-document';
import { planNativeTransaction } from './source-transaction';
import { createInkoraProjectionState } from './editor-session';
import { createEditorRuntime, type EditorRuntime } from './editor-runtime';

const previous = { document: globalThis.document, window: globalThis.window };
const live: EditorRuntime[] = [];
afterEach(() => {
  live.splice(0).forEach(runtime => runtime.destroy());
  Object.defineProperty(globalThis, 'document', { configurable: true, value: previous.document });
  Object.defineProperty(globalThis, 'window', { configurable: true, value: previous.window });
});
function setup(raw: string) {
  const dom = new JSDOM('<main></main>', { pretendToBeVisual: true });
  Object.defineProperty(globalThis, 'document', { configurable: true, value: dom.window.document });
  Object.defineProperty(globalThis, 'window', { configurable: true, value: dom.window });
  const parent = dom.window.document.querySelector('main')!;
  const runtime = createEditorRuntime(parent, raw, () => {});
  live.push(runtime);
  const view = (runtime as unknown as { view: EditorView }).view;
  return { runtime, view, parent, dom };
}
function type(view: EditorView, text: string) {
  for (const char of text) {
    const { from, to } = view.state.selection;
    const handled = view.someProp('handleTextInput', handler => handler(view, from, to, char, () => view.state.tr.insertText(char)));
    if (!handled) view.dispatch(view.state.tr.insertText(char));
  }
}
function evidence(runtime: EditorRuntime, view: EditorView) {
  return JSON.stringify({ raw: runtime.getText(), selection: view.state.selection.toJSON(), status: runtime.status, diagnostic: (runtime as unknown as { session: { diagnostic: string } }).session.diagnostic, doc: view.state.doc.toJSON() });
}
it.each(['- a', '上\n\n- a', '- a\n- b'])('Backspace removes first-character list indentation for %j', raw => {
  const { runtime, view, dom } = setup(raw);
  let pos = 0;
  view.state.doc.descendants((node, at) => { if (node.isText) pos = at; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(runtime.getText(), evidence(runtime, view)).not.toBe(raw);
});
it('creates a checkbox while typing a standard task item', () => {
  const { runtime, view, parent } = setup('');
  type(view, '- [ ] ');
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(parent.querySelector('input[type=checkbox]'), evidence(runtime, view)).not.toBeNull();
});

it.each(['- [ ]', '- [ ] ', '- [ ] a'])('types and toggles standard task %j', typed => {
  const { runtime, view, parent, dom } = setup('');
  type(view, typed);
  const input = parent.querySelector<HTMLInputElement>('input[type=checkbox]');
  expect(input, evidence(runtime, view)).not.toBeNull();
  expect(runtime.getText()).toBe(typed);
  input!.click();
  expect(runtime.getText(), evidence(runtime, view)).toBe(typed.replace('[ ]', '[x]'));
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(typed);
  expect(runtime.redo()).toBe(true);
  expect(runtime.getText(), evidence(runtime, view)).toBe(typed.replace('[ ]', '[x]'));
  parent.querySelector('input')!.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: ' ', bubbles: true, cancelable: true }));
  expect(runtime.getText()).toBe(typed);
  expect(runtime.status.unresolved).toBe(false);
});
it.each(['Enter', 'Backspace'])('exits a newly-created empty list item with %s then merges backward', key => {
  const { runtime, view, dom } = setup('上\n\n- a');
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 7)));
  const press = (value: string) => view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: value, keyCode: value === 'Enter' ? 13 : 8, bubbles: true, cancelable: true }));
  press('Enter');
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(runtime.getText(), evidence(runtime, view)).toBe('上\n\n- a\n- ');
  press(key);
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(view.state.selection.$from.parent.type.name).toBe('paragraph');
  expect(view.state.selection.$from.depth).toBe(1);
  press('Backspace');
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
});
it.each(['- a', '上\n\n- a', '- a\n- b', '\uFEFF上\r\n\r\n- a\r\n'])('keeps list boundary deletion reversible: %j', raw => {
  const { runtime, view, dom } = setup(raw);
  let pos = 0;
  view.state.doc.descendants((node, at) => { if (node.isText) pos = at; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  const result = runtime.getText();
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(result).not.toBe(raw);
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(raw);
  expect((runtime as unknown as { view: EditorView }).view.state.selection.anchor).toBe(pos);
  expect((runtime as unknown as { view: EditorView }).view.state.selection.head).toBe(pos);
  expect(runtime.redo()).toBe(true);
  expect(runtime.getText()).toBe(result);
});
it.each(['\uFEFF- [ ]\r\n', '- [X]', '- [ ]\n- [ ]'])('toggles the owned empty task without rewriting other bytes: %j', raw => {
  const { runtime, parent, dom } = setup(raw);
  const inputs = parent.querySelectorAll<HTMLInputElement>('input[type=checkbox]');
  const input = inputs[inputs.length - 1];
  input.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: ' ', bubbles: true, cancelable: true }));
  const offset = raw.lastIndexOf('[') + 1;
  const expected = raw.slice(0, offset) + (raw[offset] === ' ' ? 'x' : ' ') + raw.slice(offset + 1);
  expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(raw);
  expect(runtime.redo()).toBe(true);
  expect(runtime.getText()).toBe(expected);
});
it('does not accept unrelated text under task toggle metadata', () => {
  const { runtime, view } = setup('- [ ] a\n\n后');
  const tr = view.state.tr.setNodeMarkup(1, undefined, { task: true, checked: true, stateChar: 'x' });
  tr.insertText('X', tr.doc.content.size - 1).setMeta('inkoraTaskToggle', { pos: 1, checked: true });
  view.dispatch(tr);
  expect(runtime.getText()).toBe('- [ ] a\n\n后');
  expect(runtime.status).toMatchObject({ unresolved: true, canUndo: false });
});
it('clears a rolled-back task edit when a subsequent checkbox toggle is proven', () => {
  const raw = '- [ ] dsf\n\n保留';
  const { runtime, view, parent } = setup(raw);
  const tr = view.state.tr.setNodeMarkup(1, undefined, { task: true, checked: true, stateChar: 'x' });
  tr.insertText('X', tr.doc.content.size - 1).setMeta('inkoraTaskToggle', { pos: 1, checked: true });
  view.dispatch(tr);
  expect(runtime.getText()).toBe(raw);
  expect(runtime.status.unresolved).toBe(true);

  parent.querySelector<HTMLInputElement>('.inkora-task-checkbox')!.click();
  expect(runtime.snapshotText()).toEqual({ ok: true, value: '- [x] dsf\n\n保留' });
  expect(runtime.status.unresolved).toBe(false);
  expect(runtime.undo()).toBe(true);
  expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
});
it.each(['\n', '\r\n'])('toggles a newly entered empty task before a sibling with %j', eol => {
  const raw = ['- [ ] a', '- [ ] dsf'].join(eol);
  const { runtime, view, parent, dom } = setup(raw);
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 4)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', {
    key: 'Enter', keyCode: 13, bubbles: true, cancelable: true,
  }));
  const unchecked = ['- [ ] a', '- [ ] ', '- [ ] dsf'].join(eol);
  const checked = ['- [ ] a', '- [x] ', '- [ ] dsf'].join(eol);
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: unchecked });

  const checkbox = parent.querySelectorAll<HTMLInputElement>('.inkora-task-checkbox')[1];
  checkbox.click();
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: checked });
  expect(checkbox.checked).toBe(true);
  expect(runtime.undo()).toBe(true);
  expect(runtime.snapshotText()).toEqual({ ok: true, value: unchecked });
  expect(runtime.redo()).toBe(true);
  expect(runtime.snapshotText()).toEqual({ ok: true, value: checked });
});
it.each(['\n', '\r\n'])('proves a projected single separator at the end of an empty task line with %j', eol => {
  const raw = `- [ ] ${eol}- [ ] dsf`;
  const canonical = parse(raw).doc;
  let state = createInkoraProjectionState(canonical);
  state = createInkoraProjectionState(state.tr.insertText(' ', 3).doc);
  const tr = state.tr.setNodeMarkup(1, undefined, { task: true, checked: true, stateChar: 'x' })
    .setMeta('inkoraTaskToggle', { pos: 1, checked: true });
  expect(planNativeTransaction(raw, state, [], tr, () => 5)).toMatchObject({
    kind: 'task-toggle', patches: [{ from: 3, to: 4, insert: 'x' }], candidate: `- [x] ${eol}- [ ] dsf`,
  });
});
it('does not accept empty-paragraph metadata that deletes a nonempty paragraph', () => {
  const { runtime, view } = setup('- a\n\n后');
  const tr = view.state.tr.delete(7, view.state.doc.content.size).setMeta('inkoraEmptyParagraphAfterList', true);
  view.dispatch(tr);
  expect(runtime.getText()).toBe('- a\n\n后');
  expect(runtime.status).toMatchObject({ unresolved: true, canUndo: false });
});
it('does not reinterpret bare checkbox syntax or code as tasks', () => {
  const { parent } = setup('[ ]\n\n`- [ ]`');
  expect(parent.querySelector('input')).toBeNull();
});
it.each([
  { raw: '- [ ]  ', label: ' ', marked: false },
  { raw: '- [ ] ', label: ' ', marked: true },
  { raw: '- [ ] \t\n\n后', label: ' ', marked: false },
])('rejects unsupported empty-task projection differences: %j', ({ raw, label, marked }) => {
  const canonical = parse(raw).doc;
  let state = createInkoraProjectionState(canonical);
  const text = state.schema.text(label, marked ? [state.schema.marks.strong.create()] : []);
  state = createInkoraProjectionState(state.tr.replaceWith(3, 3, text).doc);
  const tr = state.tr.setNodeMarkup(1, undefined, { task: true, checked: true, stateChar: 'x' })
    .setMeta('inkoraTaskToggle', { pos: 1, checked: true });
  expect(() => planNativeTransaction(raw, state, [], tr, () => 5)).toThrow();
});
it('continues Backspace from a lifted list item into the previous paragraph', () => {
  const { runtime, view, dom } = setup('上\n\n- a');
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 6)));
  for (let count = 0; count < 2; count++) {
    view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  }
  expect(runtime.snapshotText()).toEqual({ ok: true, value: '上a' });
  expect(view.state.selection.head).toBe(2);
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe('上\n\na');
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe('上\n\n- a');
});
it('removes a task marker on Backspace without leaving checkbox chrome', () => {
  const { runtime, view, parent, dom } = setup('- [ ] a');
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 3)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.snapshotText()).toEqual({ ok: true, value: 'a' });
  expect(parent.querySelector('input')).toBeNull();
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe('- [ ] a');
  expect(parent.querySelector('input')).not.toBeNull();
});
it.each([
  ['1. a\n2. b', 'b'],
  ['- a\n  - b', 'b'],
  ['- a\n- b\n- c', 'b'],
])('lifts list boundaries in %j at %j', (raw, text) => {
  const { runtime, view, dom } = setup(raw);
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.isText && node.text === text) pos = at; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(runtime.getText()).not.toBe(raw);
});
it.each(['- a\n- \n', '\uFEFF- a\r\n- \r\n', '- a\n- [ ]\n'])('exits the final empty item while preserving EOL bytes: %j', raw => {
  const { runtime, view, dom } = setup(raw);
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.type.name === 'paragraph' && node.content.size === 0) pos = at + 1; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(runtime.getText()).not.toBe(raw);
});

it.each(['- a\n- ', '\uFEFF- a\r\n\r\n  * \r\n', '- \n- [ ]'])('maps empty list owners after other items: %j', raw => {
  const parsed = parse(raw);
  const result = buildSourceLedger(raw, parsed.doc, parsed.ranges, parsed.tokenEvidence);
  expect(result.ok, JSON.stringify(result)).toBe(true);
  if (!result.ok) return;
  const empty: number[] = [];
  parsed.doc.descendants((node, pos) => { if (node.type.name === 'paragraph' && node.content.size === 0) empty.push(pos + 1); });
  for (const pos of empty) {
    const mapped = visualToSource(result.ledger, pos, pos);
    expect(mapped.ok, JSON.stringify(mapped)).toBe(true);
  }
});
it('rejects list owner count mismatches in accepted evidence', () => {
  const raw = '- a\n- ';
  const parsed = parse(raw);
  const evidence = { ...parsed.tokenEvidence, tokens: parsed.tokenEvidence.tokens.filter(token => token.type !== 'list_item_open') };
  expect(buildSourceLedger(raw, parsed.doc, parsed.ranges, evidence).ok).toBe(false);
});

it('does not invent an insertion anchor for a schema-only paragraph before setext', () => {
  const raw = '- a\n  - \n';
  const parsed = parse(raw);
  const result = buildSourceLedger(raw, parsed.doc, parsed.ranges, parsed.tokenEvidence);
  expect(result.ok, JSON.stringify(result)).toBe(true);
  if (result.ok) expect(visualToSource(result.ledger, 3, 3).ok).toBe(false);
});
it('deletes the final list character without a semantic mismatch', () => {
  const { runtime, view } = setup('上一段\n\n- 项\n');
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.isText && node.text === '项') pos = at; });
  view.dispatch(view.state.tr.delete(pos, pos + 1));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(runtime.snapshotText()).toEqual({ ok: true, value: '上一段\n\n- \n' });
});

it.each([
  ['- \n', true],
  ['1. \n', true],
  ['- [ ]\n', true],
  ['- \n- a', true],
  ['- \n\n- a', false],
  ['- a\n\n- b', false],
  ['- a\n  - nested\n\n  - next', true],
  ['- \n\nplain', true],
])('derives tightness from only the current list paragraphs: %j', (raw, expected) => {
  expect(parse(raw).doc.firstChild!.attrs.tight).toBe(expected);
});
it('deletes all list text, lifts, and merges into the previous paragraph', () => {
  const { runtime, view, dom } = setup('上一段\n\n- 项\n');
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.isText && node.text === '项') pos = at; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos + 1)));
  view.dispatch(view.state.tr.delete(pos, pos + 1));
  for (let count = 0; count < 2; count++) {
    view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
    expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  }
  expect(view.state.doc.childCount).toBe(1);
  expect(view.state.selection.head).toBe(4);
  view.dispatch(view.state.tr.delete(3, 4));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(view.state.doc.textContent).toBe('上一');
});
it.each(['- a\n\n- b', '> - b', '> - a\n>\n> - b'])('lifts loose and quoted list boundaries: %j', raw => {
  const { runtime, view, dom } = setup(raw);
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.isText) pos = at; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(runtime.getText()).not.toBe(raw);
});
it.each([
  ['- a\n\n- b', '- a\n\nb'],
  ['> - b', '> b'],
  ['> - a\n>\n> - b', '> - a\n>\n> b'],
  ['\uFEFF> > - b\r\n', '\uFEFF> > b\r\n'],
  ['- a\n\n- b\n\n- c', '- a\n\nb\n\n- c'],
])('preserves surrounding bytes and source history on lift: %j', (raw, expected) => {
  const { runtime, view, dom } = setup(raw);
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.isText && node.text === 'b') pos = at; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: expected });
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(raw);
  expect(runtime.redo()).toBe(true);
  expect(runtime.getText()).toBe(expected);
});
it('continues backward from a quoted list through the quote boundary', () => {
  const { runtime, view, dom } = setup('> - b');
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 4)));
  for (let count = 0; count < 2; count++) view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: 'b' });
});
it.each(['> - [ ]', '> - [ ] ', '> - [ ] label'])('toggles quoted task with exact owner: %j', raw => {
  const { runtime, parent } = setup(raw);
  parent.querySelector<HTMLInputElement>('input')!.click();
  expect(runtime.snapshotText()).toEqual({ ok: true, value: raw.replace('[ ]', '[x]') });
});
it('continues from a lifted quoted list into its previous quoted paragraph', () => {
  const { runtime, view, dom } = setup('> a\n>\n> - b');
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.isText && node.text === 'b') pos = at; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  for (let count = 0; count < 2; count++) {
    view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  }
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: '> ab' });
});

it('rejects mixed text under list lift metadata', () => {
  const raw = '- a\n\n- b';
  const { runtime, view } = setup(raw);
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 8)));
  expect(listBoundaryBackspace(view.state, tr => {
    view.dispatch(tr.insertText('X', tr.doc.content.size - 1));
  }, view)).toBe(true);
  expect(runtime.getText()).toBe(raw);
  expect(runtime.status).toMatchObject({ unresolved: true, canUndo: false });
});
it('joins adjacent quoted paragraphs without rewriting BOM or CRLF', () => {
  const raw = '\uFEFF> > a\r\n> >\r\n> > - b\r\n';
  const { runtime, view, dom } = setup(raw);
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.isText && node.text === 'b') pos = at; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  for (let count = 0; count < 2; count++) view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.snapshotText()).toEqual({ ok: true, value: '\uFEFF> > ab\r\n' });
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(raw.replace('- b', 'b'));
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(raw);
});
it('lifts an empty final task inside a quote after a previous paragraph', () => {
  const { runtime, view, dom } = setup('> a\n>\n> - [ ]\n');
  let pos = -1;
  view.state.doc.descendants((node, at) => { if (node.type.name === 'paragraph' && node.content.size === 0) pos = at + 1; });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
});
it('continues from a lifted loose item into the previous list paragraph', () => {
  const { runtime, view, dom } = setup('- a\n\n- b');
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 8)));
  for (let count = 0; count < 2; count++) view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true }));
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: '- ab' });
  expect(view.state.selection.head).toBe(4);
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe('- a\n\nb');
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe('- a\n\n- b');
});
it.each(['- a\n\n  more\n\nb', '- a\n\n---\n\nb'])('declines list paragraph join outside its owner shape: %j', raw => {
  const { runtime, view } = setup(raw);
  const pos = view.state.doc.content.size - 2;
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
  expect(listBoundaryBackspace(view.state, view.dispatch, view)).toBe(false);
  expect(runtime.getText()).toBe(raw);
});
it('rejects mixed edits under paragraph-after-list metadata', () => {
  const raw = '- a\n\nb';
  const { runtime, view } = setup(raw);
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 8)));
  expect(listBoundaryBackspace(view.state, tr => view.dispatch(tr.insertText('X', 3)), view)).toBe(true);
  expect(runtime.getText()).toBe(raw);
  expect(runtime.status.unresolved).toBe(true);
});

it('keeps a typed bare bullet literal until space, then continues and exits the list', () => {
  const { runtime, view, dom, parent } = setup('');
  type(view, '-');
  expect(parent.querySelector('ul')).toBeNull();
  expect(view.state.doc.firstChild!.type.name).toBe('paragraph');
  expect(runtime.getText()).toBe('-');
  type(view, ' ');
  expect(parent.querySelector('ul')).not.toBeNull();
  expect(view.state.doc.firstChild!.firstChild!.firstChild!.content.size).toBe(0);
  type(view, '读书');
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', {key:'Enter',keyCode:13,bubbles:true,cancelable:true}));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(runtime.getText()).toBe('- 读书\n- ');
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', {key:'Backspace',keyCode:8,bubbles:true,cancelable:true}));
  expect(runtime.status.unresolved, evidence(runtime, view)).toBe(false);
  expect(runtime.getText()).toBe('- 读书\n\n');
  type(view, '正文');
  expect(runtime.getText()).toBe('- 读书\n\n正文');
});

it.each(['-', '+', '*'])('activates a typed %j only after space and preserves literal continuations', marker => {
  const {runtime,view,parent}=setup('');
  type(view,marker);
  expect(parent.querySelector('ul')).toBeNull();
  expect(runtime.snapshotText()).toEqual({ok:true,value:marker});
  type(view,' ');
  expect(parent.querySelector('ul')).not.toBeNull();
  expect(runtime.status.unresolved).toBe(false);
  type(view,'a');
  expect(runtime.snapshotText()).toEqual({ok:true,value:marker+' a'});
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(marker+' ');
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(marker);
  expect(parent.querySelector('ul')).toBeNull();
});
it.each(['-', '+', '*'])('keeps existing file syntax canonical for %j', marker => {
  const {runtime,parent}=setup(marker);
  expect(parent.querySelector('ul')).not.toBeNull();
  expect(runtime.snapshotText()).toEqual({ok:true,value:marker});
});
it.each(['-a','+a','*a','**a**'])('keeps a non-list literal typed as %j', text => {
  const {runtime,view,parent}=setup('');type(view,text);
  expect(parent.querySelector('ul')).toBeNull();
  expect(runtime.snapshotText()).toEqual({ok:true,value:text});
});

it.each(['-', '+', '*'])('allows Enter after an uncompleted %j without activating a list', marker => {
  const {runtime,view,parent,dom}=setup('');type(view,marker);
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown',{key:'Enter',keyCode:13,bubbles:true,cancelable:true}));
  expect(runtime.status.unresolved,evidence(runtime,view)).toBe(false);
  expect(runtime.snapshotText()).toEqual({ok:true,value:marker+'\n\n'});
  expect(parent.querySelector('ul')).toBeNull();
  type(view,'after');
  expect(runtime.snapshotText()).toEqual({ok:true,value:marker+'\n\nafter'});
});

it.each([
  ['- dsf', '- dsf\n- ', '- dsf\n\n', '- dsf\n\n后续'],
  ["+ a", "+ a\n+ ", "+ a\n\n", "+ a\n\n后续"],
  ["* a", "* a\n* ", "* a\n\n", "* a\n\n后续"],
  ["1. a", "1. a\n1. ", "1. a\n\n", "1. a\n\n后续"],
  ["1) a", "1) a\n1) ", "1) a\n\n", "1) a\n\n后续"],
  ["- [x] a", "- [x] a\n- [ ] ", "- [x] a\n\n", "- [x] a\n\n后续"],
  ["> - a", "> - a\n> - ", "> - a\n> \n> ", "> - a\n> \n> 后续"],
  ["\uFEFF保留\r\n\r\n- a\r\n", "\uFEFF保留\r\n\r\n- a\r\n- \r\n", "\uFEFF保留\r\n\r\n- a\r\n\r\n\r\n", "\uFEFF保留\r\n\r\n- a\r\n\r\n后续\r\n"],
])("continues then exits the original list syntax: %j", (raw, split, exited, edited) => {
  const { runtime, view, dom } = setup(raw);
  view.dispatch(view.state.tr.setSelection(TextSelection.atEnd(view.state.doc)));
  const enter = () => view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", {
    key: "Enter", keyCode: 13, bubbles: true, cancelable: true,
  }));
  for (const expected of [split, exited]) {
    enter();
    expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: expected });
    expect(runtime.status).toMatchObject({ unresolved: false, saveEligible: true });
  }
  for (const [move, expected] of [[runtime.undo.bind(runtime), split], [runtime.undo.bind(runtime), raw],
    [runtime.redo.bind(runtime), split], [runtime.redo.bind(runtime), exited]] as const) {
    expect(move()).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
  }
  type((runtime as unknown as { view: EditorView }).view, "后续");
  expect(runtime.snapshotText()).toEqual({ ok: true, value: edited });
});

it("lifts a nested empty item one level per Enter", () => {
  const raw = "- a\n  - b";
  const { runtime, view, dom } = setup(raw);
  view.dispatch(view.state.tr.setSelection(TextSelection.atEnd(view.state.doc)));
  for (const [expected, depth] of [["- a\n  - b\n  - ", 5], ["- a\n  - b\n- ", 3], ["- a\n  - b\n\n", 1]] as const) {
    view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Enter", keyCode: 13, bubbles: true, cancelable: true }));
    expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: expected });
    expect(view.state.selection.$from.depth).toBe(depth);
    expect(runtime.status.saveEligible).toBe(true);
  }
  type(view, "后续");
  expect(runtime.getText()).toBe("- a\n  - b\n\n后续");
});

it.each([
  ['[ ] sd\n\n- \n- \n- \n- \n- dsf\n- \n- \n- \n- ', '[ ] sd\n\n- \n- \n- \n- \n- dsf\n- \n- \n- \n\n'],
  ['- a\n- \n\n- ', '- a\n- \n\n'],
  ['1) a\n1) \n\n1) ', '1) a\n1) \n\n'],
])('lifts a final empty item and keeps all preceding list items: %j', (raw, exited) => {
  const { runtime, view, dom } = setup(raw);
  view.dispatch(view.state.tr.setSelection(TextSelection.atEnd(view.state.doc)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key: 'Enter', keyCode: 13, bubbles: true, cancelable: true }));
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: exited });
  expect(runtime.status).toMatchObject({ unresolved: false, saveEligible: true });
  expect(view.state.selection.$from.depth).toBe(1);
  type(view, '后续');
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: exited + '后续' });
});

it.each([
  ["- \n- b", "\n\n- b", "正文\n\n- b"],
  ["- a\n- \n- b", "- a\n\n\n\n- b", "- a\n\n正文\n\n- b"],
  ["- [ ] \n- [x] b", "\n\n- [x] b", "正文\n\n- [x] b"],
  ["- [x] a\n- [ ] \n- [ ] b", "- [x] a\n\n\n\n- [ ] b", "- [x] a\n\n正文\n\n- [ ] b"],
  ["- a\n- \n- \n- b", "- a\n\n\n\n- \n- b", "- a\n\n正文\n\n- \n- b"],
  ["> - \n> - b", "> \n> \n> - b", "> 正文\n> \n> - b"],
  ["> - a\n> - \n> - b", "> - a\n> \n> \n> \n> - b", "> - a\n> \n> 正文\n> \n> - b"],
  ["\uFEFF> > - a\r\n> > - \r\n> > - b", "\uFEFF> > - a\r\n> > \r\n> > \r\n> > \r\n> > - b",
    "\uFEFF> > - a\r\n> > \r\n> > 正文\r\n> > \r\n> > - b"],
])("exits an empty list item into an editable source gap: %j", (raw, exited, edited) => {
  const { runtime, view, dom } = setup(raw);
  let at = -1;
  view.state.doc.descendants((node, pos) => {
    if (at < 0 && node.type.name === "paragraph" && node.content.size === 0) at = pos + 1;
  });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, at)));
  const listDepth = view.state.selection.$from.depth;
  view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Enter", keyCode: 13, bubbles: true, cancelable: true }));
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: exited });
  expect(view.state.selection.$from.depth).toBe(listDepth - 2);
  type(view, "正文");
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: edited });
  expect(view.state.selection.$from.parent.textContent).toBe("正文");
});

it.each([
  ['- \n\n- a\n- b', '\n\n- a\n- b'],
  ['> - [ ] \n>\n> - [x] b', '> \n>\n> - [x] b'],
])('lifts a leading empty item with Backspace and preserves the remaining list: %j', (raw, lifted) => {
  const { runtime, view, dom } = setup(raw);
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', {
    key: 'Backspace', keyCode: 8, bubbles: true, cancelable: true,
  }));
  expect(runtime.snapshotText(), evidence(runtime, view)).toEqual({ ok: true, value: lifted });
  expect(runtime.status).toMatchObject({ unresolved: false, saveEligible: true });
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(raw);
  expect(runtime.redo()).toBe(true);
  expect(runtime.getText()).toBe(lifted);
});

it.each(['- abc','- [ ] abc'])('keeps selected-text Enter splitting list items in %j',raw=>{
  const {view}=setup(raw);view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc,4,5)));
  let result=view.state;
  expect(blockKeyBindings.Enter(view.state,tr=>{result=view.state.apply(tr);},view)).toBe(true);
  expect(result.doc.firstChild!.childCount).toBe(2);
  expect(result.doc.firstChild!.child(0).textContent).toBe('a');
  expect(result.doc.firstChild!.child(1).textContent).toBe('c');
});

it.each([{ isComposing: true, keyCode: 13 }, { keyCode: 229 }])('leaves IME confirmation Enter alone: %j', flags => {
  const raw = '- a\n- ';
  const { runtime, view, dom } = setup(raw);
  view.dispatch(view.state.tr.setSelection(TextSelection.atEnd(view.state.doc)));
  const confirm = new dom.window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true, ...flags });
  view.dom.dispatchEvent(confirm);
  expect(confirm.defaultPrevented).toBe(false);
  expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
  expect(view.state.selection.$from.depth).toBe(3);
});
it('continues ordinary Enter inside a middle list source gap',()=>{
  const {runtime,view,dom}=setup('- a\n- \n- b');
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc,8)));
  const key=(key:string)=>view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown',{key,keyCode:key==='Enter'?13:8,bubbles:true,cancelable:true}));
  key('Enter');key('Enter');
  expect(runtime.status.unresolved,evidence(runtime,view)).toBe(false);
  type(view,'正文');expect(runtime.status.unresolved,evidence(runtime,view)).toBe(false);
  expect(runtime.snapshotText().ok).toBe(true);
});
it.each(['- \n\n水电费\n\n- 第三方\n- ', '- \n\n水电费\n- 第三方\n- '])('Backspace at a paragraph start reaches the previous list line: %j',raw=>{
  const {runtime,view,dom}=setup(raw);let at=-1;
  view.state.doc.descendants((node,pos)=>{if(node.type.name==='paragraph'&&node.textContent==='水电费')at=pos+1;});
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc,at)));
  view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown',{key:'Backspace',keyCode:8,bubbles:true,cancelable:true}));
  expect(runtime.status.unresolved,evidence(runtime,view)).toBe(false);
  expect(runtime.getText()).toContain('- 水电费');
  expect(runtime.getText()).toContain('- 第三方');
  expect(runtime.directedSelection.selectionHead).toBe(2);
  expect(runtime.undo()).toBe(true);expect(runtime.getText()).toBe(raw);
});
it('Backspace returns from an empty middle paragraph to the preceding list line',()=>{
  const {runtime,view,dom}=setup('- a\n- \n- b');view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc,8)));
  const key=(key:string)=>view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown',{key,keyCode:key==='Enter'?13:8,bubbles:true,cancelable:true}));
  key('Enter');key('Backspace');
  expect(runtime.status.unresolved,evidence(runtime,view)).toBe(false);
  expect(view.state.selection.$from.depth).toBe(3);
  expect(runtime.snapshotText().ok).toBe(true);
});

it.each(['- a\n- \n- b', '> - a\n> - \n> - b'])('rejects an unrelated text mutation attached to a middle exit: %j', raw => {
  const { runtime, view } = setup(raw);
  let at = -1;
  view.state.doc.descendants((node, pos) => {
    if (node.type.name === 'paragraph' && node.content.size === 0) at = pos + 1;
  });
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, at)));
  blockKeyBindings.Enter(view.state, tr => {
    let end = 0;
    tr.doc.descendants((node, pos) => { if (node.isText) end = pos + node.nodeSize; });
    view.dispatch(tr.insertText('X', end));
  }, view);
  expect(runtime.getText()).toBe(raw);
  expect(runtime.status).toMatchObject({ unresolved: true, saveEligible: false });
});
