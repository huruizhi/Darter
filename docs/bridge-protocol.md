# Editor Bridge Protocol v1

Darter 使用 v1 JSON Bridge 连接原生 `NSDocument` 与离线 Web 编辑器。原生层拥有文件、窗口、保存和关闭决策。编辑器拥有文档模型、selection、history 与 composition。Bridge 不访问网络。

## 传输与公共字段

- Swift 通过 `window.darter.receive(serializedJSON)` 发送命令。
- 编辑器通过 `window.webkit.messageHandlers.darter.postMessage(serializedJSON)` 发送事件。
- v1 命令与事件均为 UTF-8 JSON 字符串，且必须包含 `protocolVersion: 1` 和 `type`。
- 每个 Native → Editor 命令必须带非空 `requestID`；同一编辑器会话内不得复用。
- 文档相关命令携带非空 `documentID` 和非负、JavaScript safe integer `revision`。
- 正文只出现在 `loadDocument.text`、`snapshotReady.text` 与 `markSaved.text`，必须作为 JSON string 原样传输。

原生使用 `WKScriptMessageHandlerWithReply` 处理请求。相关消息只接受来自 `darter-editor://app` 主框架的 ID 字符串。`darterSourceLink` 和 `darterFormulaCopy` 分别对链接面板和公式另存请求回复布尔值。`darterSourceLink` 使用普通源码链接的加载请求 ID 或剪贴板链接的原生命令请求 ID。`darterInlineMath` 按原生命令请求 ID 授权行内公式动作及可视对话框的提交。正文、修订和草稿状态仍通过 v1 命令与事件同步。

### `darterOpenLink` 打开链接

可视、源码和分栏实时预览中，`⌘+左键` 命中链接时通过独立的 `WKScriptMessageHandler` 通道发送 `{"documentID":"document-uuid","loadRequestID":"load-1","href":"./notes.md#安装"}`。消息必须是最多 8,192 字节的 UTF-8 JSON 字符串，且来自该编辑器 WebView 的 `darter-editor://app` 主框架。Native 核对文档 ID 和已接受且仍有效的加载请求 ID，忽略失效或格式错误的请求。

纯 `#fragment` 在 Web 内定位标题或脚注。Native 可以使用 `window.darter.navigateLinkFragment(documentID, loadRequestID, href, fromPreview)` 请求同样的定位，用于右键菜单和打开另一篇文档后的锚点跳转。Web 再次核对文档 ID、加载请求 ID 和组合输入状态。跳转保留当前原文、修订、草稿和撤销历史。

Native 把有效的 HTTP、HTTPS 和 mailto 链接交给系统打开，把相对 Markdown 路径交给 Darter 文档控制器。相对路径解析遵循当前文件和已获准的目录，必要时由系统打开面板取得指定文件的授权。

### `darterContextMenu` 编辑区右键快照

编辑器在同一个 `contextmenu` 回调内同步向 `window.webkit.messageHandlers.darterContextMenu` 发布 JSON 字符串。此独立通道仅接受 `darter-editor://app` 主框架消息。非编辑区域发送 `null`，清除待消费的快照。编辑区允许 WebKit 继续打开 AppKit 菜单，以保留 WebKit 提供的系统「查询」项。

快照携带 `documentID`、`revision`、`loadRequestID`、`viewMode`、`selectionAnchor`、`selectionHead`、可选的 `sourceDraftBinding` 与 `tableCommandBinding`，以及右键视口坐标 `x`、`y`。菜单状态含 `availableCommands`、`activeInlineMarks`、`headingLevel`（正文为 0）、`taskListActive`、`inBlockquote`、`inCodeBlock`、`inTable`、可选的 `tableAlignment` 和 `linkHref`、`canOpenBlockSource` 及 `composing`。能力复用格式、源码链接及源码代码块的实时查询证明。组合输入的快照没有可写命令。

在可视表格单元格内右键时，`inTable` 标记被点击的格子，`tableAlignment` 提供其列对齐状态。组合输入结束后才允许定位与验证。选区端点未同在被点击的格子时，先把光标移至该格起点，再同步按 `verifyTables` 采样表格命令和绑定。整表对齐及格式化派发时核对右键采样与重新查询的绑定一致，随后使用 `darterTableCommand` 申请单次提交授权。表格内的 `linkHref` 随采样选区绑定，打开或复制时优先使用鼠标命中的 `clickedLinkHref`。分栏右侧链接使用 `previewLink: true` 和 `clickedLinkHref`，只提供打开和复制。

Native 仅在坐标匹配、快照到达后不足一秒，且活动窗口、文档、加载请求、修订和原生文档代际仍一致时使用快照。每次 `willOpenMenu` 都消费待用快照。菜单派发通过普通 `queryState` 复核有向选区和活动草稿绑定，再沿用 `executeCommand` 的队列与检查。由右键菜单发出的 `blockSource` 额外携带两个选区端点，Web 核对端点后才打开面板。右键采样本身不增加修订，也不写入撤销历史。

## Revision 不变量

1. `revision` 属于一个 `documentID`，从原生加载值开始，只能单调递增。
2. 每次已经提交的用户编辑或 history transaction 恰好增加一次 revision；IME composition 中间态及 DOM end 后尚未稳定的 PM final 不增加，稳定边界只增加一次。
3. 相同文档的旧 `stateChanged` 不得覆盖较新状态；不同 `documentID` 的事件不得改变当前文档。
4. `createSnapshot.revision` 是原生已确认的最低 revision；编辑器原子捕获不低于该值的当前 revision 与文本。文档不一致或请求 revision 超前时返回 `stale_revision`。
5. `snapshotReady` 固定表示编辑器处理请求时捕获的 revision。之后发生的新编辑不会改变该 snapshot，也不得被旧 snapshot 反向覆盖。可选 `imageOwnership` 把同一次捕获的 `documentID`、revision、逐字 `raw` 与语义投影中的图片 URI 顺序绑定；四者任一不一致即为非法 proof。
6. 磁盘提交成功后，原生以 `markSaved` 确认实际落盘的 snapshot。普通确认不增加 revision，若期间已有更高 revision，编辑器仍保持 dirty。匹配公式另存回执的确认会提交一次内容编辑并增加一次 revision。

## Native → Editor

### `loadDocument`

```json
{
  "protocolVersion": 1,
  "type": "loadDocument",
  "requestID": "load-1",
  "documentID": "document-uuid",
  "revision": 0,
  "text": "# Markdown"
}
```

建立当前文档。相同文档的较低 revision 必须以 `stale_revision` 拒绝。成功后发送带相同 `requestID` 的 `stateChanged`。加载不得产生用户编辑 transaction，未修改 snapshot 必须返回原始正文。

### `createSnapshot`

```json
{
  "protocolVersion": 1,
  "type": "createSnapshot",
  "requestID": "snapshot-1",
  "documentID": "document-uuid",
  "revision": 4
}
```

请求不可变 Markdown snapshot。`revision` 表示调用方已知的最低版本；成功响应可携带相同或更高的当前 revision。文档不一致或请求版本高于编辑器当前版本时返回 `stale_revision`。composition 尚未到稳定发布边界时不得返回候选中间态；编辑器在有界 drain 后捕获最终值，超时或跨 load/destroy 返回可重试 `editor_not_ready`。

### `executeCommand`

```json
{
  "protocolVersion": 1,
  "type": "executeCommand",
  "requestID": "command-1",
  "documentID": "document-uuid",
  "revision": 4,
  "command": "undo"
}
```

基础历史命令为 `undo`、`redo`。修改已接受原文时增加一次 revision，源码草稿内的历史操作保留当前 revision。扩展动作通过可选的 `state.availableCommands` 协商。`splitMode` 切换整篇源码的只读预览分栏，`blockSource` 打开块源码面板，`sourceMode` 和 `visualMode` 切换编辑面。分栏中执行 `sourceMode` 只关闭预览，保留源码草稿和有向选区。源码沿用 `applySource` 和 `cancelSource`，内容改变时才发布 revision。其余扩展动作包括 `insertTable`、`insertLink`、`removeLink`、`insertCodeBlock`、`insertInlineMath`、`insertMathBlock`、`insertHorizontalRule`、`insertMermaid`、`find`、`showReplace`、`findNext`、`findPrevious`、`toggleOutline`、`readingWidth760`、`readingWidth900`。Native 只向 Web 发送对方声明支持的动作。

每条命令校验当前document/revision/requestID，成功用相同requestID的`stateChanged`确认。`insertTable`还必须携带同次queryState取得的`selectionAnchor/selectionHead`；Web逐项比较当前有向raw选区，同版本caret移动也拒绝，不能改投新光标。模式、导航、布局以及no-op源码提交不增加revision，不写history/dirty；插表、有效源码提交等已接受内容变化恰好增加一次。拒绝返回`command_rejected`，不静默忽略。所有扩展动作在Web执行时重新检查composition、模式、草稿及相关文本控件焦点；能力列表是即时资格提示，不是绕过守卫的许可。

可视模式的 `insertLink` 和 `insertCodeBlock` 使用同一次 `queryState` 取得的有向 UTF-16 原文选区。两者要求当前窗口的 Web 编辑器获焦，执行时复核实时 DOM 与 ProseMirror 的有向选区。`insertLink` 打开 `⌘K` 使用的链接面板，支持编辑包住图片的外层链接。打开和取消保留当前原文、修订和历史，提交沿用面板的编辑目标绑定。`insertCodeBlock` 与 `⌘⌥C` 使用同一个块编辑命令，选区触及已有代码块时停用，保留围栏和语言。

可视模式的 `removeLink` 使用正文的有向 UTF-16 原文选区。可写文档的正文持焦、组合输入已结算且链接位置经过原文账本核验时，原生菜单和 `⇧⌘K` 都可以发出此命令。执行前复核文档修订、窗口和选区。移除链接定界符计一次原文修订与撤销步骤。仅清除待输入链接标记时，原文修订和历史保持原样。

展开「插入」菜单及派发「数学公式块…」时以 `queryState(verifyMathBlock: true)` 验证落点。普通查询和状态广播只复用当前编辑状态已有的验证结果。Native 在派发前核对活动可写文档、焦点、修订和有向 UTF-16 原文选区。可视模式下，Web 执行时复核同一位置，确认选区触及的最后一个合法顶层块边界或空段落，再把焦点交给就地草稿。取消保留原文、选区和历史。完成新建及就地编辑器中显式删除已提交公式各形成一次可撤销编辑。

Native 在 `loadDocument` 中提供 `blockMathEditingAllowed`，磁盘可写状态变化时向同一文档和加载代际发送 `setBlockMathEditingAllowed`。权限更新独立于内容修订，仍使用 Bridge 的 request ID 去重。已打开的公式草稿在完成或显式删除前再次检查当前权限，Escape 仍可取消。

「水平分隔线」使用 `insertHorizontalRule`。展开「插入」菜单及派发动作时发送可选的 `queryState(verifyHorizontalRule: true)` 验证落点，普通状态消息复用当前选区已有的证明。该动作共用同一磁盘写权限、焦点、修订和有向原文选区检查。成功时一次提交分隔线与必需的换行，光标留在分隔线后，撤销恢复原字节及有向选区。

源码和分栏的左侧编辑区通过 `stateChanged.state.sourceDraftBinding` 提供可选的 `loadRequestID`、`draftVersion` 和 `viewMode`。此时 `selectionAnchor`、`selectionHead` 是同次采样的草稿 UTF-16 有向偏移。Native 核对菜单采样与派发前查询，将绑定连同文档、当前原文修订和选区一并传回 `executeCommand`。Web 执行前核对加载身份、草稿版本、焦点、模式、选区、写权限和组合输入状态。源码水平线写入活动草稿并更新分栏预览，撤销和重做留在草稿历史内。显式提交后才更新当前原文修订。

展开「插入」菜单和派发 `insertInlineMath` 时，以 `queryState(verifyInlineMath: true)` 验证有向选区。可视模式打开局部行内公式对话框，确认时解析候选原文，核对目标 `SYN-D009` 片段的精确范围和其余投影，再由 Native 核对原窗口、文档、修订及磁盘写权限。取消保留原文、选区和历史。源码与分栏源码侧沿用草稿绑定，解析证明确立后直接写入一次草稿历史并更新分栏预览。折叠光标插入 `$x$` 并选中 `x`。

源码 `insertCodeBlock` 沿用这份草稿绑定。展开插入菜单和派发前发送 `queryState(verifySourceCodeBlock: true)`，验证选区及其触及的最后一个顶层块外侧落点。已有代码内部、保护范围和无法确认的边界拒绝动作。解析器确认闭合的顶层围栏允许在闭合行右端的折叠光标处向后插入，包括文件没有末尾换行的情况。一次草稿编辑插入闭合围栏，保留选中原文，并将光标移到围栏正文。

源码 `insertMathBlock` 复用 `queryState(verifyMathBlock: true)` 和草稿绑定。在已验证的顶层边界插入三行 `$$` 围栏，保留选区文字和邻接原字节，源码文本框保持焦点且光标进入中间空行。已闭合顶层围栏右端的折叠光标、完整覆盖该围栏或行内公式的选区可向后插入。端点落入这些范围内部、选区触及其他受保护片段，或草稿存在解析诊断时，动作拒绝。分栏预览沿用原有公式渲染和错误提示，撤销恢复插入前的草稿与有向选区，显式提交后才更新当前原文。

`insertTable` 尺寸面板按命令的 request ID 通过 `darterTableInsertion` 准备提交，覆盖可视、源码和分栏模式。回复 `true` 后，Web 通过 `darterTableInsertionCommit` 请求 Native 提交。Native 消费同一请求，再核对权限代次、加载、文档和修订、文件路径、原窗口及其焦点，并重读磁盘版本和写权限。Native 通过 `darter.commitTableInsertion(requestID)` 派发提交。Web 在回调内消费待提交请求，并同步核对权限代次、面板焦点与尺寸、组合输入、可编辑投影或源码草稿、模式和有向选区，随后应用编辑。提交请求的回复仅记录结果。`permissionDenied` 时若面板及原编辑区仍有效，可以恢复原编辑区焦点。

一旦任一侧观察到权限被撤销，恢复可写不会重新激活旧面板。Native 最后一次磁盘检查与 WK 的同步应用之间仍跨进程。外部进程在该检查之后改动文件且撤销尚未送达 WK 时，无法与 WK 的内存事务原子协调。磁盘写入仍经过保存时的文件版本及权限检查。

源码 `insertTable` 在展开表格子菜单和派发前使用 `queryState(verifySourceTable: true)` 验证顶层落点。选区完整覆盖已确认闭合的围栏时，从最后触及的块核对落点，选区可以止于闭合行右端。尺寸面板使用现有尺寸限制，总行数含表头。面板打开期间暂停草稿撤销和重做，也拒绝此前已派发的历史命令。成功后一次草稿编辑插入独立表格，分栏预览同步，光标落在首格。

源码 `insertLink` 和 `removeLink` 沿用该草稿绑定。插入菜单和源码链接动作通过 `queryState(verifySourceLink: true)` 验证原文范围及 Markdown 语义。普通状态查询对同一草稿和选区复用原文偏移结果。`commandsChanged.state.sourceLinkBinding` 为源码插入、行内格式、移除链接及块级格式快捷键提供加载代次、模式及由原始 textarea 有向选区和草稿变化维护的版本，无需计算原文偏移。快捷键发起异步查询前保存这份绑定、文档修订及窗口代次。查询须返回相同绑定，派发仍携带已证明的原文偏移。组合输入结算后主动发布实时绑定。窗口失去 key 即取消该窗口已发起的请求。

源码模式及分栏源码侧的 `formatBold`、`formatItalic`、`formatStrike`、`formatInlineCode` 和 `formatClearInline` 由 `queryState(verifyFormats: true)` 核验。它们和 `removeLink` 都必须证明候选草稿无解析诊断，并保留动作以外的语义投影和原文字节。每次成功执行计一次草稿历史，立即更新分栏预览，直到显式提交才增加当前原文修订。

`formatClearInline` 绑定当前有向选区。可视模式只移除选中范围内的粗体、斜体、删除线、行内代码和链接。折叠光标只清除待输入标记，原文修订及历史保持原样。源码或分栏模式剥离选区触及或包含折叠光标的相应定界符，保留可见文字及块级结构。

打开链接面板只转移焦点，面板内鼠标操作保留表单焦点。确认时 Web 复核原文修订、加载代次、草稿版本、模式、实时有向选区及面板焦点。`darterSourceLink` 回复检查同一加载的原窗口仍拥有编辑焦点和写权限。确认成功后的单次编辑只进入草稿历史，分栏预览随草稿更新。

`insertClipboardLink` 绑定可视、源码或分栏左侧的有向选区。Web 核对实时目标后，通过 `darterClipboardLink` 发送原生命令请求 ID。原生只接受仍在执行且尚未读取过的同一请求，并核对文档、加载、修订、窗口、焦点和写权限。单个剪贴板条目优先读取 `public.url`，否则读取纯文本。纯文本在外层查询或片段之前含有以逗号、分号分隔的 HTTP(S) 地址时回到手输，因为整串也可能被解析成一个网址的路径。返回可用表示的字符串，缺少单项可用表示时返回 `null`，拒绝或重放返回 `false`。字符串在本地解析为单个 HTTP(S) 地址才预填，`null` 或无效地址打开可手输的链接面板，`false` 取消打开。面板只使用这一次读取的值。确认经 `darterSourceLink` 用相同的原生命令请求 ID 复核窗口和权限，再由 Web 核对原目标并提交编辑。可视模式提交一次原文事务，源码和分栏提交一次草稿事务。

新建源码链接沿用 Markdown 的协议过滤。显式带 authority 的地址交由标准 URL 解析器校验，其中 HTTP(S)、FTP、WebSocket 和协议相对地址还须有有效主机。校验保留目标原有写法。

「Mermaid 图表」使用 `insertMermaid` 和可选的 `queryState(verifyMermaid: true)`，沿用可视块插入的写权限、焦点、修订和有向 UTF-16 选区校验。焦点在已有代码块或受保护块时拒绝。验证落点后一次提交带 `mermaid` 语言标记的闭合围栏和流程图示例，光标进入新代码块。现有本地渲染器在代码下方显示预览或错误提示，渲染状态独立于文档修订和历史。撤销恢复原文与有向选区。

源码和分栏的源码一侧通过同一查询验证顶层落点，并随 `insertMermaid` 传回草稿绑定。光标可从已闭合的顶层围栏右端向后插入。选区完整覆盖这种围栏时，按选区最后触及的顶层块验证落点。已有代码内部、部分覆盖围栏和无法确认的边界拒绝动作。闭合围栏与可视模式共用默认流程图示例，光标停在示例末尾。分栏通过本地渲染器显示草稿图表或语法错误。撤销恢复插入前的草稿与有向选区，显式提交后才更新当前原文。

`queryState` 的可选 `verifyTables` 由表格子菜单、整表对齐子菜单展开和表格操作派发时使用。Web 核对实时 DOM、ProseMirror 与有向 UTF-16 原文选区，要求两个端点都在同一张表的单元格内。命令可用性取决于当前表格能否生成安全的原文事务。普通查询和状态广播可沿用同一编辑状态已有的验证结果。Native 发起操作时保存菜单已验证的文档、修订及选区，查询返回后须逐项匹配。表格操作在查询返回和队列派发时核对原窗口与失焦代次。Web 执行时再核对焦点、组合输入和端点。

`tableAlignAllLeft`、`tableAlignAllCenter`、`tableAlignAllRight` 和 `tableFormat` 还携带查询返回的 `tableCommandBinding`。该值绑定加载代次和当前表格选区证明。Native 发起动作后查询须返回同一个绑定，选区移走再移回会重新证明。窗口失去 key 或写权限变化时，Native 通过既有 `setBlockMathEditingAllowed` 消息使 Web 的表格绑定失效。

Web 首先在隔离会话生成表格原文候选，再通过主框架的 `darterTableCommand` 请求当前动作的单次提交授权。Native 按请求 ID 核对在途动作、加载、文档、修订、窗口代次和写权限。授权请求先于 Web 的写入，即使 `executeCommand` 在失效消息之前到达也需通过这一检查。Web 收到授权后重验实时有向选区和表格绑定，随后提交已证明的候选。

整表对齐在一次表格事务中统一各列对齐，仅增删所需的分隔行冒号。单元格投影只更新对齐属性，保留保护片段。全部列已匹配时没有可提交事务。整表对齐保留有向可视选区，撤销和重做恢复相应的原文和选区。

格式化表格以解析器接受的物理行和容器前缀定位管道。候选仅调整分隔符旁的横向空白和分隔行的连字符。候选须重解析为相同投影和同一个表格行范围，并重新证明有向选区。一次事务记录原文字节和选区，已格式化的表格没有可提交事务。

显式查询可在边界独立、原文与投影一致的顶层表格内预检行列和对齐。局部解析沿用整篇的有效引用定义，定义本身仍由整篇原文和账本持有。原文含诊断、局部投影不一致、候选可能引入定义或进入相邻容器，以及删除整表时，预检整篇。执行时仍在当前文档提交同一事务。

`insertImage`仅在能力列表中表示可打开Native文件选择器；Native重新queryState验证同一加载代际后复用既有图片流程，不向Web发送`executeCommand(insertImage)`。实际图片插入仍走`applyImageImport`，不另造DOM点击入口。

`insertClipboardImage` 也是仅供原生处理的能力。可视编辑器提供有向选区和实时位置依据，原生在授权前捕获单次绑定。`applyImageImport` 的可选 `clipboardImageToken` 标记该入口。Web 核对绑定，透过 `darterClipboardImage` 请求原生确认同一窗口、权限和加载代次，再核对实时位置并提交一次图片事务。常规文件选择、拖入和粘贴沿用现有消息。

新动作固定请求时document/revision，不使用历史命令的过期重试重放策略。Native重新加载文档时取消旧排队/在途命令；Web仍校验版本与实时资格。菜单快捷键通过当前窗口响应者链调用，未提交源码草稿不会被可视模式命令无提示丢弃。

用户明确另存到不同文件时，Native 可为 `createSnapshot` 提供 `saveAsLoadRequestID`。Web 返回已验证的公式草稿候选和 `blockMathSaveAsReceipt`，保留当前原文、草稿和历史。Native 在完成保存准备后重新核对同一候选。若含待落盘图片，Native 依照 `acceptedImageOwnership` 验证已接受原文中的图片归属，并用计划的 `rewrites` 请求最终候选。配套 `imageOwnership` 描述最终候选。Native 先写出副本，`markSaved` 携带回执和对应的图片重写。Web 核对文档、加载代际、内容修订和草稿版本。Native 采用副本后，Web 一次提交公式及图片路径并确认保存点，Native 收到该修订确认后按最终归属刷新图片描述符。过期或拒绝的回执保留原会话路径与草稿。普通保存、恢复和关闭快照继续拒绝未提交草稿。

副本写出后先用 `markSaved(verifyBlockMathSaveAs: true)` 核对当前草稿，响应保留原 revision 和保存点。最终 `markSaved(authorizeBlockMathSaveAs: true)` 暂时锁定匹配的公式草稿。Web 通过仅限编辑器主框架的 `darterFormulaCopy` 消息提交一次请求 ID，Native 同步复核目标的文件身份、字节和修改时间并采用路径。拒绝时 Web 解锁并保留原草稿。加载失效或最终提交拒绝时，Native 恢复原路径。跨目录复制时按已接受原文预留原有图片的目标路径及其目录，待落盘图片沿用同名后缀规则。撤销或重做只在恢复相关历史一步时更新图片路径，保留引用式或行内写法和自动链接原文。

历史图片迁移只重证解析器已接受的图片目标及其引用定义，检查修改后的解析结果，保留其余原文。共享定义仅更新重新解析后目标实际变化的链接区间，包括视觉投影中曾合并的相邻链接。ATX 标题使用接受规则记录的正文起点。段落和 Setext 标题的历史映射保留解析器裁去的末尾空格和 Tab，以及段内语义换行。重新打开时，`createSnapshot(imageDescriptorsOnly: true)` 可读取当前已接受的图片归属，用于刷新资源描述符。此响应保留原保存权限及已接受的保存基线。

### `markSaved`

```json
{
  "protocolVersion": 1,
  "type": "markSaved",
  "requestID": "saved-1",
  "documentID": "document-uuid",
  "revision": 4,
  "text": "persisted Markdown"
}
```

只在原子磁盘提交成功后发送，正文必须与刚刚写入的 snapshot 完全一致。相同文档中低于或等于当前版本的 revision 均可接受，以支持“保存中继续编辑”；高于当前版本或文档不一致时返回 `stale_revision`。普通确认响应 `stateChanged`，保留当前 revision 和该 snapshot 之后产生的 dirty 状态。匹配公式另存回执时，`stateChanged` 返回提交草稿后的下一 revision。

### `queryState`

```json
{
  "protocolVersion": 1,
  "type": "queryState",
  "requestID": "state-1"
}
```

返回带相同 `requestID` 的 `stateChanged`。尚未加载文档时返回 `editor_not_ready`。

可选`observeCommands: true`由已安装新菜单的Native显式订阅。Web收到后才收起旧顶栏入口，并在资格变化时发送`commandsChanged`；未订阅的旧Native/Web组合继续保留原按钮，不广播新事件。Native ready后立即订阅，菜单展开及动作前仍重新采样。

「格式」菜单展开时发送可选的 `verifyFormats: true`，为当前文档和有向选区验证格式项。普通查询和能力广播只携带当前编辑状态已有的格式证明。选区、原文或焦点使证明失效时，相关格式项禁用到下一次核验。Native 执行源码行内与块级格式、可视任务列表与缩进或标题升降命令前也发送 `verifyFormats`，用返回的绑定派发实际动作。Web 执行时复核实际操作与选区。

源码模式和分栏源码侧的正文、各级标题、列表及引用命令使用 `verifyFormats` 建立活动草稿的解析与账本证明。菜单与快捷键沿用同一执行入口，Native 复核文档、修订、加载代次、草稿版本和有向选区，Web 在执行前再次核对焦点、组合输入状态、写权限和实际选区。一次操作只更新草稿及分栏预览，并记录一步草稿历史。

`formatIncreaseHeading`（⌥⌘]）和 `formatDecreaseHeading`（⌥⌘[）在可视、源码及分栏源码侧沿正文、六级至一级标题逐级转换。一级标题禁提升，正文禁降低。命令需证明选区归属同一可转换块，并通过 `darterHeadingStep` 在提交前确认原窗口仍具备写入权限。可视模式记录一步当前原文历史，源码和分栏记录一步草稿历史，分栏预览及大纲跟随草稿刷新。

`state.taskListActive` 为 `true` 表示当前有向选区位于同一任务项中。`state.sourceHeadingLevel` 与 `sourceDraftBinding` 一起返回，正文为 `0`，标题为 `1` 至 `6`。「格式」菜单用这些值同步勾选态。

### 图片命令

`applyImageImport` 携带 document/revision、`documentEpoch`、asset UUID、已确定 URI、alt、可空 title、导入意图采样的 `selectionAnchor/selectionHead` 与单个 `darter-asset://resource/<uuid>` capability。selection 使用当前原文的 directed offsets；执行时 selection、document、revision 或 epoch 任一不匹配都拒绝，不迁移到当前光标。成功是一次正文/history/revision 事务；composition、源码 dirty draft、过期 revision 或无法证明 owner 时拒绝。

`setImageDescriptors` 携带同一 document epoch 的 descriptor 数组和完整 `imageOwnership` proof。状态限定为 `ready/missing/denied/unsupported/error/pending`；只有 ready 必须且只能带 capability URL。Native 在读取或注册前重新捕获当前 proof，且只生成 proof owner 中的 descriptor；命令固定到 proof 的 document/revision/raw/有序 URI。Web 在 ack 前再次核对当前 accepted raw、完整 owner 数组和 composition 状态，缺 proof 或任一不一致均拒绝。ready capability 先以不可读取的 provisional 状态注册，Web ack 入队后才提交为 live；拒绝、超时、跨 load/epoch 或迟到 ack 全部回滚。descriptor ack 先于 NodeView 副作用；命令不改变正文、dirty、revision、selection 或 history。

`prepareImageSave` 携带非空 rewrite 数组、完整 `imageOwnership` proof，每项以 asset ID 绑定唯一 `from` owner 和确定 `to` URI。命令必须固定到产生 plan 的 document/revision/raw/有序 owner；Native 在授权返回后、建立 plan 前重新捕获并逐项比较 proof，Web 在执行前再比较当前 accepted raw/owners 并拒绝 composition。授权等待期间若版本或 owner 前进，旧 plan 在资源或正文变化前以 `stale_revision` 拒绝。编辑器整体校验并作为一个内容事务接受或拒绝；该命令不能由 `markSaved` 替代，也不得改写已有非托管引用。

## Editor → Native

### `ready`

```json
{"protocolVersion":1,"type":"ready"}
```

表示编辑器完成初始化，可以接收 v1 命令。版本不匹配时原生层停止发送文档正文和保存请求。

### `stateChanged`

```json
{
  "protocolVersion": 1,
  "type": "stateChanged",
  "requestID": "state-1",
  "state": {
    "documentID": "document-uuid",
    "revision": 4,
    "dirty": true,
    "canUndo": true,
    "canRedo": false,
    "selectionAnchor": 12,
    "selectionHead": 8
  }
}
```

`requestID` 只在响应 `loadDocument`、`queryState` 或 command 时提供；主动状态变化可省略。`queryState` 同 turn 采样当前原文或活动源码草稿的有向选区，但不增加 revision、dirty 或 history。原文偏移无法映射时同时省略两个端点。旧 v1 发送方可省略 selection；图片导入意图必须取得一对完整 selection 后才可持久化。原生层按 `(documentID, revision)` 丢弃错误文档或旧状态。

`availableCommands` 是当前模式、组合输入和焦点下可执行的动作。`readingWidth` 为 760 或 900，独立于 `viewMode`。`viewMode` 从编辑器实际状态派生，值为 `visual`、`source` 或 `split`，只读视图省略此字段。原生菜单展开时通过 `queryState` 刷新。侧栏命令在发送时核对窗口及组合输入状态，由 Web 在执行时校验当前命令资格。模式、阅读宽度和焦点变化保留正文 revision。

### `commandsChanged`（显式订阅后）

携带 `documentID`、`revision`、`availableCommands`、`readingWidth` 和可选的 `viewMode`。Web 在命令资格、阅读宽度或模式变化时发布，Native 仅用当前文档及 revision 的事件更新菜单缓存。源码草稿变为可提交、点击取消回可视后，菜单和快捷键随之更新。正文、dirty、历史及恢复逻辑仍走现有文档事件。

`stateChanged.state` 和 `commandsChanged` 可携带 `sidebar`，其中 `expanded` 是展开态，`view` 为 `outline` 或 `files`。侧栏按钮和菜单引发的视图变化都同步到原生菜单，不增加正文 revision。

可视模式下，`availableCommands` 含 `insertClipboardImage`、`insertClipboardLink` 或 `removeLink` 时，可在 `state` 广播这些命令使用的最新原文 UTF-16 有向选区。两个端点须同时提供，内外 `documentID`、`revision` 和 `viewMode` 须一致。源码与分栏的 `state` 仍通过 `sourceDraftBinding` 或 `sourceLinkBinding` 发布绑定。

### `snapshotReady`

```json
{
  "protocolVersion": 1,
  "type": "snapshotReady",
  "requestID": "snapshot-1",
  "documentID": "document-uuid",
  "revision": 4,
  "text": "current Markdown",
  "imageOwnership": {
    "documentID": "document-uuid",
    "revision": 4,
    "raw": "current Markdown",
    "imageURIs": ["Note.assets/a.png"]
  }
}
```

`imageOwnership` 是 v1 的可选兼容扩展；旧 golden 可省略，但所有图片资源流程必须显式要求它。编辑器在同一稳定 runtime、同一个 JavaScript turn 捕获 `text/raw` 与语义投影 owner；`raw` 必须逐字等于 `text`，owner 数组保留文档顺序和重复使用。同一 URI 被两个图片节点使用时保留两项；代码、数学、普通链接与保护块中的伪图片不进入数组。

原生层只完成相同 `requestID`、`documentID` 且响应 revision 不低于请求门槛的等待请求。若 proof 存在，还必须严格验证内外 document/revision/raw 与非空 URI。未知 request ID 被忽略；字段不匹配导致该请求失败，不得使用返回正文覆盖当前状态。缺少 proof 表示“未知”，不等价于 `imageURIs: []`；后者才是已证明无图片。

### `editorError`

```json
{
  "protocolVersion": 1,
  "type": "editorError",
  "requestID": "snapshot-1",
  "documentID": "document-uuid",
  "revision": 4,
  "code": "stale_revision",
  "action": "retry",
  "message": "Revision does not match"
}
```

`requestID` 在错误可关联请求时必填。无法关联时省略，原生层终止所有等待请求。`message` 只用于诊断，不得包含文档正文。

| code | action | 调用方行为 |
| --- | --- | --- |
| `editor_not_ready` | `retry` | 等待 ready 或重新加载后重试 |
| `stale_revision` | `retry` | 以最近确认的 revision 重试，达到次数上限后失败 |
| `request_conflict` | `retry` | 使用新的 request ID 重试 |
| `command_rejected` | `notify` | 保持文档状态并向用户说明命令未执行 |
| `invalid_message` | `stop_saving` | 停止保存，记录协议错误 |
| `unsupported_version` | `stop_saving` | 停止跨层操作并要求版本一致 |
| `internal_error` | `stop_saving` | 停止保存，允许重新加载或用户另存恢复 |

`code` 与 `action` 的组合是固定契约；不匹配的组合本身视为 `invalid_message`。

### `imageAccessRequested`

图片占位的「授权/定位」动作发送 document ID、revision、原 `href` 和同一当前版本的 `imageOwnership`。proof 必须包含该 href；原生只接受当前 document/revision，经过用户选择签发新 capability，再用固定到同一 proof 的 `setImageDescriptors` 回填。缺失、跨文档、跨 revision 或不再拥有 href 的事件被忽略；该事件本身不改正文或焦点。

## 请求、超时与乱序

- 原生层为每个等待响应的请求启动超时；超时只失败该 request ID，不清除 dirty 或覆盖文件。
- 编辑器拒绝会话内重复 request ID，返回 `request_conflict`。
- 原生层忽略未知 request ID 的迟到响应。
- 多个请求可以并发；响应顺序不构成状态顺序，状态只由 revision 决定。
- Web 进程终止时所有等待请求失败，最近确认的 `(documentID, revision)` 仍是原生层唯一可信状态。

## v0 → v1

v1 不兼容 v0。映射如下：

| v0 | v1 |
| --- | --- |
| `load` | `loadDocument` + documentID + revision + requestID |
| `getText` | `createSnapshot` / `snapshotReady` |
| `contentChanged` | `stateChanged`，正文不再随每次编辑传输 |
| `text` | `snapshotReady` |
| `error` | `editorError` + 固定 code/action |

双方必须整体切换到 v1，不允许在一个会话中混用 v0/v1 消息。

## 标题元数据与范围定位（additive v1）

`setDocumentTitle` 与 `revealRange` 均通过既有 `window.darter.receive` 入口，
包含 `protocolVersion: 1`、唯一非空 `requestID`、当前 `documentID/revision`，以及
`loadRequestID`：Web 最近一次**接受**的 `loadDocument.requestID`。同一文档以相同
revision 重载后，旧 load 身份仍失效。Native 仅在该 load 的 `stateChanged` 确认后发起。

- `setDocumentTitle` 仅附带 `title` 文件名；它是窗口标题 UI 元数据，不是正文 H1。
- `revealRange` 仅附带非负安全整数 `selectionAnchor/selectionHead`，要求 head ≥ anchor，
  坐标为当前已接受原文的 UTF-16；Native 对文件搜索的原始 BOM 坐标扣除文件前导 BOM。
  不传全文、重复 raw、保存点、catalog 原文或 Markdown 片段。Native 先通过原始文件
  exact-version capability 重验；已有目标的搜索命中还要用实时 snapshot 验证当前内容。

Web 先消费 requestID，校验 doc/revision/load/range/composition/草稿/未解决意图，
再执行呈现。成功返回 `presentationApplied`，携带相同 requestID/docID/revision/loadRequestID，
`outcome: "applied"`。受保护或语法范围无法严格映射时，只创建显式源码定位选择，回执
`outcome: "sourceChoice"`；作者选择前不改变模式或选区。该选择自身再次验证加载代际、
原文版本与输入状态。没有可用选择的拒绝返回可关联 `editorError`，不产生正文事务。
重复 requestID 返回 `request_conflict`；旧身份返回 `stale_revision`。成功、选择和拒绝都不
增加 revision、不更改 dirty/history/保存点。Native 精确匹配回执；跨 load 取消在途请求，
迟到回执丢弃，超时向调用者返回 `requestTimedOut`，不重放导航或改写正文。

## 文件夹 UI 通道的限定例外

`darterSidebar` 是目录 capability 与索引展示的专用 UI 通道，唯一允许的动作为
ready/chooseFolder/refresh/search/open/cancelSearch，及其 ready/folderAuthorized/catalog/search/invalidated/error/cancelled 回复。
它不承载**当前文档全文、正文事务或保存真值**，不得用于替代 Editor Bridge。
目录摘要和搜索命中片段来自显式授权目录，不能当作当前已接受原文或保存依据。

`ready` 回复的 `folderAuthorized` 表示当前目录授权。侧栏目录选择成功也发送 `folderAuthorized` 回复，使文件夹查找可在索引完成前聚焦输入框。原生菜单确认目录后先更新当前窗口的访问句柄，再通过当前文档绑定重新连接侧栏并展开文件夹视图。

Native 验证本地 editor scheme/host 的 main frame、请求大小、requestID、当前 document、
context、catalog 与不透明 file/hit 身份；Web 按当前 document/context/request 接收结果。
目录扫描/搜索与正文 revision 解耦，但跨文档/目录代际结果失效；open 需精确绑定 revision
并签发受限导航票据。在关闭审查、snapshot 等异步等待后必须重新验证票据及安全文件描述符
的 root/file 身份和 exact bytes/version，转交前再验证；失败发 error/invalidated 并保留源会话。
标题与选区呈现不属于此例外，必须使用上述正式 v1 请求与回执。

`cancelSearch` 也跨进程：携带原绑定、requestID/contextID/catalogID，以及至少一个
`targetSearchRequestID` / `targetOpenRequestID`。Native 只撤销匹配的搜索意图、命中 capability
或在途 open/navigation 票据；迟到取消不能撤销新请求，不清空正常 catalog/watch。
回复 `cancelled` 包含同次 requestID/doc/context/catalog 与 `cancelledSearch/cancelledOpen`，
仅作回执，不覆盖当前列表/搜索 UI。Web 返回列表、清空或换视图时不能仅删除本地回包 ID。

## 标题栏拖动布局事件（INK-FIX-164）

`titlebarLayout` 沿用 `darter` JSON 字符串通道与主框架、本地 origin 校验，
仅传递 UI 几何，不进入文档 revision、保存、selection 或历史协议。
发送方是原生安装的离线 `WKUserScript`，在标题行/工具尺寸、窗口尺寸及侧栏阶段变化时更新。
字段为 `protocolVersion:1`、`type:"titlebarLayout"`，以及 CSS viewport 点数
`viewportWidth/viewportHeight/left/right/top/bottom`。不含正文、文件路径或编辑命令；
这是无请求回执的布局通知，不依赖正文 revision。

Native 仅接受有限数值、与当前 viewport 相符的尺寸，以及 x≥90、y∈[0,28] 的矩形；
矩形右边界由实际右上工具容器左边界确定。非法/过期尺寸清除拖动区域。
导航开始和窗口尺寸改变时先清旧区域。矩形内真实左键按下由原生透明视图接收，
交给 `NSWindow.performDrag(with:)`；系统按钮、工具、侧栏及正文继续原来的命中路径。
布局事件不能启动拖动，拖动仍需要来自同一窗口、同一区域的真实原生鼠标事件。
