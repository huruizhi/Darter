# VMark 的中文输入法与光标实现

Inkora 最值得借鉴 VMark 的两处代码。第一处区分浏览器派发的键盘事件和 ProseMirror 对 DOM 变化的按键推断，避免编辑器误吞已经确认的汉字。第二处把组字锚点与具体文档绑定，让它随已应用的事务移动，并在归属不确定时停止修补。外部写入排队及分层测试也可借鉴。表头、标题和残余拼音的补丁各有触发前提，是否需要由 Inkora 自己的 WKWebView 复现决定。[按键判别][keys] · [组字锚点][anchor] · [外部写入][gate] · [Inkora 原文契约](source-authority-production-v1.md)

调研以 VMark `v1.0.3` 对应的 `dab4f3073f8cc19474ca94224e05c4f205ca1e59` 为准。VMark 使用 Tiptap／ProseMirror 可视编辑和 CodeMirror 6 源码编辑，依赖锁定了带补丁的 `prosemirror-view` 1.42.8。以下是源码核对与接入判断，VMark 应用、WebKit 测试和真实输入法均未运行。[版本][release] · [依赖锁][lock] · [编辑器模式][modes]

## 中文输入从按键到事务

1. **组字开始。** Tiptap 扩展以优先级 `1200` 注册 ProseMirror 插件，在 `compositionstart` 清空会话字段，再用当前文档和选区起点登记锚点。若选区跨文本块，它会先派发 `deleteSelection()`，处理浏览器只替换第一块的问题。对应插件没有在取消时恢复预删选区的分支。Inkora 需要沿现有输入法历史单元验证跨块确认、取消和撤销后保存的原文，才能选择替换策略。[扩展入口][guard-start] · [跨块选区][guard-selection] · [Inkora 原文契约](source-authority-production-v1.md)
2. **按键交给正确的处理层。** 浏览器派发到 `handleKeyDown` 的键盘事件可以由 composition guard 认领，`event.isComposing` 或旧的 `keyCode === 229` 是输入法信号。ProseMirror 也会在解析 DOM 变化时，把未派发的合成 Enter 或 Backspace 直接交给同一处理钩子。这条路径收到 `true` 时会丢弃解析到的 DOM 变化。VMark 用 `target === null` 识别这个调用并返回 `false`，对所有按键生效。源码记录的案例是空单元格确认 `路` 后，WebKit 重排表格 DOM，ProseMirror 把结构差异当作 Backspace，旧 guard 的 `true` 让已确认文本被 `lu` 覆盖。修正的是 guard 的认领范围，其他确实要响应 ProseMirror 推断按键的命令仍应各自核对。[按键判别与故障链][keys] · [IME 信号][ime-utils] · [上游表格问题][pm-webkit]
3. **已应用事务更新锚点。** `Plugin.state.apply` 将实际生效的事务传给 `anchor.follow(tr)`，用 `WeakMap` 记录锚点在每个不可变 PM 文档的位置。组字自身在锚点插入时让锚点留在插入前，重写覆盖锚点时按步保留区间内偏移并约束到新边界。程序在锚点插入时让锚点跟到插入后，外部替换跨越锚点时废弃锚点及其后续映射。未知文档查不到位置。VMark 用 `preventUpdate === true` 或显式 `addToHistory` 判定程序写入，用 `composition`、`uiEvent` 判定输入。这个启发式依赖 VMark 的调用方约定，未经标记的锚点处插入可能被当成输入，Inkora 应使用自己的事务来源、文档和版本归属。[文档锚点与映射][anchor]
4. **过滤器给真实文档变更留出通路。** 组字期间 `filterTransaction` 先放行 `composition`、`uiEvent` 为 `input` 或 `composition`、以及 VMark 识别的 `history$`；其余文档变更通常也放行，因为 stored marks 场景中 ProseMirror 可能缺少 `composition` 元数据。组字起点在标题、顶层子节点增多且检查位置出现段落时，剩余结构变更才可能遭到拒绝。把这段过滤器搬进 Inkora 会把 VMark 的 Undo／Redo、未标记事务和选区策略一起带过来，Inkora 生产会话的历史和原文归属需要继续由自身决定。[事务过滤][guard-filter] · [Inkora 原文契约](source-authority-production-v1.md)
5. **结束后等浏览器收尾。** `compositionupdate` 记候选字符串，`compositionend` 保留上一版为预编辑文本，用非空的 `event.data` 更新最终数据。下一帧核对会话身份后才处理标题或残余字符，随后结束锚点并清空 PM 操作队列。VMark 用 `50 ms` 宽限窗口继续阻止编辑命令，composition guard 在该窗口会认领已派发按键，不限于 Enter 或 Space。韩文另有带选区检查的延后 `splitBlock`。Inkora 已有区分 active 和 settling 的逻辑，保留原有收口与后继输入归属，用快速输入的实际记录验证需要延后的命令范围。[结束、清理及延后处理][guard-end] · [宽限窗口][ime-utils] · [Inkora 收口逻辑](../../editor/src/editor-runtime.ts#L1038-L1092)

### 外部写入

VMark 将文件变化、内容同步等非键盘写入挡在输入法会话及宽限期外。可延期写入提交函数，按视图排队，到执行时重读状态和目标；同步工具需要立即回答时返回 `BUSY`。视图销毁时丢弃排队写入。可借用意图延后和重新核验的方式，在 Inkora 继续根据 `documentID`、revision 和 epoch 检查目标，避免延迟动作切换到另一文档或创建过期快照。VMark 的 CodeMirror 路径有独立的组字检测及队列，Inkora 源码视图用当前的 textarea 生命周期处理对应动作。[写入守卫][gate] · [编辑器载入重查][content-load] · [文件、工具与源码入口][writer-ledger] · [Inkora 原文契约](source-authority-production-v1.md)

## 三种 WebKit 修补的适用范围

| 观察到的情形 | VMark 实现 | Inkora 可用的部分 |
| --- | --- | --- |
| 表头确认后光标落在单元格开头 | `compositionend` 根据锚点记录待修复表头。下一次文档事务经 `appendTransaction` 检查当前选区起点是否落在 `tableHeader` 内段落的首位、段落是否以提交文字开头，随后用选区事务移动到文字之后。待处理标记消费于下一次文档变化，匹配属于启发式。 | 可借用「在已提交文字之后恢复」的验证目标。Inkora 的 `table_header` 与 `table_cell` 直接容纳行内内容，表头下段落条件不适用。复现后从实际事务和当前单元格定位提交范围，保留反向选区、其他单元格与未变动源码。[表头选区修复][guard-table] · [标记时机][guard-end] · [Inkora 表格 schema](../../editor/src/schema.ts#L271-L290) |
| 标题中按空格确认，汉字落入新段落 | 除过滤异常拆分外，`appendTransaction` 记录顶层块增多且锚点仍在标题的情况。下一帧的回退分支可通过内部 `domObserver.flush()` 让 DOM 差异先落到 PM，再尝试修补。辅助函数要求光标所在段落紧邻原标题、内容恰好为确认文字，才合回标题，只移除与捕获预编辑字符串精确匹配的前缀，并把选区放在确认文字之后。 | 复用异常样本及邻接、提交文字和会话归属等证据。若 Inkora 需要修正，用原文补丁和编辑会话提交完整变更，区别对待候选确认和真实的标题后换行，挂起旧会话时禁止修复。现有 Inkora 等待公共 `view.composing` 与安静窗口，内部 DOM observer flush 属于 VMark 的兼容补丁。[拆分检测][guard-detect] · [下一帧处理][guard-frame] · [标题修补][split] · [Inkora 收口逻辑](../../editor/src/editor-runtime.ts#L1038-L1092) |
| 提交后的文字前还留着拼音 | 通用清理从映射后的锚点读到文本块末尾，表格内扩大到整个单元格。只要片段以确认的中日韩文字结尾，之前的字符符合 ASCII 字母、数字、少数标点与空白的模式，且前缀至少有一个字母，就派发删除事务。这一分支不核对捕获的拼音。例如给辅助函数输入 `abc你好` 和确认文字 `你好`，会得到待删除长度 `3`。两套正则都有 `\s`，关闭 `allowNewlines` 也仍可匹配换行。 | 复用「合法中英混排不得被删」的回归样本。用捕获的输入范围及事务来源确认拥有的临时文本。范围证明缺失时保留原文。[清理范围][cleanup] · [前缀判断][ime-prefix] · [Inkora 原文契约](source-authority-production-v1.md) |

另外，VMark 用 `appendTransaction` 在行内代码左边界设置 `storedMarks`，让新字留在代码跨度内，且遇到明确组字元数据时跳过。Inkora 可采用组字期间不额外改写标记和 DOM 的约束，利用自身会话状态处理缺少元数据的情况。[行内代码光标][inline-code] · [事务过滤][guard-filter]

## 光标、选区、焦点与滚动

- **选区映射。** VMark 的 Source Peek 扩展从光标所在位置寻找最外层表格、列表或引用等复合块，解析修改后的 Markdown，用 `replaceRange` 更新 PM 文档，再根据 `tr.mapping` 和 `Selection.near` 取得有效位置。Inkora 可复用复合块范围判断，以及在目标文档中映射后校验位置的做法。需要保留方向的选区要分别映射 `anchor` 与 `head`，同时使用 Inkora 的原文跨度来完成读写，避免生成同义但字节不同的 Markdown。[Source Peek 范围与回写][peek] · [Inkora 原文契约](source-authority-production-v1.md)
- **焦点、光标和滚动分开请求。** VMark 大纲限定当前窗口和活动面板，按标题序号找到 PM 位置，设选区、聚焦，最后按布局稳定后的目标滚动。源码模式还区分是否可拿走 DOM 焦点，恢复光标时不连带滚动，再恢复各 tab 的滚动偏移。Inkora 应继续用原文快照定位标题，分别核对业务选区、WKWebView DOM 选区以及 Native first responder。异步恢复前检查当前文档、视图、选区版本和焦点归属，以免覆盖后来发生的点击或侧栏输入。失焦时若只需要保留选中外观，也可以借鉴 VMark 的 `Decoration.inline`，它只画高亮。[大纲导航][outline] · [源码光标恢复][source-focus] · [失焦高亮][inactive]

## 验证分层

| 层 | VMark 源码覆盖 | Inkora 对照 |
| --- | --- | --- |
| 单元测试与 jsdom | 按键认领、锚点映射、清理、标题、表头、DOM 协调、外部写入，及合成组字注入。[测试清单][guard-ledger] | 为变更补测试，区分派发的键盘事件和直接送入钩子的 `target === null`；以真实 PM 事务检验插入前后和锚点废弃，并覆盖合法英文、取消和过期视图。 |
| Playwright WebKit | 在 WebKit 内用合成 composition 事件配合 DOM 变更，覆盖中文落地和序列化、日文多轮组字、取消、删减、确认后立即输入 ASCII 和在已有文本中插入。[WebKit 配置][webkit-config] · [编辑器用例][webkit-test] | 可以用来隔离引擎问题，断言确认时 DOM 变化、PM 结果和选区；真实系统输入法仍需单独验证。 |
| 应用内 WKWebView | VMark journey 用合成输入跑真实应用，检查取消后仍干净、提交后变脏，以及保存后磁盘字节符合预期。[应用内事件][journey-events] · [保存断言][journey-assert] | 复用 Inkora 现有宿主：检查光标或选区、保存回执和磁盘字节，再重开核对；确认、取消、撤销及重做各自的历史与光标。 |
| 真实 macOS 输入法 | opt-in 脚本通过 System Events 的物理键码而非文本注入，按微软双拼或全拼配置检查 `你好`、`;` 参与的 `明天`、Esc 取消及组字中 Backspace。脚本检查解锁会话、Accessibility、实际按键交付和当前输入法配置，末尾恢复原输入源。组合快捷键仍留给 WebKit 测试及人工清单。[真实输入法脚本][real-ime] · [手工清单][webkit-test] | 用 Inkora 的真实 WKWebView 配合搜狗与系统拼音复核。优先覆盖空表头和普通单元格、标题开头/中段/末尾、中英混排、候选确认后马上输入、跨块正反选区、侧栏或工具栏夺焦、确认或取消后立即保存。合成事件测试结果单独标记。 |

## 实现取舍

1. **先核查键盘认领。** 用 Inkora 安装版本的 ProseMirror 路径复现 VMark 的未派发 Enter／Backspace 场景。若 Inkora 的全局或局部 IME 保护认领了这种调用，优先修改对应 guard，保持真正收到的快捷键、候选键和结构命令职责分离。[按键判别][keys] · [Inkora 可视入口](../../editor/src/editor-runtime.ts#L786-L819)
2. **只在确实要跨事务恢复位置时采用映射锚点。** 原文会话已有组字所有权、排空、保存和历史。若需要等待恢复选区，优先保留一份绑定 PM 文档与原文 revision 的意图，并约束其只能在所属会话中生效。路由到现有可审计的原文补丁事务。标题拆块、单元格光标和选择重建可以分别复现与验收。[文档锚点][anchor] · [Inkora 原文契约](source-authority-production-v1.md)
3. **工程增量保持在 Inkora。** 可参考小型纯函数与测试案例，迁入源码时保留 ISC 的版权声明和许可文字。表格／标题 schema、原文映射、原生焦点、桥接保存和撤销重做均由 Inkora 保持一致，调研未引入 Tiptap、CodeMirror、VMark 补丁或依赖。[ISC 许可证][license] · [Inkora 原文契约](source-authority-production-v1.md)

## Inkora 现有实现与接入位置

- **组字和保存已经有完整入口。** `VisualEditorRuntime` 区分 `active` 和 `settling`。`compositionend` 后以 24 ms 静默窗口等待尾事务，匹配当前组字 ID 的尾事务，或经当前文档、版本与标题组字归属验证的无标记尾事务，会重新计时。Inkora 将原文、投影、有向选区和历史一起结算，有内容变化才发布一次逻辑 revision。原生保存通过 Bridge 等待输入稳定，再取快照。外部命令若需要延后，接现有稳定边界，执行时重新验证文档和目标。VMark 的 50 ms 用于按键保护，Inkora 的 24 ms 用于尾事务收口，各有独立目的。[运行时事件及事务](../../editor/src/editor-runtime.ts#L786-L862) · [静默窗口](../../editor/src/editor-runtime.ts#L1038-L1118) · [原文会话结算](../../editor/src/source-authority.ts#L1333-L1407) · [Bridge 保存快照](../../editor/src/main.ts#L871-L929)
- **修正内容的事务必须与原文一起验证。** Inkora 从传入事务规划 Markdown 局部补丁，再验算目标投影。直接加一个改文档的 `appendTransaction` 可能让应用后的状态包含未纳入原文补丁的改动。生产投影也不装 ProseMirror history 插件，撤销重做由原文会话处理。以后如果复现标题分裂，按 Inkora 的标题持有者、候选替换范围和补丁修复，把最终内容与光标一起交给会话，仍然只产生一个历史单元。[补丁规划与验证](../../editor/src/source-authority.ts#L1567-L1667) · [投影与历史配置](../../editor/src/editor-session.ts#L63-L90)
- **表头只在有实际复现时改。** Inkora 的 `table_header` 和 `table_cell` 直接包含 `inline*`，VMark 的分支要求当前是 `tableHeader` 里的段落。移植时若复现相似症状，只用可确认的同一单元格、提交文本范围和现有选区映射构造纯选区事务，沿用 Inkora 的表格结构。VMark 锁定有装饰映射补丁的 `prosemirror-view@1.42.8`，Inkora 锁定 `1.42.9`，现象和边界都需以 Inkora 当前 WKWebView 为准。[Inkora 表格 schema](../../editor/src/schema.ts#L266-L285) · [Inkora 版本](../../editor/package.json#L35) · [VMark 版本锁定](https://github.com/xiaolai/vmark/blob/v1.0.3/pnpm-lock.yaml#L64-L66) · [VMark 表头修复](https://github.com/xiaolai/vmark/blob/v1.0.3/src/plugins/compositionGuard/tiptap.ts#L107-L138)
- **跨模式选区保留现有原文映射。** Inkora 在可视投影与 Markdown 间来回映射 `anchor`、`head`、边界偏向，源码面由 `textarea` 保留反向选区。VMark 的跨模式光标记录从 `selection.from` 取一个点，用源行、上下文和块锚定位，适合参考阅读位置恢复。焦点恢复可借鉴它把程序设置的选区和用户操作分开，以及独立决定是否滚动或抢焦点。Inkora 大纲入口已有快照核对、无历史选区事务、再 focus 的链路。历史校准捕获的是 ProseMirror 对合成 DOM Range 的处理，应以编辑器最终选区和实际写入验证后续改动。[原文有向选区](../../editor/src/source-authority.ts#L1284-L1330) · [源码选区](../../editor/src/editor-runtime.ts#L973-L1020) · [大纲导航](../../editor/src/editor-runtime.ts#L606-L644) · [大纲校准](../evidence/INK-FIX-209/heading-outline-calibration.json) · [VMark 光标同步](https://github.com/xiaolai/vmark/blob/v1.0.3/src/utils/cursorSync/tiptap.ts#L62-L99) · [VMark 焦点与滚动](https://github.com/xiaolai/vmark/blob/v1.0.3/src/services/editor/tiptapFocus.ts#L81-L129)

## 本轮验证

- 使用现有 pnpm 11.25.0 执行 `pnpm --dir editor install --offline --frozen-lockfile`，从本地 store 安装锁定依赖。
- `make test-editor PNPM=/Users/rayhu/Documents/projects/Inkora/.tools/node_modules/.bin/pnpm` 构建成功，58 个测试文件、1100 项测试通过。Vite 提示存在最小化后超过 500 kB 的分块。
- `INKORA_WRITING_ARTIFACTS_DIR="$PWD/artifacts/vmark-ime-research" zsh tests/InkoraTests/WritingInteractionHostless.sh` 通过，36 项用例。覆盖真实 WKWebView 里的合成组字、裸井号候选、延迟确认和大纲导航等现有测试。
- 本轮只对照源码和验证 Inkora 基线。VMark 应用、移植代码、实际中文输入法候选操作仍待运行验证。若推进，先用实际输入法跑空表头的空格确认和跨块选区的 Esc 取消，再复测最终光标、带方向的选区、撤销重做和与预期一致的保存字节。

[release]: https://github.com/xiaolai/vmark/releases/tag/v1.0.3
[lock]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/pnpm-lock.yaml#L13494-L13504
[modes]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/.claude/feature-ledger.md#L981-L1005
[license]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/LICENSE#L1-L7
[keys]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/compositionKeys.ts#L4-L67
[anchor]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/compositionAnchor.ts#L84-L158
[guard-start]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/tiptap.ts#L58-L94
[guard-selection]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/tiptap.ts#L227-L261
[guard-filter]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/tiptap.ts#L150-L191
[guard-end]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/tiptap.ts#L262-L350
[guard-detect]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/tiptap.ts#L95-L112
[guard-table]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/tiptap.ts#L114-L148
[guard-frame]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/tiptap.ts#L287-L330
[ime-utils]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/utils/imeGuard.ts#L31-L101
[ime-prefix]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/utils/imeGuard.ts#L167-L187
[pm-webkit]: https://github.com/ProseMirror/prosemirror-view/issues/188
[gate]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/services/ime/compositionWriteGate.ts#L53-L117
[content-load]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/components/Editor/tiptapContentLoad.ts#L108-L184
[writer-ledger]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/.claude/feature-ledger.md#L4967-L4979
[split]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/splitBlockFix.ts#L29-L93
[cleanup]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/compositionGuard/imeCleanup.ts#L49-L94
[inline-code]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/inlineCodeBoundary/plugin.ts#L31-L72
[peek]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/services/editor/sourcePeek.ts#L52-L123
[outline]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/hooks/useOutlineSync.ts#L109-L162
[source-focus]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/components/Editor/sourceFocusRestore.ts#L11-L70
[inactive]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/plugins/inactiveSelection/inactiveSelectionPlugin.ts#L69-L106
[guard-ledger]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/.claude/feature-ledger.md#L4956-L4965
[webkit-config]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/vitest.browser.config.ts#L47-L65
[webkit-test]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/src/test/editorComposition.webkit.test.ts
[journey-events]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/e2e/journeys/25-editor-ime-composition.mjs#L38-L57
[journey-assert]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/e2e/journeys/25-editor-ime-composition.mjs#L99-L143
[real-ime]: https://github.com/xiaolai/vmark/blob/dab4f3073f8cc19474ca94224e05c4f205ca1e59/e2e/run-ime.mjs
