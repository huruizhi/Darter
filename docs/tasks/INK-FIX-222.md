# 品牌切换后的更新检查与侧栏补正（INK-FIX-222）

## 更新检查

PR #110 已在主分支加入公开 Beta 1 和 Beta 2 的兼容。查找器要求历史清单的字节命中固定 SHA-256，并核对预发行标记、官方仓库路径和 ZIP、DMG 资产身份。带 schema 的现代清单仍须使用 `darter.release.v1` 和 `com.huruizhi.Darter`。本次整合直接采用主分支的查找器及历史夹具，并在 `ReleaseLookupTests.swift` 加入两种 schema 和 Bundle ID 交叉错配的拒绝断言。[PR #110](https://github.com/huruizhi/Darter/pull/110)

重新下载公开 Beta 2 的 `PROVENANCE.json`，用 `cmp` 确认仓库夹具逐字节一致，SHA-256 为 `b4ae72712e3ba9414072f7e9f82a7ba5064cca8645a5ffa83e7c001ab07c806b`。将公开发行列表与 Beta 1、2、3 的清单交给离线回放中的 `ReleaseLookup.latest(channel: .beta)`，结果为 Beta 3 build 18。[Beta 2 发行页](https://github.com/huruizhi/Darter/releases/tag/v0.1.0-beta.2)

## 侧栏、协议与忽略规则

- 原生通道断开时，`SidebarConnection` 提示在 Darter 应用中使用文件夹侧栏。无原生文件夹操作回调时，`DocumentAnalysisPanel` 提示在 Darter 应用中打开侧栏文件夹。
- 协议文档使用当前的 `window.darter`、`darterSidebar` 和 `darter-asset://` 标识。[Bridge 协议](../bridge-protocol.md)
- `git check-ignore -v` 已验证普通目录和指向目录的软链接都命中 `.tools`、`node_modules` 的对应规则，共四个路径。

## 本地验证

- 分别用 `.tools/node_modules/.bin/pnpm --dir editor exec vitest run` 运行 `src/sidebar-connection.test.ts` 和 `src/document-analysis-panel.test.ts`。在主分支代码上，两条新增断言都收到旧的 Inkora 提示并失败。修正文案后，两个文件共 25 个测试通过。
- macOS 27.2、Xcode 27.2 上，`make setup`、`make lint` 和 `make test-non-ui` 通过。编辑器 1136 项、TypeScript Bridge 16 项、原生 Bridge 16 项、原生套件 286 项通过，CI 脚本检查通过。原生套件包含 12 个更新检查用例，按默认配置跳过了 9 项性能基准。
- `make release-bundle-check` 通过，Release Bundle 的离线编辑器资源检查通过。桌面 UI 未验证。
