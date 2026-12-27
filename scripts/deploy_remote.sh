#!/usr/bin/env bash
# 在部署主機上執行，由 deploy_bongo.sh 透過 stdin 送入。
#   check：唯讀檢查現況
#   apply：備份 -> 覆蓋程式 -> 重建 -> 驗證；任何一步失敗就還原舊版
# 放在遠端跑，是為了讓 SSH 中途斷線時仍能完成驗證或還原。
set -euo pipefail

ROOT="$HOME/docker/SaleTracker"
APP="$ROOT/app"
STAGING="$ROOT/.staging"
COMPOSE="$ROOT/docker-compose.yml"
VOLUME=saletracker_sale_tracker_data
CONTAINERS=(sale-tracker-web sale-tracker-scraper)
IMAGES=(saletracker-web saletracker-scraper)
BASE_URL=http://127.0.0.1:8090
VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-600}"
VERIFY_INTERVAL="${VERIFY_INTERVAL:-5}"
OLD_PORT='- "8090:8080"'
NEW_PORT='- "127.0.0.1:8090:8080"'

XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_RUNTIME_DIR
export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/docker.sock"

stopped=0
started=0

die() {
    echo "[deploy] 失敗：$*" >&2
    exit 1
}

dc() { docker compose -f "$COMPOSE" --project-directory "$ROOT" "$@"; }

# 以 root 身分掛載資料 volume，保留檔案原本的擁有者。
in_volume() {
    docker run --rm -i --network none --user 0 -v "$VOLUME:/data" \
        --entrypoint sh saletracker-web:rollback -c "$1"
}

check() {
    [[ -d $APP && -f $COMPOSE ]] || die "找不到 $APP 或 $COMPOSE"
    grep -qF -e "$OLD_PORT" -e "$NEW_PORT" "$COMPOSE" ||
        die "compose 的 8090 設定不是預期的寫法，請先人工確認"
    command -v curl >/dev/null || die "主機沒有 curl"
    docker volume inspect "$VOLUME" >/dev/null || die "找不到 volume $VOLUME"
    local name
    for name in "${CONTAINERS[@]}"; do
        [[ $(docker inspect -f '{{.State.Running}}' "$name") == true ]] ||
            die "$name 目前沒在跑，無法確認可還原的舊版"
    done
    echo "[check] 兩個容器在跑；compose 埠設定：$(grep -F ':8080"' "$COMPOSE" | xargs)"
}

backup() {
    BACKUP="$HOME/backups/sale-tracker/$(date -u +%Y%m%dT%H%M%SZ)"
    mkdir -p "$BACKUP"
    cp -a "$APP" "$BACKUP/app"
    cp -a "$COMPOSE" "$BACKUP/docker-compose.yml"
    local i image
    for i in "${!IMAGES[@]}"; do
        image=$(docker inspect -f '{{.Image}}' "${CONTAINERS[$i]}")
        docker tag "$image" "${IMAGES[$i]}:rollback"
    done
    echo "[deploy] 舊版已備份到 $BACKUP"
}

restore_files() {
    mv "$APP" "$BACKUP/app.failed" &&
        cp -a "$BACKUP/app" "$APP" &&
        cp -a "$BACKUP/docker-compose.yml" "$COMPOSE"
}

restore_images() {
    local image
    for image in "${IMAGES[@]}"; do
        docker tag "$image:rollback" "$image:latest" || return 1
    done
}

# 資料以備份覆蓋回去；不刪任何檔案。
restore_containers() {
    ((stopped)) || return 0
    dc stop || return 1
    if ((started)); then
        in_volume 'tar -C /data -xpf -' <"$BACKUP/data.tar" || return 1
    fi
    dc up -d --no-build --force-recreate
}

rollback() {
    local code=$?
    trap - EXIT
    set +e
    echo "[deploy] 部署未通過，開始還原舊版" >&2
    if restore_files && restore_images && restore_containers; then
        echo "[deploy] 已還原舊版（備份保留在 $BACKUP）" >&2
        exit "$((code ? code : 1))"
    fi
    echo "[deploy] 還原失敗，需要人工處理；備份在 $BACKUP" >&2
    exit 2
}

wait_for_heartbeat() {
    local since=$1 deadline=$((SECONDS + VERIFY_TIMEOUT)) beat status
    while ((SECONDS <= deadline)); do
        beat=$(docker exec sale-tracker-scraper cat /app/data/heartbeat.json 2>/dev/null) || beat=""
        # 只認本次啟動之後寫的心跳；舊的或寫到一半的一律當作還沒好。
        status=$(python3 -c '
import json, sys
beat = json.loads(sys.argv[1])
print(beat["status"] if beat["ts"] >= sys.argv[2] else "")
' "$beat" "$since" 2>/dev/null) || status=""
        [[ $status == ok ]] && return 0
        [[ -z $status ]] || die "心跳狀態是 $status"
        sleep "$VERIFY_INTERVAL"
    done
    die "等了 ${VERIFY_TIMEOUT} 秒心跳仍未更新"
}

expect_http() {
    local path=$1 want=$2 got
    got=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
        --retry 5 --retry-delay 2 --retry-all-errors "$BASE_URL$path") || true
    [[ $got == "$want" ]] || die "$path 回 $got，預期 $want"
    echo "[verify] $path -> $got"
}

verify() {
    local since=$1 since_epoch=$2 name state
    wait_for_heartbeat "$since"
    echo "[verify] 心跳已更新且為 ok"
    # 爬蟲全部抓空時仍會回報 ok，所以另外確認清單真的重寫了。
    docker exec sale-tracker-scraper python3 -c \
        'import os, sys; sys.exit(os.path.getmtime("/app/data/all_sale.json") < int(sys.argv[1]))' \
        "$since_epoch" || die "本輪沒有寫出新的 all_sale.json"
    expect_http /CLAUDE.md 404
    expect_http /data/all_sale.json 200
    for name in "${CONTAINERS[@]}"; do
        state=$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$name")
        [[ $state == "true 0" ]] || die "$name 狀態異常（running restarts = $state）"
    done
    [[ $(docker port sale-tracker-web 8080/tcp) == 127.0.0.1:8090 ]] ||
        die "8090 沒有只綁在 127.0.0.1"
    echo "[verify] 容器在跑，8090 只綁 127.0.0.1"
}

apply() {
    exec 9>"$ROOT/.deploy.lock"
    flock -n 9 || die "另一個部署正在進行"
    [[ -f $STAGING/run_scrapers.py ]] || die "暫存目錄沒有新版程式"
    check
    backup

    trap rollback EXIT
    trap 'exit 130' INT TERM
    trap '' HUP PIPE

    cp -a "$STAGING/." "$APP/"
    sed -i "s/$OLD_PORT/$NEW_PORT/" "$COMPOSE"
    dc build

    stopped=1
    dc stop
    in_volume 'tar -C /data -cf - .' </dev/null >"$BACKUP/data.tar"

    local since since_epoch
    since_epoch=$(date -u +%s)
    since=$(date -u -d "@$since_epoch" +%Y-%m-%dT%H:%M:%SZ)
    started=1
    dc up -d
    verify "$since" "$since_epoch"

    trap - EXIT
    echo "[deploy] 完成。備份在 $BACKUP"
}

main() {
    case "${1:-}" in
    check) check ;;
    apply) apply ;;
    *) die "用法：deploy_remote.sh check|apply" ;;
    esac
}

# 整支讀完才執行，避免傳輸中斷時只跑一半。
main "$@" </dev/null
exit
