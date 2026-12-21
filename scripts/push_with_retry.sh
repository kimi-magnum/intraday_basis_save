#!/bin/bash
# 收盘后归档推送：可被定时任务直接调用的幂等推送入口。
#
# 用法：
#   bash scripts/push_with_retry.sh [branch] [session_date]
#       branch       默认 main
#       session_date 默认 Asia/Shanghai 今天；若当天 4 个 data 文件尚未提交，会先只提交这 4 个文件
#
# 两种模式（用环境变量 PUSH_ONCE 切换）：
#   PUSH_ONCE=1  —— 只做一轮推送：成功 exit 0，失败 exit 1（适合由平台"失败后30分钟重试"来驱动）
#   默认         —— 常驻循环：失败后每 RETRY_INTERVAL 秒重试，直到成功才 exit 0
#
# 其它可调环境变量：
#   RETRY_INTERVAL  重试间隔秒数，默认 1800（30 分钟）
#   RETRY_LOG       日志文件，默认 /tmp/push_retry_<repo>.log
#
# 关键点：
#   - 幂等：远端已含目标提交则立即成功退出，不会重复推送
#   - 每轮重新获取令牌（应对过期）；令牌只经变量引用，绝不打印
#   - 先试 x-access-token（GitHub 官方推荐，实测可用），失败回退 oauth2
#   - 单次 push 对 502/网络抖动做 0/5/10 秒短重试；认证类错误直接切换方式
#   - 成功后把 origin 恢复为无凭据 URL；日志全程脱敏；禁止交互式凭据输入避免卡死

set -u
export GIT_TERMINAL_PROMPT=0

BRANCH="${1:-main}"
SESSION_DATE="${2:-$(TZ=Asia/Shanghai date +%F)}"
RETRY_INTERVAL="${RETRY_INTERVAL:-1800}"
REPO_HTTPS="https://github.com/kimi-magnum/intraday_basis_save.git"
TOKEN_SCRIPT="${HOME}/.codebuddy/skills/github-connector/scripts/get_token.sh"
LOG="${RETRY_LOG:-/tmp/push_retry_intraday_basis_save.log}"
TMP="$(mktemp)"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1

mask() { sed -E 's#https://[^@ /]+@github\.com#https://***@github.com#g'; }
log()  { echo "[$(TZ=Asia/Shanghai date '+%F %T %Z')] $*" | tee -a "$LOG"; }
# 无论正常结束还是被中断，都清除临时文件并把 remote 恢复为无凭据 URL，避免令牌残留在 .git/config
cleanup() {
  rm -f "$TMP"
  git -C "$REPO_DIR" remote set-url origin "$REPO_HTTPS" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 1' TERM INT

# 若当天 4 个数据文件尚有未提交改动，先只提交这 4 个文件（不碰无关文件）
FILES=(
  "data/futures_1m/${SESSION_DATE}.csv"
  "data/index_1m/${SESSION_DATE}.csv"
  "data/basis_1m/${SESSION_DATE}.csv"
  "data/qa/${SESSION_DATE}.json"
)
present=()
for f in "${FILES[@]}"; do [ -f "$f" ] && present+=("$f"); done
if [ "${#present[@]}" -gt 0 ] && git status --porcelain -- "${present[@]}" | grep -q .; then
  git add -- "${present[@]}"
  git -c user.name="Intraday Archiver" -c user.email="archiver@example.com" \
      commit -m "data: intraday 1m ${SESSION_DATE}" >>"$LOG" 2>&1
  log "已补提交当天数据文件（${SESSION_DATE}）"
fi

TARGET="$(git rev-parse HEAD)"
if [ "${PUSH_ONCE:-0}" = "1" ]; then MODE_LABEL=once; else MODE_LABEL=loop; fi
log "启动：目标提交 ${TARGET:0:8} / 分支 ${BRANCH} / 会话日 ${SESSION_DATE} / 模式 ${MODE_LABEL}"

fetch_token() {
  source "$TOKEN_SCRIPT" github >/dev/null 2>&1
  set +e   # get_token.sh 内部带 set -e，这里关掉以免影响重试控制流
  [ -n "${GITHUB_TOKEN:-}" ]
}

set_remote() {
  git remote set-url origin "https://${1}:${GITHUB_TOKEN}@github.com/kimi-magnum/intraday_basis_save.git"
}
restore_remote() { git remote set-url origin "$REPO_HTTPS"; }
remote_head() {
  git ls-remote origin "refs/heads/${BRANCH}" 2>/dev/null | awk 'NR==1{print $1}'
}

# 单次推送：对 502/网络抖动做 0/5/10 秒短重试；认证失败返回 2 以切换方式
push_once() {
  local user="$1" d
  set_remote "$user"
  for d in 0 5 10; do
    [ "$d" -gt 0 ] && sleep "$d"
    if git push origin "$BRANCH" >"$TMP" 2>&1; then
      mask <"$TMP" | log
      return 0
    fi
    mask <"$TMP" | log
    if grep -qE "Invalid username or token|Authentication failed|Permission denied|not supported for Git" "$TMP"; then
      return 2
    fi
  done
  return 1
}

# 一轮：成功返回 0，失败返回 1（幂等与令牌失败都已考虑）
run_round() {
  if ! fetch_token; then
    log "令牌获取失败"
    restore_remote
    return 1
  fi
  set_remote x-access-token
  if [ "$(remote_head)" = "$TARGET" ]; then
    log "远端已包含目标提交，无需推送"
    restore_remote
    return 0
  fi
  local rc=1 user
  for user in x-access-token oauth2; do
    push_once "$user"
    rc=$?
    [ "$rc" -eq 0 ] && break
  done
  restore_remote
  if [ "$rc" -eq 0 ]; then
    set_remote x-access-token
    local rh
    rh="$(remote_head)"
    restore_remote
    if [ "$rh" = "$TARGET" ]; then
      log "推送成功并已确认远端为 ${rh:0:8}"
      return 0
    fi
    log "push 返回成功但远端 HEAD 未对齐（${rh:0:8:-none}）"
    return 1
  fi
  log "本轮推送失败"
  return 1
}

if [ "${PUSH_ONCE:-0}" = "1" ]; then
  if run_round; then
    log "单次推送完成（成功）"
    exit 0
  else
    log "单次推送失败（交由上层重试）"
    exit 1
  fi
fi

attempt=0
while true; do
  attempt=$((attempt + 1))
  log "=== 第 ${attempt} 轮推送 ==="
  if run_round; then
    log "推送完成，退出"
    exit 0
  fi
  log "推送失败，${RETRY_INTERVAL}s 后重试"
  sleep "$RETRY_INTERVAL"
done
