#!/bin/bash
# Orchestrator utilities for managing Claude worker sessions
# Source this or use individual functions

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common library if available
if [[ -f "$SCRIPT_DIR/lib/common.sh" ]]; then
    # shellcheck source=lib/common.sh
    source "$SCRIPT_DIR/lib/common.sh"
    init_orchestrator_lib
else
    # Fallback for standalone usage
    CLAUDE_DIR="$HOME/.claude"

    # Auto-detect repo from git remote
    detect_repo() {
        local remote_url
        remote_url=$(git remote get-url origin 2>/dev/null) || return 1
        if [[ "$remote_url" =~ ^git@[^:]+:(.+)$ ]]; then
            echo "${BASH_REMATCH[1]%.git}"
        elif [[ "$remote_url" =~ ^https?://[^/]+/(.+)$ ]]; then
            echo "${BASH_REMATCH[1]%.git}"
        fi
    }

    REPO_FULL="${REPO_FULL:-$(detect_repo)}"
    REPO_NAME="${REPO_NAME:-$(basename "$REPO_FULL" 2>/dev/null)}"
fi

# List all worker tabs and their status
workers_list() {
    osascript << 'APPLESCRIPT'
tell application "iTerm"
    tell current window
        set tabCount to count of tabs
        set output to ""
        repeat with t from 1 to tabCount
            tell tab t
                tell current session
                    set tabName to name
                    set output to output & "Tab " & t & ": " & tabName & "\n"
                end tell
            end tell
        end repeat
        return output
    end tell
end tell
APPLESCRIPT
}

# Read output from a worker tab (last N lines)
worker_read() {
    local TAB="${1:-2}"
    local LINES="${2:-50}"
    osascript << APPLESCRIPT | tail -"$LINES"
tell application "iTerm"
    tell current window
        tell tab $TAB
            tell current session
                return contents
            end tell
        end tell
    end tell
end tell
APPLESCRIPT
}

# Send a message to a worker tab (with sanitization if available)
worker_send() {
    local TAB="${1:-2}"
    local MESSAGE="$2"

    # Sanitize if function is available
    if declare -f sanitize_applescript &>/dev/null; then
        MESSAGE=$(sanitize_applescript "$MESSAGE")
    fi

    osascript << APPLESCRIPT
tell application "iTerm"
    tell current window
        tell tab $TAB
            tell current session
                write text "$MESSAGE"
            end tell
        end tell
    end tell
end tell
APPLESCRIPT
    echo "Sent to tab $TAB"
}

# Initialize a worker with its task prompt
worker_init() {
    local TAB="${1:-2}"
    local WORKER_NAME="$2"

    # Sanitize worker name if function is available
    if declare -f sanitize_shell &>/dev/null; then
        WORKER_NAME=$(sanitize_shell "$WORKER_NAME")
    fi

    local MESSAGE="You are worker '$WORKER_NAME'. Read CLAUDE.md for your task and ownership rules. Enable auto-accept mode (Shift+Tab) and begin."
    worker_send "$TAB" "$MESSAGE"
    echo "Initialized worker '$WORKER_NAME' in tab $TAB"
}

# Initialize all workers from active-sessions.log
workers_init_all() {
    local TAB=2
    local sessions_file="$CLAUDE_DIR/active-sessions.log"

    if [[ ! -f "$sessions_file" ]]; then
        echo "No active sessions found at $sessions_file"
        return 1
    fi

    while IFS='|' read -r name branch path date task; do
        if [ -n "$name" ]; then
            worker_init "$TAB" "$name"
            ((TAB++))
            sleep 1
        fi
    done < <(tail -n 10 "$sessions_file" 2>/dev/null | grep "$REPO_NAME")
}

# Check for open PRs (with retry if available)
prs_list() {
    if [[ -z "$REPO_FULL" ]]; then
        echo "Error: Could not detect repository. Run from a git repo or set REPO_FULL."
        return 1
    fi

    if declare -f gh_retry &>/dev/null; then
        gh_retry gh pr list --state open --repo "$REPO_FULL" 2>/dev/null
    else
        gh pr list --state open --repo "$REPO_FULL" 2>/dev/null
    fi
}

# Show current configuration
show_config() {
    echo "Orchestrator Configuration:"
    echo "  REPO_FULL: ${REPO_FULL:-<not set>}"
    echo "  REPO_NAME: ${REPO_NAME:-<not set>}"
    echo "  CONFIG_FILE: ${CONFIG_FILE:-<not set>}"
    echo "  POLL_INTERVAL: ${POLL_INTERVAL:-5}"
    echo "  AUTO_MERGE: ${AUTO_MERGE:-false}"
    echo "  REQUIRE_REVIEW: ${REQUIRE_REVIEW:-true}"
    echo "  REQUIRE_CI: ${REQUIRE_CI:-true}"
}

# Show command help
show_help() {
    echo "Orchestrator Commands:"
    echo "  workers_list          - List all iTerm tabs"
    echo "  worker_read <tab> [n] - Read last n lines from tab"
    echo "  worker_send <tab> msg - Send message to tab"
    echo "  worker_init <tab> name - Initialize worker with task"
    echo "  workers_init_all      - Initialize all workers from log"
    echo "  prs_list              - List open PRs"
    echo "  config                - Show current configuration"
    echo ""
    echo "Repository: ${REPO_FULL:-<auto-detected from git remote>}"
}

# If sourced, export functions; if run directly, execute command
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "$1" in
        list) workers_list ;;
        read) worker_read "$2" "$3" ;;
        send) worker_send "$2" "$3" ;;
        init) worker_init "$2" "$3" ;;
        init-all) workers_init_all ;;
        prs) prs_list ;;
        config) show_config ;;
        *) show_help ;;
    esac
fi
