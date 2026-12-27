
#!/usr/bin/env bash
# Place Explore Backend Deployment
# Usage: bash deploy-backend.sh <incoming.jar>
# Source of truth: repository deploy/deploy-backend.sh

set -Eeuo pipefail

RELEASE_DIR="/opt/place-explore/backend/releases"
APP_JAR_LINK="/opt/place-explore/backend/app.jar"
SERVICE_NAME="place-explore-backend.service"

KEEP_RELEASES=5

# 使用 Readiness 而不是全局 Health。
# 非核心外部服务（例如邮件 SMTP）故障不应阻断应用发布。
READINESS_URL="http://127.0.0.1:9091/actuator/health/readiness"

HEALTH_TIMEOUT_SECONDS=90
HEALTH_CHECK_INTERVAL=3
CURL_CONNECT_TIMEOUT=2
CURL_MAX_TIME=5

LAST_HTTP_CODE=""
LAST_RESPONSE=""

# ============================================================
# 1. 基础检查
# ============================================================

if [[ $# -ne 1 ]]; then
    echo "用法: $0 <新jar文件路径>"
    exit 1
fi

INCOMING_JAR="$1"

if [[ ! -s "$INCOMING_JAR" ]]; then
    echo "错误: JAR 文件不存在或为空: $INCOMING_JAR"
    exit 1
fi

if [[ ! -d "$RELEASE_DIR" ]]; then
    echo "错误: releases 目录不存在: $RELEASE_DIR"
    exit 1
fi

for cmd in curl python3 flock; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误: 缺少必要命令: $cmd"
        exit 1
    fi
done

# 防止两个部署任务同时修改 app.jar 软链接。
exec 9>"${RELEASE_DIR}/.deploy.lock"

if ! flock -n 9; then
    echo "错误: 另一个后端部署任务正在执行，拒绝并发部署。"
    exit 1
fi

# 记录旧版本，作为回滚目标。
PREV_JAR="$(readlink -f "$APP_JAR_LINK" 2>/dev/null || true)"

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BASE_NAME="$(basename "$INCOMING_JAR" .jar)"
NEW_JAR="${RELEASE_DIR}/${BASE_NAME}-${TIMESTAMP}.jar"

# 避免同一秒内重复部署时覆盖已有文件。
if [[ -e "$NEW_JAR" ]]; then
    NEW_JAR="${RELEASE_DIR}/${BASE_NAME}-${TIMESTAMP}-$$.jar"
fi

TMP_JAR="${NEW_JAR}.uploading.$$"

cleanup_tmp() {
    if [[ -n "${TMP_JAR:-}" && -e "$TMP_JAR" ]]; then
        rm -f -- "$TMP_JAR"
    fi
}

trap cleanup_tmp EXIT

# ============================================================
# 2. 原子切换软链接
# ============================================================

switch_release() {
    local target="$1"
    local tmp_link="${APP_JAR_LINK}.tmp.$$"

    if [[ ! -f "$target" ]]; then
        echo "错误: 发布目标不存在: $target"
        return 1
    fi

    rm -f -- "$tmp_link"

    ln -s -- "$target" "$tmp_link"

    # 临时软链接与正式软链接位于同一文件系统，
    # mv -T 使用原子重命名替换原链接。
    if ! mv -Tf -- "$tmp_link" "$APP_JAR_LINK"; then
        rm -f -- "$tmp_link"
        return 1
    fi

    return 0
}

# ============================================================
# 3. Readiness 健康检查
# ============================================================

probe_readiness() {
    local response

    if response="$(
        curl \
            --silent \
            --show-error \
            --connect-timeout "$CURL_CONNECT_TIMEOUT" \
            --max-time "$CURL_MAX_TIME" \
            --write-out $'\n%{http_code}' \
            "$READINESS_URL" 2>&1
    )"; then
        LAST_HTTP_CODE="${response##*$'\n'}"
        LAST_RESPONSE="${response%$'\n'*}"
    else
        LAST_HTTP_CODE="curl-error"
        LAST_RESPONSE="$response"
    fi

    # 同时要求 HTTP 200 和 JSON 顶层 status=UP。
    # 不依赖 jq，使用 Python 标准库解析 JSON。
    if [[ "$LAST_HTTP_CODE" == "200" ]] &&
       printf '%s' "$LAST_RESPONSE" |
       python3 -c '
import json
import sys

data = json.load(sys.stdin)
sys.exit(
    0 if isinstance(data, dict) and data.get("status") == "UP" else 1
)
' >/dev/null 2>&1; then
        return 0
    fi

    return 1
}

wait_for_readiness() {
    local timeout="$1"
    local deadline=$((SECONDS + timeout))

    LAST_HTTP_CODE="not-checked"
    LAST_RESPONSE=""

    while true; do

        # 服务进程必须处于 active 状态。
        if ! sudo systemctl is-active --quiet "$SERVICE_NAME"; then
            LAST_HTTP_CODE="service-inactive"
            LAST_RESPONSE="systemd reports service is not active"
            echo "==> 失败: $SERVICE_NAME 未处于 active 状态"
            return 1
        fi

        if probe_readiness; then
            echo "==> Readiness 检查通过（HTTP 200，status=UP）"
            return 0
        fi

        if (( SECONDS >= deadline )); then
            break
        fi

        sleep "$HEALTH_CHECK_INTERVAL"
    done

    echo "==> 失败: Readiness 检查超时 ${timeout}s"
    echo "==> 检查地址: $READINESS_URL"
    echo "==> 最近一次 HTTP 状态: $LAST_HTTP_CODE"
    echo "==> 最近一次响应:"
    printf '%s\n' "${LAST_RESPONSE:0:500}"

    return 1
}

# ============================================================
# 4. 故障诊断
# ============================================================

show_diagnostics() {
    echo
    echo "========== 后端服务状态 =========="
    sudo systemctl status "$SERVICE_NAME" --no-pager -l || true

    echo
    echo "========== 最近 80 行后端日志 =========="
    sudo journalctl -u "$SERVICE_NAME" -n 80 --no-pager || true

    echo
    echo "========== 当前端口监听情况 =========="
    sudo ss -lntp | grep -E ':(8080|9091)\b' || true

    echo
    echo "========== 当前 app.jar 指向 =========="
    readlink -f "$APP_JAR_LINK" || true
}

# ============================================================
# 5. 自动回滚
# ============================================================

fail_and_rollback() {
    local reason="$1"

    echo
    echo "========== 部署失败 =========="
    echo "失败原因: $reason"

    show_diagnostics

    if [[ -z "$PREV_JAR" || ! -f "$PREV_JAR" ]]; then
        echo "==> 无可用的上一版本，无法自动回滚。"
        exit 1
    fi

    echo
    echo "==> 自动回滚到上一版本: $(basename "$PREV_JAR")"

    if ! switch_release "$PREV_JAR"; then
        echo "==> 严重: 回滚软链接失败！"
        exit 2
    fi

    if ! sudo systemctl restart "$SERVICE_NAME"; then
        echo "==> 严重: 旧版本重启命令失败！"
        show_diagnostics
        exit 2
    fi

    echo "==> 等待旧版本恢复就绪..."

    if wait_for_readiness "$HEALTH_TIMEOUT_SECONDS"; then
        echo "==> 回滚成功，上一版本已经恢复就绪。"
        echo "==> 本轮部署仍然失败，请检查新版本日志。"
        exit 1
    fi

    echo "==> 严重: 回滚后 Readiness 检查仍未通过！"
    echo "==> 请立即人工介入。"

    show_diagnostics
    exit 2
}

# ============================================================
# 6. 发布新版本
# ============================================================

echo "==> 当前版本: ${PREV_JAR:-无}"
echo "==> 准备发布: $(basename "$NEW_JAR")"

echo "==> 拷贝新版本到 releases 目录"

# 先写入临时文件，完成后再重命名，防止留下半成品 JAR。
cp -- "$INCOMING_JAR" "$TMP_JAR"
mv -- "$TMP_JAR" "$NEW_JAR"

echo "==> 原子切换 app.jar 软链接"

if ! switch_release "$NEW_JAR"; then
    echo "==> 失败: 新版本软链接切换失败"
    exit 1
fi

echo "==> 重启后端服务"

if ! sudo systemctl restart "$SERVICE_NAME"; then
    fail_and_rollback "systemctl restart 命令执行失败"
fi

echo "==> 等待新版本通过 Readiness 检查"
echo "==> 检查地址: $READINESS_URL"
echo "==> 最长等待时间: ${HEALTH_TIMEOUT_SECONDS}s"

if ! wait_for_readiness "$HEALTH_TIMEOUT_SECONDS"; then
    fail_and_rollback "新版本 Readiness 检查失败"
fi

echo
echo "==> 部署成功: $(basename "$NEW_JAR")"
echo "==> 当前版本已通过 Readiness 检查"

# ============================================================
# 7. 清理旧版本
# ============================================================

cleanup_old_releases() {
    local current_release
    local release_file
    local count=0

    current_release="$(readlink -f "$APP_JAR_LINK")"

    mapfile -t release_files < <(
        find "$RELEASE_DIR" \
            -maxdepth 1 \
            -type f \
            -name '*.jar' \
            -printf '%T@ %p\n' |
        sort -nr |
        cut -d' ' -f2-
    )

    for release_file in "${release_files[@]}"; do
        count=$((count + 1))

        # 最近 KEEP_RELEASES 个版本全部保留。
        if (( count <= KEEP_RELEASES )); then
            continue
        fi

        # 额外保护当前运行版本和上一回滚版本。
        if [[ "$release_file" == "$current_release" ||
              "$release_file" == "$PREV_JAR" ]]; then
            continue
        fi

        echo "==> 清理旧版本: $(basename "$release_file")"
        rm -f -- "$release_file"
    done
}

echo
echo "==> 清理历史版本，保留最近 ${KEEP_RELEASES} 个"

cleanup_old_releases

echo
echo "==> 部署完成，当前 releases 目录:"
ls -lah "$RELEASE_DIR"
