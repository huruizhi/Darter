import type MarkdownIt from "markdown-it";

const literalIPv6Authority = /^(?:[a-z][a-z\d+.-]*:)?\/\/(?:[^/?#\\]*@)?\[[\da-f:.]+\](?=[:/?#]|$)/i;
const encodedIPv6Authority = /^((?:[a-z][a-z\d+.-]*:)?\/\/(?:[^/?#\\]*@)?)%5b([\da-f:.]+)%5d(?=[:/?#]|$)/i;

export function installMarkdownLinkNormalization(markdown: MarkdownIt): void {
  const normalize = markdown.normalizeLink.bind(markdown);
  markdown.normalizeLink = address => {
    const normalized = normalize(address);
    if (!literalIPv6Authority.test(address)) return normalized;
    try {
      const absolute = address.startsWith("//") ? "https:" + address : address;
      if (!new URL(absolute).hostname.startsWith("[")) return normalized;
    } catch {
      return normalized;
    }
    // Markdown-it encodes the IPv6 delimiters as if they were path characters.
    return normalized.replace(encodedIPv6Authority, "$1[$2]");
  };
}
