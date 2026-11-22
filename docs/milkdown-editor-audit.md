# Milkdown 编辑器自研实现审计

日期：2026-11-14 ｜ 范围：`milkdown-web` 5 模块 1639 行自研代码 + 依赖清单
方法：逐模块对照 Milkdown 7.23.0 官方插件清单（npm 实证）与 ProseMirror 生态；结合近期选区渲染 bug 群（黑块/两种蓝/白缺口/突出块）的架构归因。

## 一、依赖面

在用（4）：`@milkdown/core` `utils` `prose` `plugin-history`
未用（生态存在、版本匹配 7.23.0）：`preset-commonmark` `preset-gfm` `plugin-block` `plugin-indent` `plugin-clipboard` `plugin-slash` `plugin-listener`、prosemirror 的 `dropcursor` 等

## 二、模块盘点

| 模块 | 行数 | 职责 | 生态对照 | 判定 |
|---|---|---|---|---|
| schema.js | 228 | 扁平块模型（wf_block: kind+indentLevel）、序列化缓存、DOM↔扁平偏移映射 | preset-commonmark（树状 markdown 模型） | **保留**（产品核心，见决策记录） |
| transactions.js | 60 | HostHistoryStep（宿主事务进撤销栈）、宿主差量同步（按块 id 的前缀/后缀对齐） | 无对应插件 | **保留**（双向同步核心资产） |
| drag.js | 50 | 块拖拽 dropTarget/moveBlock（携带选区、结构共享） | prosemirror-dropcursor 只画指示线；@milkdown/plugin-block 假定标准 NodeView | **保留** |
| ime.js | 18 | WebKit IME 回车时序判据（keyCode 229 / compositionend 竞态） | 无对应 | **保留** |
| editor.js | 1283 | 12 条 markdown 输入规则、块把手/编号回写、自绘选区层、语法高亮缓存、ghost 续写、行内日期、复制粘贴、键位、工具条 | plugin-block / plugin-indent / plugin-clipboard / preset-gfm input rules / plugin-transform | **混合**（见路线图） |

## 三、近期 bug 群的架构归因

选区渲染四个问题（失焦黑块、容器+行内两色、marker 白缺口、选区盒突出）同根：**扁平块模型要求列表 marker/把手是自绘 DOM 元素**（树状列表的 `::marker` 由浏览器原生处理，不参与选区绘制），这些元素与 WebKit 原生选区绘制的几何互相纠缠。CSS 逐条堵不住，最终修复 = 原生选区全透明 + 自绘高亮层（`selection-layer.js` + `#wf-selection-layer`），即 ProseMirror 社区的 drawSelection 标准模式。

## 四、路线图

P0（已完成）：选区层插件化——几何计算抽成 `selection-layer.js` 纯模块，8 个单测锁死行为（左缘钳制、间隙补条、行带归并、突出对齐），任何后续改动先过回归网。

P1（已完成 2026-11-14）：**输入规则表插件化 + 测试矩阵**。12 条输入规则从 editor.js 闭包抽成 `input-rules.js` 纯模块（模式表 + 抑制谓词 + 连字保护），editor.js 只保留 view 装配；10 个单测锁死规则矩阵（标题 1-6 级、列表三兄弟、divider 行尾约束、连字保护、代码块抑制、** 先于 * 的顺序）。连字保护的触发字符比对从脆弱的 `pattern.source[1]` 改为运行时 `match[0][0]`（`~` 开头的正则 source[1] 是分组括号）。编号断点（listNumbers）发现已有覆盖，未重复建设。

P2（已完成 2026-11-14）：**剪贴板插件评估（源码实证，结论：保留自研）**。下载 `@milkdown/plugin-clipboard@7.23.0` 源码逐行核对，两处硬编码假设与本项目架构直接冲突：① VSCode 粘贴路径 `getNodeFromSchema('code_block', schema)`——本项目 schema 无 `code_block` 节点（代码块是 `wf_block` kind='code'）；② 依赖 `parserCtx`/`serializerCtx`（@milkdown/preset-commonmark 的 remark 管线）——本项目未安装该管线。另 HTML 表格修正 transform 均假定标准 GFM 节点。自研 copy/paste 走 wire 文档模型 + 宿主侧 markdown 转换，是扁平架构下的必要实现。

P3（跟踪）：Milkdown 7.x 小版本升级窗口；prosemirror-view 选区绘制的上游改进（若官方修了块间隙绘制，可回退高亮层简化代码）。

## 五、明确不建议

- **换 preset-commonmark/gfm 树状模型**：放弃扁平缩进 + 缩进携带子项 + 块拖拽语义 = 放弃产品核心交互（Notion 式块编辑）。
- **用 plugin-block 替换自研把手**：它与编号回写、缩进子树联动、拖拽选区携带深度耦合，替换是纯风险无收益。
- **为选区绘制换编辑器框架**：自绘高亮层已是社区标准模式，框架差异（Tiptap 同为 ProseMirror）不改变任何绘制行为。
