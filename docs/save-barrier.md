# Revision 同步、Snapshot 与 Save Barrier

原生层与 Bridge 的逻辑 revision 是单调确认值，在每次普通编辑、Undo、Redo 或达到稳定边界的 IME 逻辑单元后增加一次。编辑器内部原文版本可随已接受的组合中间态推进，但不得直接当作 Bridge revision；composition 稳定前不发布文档 revision。

## 原子 snapshot

`createSnapshot` 中的 revision 表示原生已知的最低 revision，而不是要求精确相等：

1. 原生记录当前 `documentID` 和最低已知 revision，发送 `createSnapshot`；
2. 若 UI composition 已结束但 PM final 尚在稳定排空，编辑器先等待同一 runtime 的稳定边界；未在 120ms 内稳定或期间 load/destroy 时返回可重试 `editor_not_ready`，不读取中间拼音；
3. 稳定后，编辑器在同一个 JavaScript turn 中读取当前文本、当前 revision 与 accepted 语义投影的图片 owner；
4. 若文档一致、编辑器 revision 不低于最低值且 owner proof 的 raw 逐字等于 snapshot 文本，返回不可变的 `snapshotReady`；
5. 返回后发生的编辑只产生更高 revision，不会改变已返回的字符串；
6. 原生只完成 request ID、document ID 匹配且 revision 不低于门槛的请求，不用旧 snapshot 回写编辑器状态。

这消除了“输入事件已在 Web 端提交，但 stateChanged 尚未到达原生端”时的快速保存竞态。连续保存各自持有独立 request ID 和不可变文本，并由 `InkoraDocument` 串行提交，后发保存不会越过先发保存。

## 磁盘提交与 saved baseline

`InkoraDocument` 取得带 `(documentID, revision, text, imageOwnership)` 的 snapshot 后，交给 `NSDocument` safe-save 流程；图片 proof 严格绑定同一 document/revision/raw，缺失 proof 不等于已证明无图。实际数据写入使用 `Data.write(..., .atomic)`。只有提交成功才向编辑器发送 `markSaved`：

- `Save As` 成功后由 `NSDocument` 切换 `fileURL`，后续 `Save` 写入新路径；
- 系统保存面板负责覆盖确认与取消，取消不会进入写入阶段；
- permission、空间不足或其他写入失败不发送 `markSaved`，旧文件与 dirty 状态保持不变；
- 保存期间继续编辑时，已提交 revision 成为 saved baseline，更高 revision 仍保持 dirty；
- 保存请求按入队顺序逐一执行，因此连续 `Cmd+S` 最终落盘最新成功 snapshot。

## 超时与重试

- 每个 snapshot 请求独立计时；超时只失败对应保存，不清除其他请求；
- `stale_revision`、`request_conflict` 和 `editor_not_ready` 最多重试三次；composition drain 的 `editor_not_ready` 保留当前原文并在稳定后自动恢复资格；
- 导航、进程终止或协议错误会失败所有等待请求；
- 迟到或未知 request ID 被忽略。

每次通过校验的 `snapshotReady` 也成为原生层的最近确认恢复点。Web Content process 终止后只重放该恢复点；snapshot 请求中或其后尚未确认的编辑不会参与保存。超时、非法消息、初始化或恢复失败均把当前保存操作以错误结束，绝不继续调用磁盘写入。

## 实际编辑器

生产编辑器由唯一当前 Markdown 原文、派生语义和带位置依据的 ProseMirror 投影组成。稳定延后片段以精确原文占位与正文混排；未知、畸形或未证明事务保留当前原文、可信投影和完整意图，阻断本次快照并开放主动源码修复，不自动把整篇切到 textarea。未提交源码草稿同样阻断快照；取消草稿或修复提交后，下一次保存可以恢复。

`createSnapshot` 读取同一 turn 的安全当前原文。`markSaved` 只把命令携带的精确 snapshot 文本设为保存点；它不重建或覆盖较新的当前原文、选区和历史。未修改文档、可视/source no-op、BOM、LF/CRLF/mixed EOL 与尾部换行均返回原始字节对应字符串。

## 关闭窗口与退出

关窗或退出预检无法取得可保存快照时，默认选择「返回编辑器」，取消本次关窗或退出，并保留当前文档的编辑状态和恢复草稿。选择「不保存并关闭」或「不保存并退出」会放弃该文档未保存的更改、未提交的源码草稿及待修复的编辑，清除该文档的未保存计数和正常关闭所对应的恢复草稿。磁盘上的原文件保持原样，退出时继续审查其他文档。普通保存和另存为遇到快照失败仍会报错并终止写入。

## 图片资源前置屏障

崩溃后恢复 pending 图片使用同一内容与磁盘边界。启动选择「恢复」只创建与原 session 绑定的未命名文档，不等价于插入；作者在文档内确认后重新捕获当前位置，才发送 `applyImageImport`。Bridge 成功回执后还必须取得 revisioned snapshot，并经 `RecoveryStore.write` 写入、回读和核对 document recovery ID、revision 与 payload hash，得到明确 receipt；只有 snapshot 中存在该 asset 的真实图片 owner 且 receipt 精确匹配，manifest 才从 `confirming` 进入 `handedOff/accepted`。stale/closed/nil-store/no-write、捕获失败、跨 epoch、内容事务拒绝、snapshot 失败或 manifest 写失败均不产生 accepted 回执，旧 intent、草稿和资源继续可恢复。

未命名图片首次保存时，目标目录授权不由 Save panel 文件权限替代。Native 先用初始 snapshot proof 过滤仍被当前语义投影拥有的 accepted 草稿；已删除但仍留在恢复区的 accepted asset 不参与发布或改写。`prepareImageSave` 固定到这份 proof 的 document/revision，授权等待期间若版本变化则在资源变更前拒绝；成功重写后再采集正式 snapshot。Native 只验证 proof owner：本 plan 的每个目标 URI 必须存在，原 draft URI 必须消失；不再扫描 raw 或用 `text.contains` 推断。验证失败直接拒绝，不调用 Markdown writer。随后原生重验资源来源 SHA 和目标冲突，资源全部发布并复验后才调用 `super.save`；Markdown 成功才发送 `markSaved` 和以匹配的 plan ID 确认资源清单。

资源已发布而 Markdown 失败时不回滚或删除已发布孤儿：会话保持 `awaitingMarkdown`，但 manifest owner 仍是 draft URI；草稿源与 journal 保留，正文保持 dirty。下次保存可从当前 snapshot 和同一真实 asset 身份复用同字节目标，或对新目标执行新的显式路径事务；旧 plan 回执不能确认新重试。

Save As 的已有引用字节不改，只迁移 proof 中当前拥有的相对资源；任一缺失、拒权或异字节冲突会阻止 Markdown 提交。`imageURIs: []` 是可审计的已证明空集合，可跳过图片 source/target 目录授权而继续正常 Markdown safe-save；缺少 proof 必须失败。图片已从正文删除但恢复区仍有 accepted asset 时保留该资源供 Undo/恢复，但它不再是本次发布或 rewrite 的必要条件。

Web 会话按 asset ID 记住已经接受的当前图片 owner，并把该映射纳入 Undo/Redo 快照。Markdown 提交失败后的同目标重试必须重新验证唯一真实图片 atom 后成为严格 no-op，不增加 revision/history；改目标只从当前 owner 原子改写。owner 已被源码编辑成普通链接、消失、重复或无法证明时保守拒绝，不能按字符串全局替换。

## 显式源码提交的保存来源（GATE-004）

结构化资格和源码提交来源分别判断。生产会话在作者显式提交完整草稿后保存绑定当前原文、同一不可变PM文档和epoch的来源证明；Bridge仍在同一捕获点绑定当前document/revision/raw。源码提交前先拒绝不可无损UTF-8编码的代理项及bare CR，草稿原样保留。语法issues继续保留作诊断，不能为了保存清空或把U冒充S。

存在该证明、且原文/文档身份/epoch仍一致时，可按唯一currentRaw快照，不要求未知方言满足结构化ledger资格。composition、未提交草稿、未解决意图仍阻断；每次接受新的可视内容都因raw或doc改变而失效，重载清除证明，Undo/Redo只恢复其验证过的历史内容状态。显式源码no-op确认不改变字节/revision/history/future；单纯进入/取消源码不建立证明。markSaved只更新真实成功写入的保存点，不改变保存来源或当前内容。

用户提示按实际保存资格区分：保留未知语法诊断且源码已提交时，不再误报“保存已阻断”。这没有扩大可视编辑语法范围、取消图片owner proof、资源发布、原生文件冲突或保存失败屏障，也不解除ENC-002/EOL-003只读契约。
