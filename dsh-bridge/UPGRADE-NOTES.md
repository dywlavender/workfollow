# WorkFollow × DSH Bridge 变动与资料迁移说明

> 本文档面向**已有旧版部署的升级迁移**，可直接交给管理员或 AI 助手对照执行：完成目录整理、资料移动、配置文件填写、定时任务更新与上线验收。

---

## 0.1.27 评审台账页面优化

每次评审、问题台账和统计分析分为三个页签。使用同版本 WorkFollow 与 DSH 桥接更新包。数据库迁移沿用 0.1.26 的 `0038`。

## 0.1.26 评审台账与采纳率

先更新 WorkFollow。Windows 代码更新包覆盖原安装目录后，运行 `deploy/windows/start.bat`。后端停机时，启动脚本会先运行 Alembic，迁移 `0038` 创建评审台账的四张表。升级成功后，再覆盖并重启 DSH 桥接。保留原有运行依赖、配置和会话目录。

从 WorkFollow 左侧「评审」进入台账。新版桥接可用 `wf_record_review` 提交对话评审，定时巡检可随团队报告提交结构化缺陷和待确认项。历史报告可继续在团队知识库中查看。详细操作见 WorkFollow 更新包中的 `docs/review-ledger.md`。

## 0.1.25 聊天附件、管理员工具与定时评审

停止 DSH 服务，应用代码更新包后用原启动脚本重启。保留现有配置、会话和状态目录，无需数据库迁移。

- 普通成员可读取、检索自己上传的文件和图片。旧附件登记缺失时，桥接可从当前会话或本人的父会话中核对用户消息。长搜索结果可在原会话分段读取。
- 管理员新建、复用空白会话或分叉后，首轮即可使用已挂载的管理员工具。成员权限与会话隔离规则保留。
- 管理员在聊天中创建或修改巡检、使用审计和知识评估任务时，默认的新会话目标改为每次独立运行，使用 `workfollow-code-review`。已有任务不会批量改写。请在「助手管理 → 定时任务」检查旧任务的会话模式，并为多分支代码评审填写 `SITA, SITB`，分别核对两个分支的运行记录。

## 0.1.24 智能体团队协作与定时任务

同时更新 WorkFollow 前后端和 DSH 桥接，确认包含 `workfollow-task-control.mjs` 和新版 `workfollow-dsh.patch.yml`，使用原启动脚本重新启动桥接。无需数据库迁移，保留现有配置、会话和状态目录。首次更新后检查管理员会话的协作开关和「助手管理」中的成员总开关。定时评审请使用每次新建独立会话，先在测试团队中验证发布和通知策略。详见 [协作开关与定时任务管理](README.md#协作开关与定时任务管理)。

## 0.1.23 诊断升级

同步更新桥接和知识底座的 `knowledge-log-analysis`。日志改用 SSH 远端检索，旧快照和导出凭条参数停用。数据库只支持 Oracle 19c 和 OceanBase Oracle。旧 Oracle TLS 配置请显式填写 `protocol` 为 `tcps`。本次不会自动改写私有配置。

用桥接配置 `diagnostics.python_bin` 对应的解释器安装所需驱动。Windows 示例使用 `py`。

```powershell
py -m pip install paramiko oracledb
py -m pip install PyMySQL
```

OceanBase Oracle 默认先用 `pymysql_ob`。请用只读账号验证租户兼容性。若不兼容，显式改为 `"driver": "jaydebeapi"`，运行 `py -m pip install JayDeBeApi JPype1`，安装 JDK、配置 `JAVA_HOME` 并将官方驱动放到 `jdbc_jar` 指向的位置。Linux 日志机需具备 GNU find、grep、zgrep、gzip、sed、tail。正式环境建议配置 `known_hosts_file` 并开启 `strict_host_key_checking`。Oracle TCP 是明文连接，需加密时用 `protocol` 设为 `tcps` 并核对证书和端口。

## 0.1.22 升级要点

需**同时更新 WorkFollow 与 DSH 桥接**（无数据库迁移，保留原有 `.env`、`bridge.json`、`.dsh-home`、`.secrets` 与自动化配置）：

1. **新增线上「知识底座效果评估」闭环（仅统计普通成员，排除 `ROOT` 管理员）**：
   - 桥接层在现有审计流中轻量补记 `tool_sequence`、`kb_docs_read`、`code_dirs_read`、`tool_errors`、`assistant_msg_ids` 与 DSH 原生点赞/点踩反馈（`messageFeedback`）；放宽单行缓冲至 `6 KiB` 并支持全字段安全裁剪，保留 `/api/...` 等正常接口路径。
   - 新增原生定时任务专用工具 `wf_collect_kb_health` 与 `wf_publish_kb_health_report`（提示词以 `【知识评估】` 开头独立运行，与使用审计、代码巡检三者互斥），自动输出命中 vs 未命中效率对照、疑似过期文档、高频盲区、僵尸文档和典型难题草案，仅投递到 `ROOT` 个人笔记「知识底座效果评估」目录。
2. **配套离线黄金题集 A/B 回归评测**：在 `知识底座/evals/` 提供 `run-eval.mjs`，支持「裸仓 vs 知识底座」和「改前 vs 改后」双模式回归验证。

## 0.1.21 升级要点

需**同时更新 WorkFollow 与 DSH 桥接**（无数据库迁移，保留原有 `.env`、`bridge.json`、`.dsh-home`、`.secrets` 与自动化配置）：

1. **新增全员对话使用审计（仅审计普通成员、管理员个人笔记专属归档）**：
   - 桥接层默认实时沉淀轻量审计流到 `DSH_HOME/workfollow-audit-logs/YYYY-MM-DD.jsonl`（默认保留 30 天，自动排除 `ROOT` 与定时巡检任务，精准脱敏密码/私钥/Bearer/JWT/API Key 且保留正常代码路径、类名与 Markdown 排版）。
   - 新增原生定时任务专用工具 `wf_collect_usage_audit` 与 `wf_publish_admin_audit_report`（提示词以 `【使用审计】` 开头独立运行），支持多轮全量覆盖与损坏行容错；报告仅写入启用中 `ROOT` 管理员个人笔记「代码助手使用审计」目录，默认 `findings_only` 发现重点关注才发站内与外部通知（点击通知直达个人笔记）。
2. **包含 0.1.20 全部修复**：系统管理员（`ROOT`）在个人对话、文件树与预览中拥有全部文件的完整读写权限，历史及新建管理员会话自动保持 `danger-full-access`；多管理员会话隔离与普通成员只读围栏不变。

## 0.1.20 升级要点

仅更新 `dsh-bridge` 桥接包即可（覆盖脚本，保留 `.dsh-home`、`bridge.json`、`.secrets` 与自动化配置，无需重启 WorkFollow）：

1. **放开系统管理员（`ROOT`）对全部文件的读取与修改权限**：
   - 系统管理员在个人对话中使用 `read` / `glob` / `grep` / `present` / `write` / `edit` / `apply_patch` / `str_replace_editor`、右侧文件树（`workspaceFiles/*`）与文件预览（`/api/file`）时，不再受 `fileFence` 路径围栏和 `rg` 私有排除规则限制，可直接读写代码仓库（含 `.git`、`.env`）及宿主机任意文件。
   - 修复管理员旧会话升级或重启后停留在 `read-only` 的问题：自动将历史及新建管理员会话切换为 `danger-full-access`（完全权限），并在 `permissionPresets` 就绪和 `session/prompt` 前兜底同步，重启不再误降级。
   - 多管理员之间的会话与附件隐私隔离保持不变，普通成员及定时巡检任务的只读围栏保持不变。

## 0.1.19 升级要点

1. 同时更新 WorkFollow 和 DSH 桥接。覆盖程序文件，保留原 `.env`、`bridge.json`、自动化配置、凭据、`state_dir` 和整个 `DSH_HOME`。沿用原来的服务账号与路径。本次没有新增数据库迁移。重启后核对桥接版本。
2. **原先只勾选代码的团队也会获得日志和查库权限。** 升级前请核对授权团队和诊断只读账号。在「代码助手 → 助手管理」勾选团队的工作区。未勾选任何环境的成员只能查看和清理已有个人文件。可按用户名或姓名诊断，查看团队、环境、目录、工作区注册和工具数。无活跃会话时显示策略允许数，诊断不创建会话或试跑模型。
3. 旧部署在 `bridge.json` 中省略或留空以下两项即可。新部署可使用独立目录，例如

   ```json
   {
     "config_dir": "D:/dsh-config",
     "user_data_dir": "D:/dsh-userdata"
   }
   ```

   两项相对路径都以 `bridge.json` 所在目录为基准。配置区默认保护该目录、状态目录和引擎目录。单独指定配置区后，诊断脚本和诊断文件的相对路径从该目录解析。请将代码和技能目录放在机密区之外。未指定诊断文件时优先读取配置区的 `.secrets/kb-env.json`，再兼容工作区的 `kb-env.json`。默认开放该文件登记的只读库。要缩小范围，可设置 `diagnostics.database_environments_by_env` 为 `{"MASTER":["sita","uat"]}`。只读执行依赖目标机的诊断脚本和只读账号。

   用户目录默认是 `DSH_HOME/user-workspaces/<用户 ID>/`。设置新路径不会自动搬迁旧文件。有存量文件时先沿用原目录，切换前应停服迁移完整用户目录。跨盘迁移可能使已有新链接失效。
4. 新报告只存一份原文，分享索引保存在 `DSH_HOME/workfollow-user-file-shares/`。持链接且登录的用户可下载，默认 7 天后过期，改写、改名、删除会使原链接失效。旧版 `user-files` 的链接按原期限继续有效。清理到期链接不会删除个人原文。
5. 使用 `[authz-deny]` 检索拒绝日志。系统管理员的 DSH 会话、文件预览和上传仍按账号隔离。保留完全权限的管理员可通过宿主机脚本使用服务账号的文件权限，若需隔离受信管理员之间的宿主机操作，应使用独立系统账号和运行实例。
6. 升级 DSH 前，在源码仓库设置 `DSH_PACKAGE_ROOT` 指向安装的 `@deepseek-ai/dsh` 目录，运行 `node --test dsh-bridge/tests/dsh-contract.test.mjs`，并使用两个测试账号复核实际会话和工作区。

## 0.1.18 升级要点

- **修复新用户未分配环境时出现点不动的「选择工作区」**：普通用户尚未获得任何团队环境授权时，WorkFollow「代码助手」页面不再加载空白 DSH 画面，而是直接展示清晰的权限引导与「刷新权限」按钮；同时桥接层对 `X-WF-Allowed-Envs` 改为忽略大小写匹配（避免 `MASTER` 与 `master` 不一致），并动态同步 `workspaceRegistry` 变更。
- **修复并加固多人并发排队**：
  - 修复 `workfollow-concurrency.mjs` 中取消/超时移除时的负索引误删隐患（`settled` 幂等保护 + `index >= 0` 校验）与队头阻塞问题，延长唤醒交接保护窗口至 5 秒，并输出结构化排队日志便于排障；
  - 将默认排队等待超时从 `120` 秒提升至 `600` 秒（管理面板可调上限提升至 `3600` 秒），避免前序长轮次分析超过 2 分钟导致先排队用户的任务超时丢失、后排队用户反而执行；
  - WorkFollow 后端 `dsh_http_proxy` 在校验权限后立即释放数据库连接，避免排队等待期间占用数据库连接池。

## 0.1.17 升级要点

仅更新 `dsh-bridge` 桥接目录即可（覆盖脚本，保留现有 `bridge.json`、`.secrets/`、`.dsh-home/`），无需重启或升级 WorkFollow 后端/前端：

- **修复聊天上传附件无法读取**：普通用户在对话输入框上传的文本/代码/图片附件会存放在 `.dsh-home/attachments/v1/` 下；现在 `fileFence` 会按 `workfollow-attachment-owners.json` 严格校验附件归属，仅放行**本人上传的单个附件文件**供 `read`/`grep`/`present`/预览使用，禁止目录列举、禁止跨用户访问他人附件或读取 `.dsh-home` 内其它敏感文件。
- 包含 `0.1.16` 全部修复：普通用户生成文件点击预览（`present` + 个人目录回退）与绝对下载链接、一键停止脚本 `stop-dsh.bat` / `stop-dsh.ps1`。

## 0.1.16 升级要点

先更新 WorkFollow 后端和前端，再更新 DSH 桥接。覆盖时保留现有配置、凭据、数据和会话目录。此版本相对 0.1.14 未新增数据库迁移。

- 桥接与 WorkFollow 分机部署时，请核对 `bridge.json` 中的 `workfollow_api_url`。已有 `automation/automation.json` 的环境也要核对其中的同名地址。WorkFollow 的 `WORKFOLLOW_NOTIFICATION_HTTP_URL` 用于外部投递，`WORKFOLLOW_SERVER_URL` 用于生成成员可访问的报告链接。
- 从个人对话要求「把本次报告发送给研发一组全体成员」即可按团队全名发送。普通成员可发送给已加入的团队，系统管理员可指定任意有效团队。请先使用测试团队验证。
- 原生巡检任务选「每次新建会话」，再到「报告通知（站内及外部）」选择通知策略。若要每次巡检都推送，请选择「每次通知全员」并保存，任务内容中保留发布报告的步骤。

## 一、相对早期版本的核心变动一览

1. **工作区与分支管理重构（核心变化）**
   - 前台推荐精简为**单个主干工作区 `MASTER`**（每个微服务只检出 1 份 `master` 放在 `MASTER/<微服务目录>` 下），**不再需要在磁盘克隆 4 套 `SITA/SITB/SITC/UAT` 工作目录**。
   - 新增 6 个受控只读 Git 分支工具（`wf_git_list_branches`、`wf_git_use_branch`、`wf_git_diff`、`wf_git_read`、`wf_git_grep`、`wf_git_tree`），普通用户和管理员均可在对话中直接指定任意开发/测试分支（如 `feature/*`、`SITA`、`UAT`）或对比两个分支；带会话级防误读 `master` 护栏，零 `checkout`、多人并发完全隔离。
2. **后台同步与夜间质量巡检升级为「单仓多分支」**
   - `automation.json` 新增 `git.fetch_all_branches: true`，每小时同步 `MASTER` 时顺带拉齐全部远端分支引用（`origin/*`），磁盘和拉取耗时大幅下降。
   - DSH 原生定时巡检工具 `wf_sync_and_diff` 与 `wf_publish_patrol_report` 新增可选参数 `branch`（如 `"SITA"`、`"UAT"`），同一份 `MASTER` 仓库按「微服务@分支」独立维护增量游标、待发队列和幂等键；默认仅发现问题时通知，也可为单条任务选择「每次通知全员」或「仅保存报告」。
3. **普通用户全面可用只读日志检索与只读查库**
   - 新增 4 个受控只读诊断工具（`wf_diag_list_log_sources`、`wf_diag_search_logs`、`wf_diag_describe_db`、`wf_diag_query_db`），不放开 `bash`/`pwsh`，直接安全调用 `knowledge-log-analysis/scripts/diagnostics.py`。
   - `kb-env.json` 与 `.kb-local` 已纳入文件围栏黑名单，模型无法直接读取原始配置文件或密码。
   - **注意**：`知识底座` 仓库中的 `knowledge-log-analysis/scripts/`（`diagnostics.py`、`runtime/log_search.py`、`runtime/database_query.py`）已补充原生 Windows 兼容，请同步更新目标机上的 Skill 目录。
4. **全员会话隐私隔离 + 追问弹框修复**
   - 所有人的对话（含多个 `ROOT` 管理员之间）严格按账号隔离，互不可见。
   - 已修复对话追问弹框（`ask_user_question`）定向路由与断线重连回放：普通用户和管理员都能正常弹出并提交本人会话的弹框，且不会泄露给他人。
5. **个人文档与分享副本**
   - 个人原文保存在 `DSH_HOME/user-workspaces/<用户 ID>/`，不再定期删除，默认每人 1024 MiB。新导出的报告原文保存在该用户的「报告」目录。
   - 分享副本仍受 `user_files_ttl_days` 约束，默认 7 天。升级前只有临时副本的报告，请在过期前下载保存。
   - 在「我的文件」中管理文档，Markdown 可以直接导入个人笔记。
6. **双并发池与实时在线状态**
   - 支持普通池（`max_concurrent`）+ 管理员专属池（`admin_reserved_concurrent`，普通池满时仅管理员可用），可在「助手管理」实时热调。
   - WorkFollow 侧边栏展示 AI 空闲/繁忙/排队状态以及当前正在对话的用户列表。
7. **Windows 运行时自动发现**
   - `start-dsh.ps1` 自动优先查找系统 npm 安装的 `@deepseek-ai/dsh@0.2.3-alpha.3`（避开单文件 `dsh.exe` 的 `koffi.node` 加载失败）。

---

## 二、标准目录规划（资料移动目标结构）

请按以下目录结构整理目标机（以 `D:/` 为例，路径请避免中文和空格）：

```text
D:/
├─ dsh-bridge/                        # 解压 WorkFollow-DSH-Bridge-<版本>.zip 到这里
│  ├─ bridge.json                     # 【需按下方填写】桥接主配置（保留原 internal_token 等）
│  ├─ start-dsh.bat / start-dsh.ps1   # 启动入口
│  ├─ .dsh-home/                      # 【升级时保留】DSH 数据、模型配置、定时任务、会话与个人文件
│  ├─ .automation-state/              # 【自动生成】同步状态、各分支评审游标、待发报告与日志
│  ├─ .secrets/                       # 【新建，权限仅运行账号可读】敏感凭据目录（严禁放进代码仓库）
│  │  ├─ git-credentials.json         # 可选：仅 git.auth_mode="askpass_file" 时需要
│  │  └─ kb-env.json                  # 可选：开启只读日志/查库时需要
│  └─ automation/
│     └─ automation.json              # 【需按下方填写】自动同步与夜间巡检配置
│
├─ kb-workspaces/
│  └─ MASTER/                         # 【唯一推荐代码工作区】各微服务主干仓库放在一级子目录
│     ├─ service-order/               # 检出 master 分支，保持干净无本地修改
│     ├─ service-pay/
│     └─ ...
│
└─ kb-skills/                         # 【统一 Skill 目录】独立于代码工作区
   ├─ knowledge-base/                 # 知识底座仓库（含 .agents/skills/ 下的通用方法论 Skill）
   └─ system-knowledge/               # 本系统专属业务知识 Skill（如 <系统>-knowledge）
```

### 旧资料怎么迁移？
- **代码仓库**：
  - 把原先 `SITA/SITB/SITC/UAT` 下的各微服务，整理成一份干净的 `MASTER/<微服务名>`（切到 `master` 分支并执行一次 `git fetch --prune`）。
  - 确认新配置验证通过后，旧的 `SITA/SITB/SITC/UAT` 重复克隆目录即可归档或删除（如暂时仍想保留多环境目录，本版本也向下兼容）。
- **私有凭据与配置**：
  - 将原散落在工作区里的 `kb-env.json`、`git-credentials.json` 统一移动到 `D:/dsh-bridge/.secrets/`（工作树之外）。
- **Skill 资料**：
  - 将 `知识底座` 仓库更新到最新版本（确保 `.agents/skills/knowledge-log-analysis/scripts/` 包含原生 Windows 适配），放到 `D:/kb-skills/knowledge-base/`。
  - 将系统业务知识 Skill 放到 `D:/kb-skills/system-knowledge/`（若已直接放在 `knowledge-base/.agents/skills/` 下，填一个路径即可）。
- **必须保留不删的目录**：
  - `D:/dsh-bridge/.dsh-home/`（保留已有模型 API Key、历史会话和 DSH 设置）。

---

## 三、配置文件填写模板

### 1. `D:/dsh-bridge/bridge.json`
由 `bridge.example.json` 复制并填写（若已有旧 `bridge.json`，保留原有 `internal_token`、`bind_host`、`public_url`、`trusted_hosts`、`allowed_client_ips`，按以下结构补全/更新）：

```json
{
  "bind_host": "127.0.0.1",
  "port": 3089,
  "public_url": "http://<WorkFollow访问IP或域名>:8123/dsh/",
  "workfollow_api_url": "http://<WorkFollow服务器IP>:8123",
  "trusted_hosts": ["<WorkFollow访问IP或域名>:8123"],
  "dsh_bin": "",
  "internal_token": "<与WorkFollow .env 中 WORKFOLLOW_DSH_INTERNAL_TOKEN 完全一致，至少32位>",
  "allowed_client_ips": ["127.0.0.1", "::1", "<WorkFollow服务器内网IP>"],
  "root_as_owner": true,
  "custom_skill_dirs": [
    "D:/kb-skills/knowledge-base/.agents/skills",
    "D:/kb-skills/system-knowledge"
  ],
  "user_files_ttl_days": 7,
  "diagnostics": {
    "enabled": true,
    "python_bin": "",
    "python_args": [],
    "script_path": "",
    "env_file": "./.secrets/kb-env.json",
    "env_files_by_env": {},
    "timeout_seconds": 60,
    "max_concurrent": 2,
    "metadata_cache_ttl_seconds": 60,
    "extra_env": {}
  },
  "limits": {
    "max_concurrent": 3,
    "admin_reserved_concurrent": 1,
    "max_per_user": 1,
    "max_queue_size": 10,
    "queue_wait_timeout_ms": 120000
  },
  "environments": {
    "MASTER": { "label": "MASTER", "path": "D:/kb-workspaces/MASTER" }
  }
}
```

关键字段说明：
- `bind_host`：**严禁填 `0.0.0.0`**；同机部署填 `127.0.0.1`，跨机部署填本机具体局域网 IP。
- `dsh_bin`：留空自动查找 npm 安装的 `@deepseek-ai/dsh@0.2.3-alpha.3`。
- `diagnostics.script_path`：留空会自动在 `custom_skill_dirs` 中查找 `knowledge-log-analysis/scripts/diagnostics.py`。
- `diagnostics.python_bin`：Windows 已把 Python 3.11+ 加入 PATH 可留空；否则填具体路径如 `"C:/Python312/python.exe"`。
- `diagnostics.max_concurrent` / `diagnostics.metadata_cache_ttl_seconds`：控制只读诊断子进程独立最大并发（默认 `2`，避免多人排障压垮日志机/只读库）与元数据查询（`wf_diag_list_log_sources` / `wf_diag_describe_db`）内存短缓存秒数（默认 `60`，修改 `kb-env.json` 时自动失效；填 `0` 关闭）。
- `diagnostics.extra_env`：可选留空 `{}`——现在SSH 密码、数据库密码、CA 和 JDBC 驱动路径都支持**直接写在 `D:/dsh-bridge/.secrets/kb-env.json` 中**（无需再拆到环境变量或 `extra_env`）。暂不启用日志/查库时可设 `"enabled": false`。

### 2. `D:/dsh-bridge/automation/automation.json`
由 `automation/automation.example.json` 复制并填写：

```json
{
  "workfollow_api_url": "http://<WorkFollow服务器IP>:8123",
  "dsh_bridge_url": "http://<本机bind_host>:3089",
  "bridge_config_path": "../bridge.json",
  "state_dir": "../.automation-state",
  "git": {
    "auth_mode": "credential_manager",
    "credentials_file": "../.secrets/git-credentials.json",
    "allow_insecure_http": true,
    "timeout_seconds": 120,
    "fetch_all_branches": true,
    "reset_hard": false
  },
  "auto_discover": {
    "enabled": true,
    "review_envs": ["MASTER"],
    "review_branches": [],
    "exclude_dirs": [".agents", ".git", "node_modules"],
    "team_ids_by_env": {}
  },
  "sync_targets": [
    {
      "id": "SKILLS",
      "env_code": null,
      "path": "D:/kb-skills/knowledge-base",
      "remote": "origin",
      "branch": "main",
      "review_enabled": false
    }
  ],
  "review": {
    "initial_lookback_hours": 24,
    "max_commits_per_run": 50,
    "max_diff_bytes": 120000,
    "ignore_globs": ["**/*.lock", "**/package-lock.json", "**/pnpm-lock.yaml", "**/*.min.js", "**/*.min.css", "**/*.map", "dist/**", "build/**"],
    "prompt_timeout_seconds": 600,
    "category_name": "每日质量巡检",
    "reviewer_user_id": "system-code-review",
    "preferred_model": ""
  }
}
```

说明：
- 若使用密码文件认证，将 `git.auth_mode` 改为 `"askpass_file"`，并在 `D:/dsh-bridge/.secrets/git-credentials.json` 填写：
  ```json
  {
    "git.example.local": {
      "username": "只读账号",
      "password": "密码或访问令牌"
    }
  }
  ```
- 若 `kb-skills/knowledge-base` 不是 Git 仓库（纯手工复制），把 `sync_targets` 设为 `[]` 即可，不影响 `auto_discover` 自动发现 `MASTER` 下的所有微服务。

### 3. `D:/dsh-bridge/.secrets/kb-env.json`（开启只读日志/查库时填写）
使用只读账号，限制文件 ACL。可用 `password_env` 替代 `password`。以下地址、密码和驱动位置均需按现场替换。

```json
{
  "system": "loan-system",
  "apps": {
    "loan-api": "loan-api"
  },
  "logs": {
    "audit_dir": ".kb-local/diagnostics",
    "sources": {
      "loan-api": {
        "uat-node1": {
          "environment": "uat",
          "host": "192.0.2.11",
          "port": 22,
          "username": "logreader",
          "password": "your_ssh_password",
          "log_dir": "/var/log/loan-api",
          "file_globs": [
            "*.log",
            "*.log.*"
          ],
          "encoding": "utf-8",
          "strict_host_key_checking": false,
          "description": "UAT 节点 1 应用日志（含按天 .gz 归档）"
        }
      }
    }
  },
  "databases": {
    "loan-uat-oracle": {
      "engine": "oracle19c",
      "app": "loan-api",
      "environment": "uat",
      "protocol": "tcp",
      "host": "192.0.2.50",
      "port": 1521,
      "service_name": "orclpdb1",
      "username": "LOAN_RO",
      "password": "your_oracle_password"
    },
    "loan-sit-ob": {
      "engine": "oceanbase_oracle",
      "app": "loan-api",
      "environment": "sita",
      "driver": "pymysql_ob",
      "host": "192.0.2.60",
      "port": 2883,
      "schema": "LOAN_APP",
      "username": "LOAN_RO@ob_oracle_tenant#ob_cluster",
      "password": "your_ob_password"
    }
  }
}
```

### 4. WorkFollow 服务器 `.env`
确认以下配置与 `bridge.json` 一致（若从旧四环境迁移到单 `MASTER`，同步更新 `WORKFOLLOW_DSH_ENVIRONMENTS`）：

```env
WORKFOLLOW_DSH_WEB_URL=http://<DSH机器IP>:3089
WORKFOLLOW_DSH_INTERNAL_TOKEN=<与bridge.json一致>
WORKFOLLOW_DSH_ENVIRONMENTS=["MASTER"]
# DSH 环境仅按团队授权，空授权不会开放任何环境。
WORKFOLLOW_SERVER_URL=http://<用户访问WorkFollow的地址>:8123
```

---

## 四、升级执行步骤

1. **停服与备份**：运行 `D:/dsh-bridge/stop-dsh.bat` 停止现有 `dsh-bridge`（会一并停止后台计划任务与端口进程；若同时升级 WorkFollow 更新包也请先停 WorkFollow）；备份原 `bridge.json`、`automation/automation.json` 和 `.dsh-home/`。
2. **覆盖新包代码**：
   - 将 `WorkFollow-DSH-Bridge-<版本>.zip` 解压覆盖到 `D:/dsh-bridge/`（不会覆盖你的 `bridge.json`、`.dsh-home/`、`.secrets/`）。
   - 同步升级 WorkFollow 后端与前端。按 `DEPLOYMENT_MANUAL.md` 解压 `WorkFollow-<版本>-*-update.*` 覆盖。启动时运行数据库迁移 0037，已有授权环境同时开放只读日志和数据库诊断。
3. **整理目录与配置文件**：按第二节移动代码、Skill 和凭据，按第三节更新 `bridge.json`、`automation/automation.json` 和 WorkFollow `.env`。
4. **启动服务（调试启动或后台常驻）**：
   - **首次调试启动**：运行 `D:/dsh-bridge/start-dsh.bat`，确认终端打印 `DSH_BIN=...`、`[workfollow-dsh-bridge] loaded v0.1.19` 且出现 `[workfollow-dsh-bridge] session isolation ready`；
   - **正式去黑窗后台常驻（推荐）**：关闭调试黑窗，在 PowerShell 中注册 Windows 后台计划任务（异常退出后每分钟自动拉起，日志输出至 `.dsh-home/bridge-service.log`，单文件达 20 MB 自动轮转保留 5 份）：
     ```powershell
     cd D:\dsh-bridge
     # 推荐（需管理员权限、开机免登录自动运行）：
     powershell -ExecutionPolicy Bypass -File .\install-dsh-task.ps1 -RunLoggedOff -StartNow
     # 或仅在当前账号登录时后台启动：
     powershell -ExecutionPolicy Bypass -File .\install-dsh-task.ps1 -StartNow
     # 查看状态 / 卸载：
     powershell -ExecutionPolicy Bypass -File .\install-dsh-task.ps1 -Status
     powershell -ExecutionPolicy Bypass -File .\install-dsh-task.ps1 -Uninstall
     ```
   - 重启 WorkFollow 服务（升级含 `0037` 数据库迁移，首次启动会自动为 `dsh_team_environment_grants` 补齐 `allow_logs` / `allow_database` 列）。
5. **更新团队授权与定时任务**：
   - 以 `ROOT` 登录 WorkFollow → 「助手 → 助手管理」，为需要使用的团队勾选环境，同时授权只读日志和数据库查询。取消代码访问也会清除该团队在此环境的两类诊断授权。空授权不开放任何环境。
   - 在 DSH「自动化任务」中配置/更新定时任务（均关联 `MASTER` 工作区，错峰执行）：
     - **每小时同步**（`0 * * * *`）：
       `调用 wf_sync_and_diff，参数 env_code="MASTER"、sync_only=true。简短汇总同步、变更和失败的仓库。`
     - **每晚增量评审**（如 `SITA` 设 `15 22 * * *`，`UAT` 设 `35 22 * * *`，将提示词中的 `SITA` 替换为对应分支名）：
       见 [automation/README.md](automation/README.md) 的标准四步提示词模板（明确传 `env_code="MASTER"` 与 `branch="SITA"`）。

---

## 五、升级后快速验收清单

- [ ] **启动健康与版本确认**：日志中出现 `[workfollow-dsh-bridge] loaded v0.1.19` 与 `session isolation ready`，WorkFollow 左侧边栏显示「AI 有空位」；若使用 `install-dsh-task.ps1 -StartNow`，关闭命令行后服务仍持续在线且日志自动轮转；
- [ ] **入口与管理员设置页**：普通用户可见「新会话」按钮（无设置/添加工作区）；`ROOT` 管理员同时可见「新会话」「添加工作区」「自动化任务」与「设置 → 模型」，打开模型配置页不再报 `llm/listConfigurableProviders` 拒绝；
- [ ] **追问弹框**：普通用户与管理员发起含歧义提问触发 `ask_user_question` 时，本人页面正常弹出交互卡片并可提交答案，且他人收不到；
- [ ] **指定分支问答**：普通用户提问「查看 `<服务>` 的 `SITA`（或某 `feature/*`）分支相对 `master` 的改动」，能正常调用 `wf_git_*` 返回差异且不改动磁盘 `master`；
- [ ] **个人文件与笔记闭环**：普通用户要求「保存为 `测试报告.md`」，在页面右上角「我的文件」抽屉中可搜索、下载、生成 7 天分享链接、重命名/删除以及一键导入 WorkFollow 个人笔记；另一用户直接访问该会话文件或对话历史均不可见；
- [ ] **只读日志与查库**（若已配置 `kb-env.json`）在「助手管理」勾选一个环境，提问「列出已登记的日志源 / 查询 `<应用>` 的 `<环境>` 库表结构」，能直接通过 `wf_diag_*` 返回结果且无法用 `read` 直接读 `kb-env.json`；
- [ ] **定时巡检闭环**：`ROOT` 在 DSH「自动化任务」点击「立即执行」试跑 `SITA` 巡检，报告正确归入「团队知识 → 每日质量巡检」，在「每次通知全员」下，正常报告也应向每位有效成员发送通知。在「仅保存报告」下，确认没有产生新通知。
