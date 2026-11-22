# 语雀桌面版编辑器架构报告

分析日期：2026-11-17。目标：本机语雀桌面版 4.2.5，Bundle ID `com.yuque.app`。

## 摘要

**关键结论：语雀桌面主窗口不是固定运行安装包内的完整编辑器，而是加载线上页面；桌面宿主、线上正文编辑器、包内代码编辑组件必须分别分析。**

- **已确认**：主窗口使用 Electron，并通过 `loadURL` 打开上次页面或线上 dashboard；Web 侧还存在独立的版本更新检查。
- **已确认**：包内提供 Lake CodeMirror 7.1.3 适配资源，内部使用统一文本文档、选区、事务、可重配置扩展和历史状态。数字 7.1.3 是该资源的版本声明，不据此推定上游 CodeMirror 的版本号。
- **已确认**：包内能直接追踪的 CodeMirror 使用点是配置编辑页。不能由此声称当前线上正文中的每个代码块必然创建同一组件实例。
- **已确认**：宿主提供剪贴板、IPC、SQLCipher/SQLite、notes 草稿模型与网络代理等能力。
- **未恢复**：线上正文工具栏注册表、富文本完整 schema、代码卡片外层模型、Markdown 导入主链及协同算法。这些不能用通用编辑器知识冒充语雀实现。

因此，本报告完整覆盖架构问题及其证据状态，但**不声称已经完整逆向线上编辑器**。此前仅根据包内 Lake/CodeMirror 资源作出的技术栈初判，应以本报告更严格的调用链边界为准。

## 1. 报告范围与证据标准

本报告研究“编辑栏”背后的系统：桌面宿主、Web 页面、正文编辑内核、工具栏与选区、代码块、导入、保存和协作边界。它不是对当前语雀线上版本的官方架构说明，也不是运行时验收报告。

本轮仅静态读取安装包并提取相关代码，没有启动语雀，没有登录或请求其接口，没有读取语雀用户数据库，没有创建、编辑或保存语雀文档。

证据分为三类：

- **已确认（静态）**：在选定安装包中找到具体实现或明确调用关系；不等于证明当前运行时执行了该分支。
- **推断**：由已确认的接口关系得到的架构解释，不能替代缺失实现。
- **未知 / 未验证**：当前材料不足，或需要实际运行、网络记录、服务端实现才能证明。

安装包入口为 [app.asar](file:///Applications/语雀.app/Contents/Resources/app.asar)，SHA-256 为 `3b34dc5a07e5cc4e86c5f1e3544b0cd5b6628a1e2372af947d948c49446bc113`。提取的原始入口和相关资源保留在 [静态证据目录](file:///private/tmp/yuque-editor-analysis-qi2wrpnc)。该目录位于临时存储，系统清理后链接可能失效；复核时应使用同一摘要的安装包重新提取。

### 完整性限制

REA 检测到多个 `app.asar.unpacked` 原生文件的实际摘要与 ASAR 声明不符，涉及原生依赖。分析采用 `record-and-continue` 记录实际字节，只做静态读取。签名、裁剪等打包步骤可能造成此类差异，但本轮未查明原因，既不能据此认定恶意修改，也不能把安装包称为已通过完整性认证。

REA 初始安装包分析证据：`ev_aa437e84f1a24e8c9c3fed69984b5d474b5a955fd84a2bd7a104cbbecf5fd4a0`。

宿主精选模块分析证据：`ev_5dd88e130c3ea0be4d15224f55ed587b543e01a3967b07fd42d42d0264354e23`。该分析解析了 8 个原始 JavaScript 文件，无解析失败，但并未覆盖全部应用或证明动态 IPC 名称的运行时绑定。

下文 `.formatted.js` 是将安装包原始 JavaScript 用 esbuild 仅做语法解析和格式化得到的阅读副本，不是语雀原始开发源码；格式化过程没有执行目标代码。行号指向该阅读副本。

## 2. 已确认的总体分层

```text
语雀 Electron 桌面宿主
├─ 窗口、菜单、系统剪贴板、主题与快捷键能力
├─ preload / contextBridge
│  ├─ _desktopAppData / _desktopAppConfig
│  ├─ _electron_bridge
│  └─ YuqueDesktopJSBridge
├─ 主窗口 → 线上页面 / 上次访问地址
│  └─ 当前正文编辑器与工具栏：线上实现本轮未获取
├─ 本地 React 页面（设置、恢复等）
│  └─ Lake CodeMirror 适配资源 → 已找到配置编辑页调用
└─ 主进程服务
   ├─ Service → Leoric → SQLCipher / SQLite
   └─ Proxy → HTTP 请求
```

这些层不能混为一谈：

1. Electron 是桌面应用宿主，不是正文编辑算法。
2. React 是页面 UI 层，不等于编辑器文档模型。
3. CodeMirror 是代码编辑相关组件，不能由它的存在推导整个富文本编辑器就是 CodeMirror。
4. 有本地数据库和 HTTP 代理，不等于已证明编辑器的自动保存及多人协同协议。

## 3. 桌面宿主与 Web 页面入口

### 3.1 真正的主窗口入口

[windows/main.formatted.js:9](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/app/main/windows/main.formatted.js#L9) 创建主窗口并配置 `online-preload.js`。

[117–122 行](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/app/main/windows/main.formatted.js#L117) 的 `entry()` 读取 `latest_url`，在需要默认地址时使用配置中的 host 加 `/dashboard`，最后执行 `loadURL`。这个入口没有把本地 `index.html` 固定为完整正文编辑页。

**重要影响**：桌面应用 4.2.5 只能标识宿主版本，不能单独标识你今天打开的线上编辑器版本。线上页面加载了什么代码，必须另行采集实际资源或运行时证据。

### 3.2 本地页面加载

[renderer/index.html:7–14](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/build/renderer/index.html#L7) 显式加载主题 CSS、上传 SDK、Lake CodeMirror 资源、React 16.13.1 和 React DOM 16.13.1。

[renderer/index.html:46–52](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/build/renderer/index.html#L46) 通过 `_loadJS()` 加载 `app.js`，页面根容器为 `#app`。

由此可以确认：桌面页面不是用 AppKit 原生文本控件绘制全部正文，而是存在实际的 Web 渲染入口。但仅凭这个入口，不能确定每一种文档最终使用哪个编辑器版本。

### 3.2 主题同步

[renderer/index.html:24–39](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/build/renderer/index.html#L24) 从桌面配置读取颜色主题，切换 HTML 属性并调用 `yuqueThemeManager.switch`。随后在 [58–63 行](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/build/renderer/index.html#L58) 监听主进程的主题变更事件。

这是“宿主状态 → Web 页面主题”的桥接，不是编辑器文档内容的一部分。

### 3.3 在线窗口

[online-window-manager.formatted.js:13–33](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/core/online-window-manager.formatted.js#L13) 对本地目标转换资源 URL，对其他目标加载传入 URL，并创建带 preload 的 Electron 窗口。

该窗口配置明确包含 `contextIsolation: true`、`webSecurity: true`、`webviewTag: true`，`nodeIntegration` 取决于开发环境。配置值只证明静态声明，不构成完整的桌面安全审计。

## 4. 宿主桥接与职责边界

### 4.1 桌面配置进入渲染器

[base-preload.formatted.js:137–156](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/windows/base-preload.formatted.js#L137) 的 `invokeGlobalConfig`：

1. 通过 `ipcRenderer.sendSync` 获取全局配置。
2. 将 `_desktopAppData`、`_desktopAppConfig` 和常量暴露到页面。
3. 暴露 `_electron_bridge`，包含 IPC、剪贴板、shell 和缩放能力。
4. 暴露 `YuqueDesktopJSBridge`。

这解释了为什么编辑页面能使用桌面剪贴板、窗口、查找和缩放能力，而不需要把这些操作实现为正文节点。

### 4.2 桥接分发

[js-bridge.formatted.js:94–101](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/windows/js-bridge.formatted.js#L94) 使用函数表按消息名称分发。

其中 [90–92 行](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/windows/js-bridge.formatted.js#L90) 的 `sqlQuery` 调用主进程服务代理；[51–59 行](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/windows/js-bridge.formatted.js#L51) 提供 IPC invoke/send 的桥接。

### 4.3 编辑区事件不由宿主一律接管

[base-preload.formatted.js:11–35](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/windows/base-preload.formatted.js#L11) 将 `.ne-editor`、`.ne-viewer`、`#commonEditPage` 识别为编辑/阅读区域，在普通链接处理分支中避开这些区域。

**已确认的设计意图**：宿主知道正文组件有自己的交互处理，不能把页面所有点击都当作普通网页导航。这并不直接证明正文内部如何处理选区或链接弹层。

## 5. 本地存储：能证明什么，不能证明什么

### 5.1 SQLCipher / SQLite 与模型层

[database.formatted.js:2–13](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/config/database.formatted.js#L2) 声明：

- 数据目录取 Electron `userData`。
- 方言为 SQLite，客户端为 `@journeyapps/sqlcipher`。
- 连接数配置为 1。
- SQL 日志对正文等字段做隐藏，并避开记录 `pragma key`。

[model/index.formatted.js:16–42](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/model/index.formatted.js#L16) 包含设置密钥、检查 `sqlite_master` 和同步模型的代码路径。

[64–77 行](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/model/index.formatted.js#L64) 创建 Leoric Realm、用户/笔记/组织模型，并为会话元数据创建单独模型入口。

**边界**：这证明存在加密 SQLite 配置与模型实现；本轮没有打开实际数据库，因此不能证明当前账户所有数据都已落盘，也未验证密钥管理强度、故障恢复或实际数据库状态。

### 5.2 notes 分支

[model/note.formatted.js:2–7](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/model/note.formatted.js#L2) 的 `notes` 模型包含：

```text
id
format
body_draft_asl
organization_id
tags
created_at / updated_at
```

`body_draft_asl` 是已观察到的字段名；这里没有完整的 ASL 语法定义，不能仅凭字段名宣布它就是 Markdown、Delta 或某个已知编辑器的 JSON schema。

[service/note.formatted.js:4–18](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/service/note.formatted.js#L4) 的路径为：

```text
updateLatest(payload)
  → getLatest()：按 organization_id 找记录，缺失则创建
  → record.update(payload)
  → getLatest()
```

这是 `notes` 分支的保存实现，不应推广为所有知识库文档的完整保存模型。

### 5.3 版本表

[doc-version migration:2–5](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/migrations/20200204190615-add-doc-version-table.formatted.js#L2) 包含 `doc_versions` 建表迁移，字段有 `doc_id`、`title`、`slug`、`format`、`content_html`、`content` 和时间戳。

这证明安装包带有该迁移定义；不能据此确定当前版本何时创建历史记录、保留多少份、如何恢复，或该表是否在当前用户库中实际存在。

## 6. 服务调用与网络边界

### 6.1 本地服务路由

[ipc/proxy.formatted.js:2–12](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/ipc/proxy.formatted.js#L2) 创建调用上下文，以传入的服务名、方法名和参数调用本地 service。

[service/factory.formatted.js:16–31](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/service/factory.formatted.js#L16) 初始化 SQLite 连接，经过 SQL 扫描后执行查询。这里记录的是代码路径，没有执行任何 SQL。

### 6.2 HTTP 代理路由

[ipc/proxy.formatted.js:13–25](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/ipc/proxy.formatted.js#L13) 将网络调用路由到 `proxy[name][method + "Raw"]`。

[proxy/note.formatted.js:4–14](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/proxy/note.formatted.js#L4) 有 notes 创建、列表、单条读取和状态查询接口定义。

[proxy/factory.formatted.js:7–18](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/proxy/factory.formatted.js#L7) 构造 API 目标并调用 HTTP 客户端，处理响应或错误；[20–29 行](file:///private/tmp/yuque-editor-analysis-qi2wrpnc/host-evidence/app/main/proxy/factory.formatted.js#L20) 包含登录过期分支。

因此可以确认本地 service 与远端 proxy 是不同入口；**不能**把它们自动连成“每次输入立即先存本地再同步远端”的流水线，本轮尚无这样的完整调用证据。

### 6.3 协作与自动保存的未验证项

以下问题不能由数据库字段、HTTP 代理或事件名称单独回答：

- 自动保存使用何种节流/防抖间隔。
- 本地写入与远端确认的先后顺序。
- 多人协同使用 OT、CRDT 还是其他协议。
- 操作是否以整个文档、块、字符或增量消息传输。
- 离线队列、幂等键、服务端版本校验和冲突解决策略。
- 撤销是否仅作用于本地输入，如何与远端操作变换。

这些项目在本报告中保持未知，不能用常见编辑器架构补齐。
