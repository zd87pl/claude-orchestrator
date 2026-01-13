#!/bin/bash
set -e

# ============================================================================
# Claude Code Orchestrator - Main Loop
# Monitors worker tabs and manages PR workflow automatically
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common library
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

# Initialize configuration
init_orchestrator_lib

# Validate we have a repo configured
if ! validate_repo; then
    echo "Tip: Run this from within a git repository, or set REPO_FULL in $CONFIG_FILE"
    exit 1
fi

# Local configuration
PID_FILE="$CLAUDE_DIR/orchestrator.pid"
SESSIONS_FILE="$CLAUDE_DIR/active-sessions.log"
STATE_DIR="$CLAUDE_DIR/worker-states"

mkdir -p "$STATE_DIR"

# ============================================================================
# STATE MANAGEMENT
# ============================================================================

get_state() {
    cat "$STATE_DIR/tab${1}_state" 2>/dev/null || echo "UNKNOWN"
}

set_state() {
    echo "$2" > "$STATE_DIR/tab${1}_state"
    # Track state change time for timeout detection
    date +%s > "$STATE_DIR/tab${1}_state_time"
}

get_state_time() {
    cat "$STATE_DIR/tab${1}_state_time" 2>/dev/null || echo "0"
}

is_initialized() {
    [ -f "$STATE_DIR/tab${1}_initialized" ]
}

set_initialized() {
    touch "$STATE_DIR/tab${1}_initialized"
}

is_merged() {
    [ -f "$STATE_DIR/tab${1}_merged" ]
}

set_merged() {
    touch "$STATE_DIR/tab${1}_merged"
}

is_reviewed() {
    [ -f "$STATE_DIR/tab${1}_reviewed" ]
}

set_reviewed() {
    touch "$STATE_DIR/tab${1}_reviewed"
}

get_review_pr() {
    cat "$STATE_DIR/tab${1}_review_pr" 2>/dev/null
}

set_review_pr() {
    echo "$2" > "$STATE_DIR/tab${1}_review_pr"
}

clear_tab_state() {
    rm -f "$STATE_DIR/tab${1}_state" \
          "$STATE_DIR/tab${1}_state_time" \
          "$STATE_DIR/tab${1}_merged" \
          "$STATE_DIR/tab${1}_initialized" \
          "$STATE_DIR/tab${1}_reviewed" \
          "$STATE_DIR/tab${1}_review_pr" \
          "$STATE_DIR/tab${1}_agents_run"
}

# ============================================================================
# ITERM COMMUNICATION (with sanitization)
# ============================================================================

read_worker_output() {
    local tab="$1"
    local lines="${2:-100}"

    osascript << APPLESCRIPT 2>/dev/null | tail -"$lines"
tell application "iTerm"
    tell current window
        tell tab $tab
            tell current session
                return contents
            end tell
        end tell
    end tell
end tell
APPLESCRIPT
}

send_to_worker() {
    local TAB="$1"
    local MSG="$2"

    # Sanitize message for AppleScript injection prevention
    local SAFE_MSG
    SAFE_MSG=$(sanitize_applescript "$MSG")

    # Use keystroke approach for reliability - types text then presses return
    osascript << APPLESCRIPT 2>/dev/null
tell application "iTerm"
    activate
    tell current window
        tell tab $TAB
            tell current session
                -- First write the text
                write text "$SAFE_MSG"
            end tell
        end tell
    end tell
end tell
-- Small delay then ensure return is sent
delay 0.2
tell application "System Events"
    tell process "iTerm2"
        keystroke return
    end tell
end tell
APPLESCRIPT
    log "Sent to tab $TAB: $MSG"
}

send_enter() {
    local TAB="$1"
    osascript << APPLESCRIPT 2>/dev/null
tell application "iTerm"
    activate
    tell current window
        tell tab $TAB
            select
        end tell
    end tell
end tell
delay 0.1
tell application "System Events"
    tell process "iTerm2"
        keystroke return
    end tell
end tell
APPLESCRIPT
    log "Sent Enter to tab $TAB"
}

close_tab() {
    log "Closing tab $1"
    osascript << APPLESCRIPT 2>/dev/null
tell application "iTerm"
    tell current window
        tell tab $1
            close
        end tell
    end tell
end tell
APPLESCRIPT
}

get_worker_tabs() {
    osascript << 'APPLESCRIPT' 2>/dev/null
tell application "iTerm"
    tell current window
        set tabCount to count of tabs
        set output to ""
        repeat with t from 2 to tabCount
            set output to output & t & " "
        end repeat
        return output
    end tell
end tell
APPLESCRIPT
}

# ============================================================================
# WORKER STATE MANAGEMENT
# ============================================================================

nudge_worker() {
    local TAB="$1"
    local STATE="$2"
    case "$STATE" in
        NEEDS_INIT)
            if ! is_initialized "$TAB"; then
                send_to_worker "$TAB" "Read WORKER.md for your task. Enable auto-accept mode (Shift+Tab) and begin working. When done, commit, push, and open a PR."
                set_initialized "$TAB"
            fi
            ;;
        MCP_PROMPT)
            send_enter "$TAB"
            ;;
        TRUST_PROMPT)
            send_to_worker "$TAB" "yes"
            ;;
        WAITING_INPUT)
            send_to_worker "$TAB" "y"
            ;;
        ERROR)
            send_to_worker "$TAB" "Analyze the error and try a different approach."
            ;;
    esac
}

get_worker_info() {
    local LINE_NUM=$(($1 - 1))
    tail -n 20 "$SESSIONS_FILE" 2>/dev/null | grep "$REPO_NAME" | sed -n "${LINE_NUM}p"
}

# ============================================================================
# GITHUB OPERATIONS (with retry logic)
# ============================================================================

get_pr_for_branch() {
    local branch
    branch=$(sanitize_branch "$1")
    gh_retry gh pr list --repo "$REPO_FULL" --head "$branch" --state open --json number --jq '.[0].number' 2>/dev/null
}

check_pr_status() {
    local pr_num="$1"
    local checks_output

    checks_output=$(gh_retry gh pr checks "$pr_num" --repo "$REPO_FULL" 2>/dev/null) || {
        log_warn "Failed to get PR checks for #$pr_num"
        echo "UNKNOWN"
        return
    }

    if echo "$checks_output" | grep -q "fail"; then
        echo "FAILED"
    elif echo "$checks_output" | grep -q "pending"; then
        echo "PENDING"
    else
        echo "PASSED"
    fi
}

merge_pr() {
    local pr_num="$1"
    log "Auto-merging PR #$pr_num"

    if gh_retry gh pr merge "$pr_num" --repo "$REPO_FULL" --squash --delete-branch 2>&1 | tee -a "$LOG_FILE"; then
        log "Successfully merged PR #$pr_num"
        return 0
    else
        log_error "Failed to merge PR #$pr_num"
        return 1
    fi
}

# ============================================================================
# REVIEW AND AGENT MANAGEMENT
# ============================================================================

run_review() {
    local PR_NUM="$1"
    local BRANCH="$2"
    local TAB="$3"

    # Sanitize branch name
    local SAFE_BRANCH
    SAFE_BRANCH=$(sanitize_branch "$BRANCH")

    log "Running /review for PR #$PR_NUM (branch: $SAFE_BRANCH)"

    # Add 'review-pending' label to track review status
    gh_retry gh pr edit "$PR_NUM" --repo "$REPO_FULL" --add-label "review-pending" 2>/dev/null || true

    # Tell the worker to run the review
    send_to_worker "$TAB" "/review $SAFE_BRANCH"

    # Track that we've initiated review for this PR
    set_review_pr "$TAB" "$PR_NUM"
}

check_review_complete() {
    local OUTPUT="$1"

    if echo "$OUTPUT" | grep -qE "(RESULT:.*PASS|RESULT:.*CONDITIONAL PASS|QA GUARDIAN REVIEW)"; then
        if echo "$OUTPUT" | grep -qE "RESULT:.*FAIL"; then
            echo "FAILED"
        else
            echo "PASSED"
        fi
    else
        echo "PENDING"
    fi
}

mark_pr_reviewed() {
    local PR_NUM="$1"
    log "PR #$PR_NUM passed review"
    gh_retry gh pr edit "$PR_NUM" --repo "$REPO_FULL" --remove-label "review-pending" --add-label "reviewed" 2>/dev/null || true
}

# Check if PR needs devops review (infrastructure changes)
needs_devops_review() {
    local PR_NUM="$1"
    local FILES

    FILES=$(gh_retry gh pr diff "$PR_NUM" --repo "$REPO_FULL" --name-only 2>/dev/null) || return 1

    # Configurable infrastructure patterns
    local INFRA_PATTERNS="${INFRA_PATTERNS:-\.github/|vercel\.json|supabase/|Dockerfile|docker-compose|\.env|middleware\.ts|playwright\.config}"

    if echo "$FILES" | grep -qE "($INFRA_PATTERNS)"; then
        return 0  # true - needs devops review
    fi
    return 1  # false - no devops review needed
}

# Check if PR needs code-simplifier (large changes)
needs_code_simplifier() {
    local PR_NUM="$1"
    local STATS

    STATS=$(gh_retry gh pr view "$PR_NUM" --repo "$REPO_FULL" --json additions,deletions --jq '.additions + .deletions' 2>/dev/null) || return 1

    # Use configurable threshold
    local THRESHOLD="${CODE_SIMPLIFIER_THRESHOLD:-100}"

    if [ -n "$STATS" ] && [ "$STATS" -ge "$THRESHOLD" ]; then
        return 0  # true - needs code-simplifier
    fi
    return 1  # false - no code-simplifier needed
}

# Track which agents have run
get_agents_run() {
    cat "$STATE_DIR/tab${1}_agents_run" 2>/dev/null || echo ""
}

add_agent_run() {
    local CURRENT
    CURRENT=$(get_agents_run "$1")
    echo "$CURRENT $2" > "$STATE_DIR/tab${1}_agents_run"
}

has_agent_run() {
    get_agents_run "$1" | grep -q "$2"
}

run_devops_review() {
    local PR_NUM="$1"
    local BRANCH="$2"
    local TAB="$3"

    log "Running devops review for PR #$PR_NUM (infrastructure changes detected)"
    send_to_worker "$TAB" "/deploy"
    add_agent_run "$TAB" "devops"
}

run_code_simplifier() {
    local PR_NUM="$1"
    local BRANCH="$2"
    local TAB="$3"

    log "Running code-simplifier for PR #$PR_NUM (${CODE_SIMPLIFIER_THRESHOLD}+ lines changed)"
    send_to_worker "$TAB" "/qcode"
    add_agent_run "$TAB" "simplifier"
}

# Check if all required agents have completed
all_agents_complete() {
    local TAB="$1"
    local PR_NUM="$2"
    local OUTPUT="$3"

    # Check if QA review completed (if required)
    if [[ "$REQUIRE_REVIEW" == "true" ]] && ! is_reviewed "$TAB"; then
        return 1
    fi

    # Check if devops was needed and completed
    if needs_devops_review "$PR_NUM"; then
        if ! has_agent_run "$TAB" "devops"; then
            return 1
        fi
        # Check for devops completion marker in output
        if ! echo "$OUTPUT" | grep -qE "(DEPLOYMENT STATUS|READY WITH|DevOps.*complete)"; then
            return 1
        fi
    fi

    # Check if code-simplifier was needed and completed
    if needs_code_simplifier "$PR_NUM"; then
        if ! has_agent_run "$TAB" "simplifier"; then
            return 1
        fi
        # Check for simplifier completion marker
        if ! echo "$OUTPUT" | grep -qE "(Code.*simplified|quality.*check|QCODE.*complete)"; then
            return 1
        fi
    fi

    return 0  # All agents complete
}

# ============================================================================
# PROCESS MANAGEMENT
# ============================================================================

if [ -f "$PID_FILE" ]; then
    OLD_PID=$(cat "$PID_FILE")
    if ps -p "$OLD_PID" > /dev/null 2>&1; then
        echo "Orchestrator already running (PID: $OLD_PID)"
        exit 1
    fi
fi

echo $$ > "$PID_FILE"
log "Orchestrator started (PID: $$)"
log "Repository: $REPO_FULL"
log "Config: $CONFIG_FILE"

cleanup() {
    log "Orchestrator stopping..."
    rm -f "$PID_FILE"
    exit 0
}
trap cleanup SIGINT SIGTERM

# Check GitHub CLI availability
if ! check_gh_cli; then
    log_warn "GitHub CLI unavailable - PR operations will be skipped"
fi

# ============================================================================
# MAIN LOOP
# ============================================================================

log "Starting orchestration loop (polling every ${POLL_INTERVAL}s)"

while true; do
    TABS=$(get_worker_tabs)
    for TAB in $TABS; do
        [ -z "$TAB" ] && continue
        OUTPUT=$(read_worker_output "$TAB" 50)
        [ -z "$OUTPUT" ] && continue

        # Use improved state detection with fallbacks
        PREV_STATE=$(get_state "$TAB")
        PREV_STATE_TIME=$(get_state_time "$TAB")
        STATE=$(detect_worker_state_robust "$OUTPUT" "$PREV_STATE" "$PREV_STATE_TIME")

        if [ "$STATE" != "$PREV_STATE" ]; then
            log "Tab $TAB: $PREV_STATE -> $STATE"
            set_state "$TAB" "$STATE"
        fi

        case "$STATE" in
            NEEDS_INIT|MCP_PROMPT|TRUST_PROMPT|WAITING_INPUT)
                nudge_worker "$TAB" "$STATE"
                ;;
            ERROR)
                [ "$PREV_STATE" != "ERROR" ] && nudge_worker "$TAB" "$STATE"
                ;;
            PR_OPEN)
                # Skip PR operations if gh is not available
                if ! command_exists gh; then
                    continue
                fi

                WORKER_INFO=$(get_worker_info "$TAB")
                BRANCH=$(echo "$WORKER_INFO" | cut -d'|' -f2)
                BRANCH=$(sanitize_branch "$BRANCH")

                if [ -n "$BRANCH" ]; then
                    PR_NUM=$(get_pr_for_branch "$BRANCH")
                    if [ -n "$PR_NUM" ]; then
                        log "Tab $TAB has PR #$PR_NUM"

                        # Check CI status if required
                        if [[ "$REQUIRE_CI" == "true" ]]; then
                            PR_STATUS=$(check_pr_status "$PR_NUM")
                            log "PR #$PR_NUM CI status: $PR_STATUS"
                        else
                            PR_STATUS="PASSED"
                        fi

                        if [ "$PR_STATUS" = "PASSED" ]; then
                            # CI passed - check review status
                            REVIEW_PR=$(get_review_pr "$TAB")

                            if [ -z "$REVIEW_PR" ] && [[ "$REQUIRE_REVIEW" == "true" ]]; then
                                # Review not started yet - initiate QA review
                                log "PR #$PR_NUM CI passed, initiating review..."
                                run_review "$PR_NUM" "$BRANCH" "$TAB"
                            elif is_reviewed "$TAB" || [[ "$REQUIRE_REVIEW" != "true" ]]; then
                                # QA review passed (or not required) - check if additional agents needed

                                # Run devops review if needed and not yet run
                                if needs_devops_review "$PR_NUM" && ! has_agent_run "$TAB" "devops"; then
                                    run_devops_review "$PR_NUM" "$BRANCH" "$TAB"
                                fi

                                # Run code-simplifier if needed and not yet run
                                if needs_code_simplifier "$PR_NUM" && ! has_agent_run "$TAB" "simplifier"; then
                                    run_code_simplifier "$PR_NUM" "$BRANCH" "$TAB"
                                fi

                                # Check if all required agents have completed
                                if all_agents_complete "$TAB" "$PR_NUM" "$OUTPUT"; then
                                    if [[ "$AUTO_MERGE" == "true" ]]; then
                                        log "PR #$PR_NUM all agents passed, merging..."
                                        merge_pr "$PR_NUM"
                                        set_merged "$TAB"
                                    else
                                        log "PR #$PR_NUM ready for merge (auto-merge disabled)"
                                    fi
                                else
                                    log "PR #$PR_NUM waiting for additional agent(s) to complete..."
                                fi
                            else
                                # Review initiated but not complete - check status
                                REVIEW_RESULT=$(check_review_complete "$OUTPUT")
                                log "PR #$PR_NUM review status: $REVIEW_RESULT"

                                if [ "$REVIEW_RESULT" = "PASSED" ]; then
                                    mark_pr_reviewed "$PR_NUM"
                                    set_reviewed "$TAB"
                                    log "PR #$PR_NUM QA review PASSED, checking for additional agents..."
                                elif [ "$REVIEW_RESULT" = "FAILED" ]; then
                                    log "PR #$PR_NUM review FAILED - manual intervention required"
                                    send_to_worker "$TAB" "Review found issues. Please fix them before the PR can be merged."
                                    # Clear review state so it can be re-run after fixes
                                    rm -f "$STATE_DIR/tab${TAB}_review_pr"
                                fi
                                # If PENDING, just wait for next cycle
                            fi
                        elif [ "$PR_STATUS" = "FAILED" ]; then
                            send_to_worker "$TAB" "CI failed. Run 'gh pr checks' and fix the issues."
                            # Clear all agent state since code changed
                            rm -f "$STATE_DIR/tab${TAB}_review_pr" "$STATE_DIR/tab${TAB}_reviewed" "$STATE_DIR/tab${TAB}_agents_run"
                        elif [ "$PR_STATUS" = "UNKNOWN" ]; then
                            log_warn "Could not determine CI status for PR #$PR_NUM"
                        fi
                    fi
                fi
                ;;
            MERGED)
                if is_merged "$TAB"; then
                    log "Tab $TAB complete, closing..."
                    sleep 2
                    close_tab "$TAB"
                    clear_tab_state "$TAB"
                fi
                ;;
        esac
    done
    sleep "$POLL_INTERVAL"
done
