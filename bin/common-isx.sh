#!/usr/bin/env bash
# common-isx.sh - Shared engine of the <agent>-isx launchers (bob-isx, claude-isx,
# gemini-isx, codex-isx, enmaas-isx). Sourced by a launcher, which first sets:
#   ISX_AGENT_TOOL   the agent's isx tool, e.g. gemini-cli (also its default action)
#   ISX_AGENT_DEFAULT_ACTION  optional default action override; defaults to ISX_AGENT_TOOL
#   ISX_AGENT_SHORT  short name used in template and instance names, e.g. gemini
#   ISX_AGENT_NAME   display name, e.g. "Gemini CLI"
#   ISX_AGENT_HEADLESS  the agent's non-interactive command, which gets the prompt
#                    as its last argument, e.g. "gemini -p"
#   ISX_AGENT_INTERACTIVE  the agent's interactive command with an initial prompt, as a
#                    printf format whose %s is the prompt, e.g. "gemini -i %s"
#   ISX_AGENT_CONFIG_DIR  the agent's config directory in the home directory, e.g. .gemini
#   ISX_AGENT_CONTEXT_FILE  the file in it that holds the agent's standing instructions
#                    (compiled from rules/), e.g. GEMINI.md; empty if the agent reads
#                    a rules/ directory instead
#   ISX_AGENT_SKILLS_DIR  where the agent looks for skills (default: skills/ in its config dir)
#
# Like the <agent>-sandbox launchers, but the sandbox is an isx (incus-spawn) instance
# instead of a podman container, so the agent gets a full Linux workstation.
#
#   1. Each repository and agent gets its own isx template (isx-<repo>-<hash of the
#      path>-<agent>), created on first use and reused afterwards. The template clones
#      the repository from this checkout (a `host-source`), so no remote or credentials
#      are needed. It inherits from tpl-java for Maven/Gradle projects, tpl-dev otherwise.
#   2. A branch (instance) of the template is created, the commit you have checked
#      out is pushed into it and your current branch is checked out there.
#   3. The rules and skills shipped with llm-sandbox (plus your own in the agent's
#      config directory) and logseq-tracker are copied into the instance.
#   4. The agent runs in the instance. When it exits, its commits are fetched and you
#      choose to merge them into your local branch, keep the instance or discard it.
#      Logseq logs written by logseq-tracker are synced to your Logseq graph.
#      An instance can't be recovered once destroyed, so you are always asked to confirm
#      before it is destroyed (except with -n, which runs unattended).
#
# Usage: <agent>-isx [--parent <template>] [--rebuild] [--resume] [--keep] [-n <prompt...> | <prompt...>]
#   --parent <template>  parent of the repository's template (default: auto-detected;
#                        env ISX_SANDBOX_PARENT). Only used when the template is created
#                        or rebuilt.
#   --rebuild            rebuild the repository's template from the current repository
#                        first, e.g. to refresh its pre-built state
#   --resume             list the instances kept from earlier sessions of this repository
#                        and ask whether to connect to one of them (a shell in it, where its
#                        agent session may still be running) or to create a new instance.
#                        Not with -n.
#   --keep               always keep the instance when the agent exits: nothing is merged or
#                        destroyed (no questions asked); its work is fetched and the commands
#                        to merge it or destroy the instance are printed. Works with -n.
#   -n, --non-interactive <prompt...>
#                        run the prompt unattended (the agent's headless mode, no tty, so
#                        it can be scripted or run in parallel) and merge the result back
#                        without asking. Must come last; everything after it is the prompt.
#                        SANDBOX_EXIT_ACTION=k keeps the instance instead, =n discards it.
#   <prompt...>          start the interactive agent with this initial prompt. Must come
#                        last; everything from the first non-option word is the prompt.
#
# review-pr --isx sets SANDBOX_RESTORE_REF (the ref to switch the repository back to once
# the instance has the code) and SANDBOX_LOCK_FD (a lock to release at the same point).
set -euo pipefail

# shellcheck source=common-sandbox.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common-sandbox.sh"  # rules, skills and Logseq helpers

CONFIG_DIR="$HOME/.config/incus-spawn"
PARENT="${ISX_SANDBOX_PARENT:-}"
REBUILD=false
RESUME=false
KEEP=false
NON_INTERACTIVE=false
PROMPT=""

die() { echo "ERROR: $*" >&2; exit 1; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        --parent)  [ "$#" -ge 2 ] || die "--parent needs a template name"; PARENT="$2"; shift 2 ;;
        --rebuild) REBUILD=true; shift ;;
        --resume)  RESUME=true; shift ;;
        --keep)    KEEP=true; shift ;;
        -n|--non-interactive)
            [ "$#" -ge 2 ] || die "$1 needs a prompt, e.g. $(basename "$0") $1 \"fix the failing test\""
            NON_INTERACTIVE=true; PROMPT="${*:2}"; break ;;
        -h|--help) sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        -*)        die "unknown option: $1 (see --help)" ;;
        *)         PROMPT="$*"; break ;;
    esac
done
[ "$RESUME" = false ] || [ "$NON_INTERACTIVE" = false ] || die "--resume asks questions, so it can't be used with -n"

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
    PARENT=tpl-dev
    for f in pom.xml mvnw build.gradle build.gradle.kts settings.gradle settings.gradle.kts gradlew; do
        [ -e "$REPO_DIR/$f" ] && { PARENT=tpl-java; break; }
    done
fi

# --- Resume: pick one of this repository's existing instances, or a new one ---
RESUME_INSTANCE=""
if [ "$RESUME" = true ]; then
    [ -r /dev/tty ] || die "--resume needs a terminal"
    names=() menu=()
    # isx list --format=plain: name status ipv4 parent runtime created ...
    while IFS=$'\t' read -r name status _ _ _ created _; do
        names+=("$name")
        menu+=("$(printf '  %d) %s (%s, created %s)' "${#names[@]}" "$name" "$status" "$created")")
    done < <(isx list --format=plain | awk -F'\t' -v t="$TEMPLATE" '$4 == t')
    if [ "${#names[@]}" -eq 0 ]; then
        echo "ℹ️ No existing instances of $TEMPLATE; creating a new one."
    else
        echo "Existing instances for this repository:"
        printf '%s\n' "${menu[@]}"
        read -r -p "👉 Connect to which one? [number / N: create a new instance (default)]: " choice </dev/tty || choice=""
        if [[ "$choice" =~ ^[1-9][0-9]*$ ]] && [ "$choice" -le "${#names[@]}" ]; then
            RESUME_INSTANCE="${names[$((choice - 1))]}"
            [ -z "$PROMPT" ] || echo "⚠️ Ignoring the prompt: it only applies to a new instance."
        elif [[ -n "$choice" && ! "$choice" =~ ^[nN] ]]; then
            die "invalid choice: $choice"
        fi
    fi
fi

# --- 2. The repository's template: create it if it's missing or changed, build it if needed ---
DEFINITION="name: $TEMPLATE
description: $(yaml_str "$ISX_AGENT_NAME sandbox for $REPO_DIR")
parent: $PARENT
packages:
  - python3
tools:
  - sshd
  - gh
  - $ISX_AGENT_TOOL
repos:
  - host-source: $(yaml_str "$REPO_DIR")
    path: ~/$INSTANCE_DIR_NAME
workdir: ~/$INSTANCE_DIR_NAME
default-action: ${ISX_AGENT_DEFAULT_ACTION:-$ISX_AGENT_TOOL}
"
# Resuming connects to an existing instance, so there is nothing to create or build
if [ -z "$RESUME_INSTANCE" ]; then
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
fi

# --- 3. A branch of it, on the user's branch (or the existing instance chosen above) ---
if [ -n "$RESUME_INSTANCE" ]; then
    INSTANCE="$RESUME_INSTANCE"
else
    INSTANCE="$ISX_AGENT_SHORT-$(sanitize "$REPO_NAME" 14)-$(sanitize "$BRANCH" 14)-$(date +%m%d%H%M%S)-$$"
fi
SESSION_REF="refs/remotes/$INSTANCE/$BRANCH"
SESSION_LOG_DIR="$LOGSEQ_LOG_DIR/$INSTANCE"
REMOTE_ADDED=false

_ssh() { ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$INSTANCE" "$@"; }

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
    local keep="$KEEP" discard=false action ref answer=n
    echo ""
    echo "🔍 Checking for work done in the instance..."

    # Commit uncommitted edits so they come back too
    if ! _ssh "cd $INSTANCE_REPO && if [ -n \"\$(git status --porcelain)\" ]; then
                   git add -A && git commit -q -m 'chore: snapshot uncommitted session changes'; fi"; then
        echo "⚠️ Could not commit the uncommitted changes in the instance (is it still running?)."
        keep=true
    fi

    # Logseq run logs, whatever happens to the instance (a discarded review still has its log)
    mkdir -p "$SESSION_LOG_DIR"
    _ssh "cd ~/.local/share/logseq-tracker 2>/dev/null && tar -c run_*.md 2>/dev/null" |
        tar -x -C "$SESSION_LOG_DIR" 2>/dev/null
    _sync_logseq_logs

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
        elif git -C "$REPO_DIR" merge-base --is-ancestor "$session_commit" "$INITIAL_COMMIT"; then
            echo "ℹ️ No changes made during this session."
        else
            echo "💡 $ISX_AGENT_NAME made commits on $BRANCH:"
            git -C "$REPO_DIR" log --oneline "$INITIAL_COMMIT..$session_commit"
            echo ""
            action=k
            if [ "$NON_INTERACTIVE" = true ]; then
                action="${SANDBOX_EXIT_ACTION:-y}"
            elif [ -r /dev/tty ]; then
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

    # A destroyed instance can't be recovered, so always ask first (a -n run is unattended)
    if [ "$keep" = false ] && [ "$NON_INTERACTIVE" = false ]; then
        [ -r /dev/tty ] && read -r -p "👉 Destroy instance $INSTANCE? This can't be undone [y/N]: " answer </dev/tty
        case "$answer" in
            [yY]*) ;;
            *)     keep=true ;;
        esac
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

if [ -n "$RESUME_INSTANCE" ]; then
    echo "🔌 Resuming instance $INSTANCE..."
    isx start "$INSTANCE"
    for _ in $(seq 15); do _ssh true 2>/dev/null && break; sleep 2; done
    # The instance's branch is the one to merge back into, wherever this checkout is now
    BRANCH="$(_ssh "cd $INSTANCE_REPO && git symbolic-ref --short -q HEAD")" ||
        die "could not read the checked-out branch of $INSTANCE."
    INITIAL_COMMIT="$(git -C "$REPO_DIR" rev-parse -q --verify "refs/heads/$BRANCH")" ||
        die "branch '$BRANCH' of $INSTANCE doesn't exist in $REPO_DIR."
    SESSION_REF="refs/remotes/$INSTANCE/$BRANCH"
    trap _cleanup EXIT
    trap 'exit 130' INT TERM
else
    echo "🌿 Creating instance $INSTANCE from $TEMPLATE..."
    isx branch "$INSTANCE" --from "$TEMPLATE" --format=plain >/dev/null
    trap _cleanup EXIT
    trap 'exit 130' INT TERM
    # isx hands an instance its credential proofs when it prepares it (as isx run and
    # isx shell do), which a headless run through ssh would otherwise skip
    isx start "$INSTANCE"
fi

# isx adds a remote named after the instance to the checkout the template was cloned from
if ! git -C "$REPO_DIR" remote get-url "$INSTANCE" >/dev/null 2>&1; then
    git -C "$REPO_DIR" remote add "$INSTANCE" "isx://$INSTANCE/$INSTANCE_REPO"
    REMOTE_ADDED=true
fi

# An existing instance already has its code, rules and skills: just connect to it. When
# the shell ends, the exit trap fetches its work and asks what to do with the instance.
if [ -n "$RESUME_INSTANCE" ]; then
    isx shell "$INSTANCE" || true
    exit 0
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
# The instance has no remotes. Give it origin and its branches (so origin/main exists and
# the branch tracks its upstream), which is what gh needs to find the branch's pull request.
ORIGIN_SETUP=""
origin_url="$(git -C "$REPO_DIR" config remote.origin.url || true)"
if [ -n "$origin_url" ]; then
    git -C "$REPO_DIR" push -q --force "$INSTANCE" 'refs/remotes/origin/*:refs/remotes/origin/*' ||
        echo "⚠️ Could not copy the origin/* branches to the instance."
    ORIGIN_SETUP=" && git remote add origin $(printf '%q' "$origin_url")"
    upstream_merge="$(git -C "$REPO_DIR" config "branch.$BRANCH.merge" || true)"
    if [ "$(git -C "$REPO_DIR" config "branch.$BRANCH.remote" || true)" = origin ] && [ -n "$upstream_merge" ]; then
        ORIGIN_SETUP+=" && git config branch.$(printf '%q' "$BRANCH").remote origin"
        ORIGIN_SETUP+=" && git config branch.$(printf '%q' "$BRANCH").merge $(printf '%q' "$upstream_merge")"
    fi
fi
_ssh "cd $INSTANCE_REPO && $IDENTITY git checkout -q -B $(printf '%q' "$BRANCH") isx-session && git branch -q -D isx-session$ORIGIN_SETUP"

# The instance has what it needs from the checkout, so a caller (review-pr) that
# switched it to another branch can have it back, and release its lock
if [ -n "${SANDBOX_RESTORE_REF:-}" ]; then
    git -C "$REPO_DIR" checkout -q "$SANDBOX_RESTORE_REF" ||
        echo "⚠️ Could not switch back to '$SANDBOX_RESTORE_REF'; '$REPO_DIR' remains on '$BRANCH'." >&2
fi
_release_setup_lock

# --- 4. Rules, skills and logseq-tracker ---
# Laid out as in the home directory and copied over in one go. The shipped ones go in
# first, the host's own (if any) are layered on top, as in the -sandbox launchers.
echo "📜 Copying rules and skills to the instance..."
STAGE_DIR="$(mktemp -d)"
SKILLS_DIR="${ISX_AGENT_SKILLS_DIR:-$ISX_AGENT_CONFIG_DIR/skills}"
seed_shipped skills "$STAGE_DIR/$SKILLS_DIR"
seed_from_host "$HOME/$(dirname "$SKILLS_DIR")" "$STAGE_DIR/$(dirname "$SKILLS_DIR")" "$(basename "$SKILLS_DIR")"
if [ -n "$ISX_AGENT_CONTEXT_FILE" ]; then
    mkdir -p "$STAGE_DIR/$ISX_AGENT_CONFIG_DIR"
    compile_rules "$STAGE_DIR/$ISX_AGENT_CONFIG_DIR/$ISX_AGENT_CONTEXT_FILE" \
        "$SHIPPED_RULES_DIR" "$HOME/$ISX_AGENT_CONFIG_DIR/rules"
else
    seed_shipped rules "$STAGE_DIR/$ISX_AGENT_CONFIG_DIR/rules"
    seed_from_host "$HOME/$ISX_AGENT_CONFIG_DIR" "$STAGE_DIR/$ISX_AGENT_CONFIG_DIR" rules
fi
mkdir -p "$STAGE_DIR/.local/bin"
cp -L "$_COMMON_SANDBOX_DIR/../share/logseq-tracker" "$_COMMON_SANDBOX_DIR/../share/bob-prompt" "$STAGE_DIR/.local/bin/"
tar -C "$STAGE_DIR" -ch . | ssh -o BatchMode=yes "$INSTANCE" 'tar -x -C ~'
rm -rf "$STAGE_DIR"

# --- 5. The agent until the user quits (its default action), or the prompt is done ---
status=0
if [ "$NON_INTERACTIVE" = true ]; then
    # a login shell, which has the environment isx sets up for the agent
    _ssh "bash -lc $(printf '%q' "cd $INSTANCE_REPO && $ISX_AGENT_HEADLESS $(printf '%q' "$PROMPT")")" || status=$?
elif [ -n "$PROMPT" ]; then
    # isx run takes no prompt, so start the agent in the instance's own login shell
    # shellcheck disable=SC2059  # the format is the launcher's
    printf -v agent_cmd "$ISX_AGENT_INTERACTIVE" "$(printf '%q' "$PROMPT")"
    ssh -t -o BatchMode=yes "$INSTANCE" "bash -lc $(printf '%q' "cd $INSTANCE_REPO && $agent_cmd")" || true
else
    isx run "$INSTANCE" || true
fi
[ "$status" -eq 0 ] || exit "$status"
