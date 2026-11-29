# 品牌切换后续补正：历史 Release 只读兼容、侧栏中文提示与协议文档同步（INK-FIX-222）

基于 PR #106（`b984739`）合入后的双轴独立代码审查（Standards + Spec）与 `/retro` 环境复盘结果，在独立分支 `task/INK-FIX-222-darter-lookup-compat` 上通过 TDD 实施补正。

## 完成内容与修改文件

1. **修复线上 `v0.1.0-beta.2` 只读更新检查兼容（P1）**：
   - 固化线上真实发布的 `v0.1.0-beta.2` 清单字节至 `tests/InkoraTests/Fixtures/beta2-public-provenance.json`。
   - 更新 `app/Sources/ReleaseLookup.swift`：严格接受 `("darter.release.v1", "com.huruizhi.Darter")` 与历史已公开的 `("inkora.release.v1", "com.huruizhi.Inkora")` 成对组合，同时对交叉错配的 `(schema, bundleIdentifier)` 继续 fail-closed 拒绝。
   - 更新 `tests/InkoraTests/ReleaseLookupTests.swift`：覆盖当前线上仅存 `beta.2 + beta.1`、未来 `Darter` 新版与历史 `beta.2 + beta.1` 并存、以及错配 `(schema, bundleIdentifier)` 拒绝三类场景。
2. **补齐前端侧栏遗漏中文品牌文案**：
   - 更新 `editor/src/document-analysis-panel.ts` 与 `editor/src/sidebar-connection.ts` 中遗漏的 2 处 `"请在Inkora应用中..."` 提示为 `Darter`，并在 `document-analysis-panel.test.ts`、`sidebar-connection.test.ts` 新增红绿回归测试。
3. **同步跨层协议契约文档与 `.gitignore` 护栏**：
   - 更新 `docs/bridge-protocol.md` 中的 `window.darter`、`darterSidebar` 与 `darter-asset://resource/<uuid>` 描述，与 `ADR-0003` 及代码实现保持一致。
   - 收紧 `.gitignore` 中的 `.tools` 与 `node_modules` 忽略规则（去掉末尾 `/`），使多 worktree 下的同名符号链接同样被 Git 忽略，防止误提交。

## 实际验证

- **RED 验证**：先运行 `vitest run src/sidebar-connection.test.ts src/document-analysis-panel.test.ts` 与 `xcodebuild ... -only-testing:InkoraTests/ReleaseLookupTests test`，3 项新增断言均按预期失败。
- **GREEN 与回归验证**：
  - `make lint`：通过（`swift-format` strict + `tsc --noEmit` 零报错）。
  - `make test-editor`：通过。
  - `xcodebuild ... -only-testing:InkoraTests/ReleaseLookupTests test`：通过。
  - `make test-ci && make test-update-manifest`：通过。
