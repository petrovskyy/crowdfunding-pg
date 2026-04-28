#!/usr/bin/env bash
# pi-attribute.sh — pull wait-event-by-query attribution from RDS Performance Insights.
#
# This is the AWS-side equivalent of querying pg_wait_sampling_profile in
# Phase 0. PI samples wait events at 1 Hz and attributes them to sql_id; we pull
# the resulting time-series via the PI API and write CSVs the wait-flamegraph
# script can consume.
#
# Usage:
#   pi-attribute.sh --identifier <db-instance-id> \
#                   --start <ISO8601> --end <ISO8601> \
#                   --output <dir> [--region <r>] [--period 60]
#
# Outputs (under $output):
#   pi_top_waits.csv          — top 20 (event_type, event) by avg load
#   pi_top_sql.csv            — top 20 SQL by avg load (any wait state)
#   pi_lockmanager_by_sql.csv — top 30 SQL waiting on LWLock:LockManager
#   pi_locktx_by_sql.csv      — top 30 SQL waiting on Lock:transactionid
#   pi_raw/*.json             — raw API responses, archival
#
# Requirements: aws cli v2, jq.

set -euo pipefail

REGION="${AWS_REGION:-eu-west-2}"
PERIOD=60
IDENTIFIER=""
START_TIME=""
END_TIME=""
OUTPUT=""

usage() {
    sed -n '3,18p' "$0" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --identifier) IDENTIFIER="$2"; shift 2 ;;
        --start)      START_TIME="$2"; shift 2 ;;
        --end)        END_TIME="$2";   shift 2 ;;
        --output)     OUTPUT="$2";     shift 2 ;;
        --region)     REGION="$2";     shift 2 ;;
        --period)     PERIOD="$2";     shift 2 ;;
        -h|--help)    usage ;;
        *) echo "unknown arg: $1" >&2; usage ;;
    esac
done

[[ -z "$IDENTIFIER" || -z "$START_TIME" || -z "$END_TIME" || -z "$OUTPUT" ]] && usage

mkdir -p "$OUTPUT/pi_raw"

# PI uses DbiResourceId, not the public DBInstanceIdentifier.
RESOURCE_ID=$(aws rds describe-db-instances \
    --region "$REGION" \
    --db-instance-identifier "$IDENTIFIER" \
    --query 'DBInstances[0].DbiResourceId' \
    --output text)

if [[ -z "$RESOURCE_ID" || "$RESOURCE_ID" == "None" ]]; then
    echo "ERROR: could not resolve DbiResourceId for '$IDENTIFIER' in $REGION" >&2
    exit 1
fi

echo "PI source: $IDENTIFIER ($RESOURCE_ID)  region=$REGION"
echo "window:    $START_TIME → $END_TIME  period=${PERIOD}s"

pi_query() {
    local label="$1"
    local mq_json="$2"
    local stem="$3"
    aws pi get-resource-metrics \
        --service-type RDS \
        --identifier "$RESOURCE_ID" \
        --metric-queries "$mq_json" \
        --start-time "$START_TIME" --end-time "$END_TIME" \
        --period-in-seconds "$PERIOD" \
        --region "$REGION" \
        > "$OUTPUT/pi_raw/${stem}.json"
    echo "  $label → $OUTPUT/pi_raw/${stem}.json"
}

# Build a CSV from the JSON response. Each MetricList entry has Key.Dimensions
# (the partitioning dimensions) and DataPoints (one per period). We average
# over the window and rank by that average.
to_csv_avg() {
    local jsonfile="$1"
    local csvfile="$2"
    local primary_dim="$3"     # the dimension that names the "thing" (event or sql)
    local secondary_dim="$4"   # optional second dimension (or "")
    {
        if [[ -n "$secondary_dim" ]]; then
            echo "${primary_dim},${secondary_dim},avg_active_sessions"
        else
            echo "${primary_dim},avg_active_sessions"
        fi
        jq -r --arg pd "$primary_dim" --arg sd "$secondary_dim" '
            .MetricList[]
            | (.Key.Dimensions[$pd] // "<unknown>") as $p
            | (if $sd == "" then "" else (.Key.Dimensions[$sd] // "") end) as $s
            | ([.DataPoints[].Value] | add / (length // 1)) as $avg
            | if $sd == "" then [$p, $avg] else [$p, $s, $avg] end
            | @csv
        ' "$jsonfile" \
        | sort -t, -k$( [[ -n "$secondary_dim" ]] && echo 3 || echo 2 ) -nr
    } > "$csvfile"
    echo "  → $csvfile"
}

# 1. Top wait events overall (event name; project event type as a dimension).
pi_query "top wait events" '[
    {
        "Metric": "db.load.avg",
        "GroupBy": {
            "Group": "db.wait_event",
            "Dimensions": ["db.wait_event.name", "db.wait_event.type"],
            "Limit": 20
        }
    }
]' "top_waits"
to_csv_avg "$OUTPUT/pi_raw/top_waits.json" "$OUTPUT/pi_top_waits.csv" \
    "db.wait_event.name" "db.wait_event.type"

# 2. Top SQL by load (any wait state).
pi_query "top SQL by load" '[
    {
        "Metric": "db.load.avg",
        "GroupBy": {
            "Group": "db.sql_tokenized",
            "Dimensions": ["db.sql_tokenized.id", "db.sql_tokenized.statement"],
            "Limit": 20
        }
    }
]' "top_sql"
to_csv_avg "$OUTPUT/pi_raw/top_sql.json" "$OUTPUT/pi_top_sql.csv" \
    "db.sql_tokenized.id" "db.sql_tokenized.statement"

# 3. LockManager × SQL — the headline §7.4 attribution.
pi_query "LWLock:LockManager × SQL" '[
    {
        "Metric": "db.load.avg",
        "GroupBy": {
            "Group": "db.sql_tokenized",
            "Dimensions": ["db.sql_tokenized.id", "db.sql_tokenized.statement"],
            "Limit": 20
        },
        "Filter": {
            "db.wait_event.name": "LWLock:LockManager"
        }
    }
]' "lockmanager_by_sql"
to_csv_avg "$OUTPUT/pi_raw/lockmanager_by_sql.json" \
    "$OUTPUT/pi_lockmanager_by_sql.csv" \
    "db.sql_tokenized.id" "db.sql_tokenized.statement"

# 4. Lock:transactionid × SQL — cross-check (Phase 0 saw this as #2).
pi_query "Lock:transactionid × SQL" '[
    {
        "Metric": "db.load.avg",
        "GroupBy": {
            "Group": "db.sql_tokenized",
            "Dimensions": ["db.sql_tokenized.id", "db.sql_tokenized.statement"],
            "Limit": 20
        },
        "Filter": {
            "db.wait_event.name": "Lock:transactionid"
        }
    }
]' "locktx_by_sql"
to_csv_avg "$OUTPUT/pi_raw/locktx_by_sql.json" \
    "$OUTPUT/pi_locktx_by_sql.csv" \
    "db.sql_tokenized.id" "db.sql_tokenized.statement"

echo
echo "=== Headline: top SQL waiting on LWLock:LockManager (avg active sessions) ==="
column -t -s, "$OUTPUT/pi_lockmanager_by_sql.csv" | head -10 || cat "$OUTPUT/pi_lockmanager_by_sql.csv" | head -10
