# VMark 编辑行为对照

以 VMark `v1.0.3`（`dab4f3073f8cc19474ca94224e05c4f205ca1e59`）的实现为准。这里记录整篇源码分栏、输入配对和行内公式的交互与边界。[发布版本][release] · [即时格式与当前块源码](vmark-live-editing.md)

## 整篇源码分栏

VMark 用 Shift+F6 进入 Markdown 分栏。左侧 CodeMirror 编辑整篇 Markdown，是唯一接收编辑命令的视图。右侧只读 Tiptap 由同一份 Markdown 生成。小文档的更新直接通过，较大文档在停键后解析。预览的同步路径只更新右侧内容。[模式与快捷键][modes] · [分栏装配][split] · [预览同步][preview-sync] · [延迟规则][preview-delay]

Inkora 的左侧沿用整篇源码的草稿和提交契约，右侧从草稿派生同一份文档的只读投影。左侧输入及 IME 确认可以更新预览，显式提交才进入原文会话。验收应同时观察左侧焦点和选区、右侧内容、保存时点与重开后的 Markdown 字节，并覆盖键入后立即切换文档的情况。[原文会话](source-authority-production-v1.md) · [保存规则](../markdown-support.md#4-未知结构与保存闸门)

## 自动配对

- VMark 可视模式补全 ASCII 括号和引号，并提供 CJK 括号和弯引号选项。输入开符可包住已有选区，保留其中的标记、节点和块结构，随后将光标放在闭符前。输入紧邻的同一个闭符只移动光标，Backspace 可成对删除空括号或引号。Tab 和 Shift+Tab 也可跨过相邻配对符。[字符映射][pairs] · [配对事务][pair-transactions] · [键盘分派][pair-keydown]
- VMark 避开组字和确认后的宽限期。一般开符配对也避开代码、反斜杠后的字符和紧随词字符的单引号。反引号在可视模式另走代码标记及围栏逻辑。源码模式配置 CodeMirror 的括号和引号，再单独处理 Markdown 格式符。两种模式的配对字符配置都没有 `$`。[输入法守卫][pair-ime] · [上下文判断][pair-context] · [源码扩展][source-pairing] · [Markdown 格式符][source-markers]
- Inkora 对照验收应涵盖插入、包选区、越过闭符、空对删除、撤销和重做。带标记文本需要核对操作前后的 Markdown 拼写及选区。代码、转义、单词内的撇号和组字中的按键适合用相同输入做对照。[原文会话](source-authority-production-v1.md) · [输入法与光标](vmark-ime-caret-reuse.md)

## 行内公式

VMark 使用锁定的 `remark-math 6.0.0` 和 `micromark-extension-math 3.1.0`。普通文内的 `$x^2$` 按前后等长的美元符识别，正文中的 `$$x^2$$` 也能成为行内公式。解析器可去掉首尾各一个对称空格，因此 `$ x $` 可成为公式。VMark 接着把解析值仍有首尾空白的候选恢复成正文，例如 `$100 and $200`。独立的 `$$` 围栏使用块级规则，文档解析还可将 LaTeX 的 `\(...\)` 归一为行内公式。[依赖锁][versions] · [语法配置][dialect] · [分隔符匹配][dollar-match] · [对称空格][dollar-padding] · [金额校验][math-validation] · [LaTeX 分隔符][latex-delimiters]

VMark 的富文本行内公式是持有 LaTeX 的 atom，可显示 KaTeX 并进入局部编辑。该节点扩展未注册键入闭合 `$` 的输入规则。Inkora 将同一行内能确认归属的单美元公式纳入原文保护和 KaTeX 投影。即使可视输入在闭合后立即显示公式，保存也应保留用户键入的定界符和公式内容。验收同时覆盖代码中的美元符、转义、普通金额、未闭合输入和 KaTeX 渲染失败。[VMark 行内节点][math-node] · [VMark 节点视图][math-view] · [Inkora 技术预览](../../editor/src/technical-preview.ts)

## macOS 输入法验收

仓库允许本地 agent 在 hostless WKWebView 中运行测试。这一层可用合成事件覆盖 composition 生命周期、最后一次提交的事务、确认后首键和原文快照。VMark 另有 opt-in 的 macOS 脚本，通过活动桌面的系统输入源和物理键码测试候选确认、取消与删除。本次对照查阅了该脚本和相关用例。真实中文 IME 验收需使用有系统输入源的桌面会话，记录系统版本与输入源，并在 Inkora 的可视正文与分栏源码中各做一次确认、取消、确认后首键、撤销及保存重开。[Inkora 测试规则](../testing.md) · [VMark 合成事件套件][ime-webkit] · [VMark 系统 IME 脚本][ime-macos]

## Inkora 实现与差异

- **分栏。** 通过 Shift+F6 或「显示 → 切换源码分栏预览」打开。左侧继续使用现有整篇源码草稿，右侧在停键后解析为只读投影。组字期间冻结预览，确认后更新。显示、隐藏右栏保留同一个 textarea 和选区。预览使用已获授权的本地图片、离线 KaTeX 和 Mermaid。应用草稿才更新已接受原文和文档 revision。[分栏预览](../../editor/src/source-split-preview.ts) · [编辑运行时](../../editor/src/editor-runtime.ts)
- **配对。** 支持 ASCII 与中日韩常用括号、引号、单行包选区、跳过闭符、Tab 跳出和空对删除。源码侧通过 WKWebView 文本控件输入，再以独立的草稿历史记录原文和有向选区。正文侧在验证原文补丁和 PM 投影一致后提交一次。正文的反引号继续走既有 Markdown 输入规则，源码的反引号配对避开围栏起始行。保留用户输入的直引号拼写，跨行选区和不能证明原文归属的配对交回现有输入行为。[共享配对规则](../../editor/src/auto-pair.ts) · [源码配对](../../editor/src/source-auto-pair.ts)
- **行内公式。** 接受正文同一行内明确归属的 `$x^2$` 形式，按原文范围渲染和编辑。原样保存定界符和表达式，KaTeX 失败时显示原文。代码、转义和金额仍按自己的规则处理。VMark 额外支持正好配对的多美元符、对称空白及 LaTeX 定界符，Inkora 此次遵循 `SYN-D009` 的范围。[Markdown 矩阵](../markdown-support.md) · [原文分类](../../editor/src/protected-syntax.ts) · [离线渲染](../../editor/src/technical-preview.ts)

[release]: https://github.com/xiaolai/vmark/releases/tag/v1.0.3
[modes]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/.claude/feature-ledger.md#L981-L993
[split]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/lib/formats/adapters/markdownSurface.tsx#L75-L105
[preview-sync]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/components/Editor/useTiptapContentSync.ts#L76-L138
[preview-delay]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/components/Editor/previewDebounce.ts#L28-L60
[pairs]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/pairs.ts#L18-L43
[pair-transactions]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/handlers.ts#L73-L191
[pair-keydown]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/keyHandler.ts#L38-L89
[pair-ime]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/tiptap.ts#L63-L102
[pair-context]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/utils.ts#L19-L77
[source-pairing]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/services/assembly/sourceEditorExtensions.ts#L97-L100
[source-markers]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codemirror/markdownAutoPair.ts#L27-L34
[versions]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/pnpm-lock.yaml#L18642-L18647
[dialect]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/utils/markdownPipeline/dialectDescriptors.ts#L162-L202
[dollar-match]: https://github.com/micromark/micromark-extension-math/blob/e2afefe07f3bdbc8d7188e009aff71566a2ab6f0/dev/lib/math-text.js#L78-L188
[dollar-padding]: https://github.com/micromark/micromark-extension-math/blob/e2afefe07f3bdbc8d7188e009aff71566a2ab6f0/dev/lib/math-text.js#L195-L222
[math-validation]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/utils/markdownPipeline/parser/remarkPlugins.ts#L65-L116
[latex-delimiters]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/utils/markdownPipeline/parser/mathDelimiterSpans.ts#L1-L28
[math-node]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/latex/tiptapInlineMath.ts#L31-L72
[math-view]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/latex/MathInlineNodeView.ts
[ime-webkit]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/test/editorComposition.webkit.test.ts
[ime-macos]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/e2e/run-ime.mjs
