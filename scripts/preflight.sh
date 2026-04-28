#!/usr/bin/env bash
# preflight.sh — verify the laptop has everything required to run a pg-skip test.
#
# Run once before make test-smoke / scripts/run-test.sh. Exits 0 on all-pass, 1 on any fail.

set -euo pipefail

PASS="\033[32mPASS\033[0m"
FAIL="\033[31mFAIL\033[0m"
WARN="\033[33mWARN\033[0m"

failures=0

check() {
    local label="$1"; shift
    if "$@" > /dev/null 2>&1; then
        printf "  [%b] %s\n" "$PASS" "$label"
    else
        printf "  [%b] %s\n" "$FAIL" "$label"
        failures=$((failures + 1))
    fi
}

warn_check() {
    local label="$1"; shift
    if "$@" > /dev/null 2>&1; then
        printf "  [%b] %s\n" "$PASS" "$label"
    else
        printf "  [%b] %s\n" "$WARN" "$label"
    fi
}

echo "pg-skip preflight"
echo "================="

# ---- binaries -----------------------------------------------------------
check "docker installed" command -v docker
check "docker compose v2" docker compose version
check "jq installed" command -v jq
warn_check "psql client installed (libpq) — only needed for ad-hoc 'make psql'; tests route through docker compose exec" command -v psql
check "curl installed" command -v curl
warn_check "make installed (for the convenience targets)" command -v make

# ---- docker daemon ------------------------------------------------------
check "docker daemon reachable" docker info

# ---- ram ----------------------------------------------------------------
ram_gib=0
case "$(uname -s)" in
    Darwin)
        ram_bytes=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
        ram_gib=$(( ram_bytes / 1024 / 1024 / 1024 ))
        ;;
    Linux)
        ram_kib=$(awk '/MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
        ram_gib=$(( ram_kib / 1024 / 1024 ))
        ;;
esac
if [[ "$ram_gib" -ge 8 ]]; then
    printf "  [%b] >= 8 GiB RAM (have %s GiB)\n" "$PASS" "$ram_gib"
else
    printf "  [%b] >= 8 GiB RAM (have %s GiB)\n" "$FAIL" "$ram_gib"
    failures=$((failures + 1))
fi

# ---- disk free in repo dir ---------------------------------------------
repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
disk_free_gib=$(df -Pk "$repo_dir" | awk 'NR==2 {print int($4/1024/1024)}')
if [[ "$disk_free_gib" -ge 50 ]]; then
    printf "  [%b] >= 50 GiB free disk under %s (have %s GiB)\n" "$PASS" "$repo_dir" "$disk_free_gib"
else
    printf "  [%b] >= 50 GiB free disk under %s (have %s GiB)\n" "$FAIL" "$repo_dir" "$disk_free_gib"
    failures=$((failures + 1))
fi

# ---- docker resource limits (soft check) -------------------------------
docker_mem_gib=0
if docker info --format '{{.MemTotal}}' > /dev/null 2>&1; then
    docker_mem_bytes=$(docker info --format '{{.MemTotal}}')
    docker_mem_gib=$(( docker_mem_bytes / 1024 / 1024 / 1024 ))
fi
if [[ "$docker_mem_gib" -ge 6 ]]; then
    printf "  [%b] docker memory limit >= 6 GiB (is %s GiB)\n" "$PASS" "$docker_mem_gib"
else
    printf "  [%b] docker memory limit >= 6 GiB (is %s GiB) — bump Docker Desktop resources\n" "$WARN" "$docker_mem_gib"
fi

echo
if [[ "$failures" -gt 0 ]]; then
    printf "%b — %d check(s) failed.\n" "$FAIL" "$failures"
    exit 1
fi
printf "%b — ready.\n" "$PASS"
