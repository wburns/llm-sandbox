#!/usr/bin/env bash
# common-isx.sh - Shared engine of the <agent>-isx launchers (bob-isx, claude-isx,
# gemini-isx, codex-isx). Sourced by a launcher, which first sets:
#   ISX_AGENT_TOOL   the agent's isx tool, e.g. gemini-cli (also its default action)
#   ISX_AGENT_SHORT  short name used in template and instance names, e.g. gemini
#   ISX_AGENT_NAME   display name, e.g. "Gemini CLI"
#
# Like the <agent>-sandbox launchers, but the sandbox is an isx (incus-spawn) instance
# instead of a podman container, so the agent gets a full Linux workstation.
#
#   1. Each repository and agent gets its own isx template (isx-<repo>-<hash of the
#      path>-<agent>), created on first use and reused afterwards. The template clones
#      the repository from this checkout (a `host-source`), so no remote or credentials
#      are needed. It inherits from tpl-java for Maven/Gradle projects, tpl-minimal otherwise.
#   2. A branch (instance) of the template is created, the commit you have checked
#      out is pushed into it and your current branch is checked out there.
#   3. The agent runs in the instance. When it exits, its commits are fetched and you
#      choose to merge them into your local branch, keep the instance or discard it.
#
# Usage: <agent>-isx [--parent <template>] [--rebuild]
#   --parent <template>  parent of the repository's template (default: auto-detected;
#                        env ISX_SANDBOX_PARENT). Only used when the template is created
#                        or rebuilt.
#   --rebuild            rebuild the repository's template from the current repository
#                        first, e.g. to refresh its pre-built state
set -euo pipefail

CONFIG_DIR="$HOME/.config/incus-spawn"
PARENT="${ISX_SANDBOX_PARENT:-}"
REBUILD=false

die() { echo "ERROR: $*" >&2; exit 1; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        --parent)  [ "$#" -ge 2 ] || die "--parent needs a template name"; PARENT="$2"; shift 2 ;;
        --rebuild) REBUILD=true; shift ;;
        -h|--help) sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        *)         die "unknown option: $1 (see --help)" ;;
    esac
done

# sanitize <text> <max length>: lowercase letters, digits and single hyphens
sanitize() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9][^a-z0-9]*/-/g; s/^-//' | cut -c1-"$2" | sed 's/-$//'
}

# yaml_str <text>: a double-quoted YAML string
yaml_str() {
    local s="${1//\\/\\\\}"
    printf '"%s"' "${s//\"/\\\"}"
}

# --- 1. The repository ---
command -v isx >/dev/null 2>&1 || die "isx is not installed (see https://isx.run)."
command -v ssh >/dev/null 2>&1 || die "ssh is required to reach the isx instance."
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "Current directory is not inside a Git repository."

REPO_DIR="$(git rev-parse --show-toplevel)"
BRANCH="$(git symbolic-ref --short -q HEAD)" || die "HEAD is detached; check out a branch first."
INITIAL_COMMIT="$(git rev-parse HEAD)"
REPO_NAME="$(basename "$REPO_DIR")"
INSTANCE_DIR_NAME="$(printf '%s' "$REPO_NAME" | tr -c 'A-Za-z0-9._-' '_')"
# shellcheck disable=SC2088  # the ~ is meant for the instance's shell, not this one
INSTANCE_REPO="~/$INSTANCE_DIR_NAME"   # the repository's path in the instance

if command -v sha1sum >/dev/null 2>&1; then
    REPO_HASH="$(printf '%s' "$REPO_DIR" | sha1sum | cut -c1-8)"
else
    REPO_HASH="$(printf '%s' "$REPO_DIR" | shasum | cut -c1-8)"  # macOS
fi
TEMPLATE="isx-$(sanitize "$REPO_NAME" 24)-$REPO_HASH-$ISX_AGENT_SHORT"

if [ -z "$PARENT" ]; then
    PARENT=tpl-minimal
    for f in pom.xml mvnw build.gradle build.gradle.kts settings.gradle settings.gradle.kts gradlew; do
        [ -e "$REPO_DIR/$f" ] && { PARENT=tpl-java; break; }
    done
fi

# --- 2. The repository's template: create it if it's missing or changed, build it if needed ---
DEFINITION="name: $TEMPLATE
description: $(yaml_str "$ISX_AGENT_NAME sandbox for $REPO_DIR")
parent: $PARENT
tools:
  - sshd
  - $ISX_AGENT_TOOL
repos:
  - host-source: $(yaml_str "$REPO_DIR")
    path: ~/$INSTANCE_DIR_NAME
workdir: ~/$INSTANCE_DIR_NAME
default-action: $ISX_AGENT_TOOL
"
DEFINITION_FILE="$CONFIG_DIR/images/$TEMPLATE.yaml"
if [ ! -f "$DEFINITION_FILE" ] || [ "$(cat "$DEFINITION_FILE")" != "${DEFINITION%$'\n'}" ]; then
    findings="$(printf '%s' "$DEFINITION" | isx templates validate - --format=plain)" ||
        die "the generated template is invalid:"$'\n'"$findings"
    printf '%s\n' "$findings" | grep -v '^reach' | grep . >&2 || true
    mkdir -p "$CONFIG_DIR/images"
    printf '%s' "$DEFINITION" > "$DEFINITION_FILE"
    echo "📝 Template $TEMPLATE (parent $PARENT) written to $DEFINITION_FILE"
fi

# isx templates list --format=plain: name parent source description built built_at
# version_outdated definition_changed parent_rebuilt
IFS=$'\t' read -r _ _ _ _ built _ outdated changed parent_rebuilt < <(
    isx templates list --format=plain | awk -F'\t' -v t="$TEMPLATE" '$1 == t' ) || true
if [ "$REBUILD" = true ] || [ "${built:-}" != true ] || [ "${outdated:-}" = true ] ||
   [ "${changed:-}" = true ] || [ "${parent_rebuilt:-}" = true ]; then
    echo "🏗️ Building template $TEMPLATE (this takes a while the first time)..."
    isx build "$TEMPLATE" --yes
else
    echo "♻️ Reusing template $TEMPLATE"
fi

# --- 3. A branch of it, on the user's branch ---
INSTANCE="$ISX_AGENT_SHORT-$(sanitize "$REPO_NAME" 16)-$(sanitize "$BRANCH" 16)-$(date +%m%d%H%M%S)"
SESSION_REF="refs/remotes/$INSTANCE/$BRANCH"
REMOTE_ADDED=false

_ssh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$INSTANCE" "$@"; }

# _merge_back - merges the instance's branch into $BRANCH of the main repository,
# which may have moved to another branch meanwhile: switch to $BRANCH (only if there
# are no working changes), merge, switch back.
_merge_back() {
    local now return_ref="" status=0
    now="$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD)"
    if [ "$now" != "$BRANCH" ]; then
        if [ -n "$(git -C "$REPO_DIR" status --porcelain)" ]; then
            echo "⚠️ '$REPO_DIR' is now on '$now', not '$BRANCH', and has working changes. Not merging."
            return 1
        fi
        [ "$now" = HEAD ] && now="$(git -C "$REPO_DIR" rev-parse HEAD)"
        return_ref="$now"
        git -C "$REPO_DIR" checkout -q "$BRANCH" || return 1
    fi
    echo "🔀 Merging $INSTANCE/$BRANCH into $BRANCH..."
    if git -C "$REPO_DIR" merge --no-edit "$SESSION_REF"; then
        echo "✅ Successfully merged!"
    else
        echo "⚠️ Merge conflict! Aborted the merge."
        git -C "$REPO_DIR" merge --abort 2>/dev/null || true
        status=1
    fi
    [ -z "$return_ref" ] || git -C "$REPO_DIR" checkout -q "$return_ref" ||
        echo "⚠️ Could not switch back to '$return_ref'; '$REPO_DIR' remains on '$BRANCH'."
    return "$status"
}

# Runs on exit: fetch the agent's work, then merge it, keep the instance, or discard it.
_cleanup() {
    set +e
    trap - EXIT INT TERM
    local keep=false discard=false action ref
    echo ""
    echo "🔍 Checking for work done in the instance..."

    # Commit uncommitted edits so they come back too
    if ! _ssh "cd $INSTANCE_REPO && if [ -n \"\$(git status --porcelain)\" ]; then
                   git add -A && git commit -q -m 'chore: snapshot uncommitted session changes'; fi"; then
        echo "⚠️ Could not commit the uncommitted changes in the instance (is it still running?)."
        keep=true
    fi
    if ! git -C "$REPO_DIR" fetch -q "$INSTANCE"; then
        echo "⚠️ Could not fetch from the instance."
        keep=true
    fi

    if [ "$keep" = false ]; then
        local session_commit
        session_commit="$(git -C "$REPO_DIR" rev-parse -q --verify "$SESSION_REF")"
        if [ -z "$session_commit" ]; then
            echo "⚠️ The instance has no '$BRANCH' branch any more."
            keep=true
        elif [ "$session_commit" = "$INITIAL_COMMIT" ]; then
            echo "ℹ️ No changes made during this session."
        else
            echo "💡 $ISX_AGENT_NAME made commits on $BRANCH:"
            git -C "$REPO_DIR" log --oneline "$INITIAL_COMMIT..$session_commit"
            echo ""
            action=k
            if [ -r /dev/tty ]; then
                read -r -p "👉 Merge changes back into '$BRANCH'? [Y: merge (default) / k: keep instance / n: discard]: " action </dev/tty
            fi
            case "$action" in
                ""|[yY]*) _merge_back || keep=true ;;
                [kK]*)    keep=true ;;
                *)        echo "🗑️ Discarding the session."; discard=true ;;
            esac
        fi
    fi

    # Never destroy an instance that holds commits on other branches (unless discarding)
    if [ "$keep" = false ] && [ "$discard" = false ]; then
        while IFS= read -r ref; do
            [ -n "$(git -C "$REPO_DIR" rev-list -n 1 "$ref" --not --branches)" ] || continue
            echo "⚠️ The instance has commits on '${ref#refs/remotes/"$INSTANCE"/}' that are not in your repository."
            keep=true
        done < <(git -C "$REPO_DIR" for-each-ref --format='%(refname)' "refs/remotes/$INSTANCE/" | grep -v '/HEAD$')
    fi

    if [ "$keep" = true ]; then
        echo "📌 Instance kept: $INSTANCE"
        echo "   isx shell $INSTANCE                                # open it again"
        echo "   git fetch $INSTANCE && git merge $INSTANCE/$BRANCH  # take its work"
        echo "   isx destroy $INSTANCE                              # delete it"
    else
        echo "🧹 Destroying instance $INSTANCE..."
        isx destroy "$INSTANCE" --skip-confirmation
        [ "$REMOTE_ADDED" = false ] || git -C "$REPO_DIR" remote remove "$INSTANCE" 2>/dev/null
    fi
}

echo "🌿 Creating instance $INSTANCE from $TEMPLATE..."
isx branch "$INSTANCE" --from "$TEMPLATE" --format=plain >/dev/null
trap _cleanup EXIT
trap 'exit 130' INT TERM

# isx adds a remote named after the instance to the checkout the template was cloned from
if ! git -C "$REPO_DIR" remote get-url "$INSTANCE" >/dev/null 2>&1; then
    git -C "$REPO_DIR" remote add "$INSTANCE" "isx://$INSTANCE/$INSTANCE_REPO"
    REMOTE_ADDED=true
fi

# The template holds the repository as it was when the template was built. Push the
# checked-out commit (which may be newer, or on another branch) and check out the branch.
echo "📤 Checking out '$BRANCH' ($(git rev-parse --short HEAD)) in the instance..."
for _ in $(seq 15); do _ssh true 2>/dev/null && break; sleep 2; done
git -C "$REPO_DIR" push -q --force "$INSTANCE" HEAD:refs/heads/isx-session
# The instance has no git identity unless a GitHub token is configured in isx; lend it yours
IDENTITY=""
for key in user.name user.email; do
    value="$(git -C "$REPO_DIR" config "$key" || true)"
    [ -z "$value" ] || IDENTITY+="git config $key >/dev/null || git config $key $(printf '%q' "$value"); "
done
_ssh "cd $INSTANCE_REPO && $IDENTITY git checkout -q -B $(printf '%q' "$BRANCH") isx-session && git branch -q -D isx-session"

# --- 4. The agent (the template's default action), until the user quits ---
isx run "$INSTANCE" || true
