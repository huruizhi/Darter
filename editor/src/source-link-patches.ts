import type { NativePatch } from "./native-source-edit";
import type { SourceLinkOwner, SourceRange } from "./source-ledger";
import { escapeEditableText } from "./visual-replacement";

function escapedTitle(value: string, delimiter: string): string {
  const escapedBackslashes = value.replace(/\\/g, '\\\\');
  return escapedBackslashes.replace(new RegExp(`\\${delimiter}`, 'g'), `\\${delimiter}`);
}

function titleToken(value: string, current?: string): string {
  const open = current?.[0];
  const close = current?.at(-1);
  if ((open === '"' && close === '"') || (open === "'" && close === "'") ||
      (open === '(' && close === ')')) {
    return `${open}${escapedTitle(value, close)}${close}`;
  }
  return `"${escapedTitle(value, '"')}"`;
}

export function destinationToken(raw: string, range: SourceRange, href: string): string {
  const current = raw.slice(range.from, range.to);
  return current.startsWith('<') && current.endsWith('>') ? `<${href}>` : href;
}

function linkTail(href: string, title: string | null): string {
  return `](${href}${title === null ? '' : ` ${titleToken(title)}`})`;
}

export function planOwnedLinkPatches(
  raw: string,
  owner: SourceLinkOwner,
  attrs: { href: string; title: string | null } | null,
): NativePatch[] {
  if (!attrs) {
    if (owner.kind === 'autolink' && raw[owner.source.from] !== '<') {
      return [{ from: owner.source.from, to: owner.source.to,
        insert: escapeEditableText(raw.slice(owner.labelMarkupSource.from, owner.labelMarkupSource.to)) }];
    }
    return [
      { from: owner.source.from, to: owner.labelMarkupSource.from, insert: '' },
      { from: owner.labelMarkupSource.to, to: owner.source.to, insert: '' },
    ];
  }
  if (attrs.href === owner.href && attrs.title === owner.title) return [];
  if (owner.kind === 'autolink') {
    const label = raw.slice(owner.labelMarkupSource.from, owner.labelMarkupSource.to);
    return [{
      from: owner.source.from,
      to: owner.source.to,
      insert: `[${label}${linkTail(attrs.href, attrs.title)}`,
    }];
  }
  if (owner.kind === 'reference' &&
      (owner.referenceUsageCount !== 1 || !owner.definition)) {
    return [{
      from: owner.labelMarkupSource.to,
      to: owner.source.to,
      insert: linkTail(attrs.href, attrs.title),
    }];
  }

  const hrefSource = owner.kind === 'reference'
    ? owner.definition!.hrefSource
    : owner.hrefSource;
  if (!hrefSource) throw Error('链接 owner 缺少 href 原文范围');
  const patches: NativePatch[] = attrs.href === owner.href ? [] : [{
    from: hrefSource.from,
    to: hrefSource.to,
    insert: destinationToken(raw, hrefSource, attrs.href),
  }];
  if (attrs.title === owner.title) return patches;
  const currentTitleSource = owner.kind === 'reference'
    ? owner.definition!.titleSource
    : owner.titleSource;
  const titleSeparator = owner.kind === 'reference'
    ? owner.definition!.titleSeparatorSource
    : owner.titleSeparatorSource;
  if (currentTitleSource && attrs.title === null) {
    if (owner.kind === 'reference') {
      const opening = currentTitleSource.from - 1;
      const closing = currentTitleSource.to + 1;
      patches.push({
        from: titleSeparator?.from ?? opening,
        to: closing,
        insert: '',
      });
    } else {
      patches.push({
        from: titleSeparator?.from ?? currentTitleSource.from,
        to: currentTitleSource.to,
        insert: '',
      });
    }
  } else if (currentTitleSource && attrs.title !== null) {
    if (owner.kind === 'reference') {
      const delimiter = raw[currentTitleSource.from - 1] ?? '"';
      patches.push({
        from: currentTitleSource.from,
        to: currentTitleSource.to,
        insert: escapedTitle(attrs.title, delimiter === '(' ? ')' : delimiter),
      });
    } else {
      patches.push({
        from: currentTitleSource.from,
        to: currentTitleSource.to,
        insert: titleToken(attrs.title, raw.slice(currentTitleSource.from, currentTitleSource.to)),
      });
    }
  } else if (attrs.title !== null) {
    const destinationEnd = owner.kind === 'reference'
      ? owner.definition!.destinationSource?.to ?? hrefSource.to
      : hrefSource.to;
    patches.push({
      from: destinationEnd,
      to: destinationEnd,
      insert: ` ${titleToken(attrs.title)}`,
    });
  }
  return patches;
}
