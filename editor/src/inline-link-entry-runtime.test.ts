import { expect, it, vi } from 'vitest';
import { JSDOM } from 'jsdom';
import { TextSelection } from 'prosemirror-state';
import type { EditorView } from 'prosemirror-view';
import { SourceAuthoritySession } from './source-authority';
import { createEditorRuntime, type LinkEditBinding } from './editor-runtime';

it('expands only the chosen table link and saves its original bytes without a history entry', () => {
  const raw = '\uFEFF| 链接 |\r\n| --- |\r\n| [同一提交的复查输出](https://example.com/1) · [流水线 4564](https://example.com/2) |\r\n';
  const session = new SourceAuthoritySession(raw);
  const offset = raw.indexOf('查');
  expect(session.setRawSelection(offset)).toBe(true);
  const before = session.status;
  expect(session.expandInlineLink(session.state.selection.head)).toBe(true);
  expect(session.state.doc.textContent).toBe('链接[同一提交的复查输出](https://example.com/1) · 流水线 4564');
  expect(session.rawSelection.head).toBe(offset);
  expect(session.saveEligible).toBe(true);
  expect(session.status).toEqual(before);
  expect(session.saveMemory()).toBe(true);
  expect(session.currentRaw).toBe(raw);
});

it.each(['ArrowRight', 'ArrowLeft'])('crosses each raw character and folds on departure with %s', key => {
  const dom = new JSDOM('<main></main>', { pretendToBeVisual: true });
  vi.stubGlobal('window', dom.window);
  vi.stubGlobal('document', dom.window.document);
  const raw = 'ab [xy](cd) ef';
  const runtime = createEditorRuntime(dom.window.document.querySelector('main')!, raw, () => {});
  try {
    const view = (runtime as unknown as { view: EditorView }).view;
    const direction = key === 'ArrowRight' ? 1 : -1;
    const set = (position: number) => view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, position)));
    const step = () => {
      view.dom.dispatchEvent(new dom.window.KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }));
      set(view.state.selection.head + direction);
    };
    set(direction > 0 ? 3 : 7);
    expect(view.dom.querySelector('a')).not.toBeNull();
    step();
    expect(view.dom.querySelector('a')).toBeNull();
    const entry = direction > 0 ? raw.indexOf('[') : raw.indexOf(')') + 1;
    expect(runtime.directedSelection.selectionHead).toBe(entry);
    for (let count = 1; count <= '[xy](cd)'.length; count++) {
      step();
      expect(runtime.directedSelection.selectionHead).toBe(entry + count * direction);
      expect(view.dom.querySelector('a')).toBeNull();
    }
    step();
    expect(view.dom.querySelector('a')?.textContent).toBe('xy');
    expect(runtime.directedSelection.selectionHead).toBe(direction > 0 ? raw.indexOf('e') : 2);
    expect(runtime.getText()).toBe(raw);
  } finally {
    runtime.destroy();
    dom.window.close();
    vi.unstubAllGlobals();
  }
});

it('edits the destination in its own table cell, folds on leaving, and restores both history states', () => {
  const raw = '| 链接 |\r\n| --- |\r\n| [同一提交的复查输出](https://example.com/1) · [流水线 4564](https://example.com/2) |\r\n';
  const session = new SourceAuthoritySession(raw);
  expect(session.setRawSelection(raw.indexOf('查'))).toBe(true);
  expect(session.expandInlineLink(session.state.selection.head)).toBe(true);
  const url = raw.indexOf('/1)') + 1;
  expect(session.setRawSelection(url, url + 1)).toBe(true);
  expect(session.nativeType('新\\|页'), session.diagnostic).toBe(true);
  const edited = raw.replace('/1)', '/新\\|页)');
  expect(session.currentRaw).toBe(edited);
  expect(session.saveMemory()).toBe(true);
  expect(session.setRawSelection(edited.indexOf('4564'))).toBe(true);
  expect(session.collapseInlineLink()).toBe(true);
  expect(session.state.doc.textContent).toBe('链接同一提交的复查输出 · 流水线 4564');
  expect(session.undo()).toBe(true);
  expect(session.currentRaw).toBe(raw);
  expect(session.redo()).toBe(true);
  expect(session.currentRaw).toBe(edited);
  expect(session.saveEligible).toBe(true);
});

it('saves and folds unfinished delimiters as literal Markdown, then undoes that edit', () => {
  const raw = '前 [**中文**](https://example.com) 后\n';
  const session = new SourceAuthoritySession(raw);
  expect(session.setRawSelection(raw.indexOf('文'))).toBe(true);
  expect(session.expandInlineLink(session.state.selection.head)).toBe(true);
  const end = raw.indexOf(')');
  expect(session.setRawSelection(end, end + 1)).toBe(true);
  expect(session.nativeType(''), session.diagnostic).toBe(true);
  expect(session.saveMemory()).toBe(true);
  expect(session.currentRaw).toBe('前 [**中文**](https://example.com 后\n');
  expect(session.collapseInlineLink('label'), session.diagnostic).toBe(true);
  expect(session.state.doc.textContent).toBe('前 [中文](https://example.com 后');
  expect(session.undo()).toBe(true);
  expect(session.currentRaw).toBe(raw);
  expect(session.collapseInlineLink('label')).toBe(true);
  const chinese = session.state.doc.firstChild?.child(1);
  expect(chinese?.marks.map(mark => mark.type.name)).toEqual(expect.arrayContaining(['link', 'strong']));
});

it.each(['文字', 'query'])('commits one Chinese composition in the expanded %s field', field => {
  const raw = '前 [文字](https://example.com/?q=query) 后\r\n';
  const session = new SourceAuthoritySession(raw);
  expect(session.setRawSelection(raw.indexOf('字'))).toBe(true);
  expect(session.expandInlineLink(session.state.selection.head)).toBe(true);
  const from = raw.indexOf(field);
  expect(session.setRawSelection(from, from + field.length)).toBe(true);
  const selection = session.state.selection;
  session.startComposition();
  expect(session.nativeType('zhong', 1), session.diagnostic).toBe(true);
  expect(session.collapseInlineLink()).toBe(false);
  expect(session.status.revision).toBe(0);
  expect(session.nativeReplace(selection.from, selection.from + 5, '中文', 1), session.diagnostic).toBe(true);
  expect(session.endComposition()).toBe(true);
  expect(session.currentRaw).toBe(raw.replace(field, '中文'));
  expect(session.status.revision).toBe(1);
  expect(session.saveEligible).toBe(true);
  expect(session.undo()).toBe(true);
  expect(session.currentRaw).toBe(raw);
  expect(session.status.canUndo).toBe(false);
});

it.each([
  ['# [文字](url)', '[文字](url)'],
  ['- [文字](url)', '[文字](url)'],
  ['1. [文字](url)', '[文字](url)'],
  ['- [x] [文字](url)', '[文字](url)'],
  ['> [文字](url)', '[文字](url)'],
  ['[文字][ref]\n\n[ref]: /url\n', '[文字][ref]'],
  ['[文字][]\n\n[文字]: /url\n', '[文字][]'],
  ['[`文字` **格式**](<url> \'title\')', '[`文字` **格式**](<url> \'title\')'],
  ['<https://example.com/文字>', '<https://example.com/文字>'],
])('preserves token bytes and formatting when folding %s', (raw, literal) => {
  const session = new SourceAuthoritySession(raw);
  const original = session.state.doc;
  expect(session.setRawSelection(raw.indexOf('文字') + 1), session.diagnostic).toBe(true);
  expect(session.expandInlineLink(session.state.selection.head), session.diagnostic).toBe(true);
  expect(session.state.doc.textContent).toContain(literal);
  expect(session.collapseInlineLink('label')).toBe(true);
  expect(session.state.doc.eq(original)).toBe(true);
  expect(session.currentRaw).toBe(raw);
});

it.each(['https://example.com/a', '[![image](asset.png)](/page)'])('leaves %s in its original visual projection', raw => {
  const session = new SourceAuthoritySession(raw);
  expect(session.expandInlineLink(session.state.selection.head)).toBe(false);
  expect(session.status.canUndo).toBe(false);
});

it.each(['前 [文字](url) 后', '[文字](url)', '| 表 |\n| --- |\n| [文字](url) |\n'])('allows the full label to be retyped in %s', raw => {
  const session = new SourceAuthoritySession(raw);
  const from = raw.indexOf('文字');
  expect(session.setRawSelection(from + 1)).toBe(true);
  expect(session.expandInlineLink(session.state.selection.head)).toBe(true);
  expect(session.setRawSelection(from, from + 2)).toBe(true);
  expect(session.nativeType(''), session.diagnostic).toBe(true);
  expect(session.currentRaw).toBe(raw.replace('文字', ''));
  expect(session.nativeType('新名称'), session.diagnostic).toBe(true);
  expect(session.collapseInlineLink('label')).toBe(true);
  expect(session.currentRaw).toBe(raw.replace('文字', '新名称'));
  expect(session.linkOwnerAtSelection()?.href).toBe('url');
});

it('uses the same visual link commands after the caret enters a destination', () => {
  const dom = new JSDOM('<main></main>', { pretendToBeVisual: true });
  vi.stubGlobal('window', dom.window);
  vi.stubGlobal('document', dom.window.document);
  let binding: LinkEditBinding | undefined;
  const raw = '前 [`文字`](./old) 后';
  const runtime = createEditorRuntime(dom.window.document.querySelector('main')!, raw, () => {}, {
    onLinkRequest: target => { binding = target; },
  });
  try {
    const { view, session } = runtime as unknown as { view: EditorView; session: SourceAuthoritySession };
    const enterDestination = (source: string, destination: string) => {
      expect(session.setRawSelection(source.indexOf('字'))).toBe(true);
      expect(session.expandInlineLink(session.state.selection.head)).toBe(true);
      expect(session.setRawSelection(source.indexOf(destination) + 3)).toBe(true);
      view.updateState(session.state);
      view.focus();
    };
    enterDestination(raw, './old');
    expect(runtime.search('old', 0).matches).toEqual([]);
    expect(runtime.applyVisualInsertion('insertLink')).toBe(true);
    expect(binding?.attrs?.href).toBe('./old');
    const updated = raw.replace('./old', './new');
    expect(runtime.applyLinkEdit(binding!, { href: './new' })).toMatchObject({ ok: true });
    expect(runtime.getText()).toBe(updated);
    enterDestination(updated, './new');
    expect(runtime.applyVisualInsertion('removeLink')).toBe(true);
    expect(runtime.getText()).toBe('前 `文字` 后');
  } finally {
    runtime.destroy();
    dom.window.close();
    vi.unstubAllGlobals();
  }
});

it('keeps the URL caret when switching from an expanded link to source mode', () => {
  const raw = '前 [文字](https://example.com/exact "标题") 后\r\n';
  const session = new SourceAuthoritySession(raw);
  expect(session.setRawSelection(raw.indexOf('字'))).toBe(true);
  expect(session.expandInlineLink(session.state.selection.head)).toBe(true);
  const caret = raw.indexOf('exact') + 2;
  expect(session.setRawSelection(caret)).toBe(true);
  expect(session.beginSource(), session.diagnostic).toBe(true);
  expect(session.draft).toEqual({ raw, selection: { anchor: caret, head: caret, affinity: 'right' } });
  expect(session.cancelSource()).toBe(true);
  expect(session.state.doc.textContent).toBe('前 文字 后');
  expect(session.status.canUndo).toBe(false);
});

it('accepts a deleted delimiter when GFM subsequently links across the former owner boundary', () => {
  const raw = '[文字](https://example.com/path)尾';
  const session = new SourceAuthoritySession(raw);
  expect(session.setRawSelection(2)).toBe(true);
  expect(session.expandInlineLink(session.state.selection.head)).toBe(true);
  const end = raw.indexOf(')');
  expect(session.setRawSelection(end, end + 1)).toBe(true);
  expect(session.nativeType(''), session.diagnostic).toBe(true);
  expect(session.currentRaw).toBe('[文字](https://example.com/path尾');
  expect(session.saveEligible).toBe(true);
  expect(session.nativeType(')'), session.diagnostic).toBe(true);
  expect(session.collapseInlineLink('label')).toBe(true);
  expect(session.currentRaw).toBe(raw);
  expect(session.linkOwnerAtSelection()?.href).toBe('https://example.com/path');
});
