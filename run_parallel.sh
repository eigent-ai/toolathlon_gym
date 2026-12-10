#!/bin/bash
# Fully parallel benchmark: every task runs in its own isolated container + DB.
# Concurrency is controlled by a semaphore (max N tasks running at once).
#
# Usage:
#   ./run_parallel.sh [--shared-pg-template] <max_concurrent> [task1 task2 ...]
#   ./run_parallel.sh 10                                  # all tasks, 10 at a time (dedicated PG)
#   ./run_parallel.sh --shared-pg-template 10             # shared PG with TEMPLATE DB cloning
#   ./run_parallel.sh 5 task-a task-b task-c              # specific tasks
#
# Environment variables:
#   MODEL / PROVIDER / MAX_STEPS / IMAGE / PG_MODE (dedicated|template)
#   GEMINI_API_KEY / MODEL_API_KEY / MODEL_PLATFORM / MODEL_API_URL

set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

# ─── Arguments ────────────────────────────────────────────────────────────────
PG_MODE="${PG_MODE:-dedicated}"
while [ $# -gt 0 ]; do
    case "$1" in
        --shared-pg-template)
            PG_MODE="template"
            shift
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "[error] Unknown option: $1" >&2
            echo "Usage: $0 [--shared-pg-template] <max_concurrent> [task1] [task2] ..." >&2
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

if [ "$PG_MODE" != "dedicated" ] && [ "$PG_MODE" != "template" ]; then
    echo "[error] Invalid PG_MODE='$PG_MODE' (expected 'dedicated' or 'template')." >&2
    exit 1
fi

MAX_CONCURRENT="${1:?Usage: $0 [--shared-pg-template] <max_concurrent> [task1] [task2] ...}"
shift

if [ $# -gt 0 ]; then
    TASKS=("$@")
else
    TASKS=()
    while IFS= read -r t; do TASKS+=("$t"); done < <(ls tasks/finalpool/)
fi

# ─── Config ───────────────────────────────────────────────────────────────────
MODEL="${MODEL:-gemini-3-flash-preview}"
PROVIDER="${PROVIDER:-gemini}"
MAX_STEPS="${MAX_STEPS:-100}"
IMAGE_EXPLICIT=0
if [ -n "${IMAGE:-}" ]; then
    IMAGE_EXPLICIT=1
fi
IMAGE="${IMAGE:-toolathlon_pack-toolathlon:latest}"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_DIR="benchmark_logs/fully_parallel_${TIMESTAMP}"
DOCKER=$(which docker 2>/dev/null || echo "/usr/local/bin/docker")

# Fall back to the README Quick Start tag if the legacy default image is not present locally
if [ "$IMAGE_EXPLICIT" -eq 0 ] && ! $DOCKER image inspect "$IMAGE" >/dev/null 2>&1; then
    if $DOCKER image inspect "toolathlon-pack:latest" >/dev/null 2>&1; then
        echo "[info] Default image '$IMAGE' not found locally; falling back to 'toolathlon-pack:latest'."
        IMAGE="toolathlon-pack:latest"
    fi
fi

mkdir -p "$LOG_DIR"

echo "============================================="
echo "Fully Parallel Benchmark"
echo "  Max concurrent: $MAX_CONCURRENT"
echo "  Total tasks:    ${#TASKS[@]}"
echo "  Model:          $PROVIDER/$MODEL"
echo "  Max steps:      $MAX_STEPS"
echo "  Image:          $IMAGE"
echo "  PG mode:        $PG_MODE"
echo "  Log dir:        $LOG_DIR"
echo "============================================="

# ─── Verify image exists ─────────────────────────────────────────────────────
if ! $DOCKER run --rm "$IMAGE" true >/dev/null 2>&1; then
    echo "[error] Image '$IMAGE' not found or cannot run. Build it first."
    exit 1
fi

# ─── Semaphore via a FIFO ────────────────────────────────────────────────────
FIFO="$LOG_DIR/.semaphore"
mkfifo "$FIFO"
exec 3<>"$FIFO"
rm -f "$FIFO"

# Fill the semaphore with N tokens
for ((i = 0; i < MAX_CONCURRENT; i++)); do
    echo >&3
done

# ─── Summary file ────────────────────────────────────────────────────────────
SUMMARY="$LOG_DIR/summary.csv"
echo "task,status,eval_pass,duration_s" > "$SUMMARY"
SUMMARY_LOCK="$LOG_DIR/.summary.lock"

append_summary() {
    # Atomic append using a lock directory (works on both Linux and macOS)
    while ! mkdir "$SUMMARY_LOCK" 2>/dev/null; do sleep 0.1; done
    echo "$1" >> "$SUMMARY"
    rmdir "$SUMMARY_LOCK"
}

# ─── Track all containers and networks for cleanup ───────────────────────────
CONTAINER_LIST="$LOG_DIR/.containers"
touch "$CONTAINER_LIST"
CONTAINER_LIST_LOCK="$LOG_DIR/.containers.lock"

NETWORK_LIST="$LOG_DIR/.networks"
touch "$NETWORK_LIST"
NETWORK_LIST_LOCK="$LOG_DIR/.networks.lock"

register_container() {
    while ! mkdir "$CONTAINER_LIST_LOCK" 2>/dev/null; do sleep 0.1; done
    echo "$1" >> "$CONTAINER_LIST"
    rmdir "$CONTAINER_LIST_LOCK"
}

register_network() {
    while ! mkdir "$NETWORK_LIST_LOCK" 2>/dev/null; do sleep 0.1; done
    echo "$1" >> "$NETWORK_LIST"
    rmdir "$NETWORK_LIST_LOCK"
}

cleanup_all() {
    echo ""
    echo "Cleaning up all containers..."
    if [ -f "$CONTAINER_LIST" ]; then
        while IFS= read -r c; do
            [ -n "$c" ] && $DOCKER rm -f "$c" >/dev/null 2>&1 || true
        done < "$CONTAINER_LIST"
    fi
    if [ -f "$NETWORK_LIST" ]; then
        while IFS= read -r n; do
            [ -n "$n" ] && $DOCKER network rm "$n" >/dev/null 2>&1 || true
        done < "$NETWORK_LIST"
    fi
    # Close the semaphore fd
    exec 3>&- 2>/dev/null || true
    echo "Cleanup done."
}
trap cleanup_all EXIT

# ─── Optional shared PostgreSQL + template DB setup ──────────────────────────
SHARED_PG_CONTAINER=""
SHARED_NET_NAME=""
TEMPLATE_DB="toolathlon_template"
PG_TEMPLATE_LOCK="$LOG_DIR/.pg_template.lock"

if [ "$PG_MODE" = "template" ]; then
    SHARED_PG_CONTAINER="pg-shared-${TIMESTAMP}-$$"
    SHARED_NET_NAME="net-shared-${TIMESTAMP}-$$"
    SHARED_PG_LOG="$LOG_DIR/shared_pg.log"
    PG_MAX_CONNECTIONS=$(( MAX_CONCURRENT * 30 ))
    if [ "$PG_MAX_CONNECTIONS" -lt 200 ]; then
        PG_MAX_CONNECTIONS=200
    fi

    echo "[$(date +%H:%M:%S)] Starting shared PostgreSQL ($SHARED_PG_CONTAINER, max_connections=$PG_MAX_CONNECTIONS)..."
    register_network "$SHARED_NET_NAME"
    register_container "$SHARED_PG_CONTAINER"
    $DOCKER network create "$SHARED_NET_NAME" >> "$SHARED_PG_LOG" 2>&1 || true

    $DOCKER run -d \
        --name "$SHARED_PG_CONTAINER" \
        --network "$SHARED_NET_NAME" \
        -e POSTGRES_DB=toolathlon_gym \
        -e POSTGRES_USER=eigent \
        -e POSTGRES_PASSWORD=camel \
        -v "$(pwd)/db/init.sql.gz:/docker-entrypoint-initdb.d/init.sql.gz:ro" \
        --health-cmd="pg_isready -U eigent -d toolathlon_gym" \
        --health-interval=3s --health-retries=30 \
        postgres:15 -c max_connections="$PG_MAX_CONNECTIONS" >> "$SHARED_PG_LOG" 2>&1

    RETRIES=90
    READY=false
    while [ $RETRIES -gt 0 ]; do
        ST=$($DOCKER inspect --format '{{.State.Health.Status}}' "$SHARED_PG_CONTAINER" 2>/dev/null || echo "missing")
        if [ "$ST" = "healthy" ]; then READY=true; break; fi
        sleep 2
        RETRIES=$((RETRIES - 1))
    done

    if [ "$READY" != "true" ]; then
        echo "[error] Shared PostgreSQL '$SHARED_PG_CONTAINER' did not become healthy. See $SHARED_PG_LOG" >&2
        exit 1
    fi

    # Fix sent_log foreign key once before freezing the template database
    $DOCKER exec "$SHARED_PG_CONTAINER" psql -U eigent -d toolathlon_gym -c "
        ALTER TABLE email.sent_log DROP CONSTRAINT IF EXISTS sent_log_message_id_fkey;
        ALTER TABLE email.sent_log ADD CONSTRAINT sent_log_message_id_fkey FOREIGN KEY (message_id) REFERENCES email.messages(id) ON DELETE CASCADE;
    " >> "$SHARED_PG_LOG" 2>&1 || true

    echo "[$(date +%H:%M:%S)] Preparing read-only template database '$TEMPLATE_DB'..."
    if ! $DOCKER exec "$SHARED_PG_CONTAINER" psql -U eigent -d postgres -v ON_ERROR_STOP=1 \
        -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'toolathlon_gym' AND pid <> pg_backend_pid();" \
        -c "CREATE DATABASE ${TEMPLATE_DB} WITH TEMPLATE toolathlon_gym;" \
        -c "UPDATE pg_database SET datistemplate = true, datallowconn = false WHERE datname = '${TEMPLATE_DB}';" \
        >> "$SHARED_PG_LOG" 2>&1; then
        echo "[error] Failed to create template database '$TEMPLATE_DB'. See $SHARED_PG_LOG" >&2
        exit 1
    fi
    echo "[$(date +%H:%M:%S)] Shared PostgreSQL template ready."
fi

# ─── Export helpers for subshells ─────────────────────────────────────────────
export MODEL PROVIDER MAX_STEPS IMAGE DOCKER LOG_DIR SUMMARY SUMMARY_LOCK
export CONTAINER_LIST CONTAINER_LIST_LOCK NETWORK_LIST NETWORK_LIST_LOCK
export PG_MODE SHARED_PG_CONTAINER SHARED_NET_NAME TEMPLATE_DB PG_TEMPLATE_LOCK
export GEMINI_API_KEY="${GEMINI_API_KEY:-}"
export MODEL_API_KEY="${MODEL_API_KEY:-}"
export MODEL_PLATFORM="${MODEL_PLATFORM:-}"
export MODEL_API_URL="${MODEL_API_URL:-}"
export MODEL_PROVIDER="${MODEL_PROVIDER:-}"
export -f append_summary register_container register_network

# ─── Per-task cleanup helper (used inside worker subshells) ──────────────────
_cleanup_task_resources() {
    if [ "${TASK_CLEANED:-0}" -eq 1 ]; then
        return 0
    fi
    TASK_CLEANED=1
    local LOG_TARGET="${TASK_LOG_CLEANUP:-/dev/null}"
    if [ -n "${TASK_AGENT_CLEANUP:-}" ]; then
        $DOCKER rm -f "$TASK_AGENT_CLEANUP" >> "$LOG_TARGET" 2>&1 || true
    fi
    if [ "$PG_MODE" = "template" ]; then
        if [ -n "${TASK_DB_CLEANUP:-}" ]; then
            $DOCKER exec "$SHARED_PG_CONTAINER" psql -U eigent -d postgres \
                -c "DROP DATABASE IF EXISTS \"${TASK_DB_CLEANUP}\" WITH (FORCE);" >> "$LOG_TARGET" 2>&1 || true
        fi
    else
        if [ -n "${TASK_PG_CLEANUP:-}" ]; then
            $DOCKER rm -f "$TASK_PG_CLEANUP" >> "$LOG_TARGET" 2>&1 || true
        fi
        if [ -n "${TASK_NET_CLEANUP:-}" ]; then
            $DOCKER network rm "$TASK_NET_CLEANUP" >> "$LOG_TARGET" 2>&1 || true
        fi
    fi
}

# ─── Run a single task with full isolation ────────────────────────────────────
run_one_task() {
    local TASK="$1"
    local TASK_IDX="${2:-0}"
    local RAW_HASH=$(echo "$TASK" | md5 -q 2>/dev/null || echo "$TASK" | md5sum 2>/dev/null | cut -c1-8 || echo "$RANDOM")
    local TASK_HASH=$(echo "$RAW_HASH" | tr '[:upper:]' '[:lower:]' | tr -dc 'a-f0-9')
    [ -z "$TASK_HASH" ] && TASK_HASH="$RANDOM"
    local TASK_ID="$$-${TASK_IDX}-${TASK_HASH:0:8}"
    local AGENT_CONTAINER="agent-${TASK_ID}"
    local TASK_LOG="$LOG_DIR/${TASK}.log"
    local PG_HOST_NAME=""
    local NET_NAME=""
    local TASK_DB="toolathlon_gym"

    TASK_CLEANED=0
    TASK_LOG_CLEANUP="$TASK_LOG"
    TASK_AGENT_CLEANUP=""
    TASK_PG_CLEANUP=""
    TASK_NET_CLEANUP=""
    TASK_DB_CLEANUP=""

    local START_TS=$(date +%s)
    echo "[$(date +%H:%M:%S)] START  $TASK"

    if [ "$PG_MODE" = "template" ]; then
        TASK_DB="task_${TASK_IDX}_${TASK_HASH:0:8}"
        PG_HOST_NAME="$SHARED_PG_CONTAINER"
        NET_NAME="$SHARED_NET_NAME"

        # Serialize CREATE DATABASE from the shared template (PG disallows concurrent template reads)
        while ! mkdir "$PG_TEMPLATE_LOCK" 2>/dev/null; do sleep 0.05; done
        local CREATE_RC=0
        $DOCKER exec "$SHARED_PG_CONTAINER" psql -U eigent -d postgres -v ON_ERROR_STOP=1 \
            -c "CREATE DATABASE \"${TASK_DB}\" WITH TEMPLATE ${TEMPLATE_DB};" >> "$TASK_LOG" 2>&1 || CREATE_RC=$?
        rmdir "$PG_TEMPLATE_LOCK" 2>/dev/null || true

        if [ "$CREATE_RC" -ne 0 ]; then
            echo "[$(date +%H:%M:%S)] FAIL   $TASK (failed to clone template db $TASK_DB)" | tee -a "$TASK_LOG"
            local END_TS=$(date +%s)
            append_summary "${TASK},pg_fail,null,$((END_TS - START_TS))"
            return 1
        fi
        TASK_DB_CLEANUP="$TASK_DB"
        register_container "$AGENT_CONTAINER"
    else
        local PG_CONTAINER="pg-${TASK_ID}"
        PG_HOST_NAME="$PG_CONTAINER"
        NET_NAME="net-${TASK_ID}"

        # Create an isolated Docker network for this task
        TASK_NET_CLEANUP="$NET_NAME"
        TASK_PG_CLEANUP="$PG_CONTAINER"
        register_network "$NET_NAME"
        register_container "$PG_CONTAINER"
        register_container "$AGENT_CONTAINER"
        $DOCKER network create "$NET_NAME" >> "$TASK_LOG" 2>&1 || true

        # --- Start PostgreSQL ---
        $DOCKER run -d \
            --name "$PG_CONTAINER" \
            --network "$NET_NAME" \
            -e POSTGRES_DB=toolathlon_gym \
            -e POSTGRES_USER=eigent \
            -e POSTGRES_PASSWORD=camel \
            -v "$(pwd)/db/init.sql.gz:/docker-entrypoint-initdb.d/init.sql.gz:ro" \
            --health-cmd="pg_isready -U eigent -d toolathlon_gym" \
            --health-interval=3s --health-retries=20 \
            postgres:15 >> "$TASK_LOG" 2>&1

        # Wait for postgres to be healthy
        local RETRIES=60 READY=false
        while [ $RETRIES -gt 0 ]; do
            local ST=$($DOCKER inspect --format '{{.State.Health.Status}}' "$PG_CONTAINER" 2>/dev/null || echo "missing")
            if [ "$ST" = "healthy" ]; then READY=true; break; fi
            sleep 2
            RETRIES=$((RETRIES - 1))
        done

        if [ "$READY" != "true" ]; then
            echo "[$(date +%H:%M:%S)] FAIL   $TASK (postgres not healthy)" | tee -a "$TASK_LOG"
            local END_TS=$(date +%s)
            append_summary "${TASK},pg_fail,null,$((END_TS - START_TS))"
            _cleanup_task_resources
            return 1
        fi

        # Fix sent_log foreign key
        $DOCKER run --rm --network "$NET_NAME" \
            -e PGHOST="$PG_CONTAINER" -e PGPORT=5432 \
            -e PGDATABASE=toolathlon_gym -e PGUSER=eigent -e PGPASSWORD=camel \
            "$IMAGE" /opt/venv/bin/python3 -c "
import psycopg2, os
conn = psycopg2.connect(host=os.environ['PGHOST'], database=os.environ['PGDATABASE'],
                        user=os.environ['PGUSER'], password=os.environ['PGPASSWORD'])
conn.autocommit = True
cur = conn.cursor()
try:
    cur.execute('ALTER TABLE email.sent_log DROP CONSTRAINT sent_log_message_id_fkey')
    cur.execute('ALTER TABLE email.sent_log ADD CONSTRAINT sent_log_message_id_fkey FOREIGN KEY (message_id) REFERENCES email.messages(id) ON DELETE CASCADE')
except: pass
conn.close()
" >> "$TASK_LOG" 2>&1 || true
    fi

    # --- Start agent container ---
    local ENV_ARGS=()
    [ -n "$GEMINI_API_KEY" ]  && ENV_ARGS+=("-e" "GEMINI_API_KEY=$GEMINI_API_KEY")
    [ -n "$MODEL_API_KEY" ]   && ENV_ARGS+=("-e" "MODEL_API_KEY=$MODEL_API_KEY")
    [ -n "$MODEL_PLATFORM" ]  && ENV_ARGS+=("-e" "MODEL_PLATFORM=$MODEL_PLATFORM")
    [ -n "$MODEL_API_URL" ]   && ENV_ARGS+=("-e" "MODEL_API_URL=$MODEL_API_URL")
    [ -n "$MODEL_PROVIDER" ]  && ENV_ARGS+=("-e" "MODEL_PROVIDER=$MODEL_PROVIDER")

    TASK_AGENT_CLEANUP="$AGENT_CONTAINER"
    $DOCKER run -d \
        --name "$AGENT_CONTAINER" \
        --network "$NET_NAME" \
        -e PGHOST="$PG_HOST_NAME" \
        -e PG_HOST="$PG_HOST_NAME" \
        -e PGPORT=5432 \
        -e PGUSER=eigent \
        -e PGPASSWORD=camel \
        -e PGDATABASE="$TASK_DB" \
        -e PG_DATABASE="$TASK_DB" \
        -e LOCAL_SERVERS_PATH=/opt/local_servers \
        -e PYTHON_BIN=/opt/venv/bin/python3 \
        -e MODEL_PROVIDER="$PROVIDER" \
        "${ENV_ARGS[@]}" \
        -v "$(pwd):/workspace" \
        -w /workspace \
        "$IMAGE" sleep 7200 >> "$TASK_LOG" 2>&1

    sleep 1

    # --- Run the task ---
    $DOCKER exec \
        "$AGENT_CONTAINER" \
        /opt/venv/bin/python3 -u /workspace/main.py \
            --provider "$PROVIDER" \
            --model_name "$MODEL" \
            --task_dir "$TASK" \
            --max_steps "$MAX_STEPS" \
        >> "$TASK_LOG" 2>&1 || true

    local END_TS=$(date +%s)
    local DURATION=$((END_TS - START_TS))

    # --- Parse results ---
    local STATUS="unknown" EVAL_PASS="null"
    if grep -q "Status: success" "$TASK_LOG" 2>/dev/null; then
        STATUS="success"
    elif grep -q "Status: failed" "$TASK_LOG" 2>/dev/null; then
        STATUS="failed"
    fi

    if [ "$STATUS" = "success" ]; then
        if grep -q "Pass:.*True" "$TASK_LOG" 2>/dev/null; then
            EVAL_PASS="True"
        elif grep -q "Pass:.*False" "$TASK_LOG" 2>/dev/null; then
            EVAL_PASS="False"
        fi
    fi

    append_summary "${TASK},${STATUS},${EVAL_PASS},${DURATION}"

    # --- Determine result label ---
    local RESULT="AGENT_FAIL"
    if [ "$EVAL_PASS" = "True" ]; then
        RESULT="PASS"
    elif [ "$STATUS" = "success" ]; then
        RESULT="EVAL_FAIL"
    fi

    echo "[$(date +%H:%M:%S)] DONE   $TASK -> $RESULT (${DURATION}s)"

    # --- Cleanup this task's container, database, and network ---
    _cleanup_task_resources
}

export -f _cleanup_task_resources run_one_task

# ─── Launch all tasks with semaphore-controlled concurrency ───────────────────
PIDS=()
TASK_IDX=0
for TASK in "${TASKS[@]}"; do
    # Acquire semaphore token (blocks if all N slots are in use)
    read -u 3
    TASK_IDX=$((TASK_IDX + 1))

    (
        trap '_cleanup_task_resources; echo >&3' EXIT
        run_one_task "$TASK" "$TASK_IDX"
    ) &
    PIDS+=($!)
done

# ─── Wait for all tasks ──────────────────────────────────────────────────────
echo ""
echo "All ${#TASKS[@]} tasks launched (max $MAX_CONCURRENT concurrent). Waiting..."
echo ""

FAILED=0
for pid in "${PIDS[@]}"; do
    wait "$pid" || FAILED=$((FAILED + 1))
done

# ─── Report ──────────────────────────────────────────────────────────────────
echo ""
echo "============================================="
echo "RESULTS"
echo "============================================="

python3 - "$SUMMARY" << 'PYEOF'
import sys, csv

summary_file = sys.argv[1]
pass_count = eval_fail = agent_fail = other = 0
total_duration = 0
results = []

with open(summary_file) as f:
    reader = csv.DictReader(f)
    for row in reader:
        task = row["task"]
        status = row["status"]
        eval_pass = row["eval_pass"]
        duration = int(row["duration_s"])
        total_duration += duration

        if eval_pass == "True":
            label = "PASS"
            pass_count += 1
        elif status == "success":
            label = "EVAL_FAIL"
            eval_fail += 1
        elif status == "pg_fail":
            label = "PG_FAIL"
            other += 1
        else:
            label = "AGENT_FAIL"
            agent_fail += 1
        results.append((task, label, duration))

# Print individual results
for task, label, dur in sorted(results):
    print(f"  {task:<55s} {label:<12s} ({dur}s)")

total = pass_count + eval_fail + agent_fail + other
print()
if total > 0:
    print(f"  PASS:       {pass_count:4d}  ({100*pass_count/total:.1f}%)")
    print(f"  EVAL_FAIL:  {eval_fail:4d}  ({100*eval_fail/total:.1f}%)")
    print(f"  AGENT_FAIL: {agent_fail:4d}  ({100*agent_fail/total:.1f}%)")
    if other:
        print(f"  OTHER_FAIL: {other:4d}  ({100*other/total:.1f}%)")
    print(f"  TOTAL:      {total:4d}")
    print(f"  Wall time sum: {total_duration}s")
else:
    print("  No results.")
PYEOF

echo ""
echo "Summary CSV: $SUMMARY"
echo "Task logs:   $LOG_DIR/<task>.log"
echo "Done."
