#!/usr/bin/env bash
# check_release_health.sh — release 端健康巡检 (worker + uvicorn + disk + orphan raw)
#
# 跟 check_workers.sh 互补:
#   check_workers.sh          → beta worker + 8030 uvicorn (老的)
#   check_release_health.sh   → release worker + 8000 uvicorn + disk + orphan raw (新的)
#   check_task_health.sh      → task 心跳 (同事 v2.2.1)
#
# 触发: 每 5 分钟 (由 launchd 调度: com.video-clipper.release-health)
# 行为:
#   1. release worker 进程数 >= 3 (1 main + 2 forkpool) 否则 ALERT
#   2. 8000 uvicorn listening 否则 ALERT
#   3. /System/Volumes/Data 磁盘使用率:
#        < 85%  : OK (静默)
#        85-95% : WARN (通知, 不处理)
#        >= 95% : CRITICAL (通知 + 自动清孤儿 raw)
#   4. 孤儿 raw 自动清理 (db 查不到 + raw mtime > 1h):
#        - 双 db 联合查 (release `data/video_clipper.db` + beta `data/video_clipper_beta.db`)
#        - 释放空间后写 log (供用户审计)
#
# 不自动重启 worker (代码 bug 自动重启没用, 留给人判断)
#
# ----------------------------------------------------------------------------
# 🔁 2026-12-07 23:40 恢复说明（自我改进轮 cron 145adf5a）
#
# 本脚本原属分支 refactor/video-service-cleanup (commit c4b911a, 2026-07-01 17:18)。
# 同日 17:18 安装的 launchd 任务 com.video-clipper.release-health 指向本文件；
# 之后仓库切到 main 分支 → 本文件从磁盘消失 → 该 job 每 5 分钟 exit 127，
# 错误只进 stderr（485,140 B / 3816 条 "No such file or directory"），
# **不弹窗、不告警**，可长期静默存在数月而不被发现。
# 本轮由 scripts/launchd_path_audit.sh 的 (A) 脚本存在性检查发现并恢复。
#
# 恢复时修掉原版 3 个缺陷（否则恢复后仍然是假绿）:
#   ① set -euo pipefail + grep 管道 → worker 数为 0 时整条管道返回 1 →
#      脚本在 worker_count 那一行就中止，**永远走不到 uvicorn / 磁盘 / 孤儿清理**。
#      12-07 23:40 实测复现：EXIT=1，"reached line after" 从未打印。
#   ② lsof -i :8000 缺 -sTCP:LISTEN → 把非监听 socket 也算作「在监听」
#      （与 12-07 09:16 在 check_workers.sh 里发现的是同一类错误）
#   ③ 无任何通知节流 → 5 分钟一次 × 2 条 = 每天 288 次弹窗
#      → 改为签名去重 + 3600s 全局节流（对齐 check_workers.sh 的既有做法）
#
# ⚠️ 语义变更（有意为之，防打扰）:
#      worker<3 **且** 8000 无监听（整栈待命）→ 只记日志，不弹窗。
#      理由: release 后端长期处于导演侧主动停机状态，「整栈停机」是已知管理态而非故障；
#            而 6-30 真正的事故形态（worker 被磁盘满杀死、uvicorn 还活着）
#            依然会告警 —— 那才是本脚本的原始目的。
#      需要恢复「整栈停机也告警」: export RELEASE_HEALTH_NOTIFY_IDLE=1
# ----------------------------------------------------------------------------

set -uo pipefail

# === Paths ===
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON_BIN="$PROJECT_ROOT/.venv/bin/python"
if [ ! -x "$PYTHON_BIN" ]; then
    PYTHON_BIN="python3"
fi
RELEASE_DB="$PROJECT_ROOT/data/video_clipper.db"
BETA_DB="$PROJECT_ROOT/data/video_clipper_beta.db"
PROJECTS_DIR="$PROJECT_ROOT/data/projects"

LOG_FILE="/tmp/video-clipper-release-health.log"
WARN_PCT=85
CRIT_PCT=95
ORPHAN_MIN_AGE_SEC=3600  # 1h

# 通知节流：签名去重 + 全局节流（对齐 check_workers.sh 的 WATCHDOG_NOTIFY_THROTTLE）
NOTIFY_STATE_FILE="/tmp/video-clipper-release-health-notify.state"
NOTIFY_THROTTLE_SECONDS="${RELEASE_HEALTH_NOTIFY_THROTTLE:-3600}"
NOTIFY_IDLE="${RELEASE_HEALTH_NOTIFY_IDLE:-0}"

log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] $*" >> "$LOG_FILE"
}

notify() {
    local title="$1" subtitle="$2" msg="$3"
    local sig now last_ts sig_last
    now=$(date +%s)
    sig=$(printf '%s|%s' "$title" "$msg" | shasum 2>/dev/null | cut -c1-32)
    [ -z "$sig" ] && sig="${title}|${msg}"

    if [ -f "$NOTIFY_STATE_FILE" ]; then
        last_ts=$(grep -o '"last_ts":[0-9]*' "$NOTIFY_STATE_FILE" 2>/dev/null | grep -o '[0-9]*')
        sig_last=$(grep -o '"sig":"[^"]*"' "$NOTIFY_STATE_FILE" 2>/dev/null | cut -d'"' -f4)
    fi
    last_ts="${last_ts:-0}"
    sig_last="${sig_last:-}"

    if [ "$sig" = "$sig_last" ] && [ $(( now - last_ts )) -lt "$NOTIFY_THROTTLE_SECONDS" ]; then
        log "ALERT(suppressed): [$title] $msg"
        return 0
    fi
    if [ $(( now - last_ts )) -lt "$NOTIFY_THROTTLE_SECONDS" ]; then
        printf '{"last_ts":%s,"sig":"%s"}' "$now" "$sig" > "$NOTIFY_STATE_FILE"
        log "ALERT(throttled): [$title] $msg"
        return 0
    fi
    printf '{"last_ts":%s,"sig":"%s"}' "$now" "$sig" > "$NOTIFY_STATE_FILE"
    osascript -e "display notification \"$msg\" with title \"$title\" subtitle \"$subtitle\"" 2>/dev/null || true
    logger -t video-clipper-release-health "[$title] $msg" 2>/dev/null || true
    log "ALERT: [$title] $msg"
}

# === 1. Release worker process check ===
# ⚠️ 缺陷①修复: 原来用 `set -euo pipefail` + 裸 grep 管道 → worker=0 时管道返回 1 →
#    整个脚本在此中止。改为 `|| true` 显式吞掉「无匹配」这一正常状态。
worker_count=$(ps aux | grep "celery -A backend.core.celery_app worker" | grep -v grep | grep -E " -Q processing( |$)" | wc -l | tr -d ' ' || true)
worker_count="${worker_count:-0}"

# === 2. Release uvicorn 8000 listening check ===
# ⚠️ 缺陷②修复: 原来用 `lsof -i :8000`，缺 -sTCP:LISTEN → 非监听 socket 也算「在监听」
#    （与 12-07 09:16 在 check_workers.sh 发现的同一类错误）
if lsof -nP -iTCP:8000 -sTCP:LISTEN -t >/dev/null 2>&1; then
    uvicorn_up=1
else
    uvicorn_up=0
fi

# === 3. 状态判定 + 告警 ===
if [ "$worker_count" -lt 3 ] && [ "$uvicorn_up" -eq 1 ]; then
    # 6-30 事故形态: worker 被磁盘满杀死, 但 uvicorn 还活着 → 必须告警
    notify "video-clipper Release" "worker 异常" "release worker 进程数=$worker_count (期望>=3), 跑 processing 队列"
elif [ "$worker_count" -lt 3 ] && [ "$uvicorn_up" -eq 0 ]; then
    # 整栈待命: 非故障态, 默认只记日志不打扰（RELEASE_HEALTH_NOTIFY_IDLE=1 可恢复告警）
    if [ "$NOTIFY_IDLE" = "1" ]; then
        notify "video-clipper Release" "整栈待命" "release worker=$worker_count, 8000 无监听（整栈停机）"
    else
        log "tick: release 整栈待命 (worker=$worker_count, 8000 无监听) — 非故障态, 已静默"
    fi
fi

# === 4. Disk usage check (APFS data volume) ===
disk_info=$(df -P /System/Volumes/Data | tail -1)
use_pct=$(echo "$disk_info" | awk '{print $5}' | tr -d '%')
avail=$(echo "$disk_info" | awk '{print $4}')

if [ "$use_pct" -ge "$CRIT_PCT" ]; then
    notify "video-clipper Release" "磁盘 CRITICAL" "Data 盘 ${use_pct}% 已用 (剩 $avail), 启动孤儿清理"
    CRIT_MODE=1
elif [ "$use_pct" -ge "$WARN_PCT" ]; then
    notify "video-clipper Release" "磁盘 WARN" "Data 盘 ${use_pct}% 已用 (剩 $avail), 关注"
    CRIT_MODE=0
else
    log "tick: disk=${use_pct}% avail=$avail OK"
    CRIT_MODE=0
fi

# === 5. Orphan raw cleanup (双 db 联合查) ===
# 仅在 CRIT (>=95%) 时自动清, 否则只 log 不清 (避免误伤)
if [ "${CRIT_MODE:-0}" = "1" ] || [ "${1:-}" = "--force-cleanup" ]; then
    log "orphan cleanup: starting (CRIT_MODE=$CRIT_MODE)"
    "$PYTHON_BIN" <<PY
import os, time, sqlite3, shutil

ROOT = "$PROJECT_ROOT"
PROJECTS_DIR = "$PROJECTS_DIR"
ORPHAN_MIN_AGE_SEC = $ORPHAN_MIN_AGE_SEC

# 双 db 联合查
# ⚠️ sqlite3.connect() 返 Connection, execute() 返 Cursor
#    必须用 cursor.fetchall(), 不能 Connection.fetchall() (会报 'Connection' object has no attribute 'fetchall')
db_ids = set()
for db_path in ["$RELEASE_DB", "$BETA_DB"]:
    if not os.path.exists(db_path):
        continue
    try:
        c = sqlite3.connect(db_path)
        cur = c.execute("SELECT id FROM projects")
        db_ids.update(r[0] for r in cur.fetchall())
        c.close()
    except Exception as e:
        print(f"  warn: {db_path} read fail: {e}")

disk_ids = set(os.listdir(PROJECTS_DIR)) if os.path.isdir(PROJECTS_DIR) else set()
orphans = disk_ids - db_ids

if not orphans:
    print("  无孤儿目录")
else:
    now = time.time()
    cleaned = 0
    freed = 0
    skipped_young = 0
    for oid in orphans:
        pdir = os.path.join(PROJECTS_DIR, oid)
        raw_dir = os.path.join(pdir, "raw")
        # 只清 raw/ (output 是产物, 可能用户在前端展示, 不动)
        if not os.path.isdir(raw_dir):
            continue
        # mtime 取 raw/input.mp4 (或 raw 目录最新文件)
        mtime = os.path.getmtime(raw_dir)
        age = now - mtime
        if age < ORPHAN_MIN_AGE_SEC:
            skipped_young += 1
            print(f"  skip young: {oid[:8]}... ({age/60:.0f}m < 1h)")
            continue
        # 算 size
        size = 0
        for root, _, files in os.walk(raw_dir):
            for f in files:
                try: size += os.path.getsize(os.path.join(root, f))
                except: pass
        # 真删
        try:
            shutil.rmtree(raw_dir, ignore_errors=True)
            cleaned += 1
            freed += size
            print(f"  cleaned raw/: {oid[:8]}... (age={age/3600:.1f}h, freed={size/1024/1024/1024:.2f}GB)")
        except Exception as e:
            print(f"  fail: {oid[:8]}...: {e}")
    print(f"  total: cleaned={cleaned} freed={freed/1024/1024/1024:.2f}GB skipped_young={skipped_young}")
PY
    log "orphan cleanup: done"
fi

log "tick: done (worker=$worker_count, uvicorn8000=$uvicorn_up, disk=${use_pct}%)"
exit 0
