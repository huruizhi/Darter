# Issue tracker

Darter 的需求、规格和任务记录在 GitHub Issues。使用 gh CLI，目标仓库为 huruizhi/Darter。

## 常用操作

- 首次写入前，用 `gh repo view huruizhi/Darter --json nameWithOwner,hasIssuesEnabled,viewerPermission` 核对目标。
- 查询现有任务用 `gh issue list --repo huruizhi/Darter --state all --search '<关键词>'`，查看详情用 `gh issue view <编号> --repo huruizhi/Darter --json number,title,body,labels,comments`。
- 发布需求、规格或任务用 `gh issue create --repo huruizhi/Darter --title '<标题>' --body-file <正文文件>`。先检查同类 issue。创建后读回编号、标题和正文。
- 分诊时，根据[标签映射](triage-labels.md)添加或移除标签。关闭 issue 前，留下原因或证据。
- 拆分规格时，使用 GitHub 子 issue 和原生依赖。无法使用子 issue 时，在子任务正文首行写 `Part of #<父任务>`。无法使用原生依赖时，在正文写 `Blocked by: #<编号>`。所有阻塞项关闭后，任务才可开始。

## 分诊入口

PRs as a request surface: no.

收到用于分诊的编号时，用 issue 或 PR 的详情命令核对其类型。发布到 issue tracker 时，创建 GitHub issue。
