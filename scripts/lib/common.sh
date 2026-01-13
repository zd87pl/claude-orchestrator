#!/bin/bash
# Common library for Claude Code Orchestrator
# Provides: configuration, retry logic, sanitization, repo detection

# ============================================================================
# CONFIGURATION
# ============================================================================

CONFIG_FILE="${ORCHESTRATOR_CONFIG:-$HOME/.claude/orchestrator.conf}"
CLAUDE_DIR="$HOME/.claude"

# Default configuration values
DEFAULT_POLL_INTERVAL=5
DEFAULT_RETRY_COUNT=4
DEFAULT_RETRY_BASE_DELAY=2
DEFAULT_AUTO_MERGE=false
DEFAULT_REQUIRE_REVIEW=true
DEFAULT_REQUIRE_CI=true
DEFAULT_CODE_SIMPLIFIER_THRESHOLD=100

# Load configuration from file
load_config() {
    # Set defaults first
    POLL_INTERVAL="${POLL_INTERVAL:-$DEFAULT_POLL_INTERVAL}"
    RETRY_COUNT="${RETRY_COUNT:-$DEFAULT_RETRY_COUNT}"
    RETRY_BASE_DELAY="${RETRY_BASE_DELAY:-$DEFAULT_RETRY_BASE_DELAY}"
    AUTO_MERGE="${AUTO_MERGE:-$DEFAULT_AUTO_MERGE}"
    REQUIRE_REVIEW="${REQUIRE_REVIEW:-$DEFAULT_REQUIRE_REVIEW}"
    REQUIRE_CI="${REQUIRE_CI:-$DEFAULT_REQUIRE_CI}"
    CODE_SIMPLIFIER_THRESHOLD="${CODE_SIMPLIFIER_THRESHOLD:-$DEFAULT_CODE_SIMPLIFIER_THRESHOLD}"

    # Load from config file if it exists
    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$CONFIG_FILE"
    fi

    # Auto-detect repo if not set
    if [[ -z "$REPO_FULL" ]]; then
        REPO_FULL=$(detect_repo)
    fi

    # Extract repo name from full path
    if [[ -z "$REPO_NAME" ]] && [[ -n "$REPO_FULL" ]]; then
        REPO_NAME=$(basename "$REPO_FULL")
    fi
}

# Create default config file if it doesn't exist
create_default_config() {
    local config_dir
    config_dir=$(dirname "$CONFIG_FILE")
    mkdir -p "$config_dir"

    if [[ ! -f "$CONFIG_FILE" ]]; then
        cat > "$CONFIG_FILE" << 'EOF'
# Claude Code Orchestrator Configuration
# This file is sourced by bash, so use valid bash syntax

# Repository settings (auto-detected from git remote if not set)
# REPO_FULL="owner/repo-name"
# REPO_NAME="repo-name"

# Orchestrator loop settings
POLL_INTERVAL=5                    # Seconds between status checks

# Network retry settings
RETRY_COUNT=4                      # Number of retries for network operations
RETRY_BASE_DELAY=2                 # Base delay in seconds (exponential backoff)

# PR merge settings
AUTO_MERGE=false                   # Auto-merge PRs after all checks pass
REQUIRE_REVIEW=true                # Require QA review before merge
REQUIRE_CI=true                    # Require CI to pass before merge

# Agent thresholds
CODE_SIMPLIFIER_THRESHOLD=100      # Lines changed to trigger code-simplifier

# State detection settings (advanced)
# STATE_DETECTION_MODE="pattern"   # "pattern" or "marker"
# FALLBACK_STATE_TIMEOUT=300       # Seconds before falling back to WORKING state

# Infrastructure file patterns for devops review
# INFRA_PATTERNS="\.github/|vercel\.json|supabase/|Dockerfile|docker-compose|\.env"
EOF
        echo "Created default config at $CONFIG_FILE"
    fi
}

# ============================================================================
# REPOSITORY DETECTION
# ============================================================================

# Auto-detect repository from git remote
detect_repo() {
    local remote_url
    local repo_path

    # Try to get the origin remote URL
    remote_url=$(git remote get-url origin 2>/dev/null) || return 1

    # Handle different URL formats:
    # SSH: git@github.com:owner/repo.git
    # HTTPS: https://github.com/owner/repo.git
    # HTTPS (no .git): https://github.com/owner/repo

    if [[ "$remote_url" =~ ^git@[^:]+:(.+)$ ]]; then
        # SSH format
        repo_path="${BASH_REMATCH[1]}"
    elif [[ "$remote_url" =~ ^https?://[^/]+/(.+)$ ]]; then
        # HTTPS format
        repo_path="${BASH_REMATCH[1]}"
    else
        return 1
    fi

    # Remove .git suffix if present
    repo_path="${repo_path%.git}"

    echo "$repo_path"
}

# Validate that we have a valid repo configured
validate_repo() {
    if [[ -z "$REPO_FULL" ]]; then
        echo "Error: Could not detect repository." >&2
        echo "Please set REPO_FULL in $CONFIG_FILE or run from a git repository." >&2
        return 1
    fi
    return 0
}

# ============================================================================
# RETRY LOGIC WITH EXPONENTIAL BACKOFF
# ============================================================================

# Execute a command with retry logic
# Usage: retry_cmd <command> [args...]
# Returns: exit code of the command
retry_cmd() {
    local cmd=("$@")
    local attempt=1
    local delay="$RETRY_BASE_DELAY"
    local max_attempts=$((RETRY_COUNT + 1))
    local exit_code

    while [[ $attempt -le $max_attempts ]]; do
        if "${cmd[@]}"; then
            return 0
        fi
        exit_code=$?

        if [[ $attempt -eq $max_attempts ]]; then
            return $exit_code
        fi

        log_debug "Command failed (attempt $attempt/$max_attempts), retrying in ${delay}s: ${cmd[*]}"
        sleep "$delay"
        delay=$((delay * 2))
        ((attempt++))
    done

    return $exit_code
}

# GitHub CLI wrapper with retry
# Usage: gh_retry <gh args...>
gh_retry() {
    retry_cmd gh "$@"
}

# ============================================================================
# INPUT SANITIZATION
# ============================================================================

# Sanitize input for use in AppleScript
# Escapes backslashes, double quotes, and removes control characters
sanitize_applescript() {
    local input="$1"

    # Remove null bytes and control characters (except newline, tab)
    input=$(echo "$input" | tr -d '\000-\010\013\014\016-\037')

    # Escape backslashes first (must be done before other escapes)
    input="${input//\\/\\\\}"

    # Escape double quotes
    input="${input//\"/\\\"}"

    echo "$input"
}

# Sanitize input for use in shell commands
# Removes dangerous characters and patterns
sanitize_shell() {
    local input="$1"

    # Remove null bytes
    input=$(echo "$input" | tr -d '\000')

    # Remove command substitution patterns
    input="${input//\$(/}"
    input="${input//\`/}"

    # Remove semicolons and pipes that could chain commands
    input="${input//;/}"
    input="${input//|/}"

    # Remove redirect operators
    input="${input//>/}"
    input="${input//</}"

    echo "$input"
}

# Sanitize branch names (allow only safe characters)
sanitize_branch() {
    local input="$1"

    # Only allow alphanumeric, dash, underscore, slash, and dot
    echo "$input" | sed 's/[^a-zA-Z0-9_.\/-]//g'
}

# ============================================================================
# IMPROVED STATE DETECTION
# ============================================================================

# State detection with multiple strategies and fallbacks
# Usage: detect_worker_state_robust <output> [last_known_state] [last_state_time]
detect_worker_state_robust() {
    local OUTPUT="$1"
    local LAST_STATE="${2:-UNKNOWN}"
    local LAST_STATE_TIME="${3:-0}"
    local CURRENT_TIME
    CURRENT_TIME=$(date +%s)

    # Strategy 1: Look for explicit state markers (highest priority)
    # Workers can output these markers for reliable detection
    if echo "$OUTPUT" | grep -qE '\[STATE:([A-Z_]+)\]'; then
        local MARKER_STATE
        MARKER_STATE=$(echo "$OUTPUT" | grep -oE '\[STATE:([A-Z_]+)\]' | tail -1 | sed 's/\[STATE:\(.*\)\]/\1/')
        if [[ -n "$MARKER_STATE" ]]; then
            echo "$MARKER_STATE"
            return 0
        fi
    fi

    # Strategy 2: Pattern-based detection with confidence scoring
    # Keep track of best match
    local STATE="UNKNOWN"
    local CONFIDENCE=0
    local NEW_CONFIDENCE=0

    # Check for initialization prompt (Claude just started)
    if echo "$OUTPUT" | grep -qiE '(Try "how does|>\s*$|\? for shortcuts|Welcome to Claude)'; then
        if ! echo "$OUTPUT" | grep -qiE "(Reading|WORKER\.md|task|error|working on)"; then
            NEW_CONFIDENCE=80
            if [[ $NEW_CONFIDENCE -gt $CONFIDENCE ]]; then
                STATE="NEEDS_INIT"
                CONFIDENCE=$NEW_CONFIDENCE
            fi
        fi
    fi

    # Check for MCP server prompt
    if echo "$OUTPUT" | grep -qiE "(MCP servers found|Space to select.*Enter to confirm|Select MCP)"; then
        NEW_CONFIDENCE=90
        if [[ $NEW_CONFIDENCE -gt $CONFIDENCE ]]; then
            STATE="MCP_PROMPT"
            CONFIDENCE=$NEW_CONFIDENCE
        fi
    fi

    # Check for trust prompt
    if echo "$OUTPUT" | grep -qiE "(Trust this project|Do you trust|trust the files)"; then
        NEW_CONFIDENCE=90
        if [[ $NEW_CONFIDENCE -gt $CONFIDENCE ]]; then
            STATE="TRUST_PROMPT"
            CONFIDENCE=$NEW_CONFIDENCE
        fi
    fi

    # Check for PR-related states
    if echo "$OUTPUT" | grep -qiE "(PR created|pull request|opened.*PR|github\.com/.*/pull/)"; then
        NEW_CONFIDENCE=85
        if [[ $NEW_CONFIDENCE -gt $CONFIDENCE ]]; then
            STATE="PR_OPEN"
            CONFIDENCE=$NEW_CONFIDENCE
        fi

        # Check if merged (higher confidence than just PR_OPEN)
        if echo "$OUTPUT" | grep -qiE "(merged|✓.*merged|Pull request.*merged|has been merged)"; then
            NEW_CONFIDENCE=92
            if [[ $NEW_CONFIDENCE -gt $CONFIDENCE ]]; then
                STATE="MERGED"
                CONFIDENCE=$NEW_CONFIDENCE
            fi
        fi
    fi

    # Check for waiting for input
    if echo "$OUTPUT" | grep -qiE "(Do you want to proceed|waiting for|proceed\?|continue\?|y/n|yes/no|\[Y/n\]|\[y/N\]|Confirm\?)"; then
        NEW_CONFIDENCE=85
        if [[ $NEW_CONFIDENCE -gt $CONFIDENCE ]]; then
            STATE="WAITING_INPUT"
            CONFIDENCE=$NEW_CONFIDENCE
        fi
    fi

    # Check for errors (be careful not to match error handling code)
    if echo "$OUTPUT" | grep -qE "^(error:|Error:|ERROR:|fatal:|FATAL:)"; then
        NEW_CONFIDENCE=75
        if [[ $NEW_CONFIDENCE -gt $CONFIDENCE ]]; then
            STATE="ERROR"
            CONFIDENCE=$NEW_CONFIDENCE
        fi
    elif echo "$OUTPUT" | grep -qiE "(failed to|could not|exception occurred|traceback|stack trace)"; then
        NEW_CONFIDENCE=60
        if [[ $NEW_CONFIDENCE -gt $CONFIDENCE ]]; then
            STATE="ERROR"
            CONFIDENCE=$NEW_CONFIDENCE
        fi
    fi

    # If no strong signal, assume working (but with low confidence)
    if [[ "$STATE" == "UNKNOWN" ]] || [[ $CONFIDENCE -lt 50 ]]; then
        STATE="WORKING"
        CONFIDENCE=40
    fi

    # Strategy 3: Timeout fallback
    # If stuck in same state for too long, might need intervention
    local STATE_DURATION=$((CURRENT_TIME - LAST_STATE_TIME))
    local FALLBACK_TIMEOUT="${FALLBACK_STATE_TIMEOUT:-300}"

    if [[ "$STATE" == "$LAST_STATE" ]] && [[ $STATE_DURATION -gt $FALLBACK_TIMEOUT ]]; then
        # State hasn't changed in a while, might be stuck
        if [[ "$STATE" == "WORKING" ]]; then
            # Could be legitimately working, but log a warning
            log_debug "Worker has been in WORKING state for ${STATE_DURATION}s (timeout: ${FALLBACK_TIMEOUT}s)"
        fi
    fi

    echo "$STATE"
}

# ============================================================================
# LOGGING
# ============================================================================

LOG_FILE="${LOG_FILE:-$CLAUDE_DIR/orchestrator.log}"
LOG_LEVEL="${LOG_LEVEL:-INFO}"

# Log levels: DEBUG=0, INFO=1, WARN=2, ERROR=3
get_log_level_num() {
    case "$1" in
        DEBUG) echo 0 ;;
        INFO)  echo 1 ;;
        WARN)  echo 2 ;;
        ERROR) echo 3 ;;
        *)     echo 1 ;;
    esac
}

# Core logging function
_log() {
    local level="$1"
    shift
    local message="$*"
    local level_num
    local current_level_num

    level_num=$(get_log_level_num "$level")
    current_level_num=$(get_log_level_num "$LOG_LEVEL")

    if [[ $level_num -ge $current_level_num ]]; then
        local timestamp
        timestamp=$(date '+%Y-%m-%d %H:%M:%S')
        echo "[$timestamp] [$level] $message" >> "$LOG_FILE"

        # Also print to stdout for INFO and above
        if [[ $level_num -ge 1 ]]; then
            echo "[$timestamp] [$level] $message"
        fi
    fi
}

log() {
    _log "INFO" "$@"
}

log_debug() {
    _log "DEBUG" "$@"
}

log_warn() {
    _log "WARN" "$@"
}

log_error() {
    _log "ERROR" "$@"
}

# ============================================================================
# UTILITY FUNCTIONS
# ============================================================================

# Check if a command exists
command_exists() {
    command -v "$1" &> /dev/null
}

# Check if GitHub CLI is available and authenticated
check_gh_cli() {
    if ! command_exists gh; then
        log_warn "GitHub CLI (gh) not found. Some features will be unavailable."
        return 1
    fi

    if ! gh auth status &>/dev/null; then
        log_warn "GitHub CLI not authenticated. Run 'gh auth login' to authenticate."
        return 1
    fi

    return 0
}

# Ensure required directories exist
ensure_directories() {
    mkdir -p "$CLAUDE_DIR"
    mkdir -p "$CLAUDE_DIR/worker-states"
    mkdir -p "$(dirname "$LOG_FILE")"
}

# ============================================================================
# INITIALIZATION
# ============================================================================

# Initialize the library (call this at the start of scripts)
init_orchestrator_lib() {
    ensure_directories
    load_config
}
