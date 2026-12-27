#!/usr/bin/env bash
# deploy_bongo.sh — 把 HEAD 的 sale-tracker 部署到 bongo，驗證不過自動還原。
#
# 用法：bash deploy_bongo.sh [--dry-run]
#   --dry-run  只做唯讀檢查並列出會同步的檔案與步驟，不改 bongo。
#
# 採白名單：只送 PROGRAM_PATHS 裡 git 已提交的檔案，資料與祕密檔不在清單內。
# 新增執行時需要的檔案要記得加進清單。bongo 主機層的 compose 只改 8090 那一行。
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST=bongo
REMOTE_APP=docker/SaleTracker/app
REMOTE_STAGING=docker/SaleTracker/.staging
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o ServerAliveInterval=15)
PROGRAM_PATHS=(
    run_scrapers.py tracking.py serve.py scrapers scripts index.html
    watchlist.json requirements.txt Dockerfile .dockerignore start.sh
)

remote() {
    # shellcheck disable=SC2029  # 參數本來就要在本機展開
    ssh "${SSH_OPTS[@]}" "$HOST" "bash -s -- $1" <"$PROJECT_DIR/scripts/deploy_remote.sh"
}

dry_run=0
case "$#:${1:-}" in
0:) ;;
1:--dry-run) dry_run=1 ;;
*)
    echo "用法：bash deploy_bongo.sh [--dry-run]" >&2
    exit 64
    ;;
esac

git -C "$PROJECT_DIR" diff --quiet HEAD || {
    echo "有未提交的修改；部署只送 HEAD，請先 commit。" >&2
    exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$PROJECT_DIR" archive HEAD -- "${PROGRAM_PATHS[@]}" | tar -x -C "$tmp"
chmod 755 "$tmp"
echo "[deploy] 版本 $(git -C "$PROJECT_DIR" log -1 --format='%h %s')"

if ((dry_run)); then
    remote check
    echo "[dry-run] 會覆蓋到 $HOST:~/$REMOTE_APP/ 的檔案（不刪除任何檔案）："
    rsync -a --checksum --no-times --no-perms --itemize-changes --dry-run \
        "$tmp/" "$HOST:$REMOTE_APP/"
    cat <<PLAN
[dry-run] 正式執行時依序：
  1. 同步到 ~/$REMOTE_STAGING（暫存，不影響服務）
  2. 備份 app/、compose 到 ~/backups/sale-tracker/<時間>/，舊映像標記 :rollback
  3. 覆蓋 app/，compose 的 8090 改綁 127.0.0.1，docker compose build
  4. 停兩個容器，備份資料 volume，docker compose up -d
  5. 驗證心跳、清單、HTTP 404/200、容器與埠；不過就還原舊版並回非 0
[dry-run] 沒有改動 $HOST。
PLAN
    exit 0
fi

# 暫存目錄每次用 --delete 對齊 HEAD，正在跑的版本不受影響。
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "$HOST" "mkdir -p $REMOTE_STAGING"
rsync -a --delete "$tmp/" "$HOST:$REMOTE_STAGING/"
remote apply
