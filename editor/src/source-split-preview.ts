import { DOMSerializer } from "prosemirror-model";
import { parse } from "./source-document";
import { mountMermaidPreview } from "./mermaid-preview";
import type { ImageResourceRegistry } from "./image-view";
import { revealFootnote } from "./link-navigation";
import "./source-split-preview.css";

export function mountSourceSplitPreview(parent: HTMLElement, images: ImageResourceRegistry) {
  const doc = parent.ownerDocument;
  const window = doc.defaultView!;
  const preview = doc.createElement("article");
  preview.className = "source-split-preview";
  preview.setAttribute("aria-label", "Markdown 实时预览");
  preview.tabIndex = 0;
  parent.classList.add("source-split");
  parent.append(preview);
  let timer: number | undefined;
  let rendered: string | undefined;
  let cleanups: Array<() => void> = [];
  const pause = () => window.clearTimeout(timer);
  const render = (raw: string): void => {
    if (rendered === raw) return;
    rendered = raw;
    for (const clean of cleanups) clean();
    cleanups = [];
    try {
      const parsed = parse(raw);
      const schema = parsed.doc.type.schema;
      const nodes = DOMSerializer.nodesFromSchema(schema);
      const listItem = nodes.list_item;
      nodes.list_item = node => !node.attrs.task ? listItem(node) : [
        "li", { "data-task-state": node.attrs.stateChar },
        ["span", { class: "inkora-task-control", contenteditable: "false" },
          ["input", {
            type: "checkbox",
            class: "inkora-task-checkbox",
            disabled: "",
            "aria-hidden": "true",
            ...(Boolean(node.attrs.checked) ? { checked: "" } : {}),
          }],
        ],
        ["div", { class: "inkora-task-content" }, 0],
      ];
      const protectedBlock = nodes.protected_block;
      nodes.protected_block = node => ["table", "wiki"].includes(node.attrs.kind)
        ? ["pre", node.attrs.raw] : protectedBlock(node);
      const serializer = new DOMSerializer(nodes, DOMSerializer.marksFromSchema(schema));
      const content = serializer.serializeFragment(parsed.doc.content, { document: doc });
      content.querySelectorAll<HTMLAnchorElement>("a[href]").forEach(node => {
        node.dataset.inkoraHref = node.getAttribute("href")!;
        node.removeAttribute("href");
      });
      content.querySelectorAll("img").forEach(node => node.remove());
      preview.replaceChildren(content);
      for (const placeholder of preview.querySelectorAll<HTMLElement>("[data-inkora-image]")) {
        const href = placeholder.dataset.inkoraImage!;
        const alt = placeholder.dataset.inkoraAlt || "图片";
        const refresh = () => {
          const url = images.authorizedDisplayURL(href);
          if (!url) {
            placeholder.textContent = alt;
            return;
          }
          const image = doc.createElement("img");
          image.alt = alt;
          image.src = url;
          placeholder.replaceChildren(image);
        };
        cleanups.push(images.subscribe(href, refresh));
        refresh();
      }
      for (const code of preview.querySelectorAll("pre > code[data-language]")) {
        if (code.getAttribute("data-language")?.trim().split(/\s+/)[0].toLowerCase() !== "mermaid") continue;
        const diagram = doc.createElement("div");
        diagram.className = "mermaid-preview";
        code.parentElement!.before(diagram);
        cleanups.push(mountMermaidPreview(diagram, code.textContent ?? ""));
      }
    } catch {
      preview.textContent = "当前草稿暂无法生成预览。";
    }
  };
  return {
    update(raw: string, immediate = false): void {
      pause();
      if (immediate) render(raw);
      else timer = window.setTimeout(() => render(raw), raw.length > 100_000 ? 250 : 65);
    },
    revealFootnote(raw: string, ids: readonly string[]): boolean {
      pause();
      render(raw);
      return revealFootnote(preview, ids);
    },
    revealHeading(index: number): void {
      preview.querySelectorAll(":is(h1, h2, h3, h4, h5, h6):not(.footnote-definition *)")[index]
        ?.scrollIntoView?.({ block: "start" });
    },
    pause,
    destroy(): void {
      pause();
      for (const clean of cleanups) clean();
      preview.remove();
      parent.classList.remove("source-split");
    },
  };
}
