# Darter Agent 协作规范

- 沟通与文档使用中文；代码标识符、提交信息使用英文 Conventional Commits（subject ≤72 字符）。
- 需求讨论、只读调研和拆票草案在当前会话中完成。需要把产物提交到仓库时，按下一条开工。
- 修改仓库文件前，先按下文的 GitHub Issues 工作流查重，复用已有 Issue 或创建新 Issue。准备开工时，为任务创建独立 worktree 和 `task/<TASK-ID>-<slug>` 分支，并在 Orca 中关联该 Issue。只改任务范围内的文件，同一任务的后续阶段复用该 worktree。
- 任务完成必须回报：完成内容、修改文件、测试/构建命令及结果、未完成事项、风险、分支与 commit。
- "代码已写"不等于完成；未实际运行的测试必须如实说明。
- 不得删除或绕过有效测试；不得引入未在任务中说明的依赖。
- 编辑器核心原则：Markdown 文件保真优先；不得破坏中文输入法 composition、光标、选区、撤销重做。
- 平台：macOS 14+，App Sandbox；不访问网络（AI 模块除外，且须与编辑器解耦）。
- 统一入口：`make setup` / `make lint` / `make test` / `make run`。

## Agent skills

### Issue tracker

读取任务、整理规格或创建 issue 时，使用 [GitHub Issues 工作流](docs/agents/issue-tracker.md)。

### Triage labels

分诊时按[标签映射](docs/agents/triage-labels.md)处理 issue。

### Domain docs

梳理需求或核对设计时，按[领域文档指引](docs/agents/domain.md)阅读单一领域的词汇表与 ADR。
