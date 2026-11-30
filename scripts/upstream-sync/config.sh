#!/usr/bin/env bash
# 上游同步 loop —— 公共配置。所有脚本 source 本文件。
#
# 这是本 fork 的二开运维工具, 与上游无关。设计说明见同目录 README.md。
# 状态与日志落在 $REPO_ROOT/.sync-loop/ (已 gitignore), 不进仓库、不进容器 data/。

set -euo pipefail

# ---- 编码兜底 ------------------------------------------------------------
# cron 和 `env -i` 启动时不带 LANG → Python 3.6 的 filesystem encoding 退化成 ascii,
# os.environ 里的中文被解成 \udcXX 代理字符, json 发出去后飞书卡片显示一片 "�"
# (每个汉字 3 个, 因为一个 UTF-8 汉字 = 3 个字节)。这里统一兜底成 UTF-8;
# notify.sh 里还有一层按字节显式解码, 双保险。
export LANG="${LANG:-C.UTF-8}"
export LC_ALL="${LC_ALL:-$LANG}"

# `${BASH_SOURCE[0]:-$0}` 兜底: 本文件正常由 bash 执行, 但被非 bash shell(zsh 等)source
# 时 BASH_SOURCE 不存在, 少了兜底 REPO_ROOT 会解析成空路径
# SYNC_REPO_ROOT: run.sh 把 park.sh/config.sh 拷到 .sync-loop/bin/ 执行时(rebase 中途工作区里没有脚本), 由它指明仓库根
REPO_ROOT="${SYNC_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." && pwd)}"
export REPO_ROOT

# ---- 运行时对象 ----------------------------------------------------------
IMAGE="tickflow-stock-panel-app"
APP_CONTAINER="TickFlow_Stock_Panel"
SHIM_CONTAINER="TickFlow_FinancialShim"
HEALTH_URL="http://127.0.0.1:3018/health"   # ⚠ 是 /health, 不是 /api/health
SHIM_HEALTH_URL="http://127.0.0.1:3021/health"

# ---- 状态目录 ------------------------------------------------------------
STATE_DIR="$REPO_ROOT/.sync-loop"
LOG_DIR="$STATE_DIR/logs"
VERSIONS_FILE="$STATE_DIR/versions.tsv"   # 版本<TAB>镜像ID<TAB>git ref<TAB>时间, 最旧在前
GATE_ENV="$STATE_DIR/gate.env"            # gate.sh 产物, 可 source
GATE_SUBJECTS="$STATE_DIR/gate-subjects.txt"
RUN_STATE="$STATE_DIR/last-run.json"      # 每轮结束由 skill 写入, run.sh 兜底检查
RESUME_ENV="$STATE_DIR/resume.env"        # 断点存档(park.sh 写, run.sh 读), 存在 = 上一轮没跑完
RESUME_PARTIAL="$STATE_DIR/resume-partial.diff"  # 卡住那个提交的冲突半成品, 仅供参考

# ---- 飞书 ----------------------------------------------------------------
WEBHOOK_FILE="$REPO_ROOT/data/user_data/feishu_webhook.txt"
WEBHOOK_SECRET_FILE="$REPO_ROOT/data/user_data/feishu_webhook_secret.txt"

# ---- 同步语义 ------------------------------------------------------------
SYNC_REF="refs/upstream-sync/last"   # 上次成功同步到的上游 commit
KEEP_VERSIONS=3                      # 本地保留几版可回退
AGENT_TIMEOUT=10800                  # 单轮 agent 上限(秒) = 3 小时; 27B 模型 rebase+构建 1 小时不够
MAX_RESUME_ATTEMPTS=3                # 同一个上游目标最多续跑几次, 超过就丢弃存档从头来并告警

# 验证模式: =1 时 agent 做完 rebase + 对账 + 测试就停下, 不部署 —— 留给人先看 rebase 结果。
# 用法: SYNC_LOOP_STOP_BEFORE_DEPLOY=1 bash scripts/upstream-sync/run.sh
STOP_BEFORE_DEPLOY="${SYNC_LOOP_STOP_BEFORE_DEPLOY:-0}"
export STOP_BEFORE_DEPLOY

# ---- 构建参数(本机 ARM64 踩坑固化, 别改回默认值) ------------------------
# 默认 PYPI_INDEX 是清华源, 对 ARM64 wheel 会 403; stock-sdk 插件必须显式打开
BUILD_ARGS=(
  --build-arg INCLUDE_STOCKSDK=1
  --build-arg PYPI_INDEX=https://mirrors.aliyun.com/pypi/simple
  --build-arg PYPI_FALLBACK=https://pypi.org/simple
)

mkdir -p "$STATE_DIR" "$LOG_DIR"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# 等 app 起来(用容器内自检, 不依赖宿主端口绑定)
wait_app_healthy() {
  local tries="${1:-40}" i
  for ((i = 1; i <= tries; i++)); do
    if docker exec "$APP_CONTAINER" /app/.venv/bin/python -c "
import json, urllib.request
d = json.load(urllib.request.urlopen('$HEALTH_URL', timeout=5))
assert d.get('status') == 'ok', d
" >/dev/null 2>&1; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# shim 复用 app 的 netns, 只能从 app 容器内部探
wait_shim_healthy() {
  local tries="${1:-20}" i
  for ((i = 1; i <= tries; i++)); do
    if docker exec "$APP_CONTAINER" /app/.venv/bin/python -c "
import json, urllib.request
d = json.load(urllib.request.urlopen('$SHIM_HEALTH_URL', timeout=5))
assert d.get('ok') is True, d
" >/dev/null 2>&1; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# 重启 sidecar —— app 重启后 netns 重建, shim 不跟着重启会监听在旧 netns(东财源 refused)
restart_shim() {
  log "重启 $SHIM_CONTAINER (app 重启后 netns 已变, 必须跟一步)"
  docker restart "$SHIM_CONTAINER" >/dev/null
}

# 只保留最近 KEEP_VERSIONS 个版本的镜像标签(基线版本永不删 —— 它是最后的保底)
prune_versions() {
  local total
  total="$(wc -l <"$VERSIONS_FILE")"
  [ "$total" -gt "$KEEP_VERSIONS" ] || return 0
  head -n "$((total - KEEP_VERSIONS))" "$VERSIONS_FILE" | while IFS=$'\t' read -r v _id _ref _ts; do
    case "$v" in baseline-*) continue ;; esac
    docker rmi "$IMAGE:$v" >/dev/null 2>&1 && log "清理旧版本镜像标签: $v"
  done
  tail -n "$KEEP_VERSIONS" "$VERSIONS_FILE" >"$VERSIONS_FILE.tmp" && mv "$VERSIONS_FILE.tmp" "$VERSIONS_FILE"
}
