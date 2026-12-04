import { describe, expect, it } from "vitest";
import { planSourceDraftInline, sourceDraftInlineContext } from "./source-draft-inline";
import type { SourceDraftInlineCommand } from "./source-draft-inline";

function plan(raw: string, command: SourceDraftInlineCommand, anchor: number, head = anchor) {
  return planSourceDraftInline(sourceDraftInlineContext(raw), { anchor, head }, command);
}

describe("源码草稿行内格式", () => {
  it.each([
    ["formatBold", "__中文__", "中文", 2],
    ["formatItalic", "***中文***", "**中文**", 3],
    ["formatStrike", "~~**中文**~~", "**中文**", 4],
    ["formatInlineCode", "`` 中文 ``", "中文", 3],
    ["removeLink", '[中文](<./a b> "标题")', "中文", 1],
  ] as const)("剥离 %s 并保留折叠光标和反向选区", (command, markup, body, start) => {
    const prefix = "\uFEFF前 ";
    const suffix = " 后\r\n\r\n尾段  \n";
    const raw = prefix + markup + suffix;
    const from = prefix.length + start;
    const expected = prefix + body + suffix;
    const content = expected.indexOf("中文");
    expect(plan(raw, command, from + 1)).toEqual({
      raw: expected, selection: { anchor: content + 1, head: content + 1 },
    });
    expect(plan(raw, command, from + 2, from)).toEqual({
      raw: expected, selection: { anchor: content + 2, head: content },
    });
  });

  it("用最短无冲突的反引号包裹文字，并保留表格管道符", () => {
    const cell = "甲```乙\\|丙";
    const raw = "| 标题 | 右 |\r\n| --- | --- |\r\n| " + cell + " | 保留 |\n";
    const from = raw.indexOf(cell);
    expect(plan(raw, "formatInlineCode", from, from + cell.length)).toEqual({
      raw: raw.replace(cell, "`" + cell + "`"), selection: { anchor: from + 1, head: from + cell.length + 1 },
    });
  });

  it("剥离外层粗体时保留不同写法的内层粗体", () => {
    const raw = "前 **甲 __乙__ 丙** 后";
    const inner = raw.indexOf("乙");
    expect(plan(raw, "formatBold", inner + 1, inner)).toEqual({
      raw: "前 甲 __乙__ 丙 后", selection: { anchor: inner - 1, head: inner - 2 },
    });
  });

  it("整段链接剥离保留锚文本的转义、强调和实体字节", () => {
    const link = '[甲\\[字\\] **乙** &amp;](<./a b> "标题")';
    const raw = "前 " + link + " 后\r\n";
    const expected = "前 甲\\[字\\] **乙** &amp; 后\r\n";
    expect(plan(raw, "removeLink", 2, 2 + link.length)).toEqual({
      raw: expected, selection: { anchor: 2, head: expected.indexOf(" 后") },
    });
  });

  it("剥离多重反引号后仍保留代码原先显示的反引号", () => {
    const raw = "前 `` `中文` `` 后";
    const caret = raw.indexOf("中文") + 1;
    expect(plan(raw, "formatInlineCode", caret)).toEqual({
      raw: "前 \\`中文\\` 后", selection: { anchor: 5, head: 5 },
    });
  });

  it.each<readonly [SourceDraftInlineCommand, string, number, number]>([
    ["formatBold", "普通正文", 1, 1],
    ["formatBold", "前 **正文** 后", 8, 8],
    ["formatItalic", "```\n正文\n```", 4, 6],
    ["formatStrike", "甲 $x$ 乙", 0, 6],
    ["formatBold", "甲\r\n\r\n乙", 0, 6],
    ["formatInlineCode", "甲 ==乙==", 0, 1],
    ["removeLink", "[正文][id]\n\n[id]: ./target", 1, 3],
    ["removeLink", "[$x$](./target)", 1, 4],
    ["removeLink", "[x](./target)x", 1, 14],
    ["formatBold", "甲😀乙", 2, 3],
  ])("拒绝不安全的 %s 草稿目标 %j", (command, raw, anchor, head) => {
    expect(plan(raw, command, anchor, head)).toBeUndefined();
  });
});
