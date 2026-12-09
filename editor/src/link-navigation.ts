import type { HeadingEntry } from "./document-analysis";
import type { HeadingNavigationTarget } from "./heading-navigation";
import type { SourceDraftInlineContext } from "./source-draft-inline";
import type { DirectedSelection } from "./source-search";

export function sourceLinkHref(
  context: SourceDraftInlineContext | undefined, { anchor, head }: DirectedSelection,
): string | undefined {
  const from = Math.min(anchor, head);
  const to = Math.max(anchor, head);
  return context?.ledger.links.find(({ source }) =>
    source.from <= from && from < source.to && to <= source.to)?.href;
}

export function fragmentIDs(href: string): string[] {
  const raw = href.slice(1);
  try {
    const decoded = decodeURIComponent(raw);
    if (decoded !== raw) return [raw, decoded];
  } catch {
    // A literal percent sign can appear in a fragment.
  }
  return [raw];
}

export function headingForFragment(
  headings: readonly HeadingEntry[], ids: readonly string[],
): HeadingNavigationTarget | undefined {
  const slugs = new Map<string, HeadingNavigationTarget>();
  const suffixes = new Map<string, number>();
  headings.forEach((heading, index) => {
    const base = heading.text.trim().toLowerCase().replace(/[^\p{L}\p{M}\p{N}\s-]/gu, "").replace(/\s/g, "-");
    let slug = base;
    let suffix = suffixes.get(base) ?? 0;
    while (slugs.has(slug)) slug = `${base}-${++suffix}`;
    suffixes.set(base, suffix);
    slugs.set(slug, { ...heading, index });
  });
  for (const id of ids) {
    const heading = id && slugs.get(id);
    if (heading) return heading;
  }
}

export function footnoteForFragment(id: string): { label: string; form: "inline" | "block" } | undefined {
  const match = /^(fn|fnref)-([A-Za-z0-9_-]+)$/.exec(id);
  if (match) return { label: match[2], form: match[1] === "fnref" ? "inline" : "block" };
}

export function revealFootnote(surface: HTMLElement | undefined, ids: readonly string[]): boolean {
  if (!surface) return false;
  for (const id of ids) {
    const footnote = footnoteForFragment(id);
    if (!footnote) continue;
    const selector = footnote.form === "inline" ? ".footnote-reference" : ".footnote-definition";
    const target = [...surface.querySelectorAll<HTMLElement>(selector)]
      .find(node => node.dataset.footnoteLabel === footnote.label);
    if (target) {
      target.scrollIntoView?.({ block: "center" });
      return true;
    }
  }
  return false;
}
