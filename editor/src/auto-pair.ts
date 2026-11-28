const pairs = new Map([
  ["(", ")"], ["[", "]"], ["{", "}"], ['"', '"'], ["'", "'"],
  ["（", "）"], ["【", "】"], ["「", "」"], ["『", "』"], ["《", "》"], ["〈", "〉"],
  ["〖", "〗"], ["“", "”"], ["‘", "’"], ["`", "`"],
]);
const openers = new Map(Array.from(pairs, ([open, close]) => [close, open]));

type PairAction = { kind: "pair"; open: string; close: string } |
  { kind: "skip"; direction: 1 | -1 } | { kind: "delete" };

export function autoPairAction(key: string, before: string, after: string,
  selected: boolean, source = false): PairAction | undefined {
  const next = after[0];
  const previous = before.at(-1);
  const opener = openers.get(next);
  if (!selected && key === "Shift+Tab" && previous && (previous !== "`" || source)) {
    const close = pairs.get(previous);
    if (close && after.includes(close)) return { kind: "skip", direction: -1 };
  }
  if (!selected && opener && (next !== "`" || source)) {
    if (key === "Backspace" && previous === opener) return { kind: "delete" };
    if (key === next) return { kind: "skip", direction: 1 };
    if (key === "Tab" && (opener === next
      ? before.split(opener).length % 2 === 0
      : before.lastIndexOf(opener) > before.lastIndexOf(next))) return { kind: "skip", direction: 1 };
  }
  const close = pairs.get(key);
  if (!close || (key === "`" && (!source || /^[\t ]*`*$/.test(before))) ||
      ((/\\+$/.exec(before)?.[0].length ?? 0) % 2 === 1)) return undefined;
  if (!selected && ((key === "'" || key === '"' || key === "‘" || key === "“") &&
      /[\p{L}\p{N}]/u.test(previous ?? ""))) return undefined;
  if (!selected && next && !/[\s\p{P}]/u.test(next)) return undefined;
  return { kind: "pair", open: key, close };
}

export function eligiblePairKey(event: KeyboardEvent): boolean {
  return event.target !== null && !event.defaultPrevented && !event.isComposing && event.keyCode !== 229 &&
    !event.altKey && !event.metaKey && !event.ctrlKey && !event.repeat &&
    (pairs.has(event.key) || openers.has(event.key) ||
      event.key === "Tab" || (!event.shiftKey && event.key === "Backspace"));
}
