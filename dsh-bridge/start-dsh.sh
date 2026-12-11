#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
export WF_DSH_BRIDGE_CONFIG="${WF_DSH_BRIDGE_CONFIG:-$DIR/bridge.json}"
export WF_DSH_BRIDGE_PLUGIN="$DIR/workfollow-bridge.mjs"
# Isolate DSH_HOME from desktop DSH (~/.dsh or global env DSH_HOME); use WF_DSH_HOME to override.
export DSH_HOME="${WF_DSH_HOME:-$DIR/.dsh-home}"
export DSH_PERMISSION_MODE="read-only"

if [ ! -f "$WF_DSH_BRIDGE_CONFIG" ]; then
  echo "未找到配置文件：$WF_DSH_BRIDGE_CONFIG（请先复制 bridge.example.json 为 bridge.json 并修改配置）" >&2
  exit 1
fi

mkdir -p "$DSH_HOME"
RESOLVED_PATCH="$DSH_HOME/workfollow-dsh.resolved.patch.yml"

BRIDGE_SETTINGS="$(python3 - "$WF_DSH_BRIDGE_CONFIG" "$DIR/workfollow-dsh.patch.yml" "$RESOLVED_PATCH" "$WF_DSH_BRIDGE_PLUGIN" "$DIR/workfollow-patrol-tools.mjs" <<'PY'
import json, shlex, sys
from pathlib import Path

cfg_path, src, dst, plugin, patrol_plugin = sys.argv[1:6]
cfg = json.loads(Path(cfg_path).read_text(encoding="utf-8-sig"))
skill_dirs = [
    str((Path(cfg_path).resolve().parent / d.strip()).resolve())
    for d in (cfg.get("custom_skill_dirs") or []) if isinstance(d, str) and d.strip()
]
skill_dirs_yaml = json.dumps(skill_dirs, ensure_ascii=False)
patch_text = (
    Path(src).read_text(encoding="utf-8")
    .replace("__BRIDGE_PLUGIN_PATH__", json.dumps(plugin, ensure_ascii=False))
    .replace("__PATROL_TOOLS_PLUGIN_PATH__", json.dumps(patrol_plugin, ensure_ascii=False))
    .replace("customSkillDirs: [] # substituted by the bridge launchers", f"customSkillDirs: {skill_dirs_yaml}")
)
Path(dst).write_text(patch_text, encoding="utf-8")

trusted = cfg.get("trusted_hosts") or []
print("CFG_HOST=" + shlex.quote(str(cfg.get("bind_host") or "127.0.0.1")))
print("CFG_PORT=" + shlex.quote(str(cfg.get("port") or 3089)))
print("CFG_PUBLIC_URL=" + shlex.quote(str(cfg.get("public_url") or "http://127.0.0.1:5173/dsh/")))
print("CFG_TRUSTED_HOSTS=" + shlex.quote(",".join(str(x).strip() for x in trusted if str(x).strip()) or "127.0.0.1:5173,127.0.0.1:8123"))
print("CFG_DSH_BIN=" + shlex.quote(str(cfg.get("dsh_bin") or "").strip()))
PY
)"
eval "$BRIDGE_SETTINGS"

resolve_dsh_bin() {
  local explicit="${DSH_BIN:-$CFG_DSH_BIN}"
  if [ -n "$explicit" ]; then
    if [ ! -e "$explicit" ]; then
      echo "指定的 DSH 可执行文件不存在：$explicit" >&2
      exit 1
    fi
    printf '%s\n' "$explicit"
    return
  fi

  local cand
  for cand in \
    "$DIR/node_modules/.bin/dsh" \
    "$DIR/runtime/node_modules/.bin/dsh" \
    "$(dirname "$DIR")/workfollow-dsh-runtime/node_modules/.bin/dsh"
  do
    if [ -x "$cand" ]; then
      printf '%s\n' "$cand"
      return
    fi
  done

  if command -v npm >/dev/null 2>&1; then
    local npm_prefix
    npm_prefix="$(npm prefix -g 2>/dev/null || true)"
    if [ -n "$npm_prefix" ] && [ -x "$npm_prefix/bin/dsh" ]; then
      printf '%s\n' "$npm_prefix/bin/dsh"
      return
    fi
  fi

  if command -v dsh >/dev/null 2>&1; then
    command -v dsh
    return
  fi

  echo "未找到 dsh 命令，请先安装 @deepseek-ai/dsh（例如 npm i -g @deepseek-ai/dsh@0.2.3-alpha.3）或在 bridge.json 中配置 dsh_bin。" >&2
  exit 1
}

RESOLVED_DSH_BIN="$(resolve_dsh_bin)"
DSH_RUNTIME_VERSION="$("$RESOLVED_DSH_BIN" --version)"
if [[ "$DSH_RUNTIME_VERSION" =~ ^0\.2\.[0-2]([.+-]|$) ]]; then
  echo "DSH $DSH_RUNTIME_VERSION 不支持会话隔离，请安装 @deepseek-ai/dsh@0.2.3-alpha.3。" >&2
  exit 1
fi

HOST="${DSH_HOST:-$CFG_HOST}"
if [ "$HOST" = "0.0.0.0" ] || [ "$HOST" = "::" ] || [ "$HOST" = "[::]" ]; then
  echo "DSH 禁止绑定通配地址 ($HOST)。同机部署请将 bind_host 设为 127.0.0.1；跨机部署请设为本机具体局域网 IP。" >&2
  exit 1
fi
PORT="${DSH_PORT:-$CFG_PORT}"
PUBLIC_URL="${DSH_PUBLIC_URL:-$CFG_PUBLIC_URL}"
TRUSTED_HOSTS="${DSH_TRUSTED_HOSTS:-$CFG_TRUSTED_HOSTS}"
PROFILE="${DSH_PROFILE:-workfollow-web}"

TRUSTED_ARGS=()
IFS=',' read -ra HOSTS <<< "$TRUSTED_HOSTS"
for h in "${HOSTS[@]}"; do
  h_trimmed="$(echo "$h" | xargs)"
  if [ -n "$h_trimmed" ]; then
    TRUSTED_ARGS+=(--trusted-host "$h_trimmed")
  fi
done

INIT_ARGS=()
if [ ! -d "$DSH_HOME/profiles/$PROFILE" ]; then
  INIT_ARGS=(--from-default-profile web)
fi

echo "[workfollow-dsh-bridge] DSH_BIN=$RESOLVED_DSH_BIN"
exec "$RESOLVED_DSH_BIN" "$PROFILE" \
  ${INIT_ARGS[@]+"${INIT_ARGS[@]}"} \
  --patch "$RESOLVED_PATCH" \
  --no-open \
  --host "$HOST" \
  --port "$PORT" \
  --public-url "$PUBLIC_URL" \
  ${TRUSTED_ARGS[@]+"${TRUSTED_ARGS[@]}"}
