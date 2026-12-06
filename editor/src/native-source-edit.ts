import type { EditorState } from 'prosemirror-state';

export type NativePlacement = {
  readonly sourceCaret: number;
  /** A new insertion point owned by this edit, replacing former aliases there. */
  readonly sourceBoundary?: NativeAnchor;
};

export type NativeRange = { start: number; end: number; pos: number; size: number; kind: string };
export type NativePatch = { from: number; to: number; insert: string };
export type NativeAnchor = { pmPos: number; sourceOffset: number; reason?: string };

export type NativePlan = {
  patches: NativePatch[];
  candidate: string;
  kind: 'text' | 'empty-text' | 'paste' | 'inline-code' | 'inline-mark' | 'image-attrs' | 'block-structure' | 'table-text' | 'table-structure' | 'task-toggle' | 'list-format' | 'projection-sync' | 'heading-level' | 'fence-language' | 'paragraph-split' | 'paragraph-join' | 'list-split' | 'list-join' | 'code-exit' | 'table-escape';
  /** A Markdown source cannot represent a newly-created empty paragraph. */
  mayStage?: boolean;
  continuesTableEscape?: boolean;
} & ({
  /** Legacy planners supply their existing source placement. */
  sourceCaret?: number;
  sourceBoundary?: NativeAnchor;
  resolvePlacement?: never;
} | {
  /** Scoped contracts bind placement to the exact applied target. */
  resolvePlacement: (target: EditorState) => NativePlacement;
  sourceCaret?: never;
  sourceBoundary?: never;
});

export type LegacyNativePlan = NativePlan & { resolvePlacement?: never };

export type SourcePosition = (position: number, side?: 'from' | 'to' | 'any') => number;

export class RejectedNativeEdit extends Error {
  constructor(message: string, readonly candidate: string) {
    super(message);
  }
}

export function applyNativePatches(source: string, patches: readonly NativePatch[]): string {
  let candidate = source;
  for (const patch of [...patches].sort((a, b) => b.from - a.from)) {
    if (patch.from < 0 || patch.to < patch.from || patch.to > candidate.length) throw Error('原文补丁范围无效');
    candidate = candidate.slice(0, patch.from) + patch.insert + candidate.slice(patch.to);
  }
  return candidate;
}

export function mapRawOffset(offset: number, patches: readonly NativePatch[], side: -1 | 1): number {
  let delta = 0;
  for (const patch of [...patches].sort((a, b) => a.from - b.from || a.to - b.to)) {
    if (offset < patch.from) break;
    const mappedFrom = patch.from + delta;
    if (patch.from === patch.to) {
      if (offset === patch.from) return mappedFrom + (side < 0 ? 0 : patch.insert.length);
      delta += patch.insert.length;
      continue;
    }
    if (offset === patch.from) return mappedFrom;
    if (offset === patch.to) return mappedFrom + patch.insert.length;
    if (offset < patch.to) return mappedFrom + (side < 0 ? 0 : patch.insert.length);
    delta += patch.insert.length - (patch.to - patch.from);
  }
  return offset + delta;
}

export function eolForLine(
  source: string,
  offset: number,
  fallback: '\r\n' | '\n' = '\n',
): '\r\n' | '\n' {
  const after = source.indexOf('\n', offset);
  if (after >= 0) return after > offset && source[after - 1] === '\r' ? '\r\n' : '\n';
  const before = source.lastIndexOf('\n', offset - 1);
  if (before < 0) return fallback;
  return source[before - 1] === '\r' ? '\r\n' : '\n';
}

// Container ranges can own trailing blank lines. Preserve them outside a
// new block without scanning the entire owner (for example a long fence).
export function topLevelBlockContentEnd(raw: string, owner: NativeRange): number {
  let end = owner.end;
  let cursor = end;
  while (cursor > owner.start) {
    while (cursor > owner.start && (raw[cursor - 1] === ' ' || raw[cursor - 1] === '\t')) cursor--;
    if (cursor === owner.start || raw[cursor - 1] !== '\n') break;
    cursor -= raw[cursor - 2] === '\r' ? 2 : 1;
    end = cursor;
  }
  return end;
}
