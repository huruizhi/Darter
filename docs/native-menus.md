# 原生菜单与编辑器命令

Darter 以简体中文为开发语言。主菜单依次为「Darter」「文件」「编辑」「格式」「插入」「显示」「窗口」「帮助」。「Darter」菜单包含关于、更新、系统服务和应用显隐命令。AppKit 为「窗口」维护文档窗口列表，也为「帮助」提供原生菜单搜索框。

「帮助 → 键盘快捷键」以只读面板按菜单分组显示快捷键。每次打开都读取当前安装的主菜单，包括子菜单和当前禁用的命令。面板可用 `⌘W` 关闭。面板持有键盘焦点时，「显示」菜单清除文档勾选态，文档编辑命令也不会作用于后台窗口。

「文件」菜单使用 AppKit 文档入口。「打开最近使用」列出最近打开的文件，并提供「清除菜单」。编辑器命令通过响应者链进入当前窗口的 `EditorViewController`。WKWebView 保持第一响应者时，对应快捷键仍由 AppKit 分派，菜单点击与快捷键共享同一条执行路径。

## 命令映射

| 菜单 | 快捷键 | 执行方 |
| --- | --- | --- |
| 文件 → 新建 | `⌘N` | `NSDocumentController` |
| 文件 → 打开… | `⌘O` | `NSDocumentController` |
| 文件 → 打开文件夹… | `⌥⌘O` | 当前文档窗口或独立目录选择面板 |
| 文件 → 关闭 | `⌘W` | 当前窗口 |
| 文件 → 保存 | `⌘S` | 当前 `NSDocument` |
| 文件 → 另存为… | `⇧⌘S` | 当前 `NSDocument` |
| 编辑 → 撤销 | `⌘Z` | Bridge `executeCommand(undo)` |
| 编辑 → 重做 | `⇧⌘Z` | Bridge `executeCommand(redo)` |
| 编辑 → 在文件夹中查找… | `⇧⌘F` | Bridge `executeCommand(findInFolder)` |
| 显示 → 显示/隐藏侧栏 | `⇧⌘O` | Bridge `executeCommand(toggleOutline)` |
| 显示 → 大纲视图 | | Bridge `executeCommand(showOutlineView)` |
| 显示 → 文件夹视图 | | Bridge `executeCommand(showFolderView)` |
| 窗口 → 最小化 | `⌘M` | 当前窗口 |

撤销和重做使用 Darter 专用 selector，避免命令被 WKWebView 的浏览器历史记录截获。菜单启用状态读取编辑器最新的 `canUndo` 和 `canRedo`，Bridge 未就绪或不可用时，两项均禁用。

「打开文件夹…」把用户确认的目录授权绑定到当前文档窗口。没有文档窗口时，先选目录，确认后才创建未命名文档并展开文件夹视图。组合输入或窗口有附属面板时，当前窗口的打开文件夹入口禁用。

「在文件夹中查找…」展开文件夹视图，有授权目录时聚焦文件夹搜索输入框，否则显示打开文件夹的引导。两个侧栏子视图根据当前窗口的活动视图显示勾选，侧栏收起时清除勾选。正文查找、当前原文和历史独立于这些侧栏操作。

## Revision 与连续命令

原生层一次只发送一个编辑器命令。收到带相同 request ID 的 `stateChanged` 后，Bridge 更新 revision，再发送队列中的下一条命令。这样快速连续按键不会让多个 Undo/Redo 共用旧 revision。命令超时、JavaScript 执行失败或最终重试失败会结束对应请求并向用户报告，不会绕过编辑器 history。

## 中文输入保护

编辑器在 composition 期间拒绝 Undo/Redo，不创建 history transaction，不改动文本、选区或 revision。被拒绝的历史命令仅通过系统提示音反馈，避免错误面板抢走输入焦点。composition 完成后，仍可将该次输入作为一个 history event 撤销和重做。
