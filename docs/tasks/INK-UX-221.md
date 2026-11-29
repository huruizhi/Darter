# 品牌重塑与 Darter 图标及协议切换（INK-UX-221）

用户选定新品牌名 **`Darter`**、图标方案 **C（碧溪飞梭 Streamline Emerald）** 与 **档位 2** 迁移边界，在独立分支 `task/INK-UX-221-darter-rebrand` 上实施。

## 完成内容与修改文件

1. **应用图标重绘**：
   - 重写 `design/icon/render-icon.swift`：采用翡翠深青对角渐变底（`#0F6375` → `#0A4250` → `#062630`）、沿 `x + y = 1024` 严格对称的纯白流线飞梭钢笔尖与双折面立体阴影、落笔点外侧青蓝水波涟漪弧、裁切至笔尖顶点的深青笔缝以及翠鸟暖琥珀圆孔（`#FB923C` → `#EA580C`）。
   - 重新生成 `app/Resources/Assets.xcassets/AppIcon.appiconset/` 下 10 张全尺寸 PNG（`16x16` 至 `512x512@2x`）。
2. **产品标识、Bundle ID 与发布链路切换（档位 2）**：
   - `project.yml`、`Makefile`：`PRODUCT_NAME` 切换为 `Darter`（构建产物 `Darter.app`，可执行文件 `Contents/MacOS/Darter`），默认 Bundle ID 切换为 `com.huruizhi.Darter`，UI 测试 Bundle ID 切换为 `com.huruizhi.Darter.UITesting`。
   - `app/Sources/AppDelegate.swift`、`DocumentTerminationReview.swift`、`InkoraDocument.swift`、`EditorBridge.swift`、`EditorViewController.swift`、`RecoveryCoordinator.swift`、`AGENTS.md`、`README.md`、`GLOSSARY.md`、`editor/index.html`、`editor/package.json`、`editor/vite.config.ts`、`editor/public/THIRD_PARTY_NOTICES.txt`、`editor/scripts/prepare-renderers.mjs`：菜单栏、弹窗提示、HTML 标题与许可证抬头统一改为 `Darter`。
   - `scripts/release/release.sh`、`scripts/release/metadata.py`、`scripts/updates/manifest.py`、`scripts/updates/staging.py`、`scripts/ci/run-and-capture.sh`、`scripts/perf/extract-launch-memory.mjs`、`app/Sources/ReleaseLookup.swift`、`app/Sources/UpdatePolicy.swift`、`app/Sources/RecoveryStore.swift`、`app/Sources/BridgeDiagnostics.swift`：切换 `Darter.app` / `Darter.zip` / `Darter.dmg`、`com.huruizhi.Darter`、清单 schema `darter.release.v1`、更新偏好键 `DarterUpdates*`、恢复目录 `Darter/Recovery` 与 OSLog subsystem；同时在 `ReleaseLookup.swift` 保留 `v0.1.0-beta.1` 历史 SHA256 与旧版 `checks` 的只读兼容。
3. **内部自定义协议、消息通道与前端存储键切换**：
   - URL Scheme：`darter-editor://`（`EditorResourceSchemeHandler.swift`、`editor/index.html`）、`darter-asset://`（`DocumentAssetBroker.swift`、`BridgeProtocol.swift`、`editor/src/bridge.ts`、`editor/src/image-view.ts`）、`darter-draft://` 与 `.darter-image-staging-`（`LocalImageStore.swift`、`LocalImageMigration.swift`、`EditorViewController.swift`）。
   - WKWebView 跨层通道：`window.darter` / `messageHandlers.darter` 与 `window.darterSidebar` / `messageHandlers.darterSidebar`（`EditorBridge.swift`、`EditorViewController.swift`、`SidebarWorkspaceBridge.swift`、`WindowTitlebarDragSurface.swift`、`editor/src/main.ts`）。
   - 本地代码行号偏好键：`darter.code.line-numbers.v1`（`editor/src/code-view-preferences.ts`）。
   - 同步更新 `editor/src/*.test.ts`、`tests/InkoraTests/*`、`tests/InkoraUITests/*`、`tests/ci/*`、`tests/updates/*` 中的协议、Bundle ID 与产物路径断言。

## 实际验证

- `make lint`：通过（`swift-format` strict + `tsc --noEmit` 零报错）。
- `make test-editor`：通过（58 个测试文件，**1116/1116** 用例通过）。
- `make test-bridge`：通过（前端 `src/bridge.test.ts` **16/16** 通过；原生 `BridgeProtocolTests` **16/16** 通过）。
- `make test-native`：通过（`InkoraTests` 共 **282** 项通过、9 项按环境默认跳过、0 失败，含真实无界面 `WKWebView` 加载与 `Darter.app` Bundle 元数据断言）。
- `zsh tests/InkoraTests/SidebarHostless.sh`：通过（**22/22** 通过）。
- `make test-ci` 与 `make test-update-manifest`：通过（`entrypoint-smoke.sh`、`release-smoke.sh`、`release-scheme-smoke.py` 2/2、`ui-lock-smoke.sh`、`compare-baseline.test.mjs`、`test_manifest.py` 5/5 全部通过）。
- `make release-bundle-check`：通过（Release 配置编译生成 `Darter.app`，离线资源、CSP `script-src darter-editor://app` 与签名 entitlements 校验通过）。

## 未完成事项与风险

- **未运行的桌面 UI 测试**：遵循仓库规则（Agent 在本地不运行接管桌面的 UI 目标），`make test-ui`、`make test-document-open-ui` 与依赖官方 `SPARKLE_BIN` 二进制的 `OfficialToolTests` 未在本轮实跑。
- **沙盒与偏好全新命名空间**：Bundle ID 切换至 `com.huruizhi.Darter`、恢复目录切换至 `Darter/Recovery`、偏好键切换至 `DarterUpdates*` / `darter.code.line-numbers.v1` 后，旧版 `com.huruizhi.Inkora` 本机沙盒容器中的最近打开记录、未决恢复草稿与偏好不会自动迁移。
- **远端仓库路径与内部类型名**：GitHub 仓库 URL 仍指向现存公开仓库 `huruizhi/Inkora`（待后续若在 GitHub 侧改名再同步更新 `SUFeedURL`、`ReleaseLookup.endpoint` 与 `manifest.py`）；Swift / TypeScript 内部类型名（如 `InkoraDocument`、`inkoraSchema`）及 `docs/` 下的架构专题旧文档未做全量标识符重构。
