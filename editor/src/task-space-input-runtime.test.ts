import { JSDOM } from 'jsdom';
import { afterEach, expect, it } from 'vitest';
import type { EditorView } from 'prosemirror-view';
import { TextSelection } from 'prosemirror-state';
import { createEditorRuntime, type EditorRuntime } from './editor-runtime';
let runtime: EditorRuntime;
let dom: JSDOM;
const previous = {window: globalThis.window, document: globalThis.document};
afterEach(() => { runtime?.destroy();dom?.window.close();Object.assign(globalThis,previous); });
function boot(raw: string) {
  dom=new JSDOM('<main></main>',{pretendToBeVisual:true});
  Object.assign(globalThis,{window:dom.window,document:dom.window.document});
  // jsdom supplies no geometry; only PM's selection scrolling uses these shims.
  dom.window.Range.prototype.getClientRects=()=>[new dom.window.DOMRect()] as unknown as DOMRectList;
  dom.window.Range.prototype.getBoundingClientRect=()=>new dom.window.DOMRect();
  runtime=createEditorRuntime(dom.window.document.querySelector('main')!,raw,()=>{});
}
function view(): EditorView {return (runtime as unknown as {view:EditorView}).view;}
function type(text:string) {
  for(const char of text) {
    const v=view(),{from,to}=v.state.selection;
    const tr=v.state.tr.insertText(char,from,to);
    if(!v.someProp('handleTextInput',fn=>fn(v,from,to,char,()=>tr)))v.dispatch(tr);
  }
}
function press(keys: string) {
  for (const key of keys) {
    const event = new dom.window.KeyboardEvent('keydown', { key, bubbles: true, cancelable: true });
    if (view().dom.dispatchEvent(event)) type(key);
  }
}

it.each([
  ['[ ] sd', '- [ ] sd'],
  ['[] sd', '- [ ] sd'],
  ['[x] sd', '- [x] sd'],
  ['[X] sd', '- [X] sd'],
  ['- [ sd', '- [ ] sd'],
  ['- [ ] sd', '- [ ] sd'],
  ['- [] sd', '- [ ] sd'],
  ['- [x sd', '- [x] sd'],
  ['- [x] sd', '- [x] sd'],
  ['1. [X] sd', '1. [X] sd'],
  ['* [] sd', '* [ ] sd'],
  ['+ [] sd', '+ [ ] sd'],
])('types %j with automatic bracket pairing', (keys, expected) => {
  boot('');
  press(keys);
  expect(runtime.status.unresolved, (runtime as unknown as { session: { diagnostic: string } }).session.diagnostic).toBe(false);
  expect(runtime.getText()).toBe(expected);
  expect(view().state.doc.textContent).toBe('sd');
  expect(view().dom.querySelector<HTMLInputElement>('.inkora-task-checkbox')?.checked)
    .toBe(/\[[xX]\]/.test(expected));
  expect(runtime.directedSelection).toEqual({ selectionAnchor: expected.length, selectionHead: expected.length });
});

it.each([
  { raw: '\uFEFF> [X]**正文**\r\n\r\n尾\r\n', at: 6, expected: '\uFEFF> - [X] **正文**\r\n\r\n尾\r\n', caret: 9, lists: 1 },
  { raw: '- 上\n\n[]\n- 下', at: 7, expected: '- 上\n\n- [ ] \n- 下', caret: 11, lists: 1 },
  { raw: '[]\n- 下', at: 2, expected: '- [ ] \n- 下', caret: 6, lists: 1 },
  { raw: '03. []正文', at: 6, expected: '03. [ ] 正文', caret: 8, lists: 1 },
  { raw: '[ ]  正文', at: 3, expected: '- [ ]   正文', caret: 6, lists: 1 },
])('normalizes only the shortcut prefix in $raw', ({ raw, at, expected, caret, lists }) => {
  boot(raw);
  expect(runtime.navigateRawRange(raw, { anchor: at, head: at }).ok).toBe(true);
  press(' ');
  expect(runtime.status.unresolved, (runtime as unknown as { session: { diagnostic: string } }).session.diagnostic).toBe(false);
  expect(runtime.getText()).toBe(expected);
  expect(view().dom.querySelectorAll('ul, ol')).toHaveLength(lists);
  expect(runtime.directedSelection).toEqual({ selectionAnchor: caret, selectionHead: caret });
});

it.each(['x', 'X'])('activates an existing ordered-list marker as soon as %s is typed inside []', stateChar => {
  const raw = '03. []';
  boot(raw);
  expect(runtime.navigateRawRange(raw, { anchor: 5, head: 5 }).ok).toBe(true);
  press(stateChar);
  expect(runtime.getText()).toBe(`03. [${stateChar}]`);
  expect(view().dom.querySelector<HTMLInputElement>('.inkora-task-checkbox')?.checked).toBe(true);
  expect(runtime.directedSelection).toEqual({ selectionAnchor: 7, selectionHead: 7 });
  expect(runtime.status.unresolved).toBe(false);
});

it('keeps a literal closing bracket in a task loaded from disk', () => {
  const raw = '- [x] ';
  boot(raw);
  expect(runtime.navigateRawRange(raw, { anchor: 6, head: 6 }).ok).toBe(true);
  press(']');
  expect(runtime.getText()).toBe('- [x] ]');
  expect(view().state.doc.textContent).toBe(']');
  expect(runtime.status.unresolved).toBe(false);
});

it('skips only the first closing bracket after an automatic pair becomes a task marker', () => {
  boot('');
  press('- [x]]');
  expect(runtime.getText()).toBe('- [x] ]');
  expect(view().state.doc.textContent).toBe(']');
  expect(runtime.status.unresolved).toBe(false);
});

it('does not apply the shortcut to a space entered during composition', () => {
  const raw = '[x]';
  boot(raw);
  expect(runtime.navigateRawRange(raw, { anchor: 3, head: 3 }).ok).toBe(true);
  view().dom.dispatchEvent(new dom.window.CompositionEvent('compositionstart', { bubbles: true }));
  type(' ');
  view().dom.dispatchEvent(new dom.window.CompositionEvent('compositionend', { bubbles: true }));
  expect(runtime.getText()).toBe('[x] ');
  expect(view().dom.querySelector('.inkora-task-checkbox')).toBeNull();
  expect(runtime.status.unresolved).toBe(false);
});

it('keeps an escaped bracket prefix literal when a space is entered', () => {
  const raw = '\\[x]';
  boot(raw);
  expect(runtime.navigateRawRange(raw, { anchor: 4, head: 4 }).ok).toBe(true);
  press(' ');
  expect(runtime.getText()).toBe(raw + ' ');
  expect(view().dom.querySelector('.inkora-task-checkbox')).toBeNull();
  expect(runtime.status.unresolved).toBe(false);
});

it.each(['Backspace', 'undo'])('undoes only the task shortcut with %s', command => {
  boot('');
  press('[x]');
  press(' ');
  expect(runtime.getText()).toBe('- [x] ');
  if (command === 'undo') expect(runtime.undo()).toBe(true);
  else {
    const event = new dom.window.KeyboardEvent('keydown', { key: command, keyCode: 8, bubbles: true, cancelable: true });
    expect(view().dom.dispatchEvent(event)).toBe(false);
  }
  expect(runtime.getText()).toBe('[x]');
  expect(view().state.doc.textContent).toBe('[x]');
  expect(runtime.status.unresolved).toBe(false);
  expect(runtime.directedSelection).toEqual({ selectionAnchor: 3, selectionHead: 3 });
  expect(runtime.redo()).toBe(true);
  expect(runtime.getText()).toBe('- [x] ');
});

it('rejects an unrelated edit appended to the task shortcut transaction', () => {
  const raw = '[]\n\n后';
  boot(raw);
  expect(runtime.navigateRawRange(raw, { anchor: 2, head: 2 }).ok).toBe(true);
  const v = view(), dispatch = v.dispatch;
  let captured: Parameters<EditorView['dispatch']>[0] | undefined;
  v.dispatch = tr => { captured = tr; };
  press(' ');
  v.dispatch = dispatch;
  expect(captured?.getMeta('inkoraTaskShortcutInput')).toBeDefined();
  v.dispatch(captured!.insertText('X', captured!.doc.content.size - 1));
  expect(runtime.getText()).toBe(raw);
  expect(runtime.status).toMatchObject({ unresolved: true, canUndo: false });
});
it.each([
  {raw:'-[]',at:1,expected:'- []',checkbox:false},
  {raw:'- []',at:3,expected:'- [ ]',checkbox:true},
  {raw:'[]',at:1,expected:'[ ]',checkbox:false},
  {raw:'- []\r\n',at:3,expected:'- [ ]\r\n',checkbox:true},
])('inserts a space at raw offset $at of $raw',row=>{
  boot(row.raw);
  expect(runtime.navigateRawRange(row.raw,{anchor:row.at,head:row.at}).ok).toBe(true);
  type(' ');
  expect(runtime.getText()).toBe(row.expected);
  expect(runtime.status.unresolved).toBe(false);
  expect(!!view().dom.querySelector('input[type=checkbox]')).toBe(row.checkbox);
});
it('types the complete task marker continuously from blank',()=>{
  boot('');type('- [ ]');
  expect(runtime.getText()).toBe('- [ ]');
  expect(view().dom.querySelector('input[type=checkbox]')).not.toBeNull();
});
it('repairs both missing spaces in -[] in two explicit steps',()=>{
  boot('-[]');
  expect(runtime.navigateRawRange('-[]',{anchor:1,head:1}).ok).toBe(true);type(' ');
  expect(runtime.getText()).toBe('- []');
  expect(runtime.navigateRawRange('- []',{anchor:3,head:3}).ok).toBe(true);type(' ');
  expect(runtime.getText()).toBe('- [ ]');
  expect(view().dom.querySelector('input[type=checkbox]')).not.toBeNull();
});

it('keeps a completed empty task while the first label text is typed',()=>{
  boot('- [ ]');
  expect(runtime.navigateRawRange('- [ ]',{anchor:5,head:5}).ok).toBe(true);
  type('任务');
  expect(runtime.getText()).toBe('- [ ] 任务');
  expect(view().dom.querySelector('input[type=checkbox]')).not.toBeNull();
});

it.each([
  {raw:'\uFEFF-[]\r\n',at:2,expected:'\uFEFF- []\r\n',task:false},
  {raw:'> -[]',at:3,expected:'> - []',task:false},
  {raw:'1. []',at:4,expected:'1. [ ]',task:true},
  {raw:'- [] label',at:3,expected:'- [ ] label',task:true},
  {raw:'- [] **label**',at:3,expected:'- [ ] **label**',task:true},
  {raw:'- [] ',at:3,expected:'- [ ] ',task:true},
  {raw:'- []\n- []',at:8,expected:'- []\n- [ ]',task:true},
])('preserves container/source bytes while repairing $raw',row=>{
  boot(row.raw);
  expect(runtime.navigateRawRange(row.raw,{anchor:row.at,head:row.at}).ok).toBe(true);
  type(' ');
  expect(runtime.getText()).toBe(row.expected);
  expect(runtime.status).toMatchObject({unresolved:false,saveEligible:true});
  expect(!!view().dom.querySelector('input[type=checkbox]')).toBe(row.task);
  expect(runtime.undo()).toBe(true);
  expect(runtime.getText()).toBe(row.raw);
  expect(runtime.directedSelection).toEqual({selectionAnchor:row.at,selectionHead:row.at});
  expect(runtime.redo()).toBe(true);
  expect(runtime.getText()).toBe(row.expected);
});
it('does not accept unrelated edits appended to a genuine wrapping input rule',()=>{
  boot('-[]\n\n后');
  expect(runtime.navigateRawRange(runtime.getText(),{anchor:1,head:1}).ok).toBe(true);
  const v=view(),dispatch=v.dispatch;
  let captured: Parameters<EditorView['dispatch']>[0] | undefined;
  v.dispatch=tr=>{captured=tr;};
  type(' ');v.dispatch=dispatch;
  expect(captured).toBeDefined();
  v.dispatch(captured!.insertText('X',captured!.doc.content.size-1));
  expect(runtime.getText()).toBe('-[]\n\n后');
  expect(runtime.status).toMatchObject({unresolved:true,canUndo:false});
});
it('completes a marker after an already accepted visible trailing space',()=>{
  boot('- []');
  expect(runtime.navigateRawRange('- []',{anchor:4,head:4}).ok).toBe(true);
  // Seed literal trailing whitespace without running the new shortcut first.
  view().dispatch(view().state.tr.insertText(' '));
  expect(runtime.getText()).toBe('- [] ');
  expect(view().state.doc.resolve(4).parent.textContent).toBe('[] ');
  view().dispatch(view().state.tr.setSelection(TextSelection.create(view().state.doc,4)));
  type(' ');
  expect(runtime.getText()).toBe('- [ ] ');
  expect(view().dom.querySelector('input[type=checkbox]')).not.toBeNull();
});
