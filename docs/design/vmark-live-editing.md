# VMark 的即时格式与内嵌预览

核对版本为 VMark `v1.0.3`，提交 `dab4f3073f8cc19474ca94224e05c4f205ca1e59`，锁定的 Tiptap 为 `3.32.1`。它在可视编辑器中用 ProseMirror 文档表示块和标记，用 CodeMirror 编辑源码，由 Markdown 字符串连接两个编辑器与文件存储。即时格式依赖编辑事务更新可编辑 DOM，较重的公式、图表和分栏预览各有自己的刷新时机。[发布版本][release] · [依赖锁][lock] · [Markdown 架构决策][adr]

## 输入怎样变成行内格式

以 `你好**世界**` 为例，Tiptap 的 `handleTextInput` 将当前文本块中光标前的文字与新输入拼起来匹配。输入规则核对匹配范围可映射回文档，先派发字面输入，再以 `closeHistory` 开一个转换历史组。VMark 的粗体规则在最后一个 `*` 到达时命中，转换事务删除两端符号，添加 `bold` 标记并移除其 stored mark。ProseMirror 从标记生成 `<strong>`，光标后的新字按最终选区和标记状态继续输入。Markdown 写回发生在 `onUpdate` 调度的后续刷新中，React 也关闭了每事务强制重渲染。[VMark 粗斜体规则][marks] · [Tiptap 输入规则][tiptap-input] · [Tiptap 标记事务][tiptap-mark] · [编辑器更新][editor-update]

| 输入 | v1.0.3 的入口与边界 |
| --- | --- |
| `**粗体**`、`__粗体__`、`*斜体*`、`_斜体_` | VMark 替换了 StarterKit 的粗斜体扩展。星号规则接受相邻汉字，下划线规则用 Unicode 字母和数字判断词内边界，并对汉字、平假名、片假名和注音作例外。粘贴另有全局匹配和 URL 排除。即时规则依赖光标之前的片段，适用范围与 remark 完整解析不同。[粗斜体规则][marks] · [粘贴测试][paste-tests] |
| `~~删除~~`、行内反引号、`![alt](path)` | StarterKit 保留 Tiptap 删除线和行内代码规则。图片扩展沿用 Tiptap Image 的 `nodeInputRule`，定制部分补充引用标识和 NodeView。可视编辑器启用自动配对时，第一个反引号可直接启用代码标记，第三个连续反引号创建围栏。已有右括号可能被配对插件接管并越过。[扩展装配][extensions] · [删除线规则][tiptap-strike] · [行内代码规则][tiptap-code] · [图片规则][tiptap-image] · [反引号路径][backticks] |
| `[文字](地址)`、`$x$`、`==高亮==`、`++下划线++`、`~下标~`、`^上标^` | 链接扩展继承的 `markdownLinks` 开关默认关闭，VMark 保持这一默认值，裸 URL 自动链接另有入口。行内数学和四个扩展标记提供解析后的显示及命令入口，其扩展没有键入这些 Markdown 分隔符的输入规则。载入、切换模式和被识别为 Markdown 的粘贴走解析器。[链接配置][link] · [Tiptap Link][tiptap-link] · [行内数学节点][math-node] · [高亮][highlight] · [下划线][underline] · [上下标][subsup] · [Markdown 粘贴][markdown-paste] |
| `# `、列表、引用等行首结构 | VMark 的块扩展沿用 Tiptap 输入规则，在其基础上添加 `sourceLine`、空行间距等属性，并把可自定义的格式快捷键交给自己的命令层。新增编辑体验时需要分别检查行首结构、行内终止符、快捷键和粘贴各自的入口。[块扩展][block-extensions] · [扩展装配][extensions] |

`syntaxReveal/marks.ts` 提供当前光标处的连续标记范围和 `Intl.Segmenter` 单词查找。标记命令、链接弹层和 Escape 退出标记范围会使用这些辅助方法。普通粗斜体在转换后由 PM 标记显示，已消费的分隔符没有随光标回显的装饰。WYSIWYG 的自动配对处理 ASCII 括号、引号和可配置的 CJK 标点，可绕选区插入两端字符，越过已有右括号则只是移动选区。源码模式对 `*`、`_`、`~`、`=` 有单独的延迟判定，给列表及其它语法留出输入机会。[标记范围][mark-range] · [撤出标记][editor-keymap] · [成对字符][auto-pairs] · [配对事务][auto-handlers] · [源码配对][source-pair]

## 富块怎样显示和更新

- **普通代码围栏。** `CodeBlockWithSourceLine` 使用带行号的代码 NodeView。`<pre><code>` 是 `contentDOM`，ProseMirror 负责实际代码文本的编辑。语言菜单和行号从节点属性及文本派生，代码高亮走 Lowlight。VMark 通过扩展透传避免每层继承重复注册高亮装饰，行号仍会在文本 DOM 变化时重数。[块扩展][block-extensions] · [Lowlight 接线][code-highlighter] · [代码 NodeView][code-view]
- **块公式与图表。** 行间 `$$` 进入 `$$math$$` 语言的代码节点。围栏预览根据语言选择 KaTeX、Mermaid、Graphviz、Markmap、SVG 等渲染器，阅读时以 widget 显示预览，双击切入代码编辑，编辑时在原块下放实时预览。`200 ms` 去抖按预览元素计时，渲染用 token 拒绝陈旧结果。普通段落编辑优先映射已有装饰和代码块范围，触及围栏、语言或嵌套围栏数变化时重新扫描。销毁编辑器会释放图表资源。[围栏渲染器][fence-registry] · [围栏装饰][fence-decoration] · [增量更新][fence-update] · [去抖与编辑收尾][fence-edit] · [增量测试][fence-tests]
- **行内公式。** `math_inline` 是持有 LaTeX 内容的 atom，NodeView 在 KaTeX 结果和局部输入框间切换，编辑时有浮层预览，提交时更新节点。首个 KaTeX 渲染可以等到所属块靠近视口；此时先显示原公式，已渲染公式的编辑结果可直接替换预览。渲染任务随内容变化和销毁取消。[行内数学节点][math-node] · [公式 NodeView][math-view] · [渲染调度][math-schedule] · [延迟渲染测试][math-tests]
- **图片。** 行内图片由 NodeView 将文档里的原 `src` 解析成用于显示的资源 URL。解析依赖打开的文档位置，接近视口才开始，旧请求被新请求或销毁作废。图片的路径、标题与引用标识仍留在节点属性，供序列化写回。独占段落的块图片具有专用编辑入口。[图片扩展][image-extension] · [图片 NodeView][image-view] · [块图片与 Source Peek][peek-actions]

## F5、分栏和保存的事务边界

- **F5 Source Peek。** 按光标定位块，表格、列表、引用等扩到外层复合块。VMark 将 PM slice 序列化进临时 CodeMirror，由 widget 放到原块上方。默认隐藏原块，源码草稿在 `Mod+Enter` 时解析并用 `replaceRange` 写回。开启实时预览时，原块以淡化样式显示，每次输入会立即替换正式 PM 范围并重新定位。v1.0.3 的 `revertAndCloseSourcePeek` 实际只关闭、清理并恢复焦点，已经写入的实时改动缺少回滚步骤。测试分别检查了实时写回调用和 Escape 进入关闭回调，未验证连用两者后原文回到打开前。[选块、映射与写回][peek-range] · [装饰和实时写回][peek-widget] · [提交与关闭][peek-actions] · [对应测试][peek-tests]
- **Shift+F6 分栏。** 左边是可编辑的 Markdown CodeMirror，右边是只读 Tiptap。源码写入文档 store 后右侧解析它，只有左侧注册为活动编辑器和命令目标。短文档可在收到内容时同步，大文档在停键后按大小档位刷新，右侧的解析不写回 store、保存或抢焦点。[分栏装配][split] · [只读预览同步][preview-sync] · [延迟档位][preview-debounce] · [快捷键和模式][modes]
- **文件与历史。** 可视编辑经 remark 的 Markdown→mdast→PM→mdast→Markdown 往返。引用定义、硬换行和空行通过节点、属性和序列化处理保留，格式仍受序列化器选择影响，例如下划线粗体可写成星号。小文档将序列化合并到下一帧，长文档用较长的防抖，保存和切换前可强制刷新。两种编辑器先用各自的历史，耗尽后才用切换时的 Markdown checkpoint；Redo 检查分支基线，恢复内容时保持当前模式。大或密集的文件可直接走源码模式，避免首次建整篇富文本 DOM。[解析与序列化][pipeline] · [符号拼写][serializer] · [写回调度][flush] · [跨模式历史][history] · [大文件处理][large-files]
- **输入法与焦点。** Tiptap 输入规则跳过 `view.composing` 及代码上下文，`compositionend` 后异步再检查。VMark 另给自动配对和快捷键加组字保护；外部程序写入按 view 延后，锚点随事务映射，焦点与滚动分开恢复。具体 WebKit 故障、修补前提和测试层级见已有调研。[Tiptap 输入规则][tiptap-input] · [自动配对保护][auto-guard] · [中文输入法与光标](vmark-ime-caret-reuse.md)

## Inkora 的接入取舍

1. 行内格式从生产可视输入入口进入。取已接受原文中同一文本块的映射范围，将闭合符作为原文补丁，由现有 Markdown 解析确认变更的语义、归属和光标。这样可以让正在输入的 `__世界__` 在可视面即时显示为粗体，同时在文件里保留 `__`。源文与投影共同提交到现有历史，无法确认归属的输入继续走现有字面输入路径。不要让格式收尾进入组字或尾事务的结算过程。[Inkora 原文契约](source-authority-production-v1.md) · [中文输入法与光标](vmark-ime-caret-reuse.md)
2. 富内容使用现有 NodeView、装饰和技术预览，渲染可以延后，并随文档版本和节点归属取消。涉及受保护的公式、脚注和其它片段，继续依据现有精确边界编辑源码。块内源码草稿可以独立派生预览，提交时应用一次带文档和版本校验的补丁，Esc 则丢弃草稿。[保护片段契约](protected-syntax-production-v2.md) · [技术内容与节点工具](node-tools-technical-navigation.md)
3. 验收同时检查闭合输入后的 DOM、PM 选区、原文、Undo/Redo 和保存后重开，覆盖 CJK、词内下划线、转义、代码上下文和输入法确认后的第一键。VMark 官方用例覆盖规则及 URL 边界、围栏增量更新、公式延迟渲染、模式切换、语义往返和合成 WebKit 组字。本次核对了源码与用例，未运行 VMark 应用或其测试。[粗斜体测试][mark-tests] · [围栏增量测试][fence-tests] · [模式切换测试][mode-tests] · [语义往返测试][roundtrip-tests] · [WebKit 组字测试][ime-tests]

## Inkora 的实现

- **直接输入。** 表格单元格沿用源位置、管线转义和最小补丁。输入字符产生格式节点时，只有解析后的整个文档与 PM 结果的差异限于同一个单元格，才采用解析后的投影。行内代码闭合后，从已接受的源码光标与闭合定界符共同确认后续文字的插入位置。源码拼写留在 Markdown，DOM 使用解析后的标记。[局部事务与表格验证](../../editor/src/source-transaction.ts) · [原文会话](../../editor/src/source-authority.ts)
- **当前块源码。** 可视编辑时按 F5，或选「显示」→「编辑当前块源码」。面板选取光标所在的顶层块，表格、列表和引用按外层块编辑。草稿保留块内换行，并让新增换行继承当前行。预览在约 65 ms 的停键后用当前文档上下文解析，只渲染目标块。输入法组字期间保留稳定预览。应用需保持一个可以定位的块，周围节点的解析结果不变。[块源码面板](../../editor/src/block-source-editor.ts) · [菜单](../../app/Sources/EditorCommandMenus.swift)
- **应用、取消与保存。** 应用或 Cmd+Enter 只替换当前块的原文范围，并通过现有源码会话提交一次文档编辑。Esc 丢弃草稿，未提交的改动会阻断保存快照。关闭面板后恢复正文焦点，选区能映射时保留方向和位置。块面板使用现有 schema 的静态投影。正文中的图片解析和 Mermaid 渲染继续由原来的 NodeView 提供。[运行时接线](../../editor/src/editor-runtime.ts) · [保存与 Bridge](../bridge-protocol.md)

本次实现覆盖 Inkora 现有 Markdown 支持范围内的原位格式和当前块源码预览。整篇源码分栏、括号自动配对、VMark 的扩展标记和行内公式可另行评估。行内公式沿用 [Markdown 支持矩阵](../markdown-support.md) 的原文保护约定。

[release]: https://github.com/xiaolai/vmark/releases/tag/v1.0.3
[lock]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/pnpm-lock.yaml#L178-L222
[adr]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/.claude/adr/ADR-001-markdown-as-source-of-truth.md#L31-L52
[marks]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/markInputRules/tiptap.ts#L14-L163
[extensions]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/services/assembly/tiptapExtensions.ts#L135-L209
[tiptap-input]: https://cdn.jsdelivr.net/npm/@tiptap/core@3.32.1/src/InputRule.ts
[tiptap-mark]: https://cdn.jsdelivr.net/npm/@tiptap/core@3.32.1/src/inputRules/markInputRule.ts
[tiptap-strike]: https://cdn.jsdelivr.net/npm/@tiptap/extension-strike@3.32.1/src/strike.ts
[tiptap-code]: https://cdn.jsdelivr.net/npm/@tiptap/extension-code@3.32.1/src/code.ts
[tiptap-image]: https://cdn.jsdelivr.net/npm/@tiptap/extension-image@3.32.1/src/image.ts
[tiptap-link]: https://cdn.jsdelivr.net/npm/@tiptap/extension-link@3.32.1/src/link.ts
[editor-update]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/components/Editor/TiptapEditor.tsx#L199-L230
[paste-tests]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/markInputRules/__tests__/urlSafePasteRule.test.ts
[backticks]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/backtickToggle.ts
[link]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/services/assembly/linkExtension.ts#L22-L39
[math-node]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/latex/tiptapInlineMath.ts#L35-L77
[highlight]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/highlight/tiptap.ts
[underline]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/underline/tiptap.ts
[subsup]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/subSuperscript/tiptap.ts
[markdown-paste]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/markdownPaste/tiptap.ts#L123-L183
[block-extensions]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/shared/sourceLineNodes.ts#L33-L88
[mark-range]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/syntaxReveal/marks.ts
[editor-keymap]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/editorPlugins.tiptap.ts#L205-L250
[auto-pairs]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/pairs.ts#L19-L72
[auto-handlers]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/handlers.ts#L65-L174
[source-pair]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codemirror/markdownAutoPair.ts
[code-highlighter]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codeBlockLineNumbers/tiptap.ts#L12-L65
[code-view]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codeBlockLineNumbers/nodeView.ts#L60-L121
[fence-registry]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codePreview/builtinFenceRenderers.ts#L30-L86
[fence-decoration]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codePreview/previewDecorations.ts#L89-L218
[fence-update]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codePreview/tiptap.ts#L80-L202
[fence-edit]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codePreview/editMode.ts#L44-L217
[fence-tests]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/codePreview/__tests__/codePreviewIncremental.test.ts#L106-L166
[math-view]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/latex/MathInlineNodeView.ts
[math-schedule]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/latex/scheduleInlineMathRender.ts#L63-L138
[math-tests]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/latex/MathInlineNodeView.deferred.test.ts
[image-extension]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/imageView/tiptap.ts#L12-L29
[image-view]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/imageView/plugin.ts#L114-L184
[peek-range]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/services/editor/sourcePeek.ts#L32-L127
[peek-widget]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/sourcePeekInline/tiptap.ts#L83-L144
[peek-actions]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/sourcePeekInline/sourcePeekActions.ts
[peek-tests]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/sourcePeekInline/tiptap.test.ts#L394-L430
[split]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/lib/formats/adapters/markdownSurface.tsx#L75-L107
[preview-sync]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/components/Editor/useTiptapContentSync.ts#L76-L138
[preview-debounce]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/components/Editor/previewDebounce.ts#L28-L60
[modes]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/.claude/feature-ledger.md#L981-L993
[pipeline]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/utils/markdownPipeline/adapter.ts#L30-L99
[serializer]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/utils/markdownPipeline/serializer.ts#L93-L120
[flush]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/components/Editor/useTiptapFlush.ts#L108-L210
[history]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/services/history/unifiedUndoRedo.ts#L20-L124
[large-files]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/.claude/feature-ledger.md#L1233-L1244
[auto-guard]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/autoPair/tiptap.ts#L81-L104
[mark-tests]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/markInputRules/__tests__/markInputRules.test.ts#L180-L271
[mode-tests]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/e2e/journeys/03-mode-switch.mjs
[roundtrip-tests]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/utils/markdownPipeline/__tests__/spec/specRoundtrip.test.ts
[ime-tests]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/test/editorComposition.webkit.test.ts#L136-L194
