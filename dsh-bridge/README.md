# WorkFollow × 官方 DeepSeek Harness Web 桥接部署包

本目录不修改、不复制任何官方 DSH 前端或核心代码，而是通过官方 `dsh --patch` 挂载一个零依赖 Cordis 服务端插件（`workfollow-bridge.mjs`），实现：

1. **单点登录**：仅信任 WorkFollow 反向代理注入的内部签名头与来源 IP 白名单，浏览器永远不接触 DSH 启动令牌。
2. **原生 `remoteAccess` 权限与会话隔离**：
   - 系统管理员（WorkFollow `ROOT`）：以 `owner` 身份进入，可在原生 DSH 左下角「设置」中统一配置模型与 API Key，并可在右上角「助手管理」中实时调整全局并发与团队环境授权；
   - 普通用户：界面源头隐藏 DSH 设置与「添加工作区」，自动复用管理员配置的模型，仅可见所属团队获授权的环境工作区与自己的会话；撤权实时生效。
3. **只读安全、全局并发与侧边栏空闲提醒**：
   - 默认锁定 `read-only` 权限，禁用 `tool-bash` / `tool-pwsh` / `terminal-controller` / `tool-web` 等危险插件；
   - 实时统计活跃 Agent 并发，WorkFollow 左侧边栏醒目展示 AI 空闲/繁忙/排队/离线状态。

---

## 一、Windows 机器（运行 DSH + 存放 4 个环境代码）部署步骤

前提：Windows 机器已安装 Node.js（推荐 22+），并通过 npm 安装 DeepSeek Harness CLI（推荐 `npm i -g @deepseek-ai/dsh@0.2.3-alpha.3`）。
> **自动查找 npm 运行时**：`start-dsh.ps1` / `start-dsh.sh` 启动时会自动按优先级查找本机 npm 安装的 `@deepseek-ai/dsh`（`DSH_BIN` 环境变量 → `bridge.json` 的 `dsh_bin` → 本地 `node_modules/.bin/dsh` → 系统 `npm prefix -g` / `npm root -g` → PATH 中的 `.cmd`/`.ps1` shim），优先避开单文件打包版 `dsh.exe`（避免触发 `D:\snapshot\...\koffi.node` 加载失败）。

1. 解压 `WorkFollow-DSH-Bridge-<版本>.zip` 到固定目录（例如 `D:\dsh-bridge`，建议不含中文和空格）。
2. 复制 `bridge.example.json` 为 `bridge.json`，按实际环境修改：
   ```json
   {
     "bind_host": "<Windows本机具体IP，同机填 127.0.0.1，跨机填本机局域网IP>",
     "port": 3089,
     "public_url": "http://<WorkFollow服务器IP>:8123/dsh/",
     "trusted_hosts": ["<WorkFollow服务器IP>:8123"],
     "dsh_bin": "",
     "internal_token": "请替换为至少32位随机字符串",
     "allowed_client_ips": ["127.0.0.1", "::1", "<WorkFollow服务器IP>"],
     "root_as_owner": true,
     "custom_skill_dirs": [
       "D:/kb-skills/knowledge-base/.agents/skills",
       "D:/kb-skills/system-knowledge"
     ],
     "limits": {
       "max_concurrent": 3,
       "admin_reserved_concurrent": 1,
       "max_per_user": 1,
       "max_queue_size": 10,
       "queue_wait_timeout_ms": 120000
     },
     "environments": {
       "SITA": { "label": "SITA", "path": "D:/kb-workspaces/SITA" },
       "SITB": { "label": "SITB", "path": "D:/kb-workspaces/SITB" },
       "SITC": { "label": "SITC", "path": "D:/kb-workspaces/SITC" },
       "UAT":  { "label": "UAT",  "path": "D:/kb-workspaces/UAT" }
     }
   }
   ```
   - `bind_host`：**不要填 `0.0.0.0`**（DSH 要求具体 IPv4/IPv6 地址）；WorkFollow 与 DSH 同机填 `127.0.0.1`，跨机填 Windows 本机局域网 IP。
   - `dsh_bin`：可留空，留空时自动查找系统 npm 全局或本地安装的 `@deepseek-ai/dsh`。
   - `environments.*.path`：4 个环境各自的外层工作区目录（多微服务场景下把该环境的多个微服务仓库放在这个目录内部，如 `D:/kb-workspaces/SITA/service-order`、`service-pay`；建议路径统一用正斜杠 `/`）。
   - `custom_skill_dirs`：统一维护的通用方法论 Skill 目录与系统业务知识 Skill 目录（4 个环境自动共享，无需复制到各分支目录）。
   - `allowed_client_ips`：填入 **WorkFollow 服务器的内网 IP**。启用评审自动化时，同时放行代码机访问 Bridge 所用的本机地址。
   - `max_concurrent` 是普通池席位数。系统管理员优先使用普通池，满后可用 `admin_reserved_concurrent` 个专属席位，填 `0` 关闭。两条队列各自使用 `max_queue_size` 上限，正在运行的对话保留原席位直到结束。原生巡检运行时计入普通池。可在「助手管理」热调，配置保存到 `workfollow-limits.json`。
   - **运行版本**：会话隔离和原生定时巡检使用官方 DeepSeek Harness `0.2.3-alpha.3`。使用 `0.2.1` 的环境须先升级 DSH。
   - **数据目录隔离**：默认强制使用桥接目录下的 `.dsh-home`（不继承系统 `DSH_HOME`，避免与桌面版 DSH 串工作区或抢锁）；如需指定独立数据目录，请设置环境变量 `WF_DSH_HOME`。首次启动会自动预确认「预览版说明」，不再弹出阻塞弹窗。
   - **会话与下载**：普通对话按发起账号隔离，管理员可从原生定时任务入口只读查看巡检历史。升级前缺少归属记录的会话和未登记的附件会隐藏或拒绝读取。用户可在对话里要求“保存为报告.md”，将返回的链接转发给已登录 WorkFollow 的同事下载。临时文件与链接默认保留 7 天，可通过 `user_files_ttl_days` 调整。覆盖报告会生成新链接，之前生成的私有报告可重新导出以获取分享链接。
3. Windows 防火墙放行 TCP `3089` 端口（建议仅对 WorkFollow 服务器 IP 放行）。
4. 双击 `start-dsh.bat`（或在 PowerShell 执行 `.\start-dsh.ps1`），看到如下日志即启动成功：
   ```text
   [workfollow-dsh-bridge] session isolation ready
   ```

---

## 二、WorkFollow 服务器对接配置

1. 按 `DEPLOYMENT_MANUAL.md` 安装或升级 WorkFollow（如从旧版本升级，需确认已安装 `websockets` 依赖并执行一次 `alembic upgrade head`）。
2. 在 WorkFollow 根目录 `.env` 中新增：
   ```env
   WORKFOLLOW_DSH_WEB_URL=http://<Windows机器局域网IP>:3089
   WORKFOLLOW_DSH_INTERNAL_TOKEN=<与bridge.json中internal_token完全一致>
   WORKFOLLOW_DSH_ENVIRONMENTS=["SITA","SITB","SITC","UAT"]
   WORKFOLLOW_DSH_DEFAULT_OPEN_ALL_ENVS=true
   ```
3. 重启 WorkFollow（`deploy/linux/stop.sh && deploy/linux/start.sh` 或 Windows `stop.bat` / `start.bat`）。
4. 使用 WorkFollow **系统管理员（ROOT）** 账号登录，点击左侧「助手」：
   - 在左下角 DSH 原生「设置」中配置模型与 API Key（保存后所有普通用户自动复用）；
   - 点击右上角「助手管理」按需热调整全局并发上限与各团队可见环境。

---

## 三、macOS / Linux 本地快速启动

```bash
cp bridge.example.json bridge.json
./start-dsh.sh
```

## 四、代码同步与夜间评审

以 WorkFollow `ROOT` 管理员打开「助手」里的 DSH「自动化任务」。原生质量巡检使用独立的只读预设。确认有问题才向团队通知，正常结果保存在团队知识库。任务配置、提示词和 CLI 排障见[自动化部署说明](automation/README.md)。
