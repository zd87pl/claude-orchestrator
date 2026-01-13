#!/bin/bash
# Worktree management helper for Claude Code parallel sessions

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKTREE_BASE="$HOME/.worktrees"

# Source common library if available for repo detection
if [[ -f "$SCRIPT_DIR/lib/common.sh" ]]; then
    # shellcheck source=lib/common.sh
    source "$SCRIPT_DIR/lib/common.sh"
    init_orchestrator_lib 2>/dev/null || true
fi

# Auto-detect repo name from current directory
auto_detect_repo() {
    local remote_url
    remote_url=$(git remote get-url origin 2>/dev/null) || return 1

    # Extract repo name from URL
    if [[ "$remote_url" =~ /([^/]+)(\.git)?$ ]]; then
        echo "${BASH_REMATCH[1]%.git}"
    fi
}

# Get current repo name (from config, env, or auto-detect)
get_repo_name() {
    if [[ -n "$REPO_NAME" ]]; then
        echo "$REPO_NAME"
    else
        auto_detect_repo
    fi
}

usage() {
    local repo_hint
    repo_hint=$(get_repo_name)

    echo "Usage: wt <command> [options]"
    echo ""
    echo "Commands:"
    echo "  create <repo> <name> [base-branch]  Create new worktree"
    echo "  list [repo]                          List worktrees"
    echo "  remove <repo> <name>                 Remove worktree"
    echo "  cd <repo> <name>                     Print cd command for worktree"
    echo "  clean <repo>                         Remove all worktrees for repo"
    echo ""
    echo "Examples:"
    if [[ -n "$repo_hint" ]]; then
        echo "  wt create $repo_hint auth-flow main"
        echo "  wt list $repo_hint"
        echo "  wt remove $repo_hint auth-flow"
    else
        echo "  wt create myrepo auth-flow main"
        echo "  wt list myrepo"
        echo "  wt remove myrepo auth-flow"
    fi
    echo ""
    echo "Worktrees are stored in: $WORKTREE_BASE/<repo>/<name>"
}

create_worktree() {
    local repo="$1"
    local name="$2"
    local base="${3:-main}"
    local branch="feature/$name"
    local worktree_path="$WORKTREE_BASE/$repo/$name"

    # Sanitize inputs if function is available
    if declare -f sanitize_branch &>/dev/null; then
        name=$(sanitize_branch "$name")
        branch="feature/$name"
        worktree_path="$WORKTREE_BASE/$repo/$name"
    fi

    if [ -z "$repo" ] || [ -z "$name" ]; then
        echo "Error: repo and name required"
        usage
        exit 1
    fi

    # Check if worktree already exists
    if [ -d "$worktree_path" ]; then
        echo "Error: Worktree already exists at $worktree_path"
        echo "Use 'wt remove $repo $name' to remove it first, or choose a different name."
        exit 1
    fi

    # Check if branch already exists
    if git show-ref --verify --quiet "refs/heads/$branch" 2>/dev/null; then
        echo "Error: Branch '$branch' already exists."
        echo "Use 'git branch -D $branch' to remove it first, or choose a different name."
        exit 1
    fi

    mkdir -p "$WORKTREE_BASE/$repo"

    echo "Creating worktree: $worktree_path"
    echo "Branch: $branch (from $base)"

    if ! git worktree add -b "$branch" "$worktree_path" "$base"; then
        echo "Error: Failed to create worktree"
        exit 1
    fi

    echo ""
    echo "Worktree created!"
    echo ""
    echo "To start working:"
    echo "  cd $worktree_path && claude"
}

list_worktrees() {
    local repo="$1"

    if [ -n "$repo" ]; then
        echo "Worktrees for $repo:"
        if [ -d "$WORKTREE_BASE/$repo" ]; then
            ls -la "$WORKTREE_BASE/$repo" 2>/dev/null
        else
            echo "  (none)"
        fi
    else
        echo "All worktrees:"
        git worktree list

        echo ""
        echo "By repository:"
        if [ -d "$WORKTREE_BASE" ]; then
            for repo_dir in "$WORKTREE_BASE"/*/; do
                if [ -d "$repo_dir" ]; then
                    local repo_name
                    repo_name=$(basename "$repo_dir")
                    echo "  $repo_name:"
                    for wt in "$repo_dir"*/; do
                        if [ -d "$wt" ]; then
                            echo "    - $(basename "$wt")"
                        fi
                    done
                fi
            done
        fi
    fi
}

remove_worktree() {
    local repo="$1"
    local name="$2"
    local worktree_path="$WORKTREE_BASE/$repo/$name"
    local branch="feature/$name"

    if [ -z "$repo" ] || [ -z "$name" ]; then
        echo "Error: repo and name required"
        usage
        exit 1
    fi

    if [ ! -d "$worktree_path" ]; then
        echo "Warning: Worktree directory does not exist at $worktree_path"
    fi

    echo "Removing worktree: $worktree_path"

    # Remove worktree
    git worktree remove "$worktree_path" --force 2>/dev/null || true

    # Remove branch
    git branch -D "$branch" 2>/dev/null || true

    # Clean up directory if it still exists
    rm -rf "$worktree_path" 2>/dev/null || true

    echo "Worktree removed"
}

clean_repo() {
    local repo="$1"

    if [ -z "$repo" ]; then
        echo "Error: repo name required"
        usage
        exit 1
    fi

    if [ ! -d "$WORKTREE_BASE/$repo" ]; then
        echo "No worktrees found for $repo"
        return 0
    fi

    echo "Removing all worktrees for $repo..."

    # Remove each worktree properly
    for wt in "$WORKTREE_BASE/$repo"/*/; do
        if [ -d "$wt" ]; then
            local name
            name=$(basename "$wt")
            echo "  Removing: $name"
            git worktree remove "$wt" --force 2>/dev/null || true
            git branch -D "feature/$name" 2>/dev/null || true
        fi
    done

    # Clean up the directory (use :? to prevent accidental deletion of parent)
    rm -rf "${WORKTREE_BASE:?}/${repo:?}"

    echo "Cleaned"
}

case "$1" in
    create)
        create_worktree "$2" "$3" "$4"
        ;;
    list)
        list_worktrees "$2"
        ;;
    remove)
        remove_worktree "$2" "$3"
        ;;
    cd)
        if [ -n "$2" ] && [ -n "$3" ]; then
            echo "cd $WORKTREE_BASE/$2/$3"
        else
            echo "Error: repo and name required"
            echo "Usage: wt cd <repo> <name>"
        fi
        ;;
    clean)
        clean_repo "$2"
        ;;
    *)
        usage
        ;;
esac
