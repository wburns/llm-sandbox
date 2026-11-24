#!/usr/bin/env bash
#
# rebuild-pr.sh - Rebuilds a PR in GitHub Actions by requeueing its build job.
# Requires: gh (GitHub CLI) authenticated via `gh auth login`.
#
set -euo pipefail

DEFAULT_REPO="infinispan/infinispan"
DEFAULT_COMMENT="Restarting the build since part of the build was flaky."

show_help() {
  cat <<'EOF'
Usage: rebuild-pr.sh [OPTIONS] <PR-NUMBER | PR-URL | JOB-URL | RUN-URL> ...

Rebuild a pull request in GitHub Actions by requeueing its build job.

Arguments:
  <PR-NUMBER | PR-URL | JOB-URL | RUN-URL>
    One or more PR numbers (e.g. 18585 or #18585), PR URLs,
    or GitHub Actions job/run URLs.

Options:
  -R, --repo OWNER/REPO   GitHub repository (default: infinispan/infinispan, or from URL/git)
  -m, --comment TEXT      PR comment body (default: "Restarting the build since part of the build was flaky.")
      --no-comment        Do not post a comment to the PR
  -d, --debug             Rerun with debug logging enabled
  -n, --dry-run           Show what job would be rerun without triggering it
  -h, --help              Show this help message

Examples:
  rebuild-pr.sh 18585
  rebuild-pr.sh https://github.com/infinispan/infinispan/pull/18585
  rebuild-pr.sh https://github.com/infinispan/infinispan/actions/runs/44430121065/job/135245206981?pr=18585
  rebuild-pr.sh --repo infinispan/infinispan 18585
  rebuild-pr.sh --dry-run 18585
EOF
}

check_gh() {
  if ! command -v gh >/dev/null 2>&1; then
    echo "rebuild-pr: gh is required; install GitHub CLI and run gh auth login" >&2
    exit 1
  fi
}

detect_default_repo() {
  local detected
  detected=$(gh repo set-default -v 2>/dev/null || true)
  if [[ -n "$detected" && "$detected" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "$detected"
    return
  fi

  local git_remote
  git_remote=$(git config --get remote.origin.url 2>/dev/null || true)
  if [[ -n "$git_remote" ]]; then
    local repo_pattern='github\.com[:/]([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(\.git)?$'
    if [[ "$git_remote" =~ $repo_pattern ]]; then
      echo "${BASH_REMATCH[1]}"
      return
    fi
  fi

  echo "$DEFAULT_REPO"
}

rebuild_target() {
  local target="$1"
  local explicit_repo="$2"
  local comment_body="$3"
  local post_comment="$4"
  local debug="$5"
  local dry_run="$6"

  local repo=""
  local run_id=""
  local job_id=""
  local pr_number=""
  local pr_title=""
  local job_name=""
  local job_status=""
  local job_conclusion=""
  local job_url=""
  local run_title=""
  local head_branch=""

  local job_url_pattern='^https?://[^/]+/([^/]+/[^/]+)/actions/runs/([0-9]+)/jobs?/([0-9]+)'
  local run_url_pattern='^https?://[^/]+/([^/]+/[^/]+)/actions/runs/([0-9]+)'
  local pr_url_pattern='^https?://[^/]+/([^/]+/[^/]+)/pull/([0-9]+)'
  local pr_num_pattern='^#?([0-9]+)$'
  local pr_param_pattern='[?&]pr=([0-9]+)'

  if [[ "$target" =~ $job_url_pattern ]]; then
    repo="${BASH_REMATCH[1]}"
    run_id="${BASH_REMATCH[2]}"
    job_id="${BASH_REMATCH[3]}"
    if [[ "$target" =~ $pr_param_pattern ]]; then
      pr_number="${BASH_REMATCH[1]}"
    fi
  elif [[ "$target" =~ $run_url_pattern ]]; then
    repo="${BASH_REMATCH[1]}"
    run_id="${BASH_REMATCH[2]}"
    if [[ "$target" =~ $pr_param_pattern ]]; then
      pr_number="${BASH_REMATCH[1]}"
    fi
  elif [[ "$target" =~ $pr_url_pattern ]]; then
    repo="${BASH_REMATCH[1]}"
    pr_number="${BASH_REMATCH[2]}"
  elif [[ "$target" =~ $pr_num_pattern ]]; then
    pr_number="${BASH_REMATCH[1]}"
  else
    echo "rebuild-pr: unrecognized argument: $target" >&2
    echo "Expected a PR number (#123), PR URL, or Actions run/job URL." >&2
    return 1
  fi

  # Apply explicit repo override if provided
  if [[ -n "$explicit_repo" ]]; then
    repo="$explicit_repo"
  elif [[ -z "$repo" ]]; then
    repo=$(detect_default_repo)
  fi

  # If we have a PR number, fetch PR metadata (title, headRefOid, headRefName)
  local head_sha=""
  local pr_url=""
  if [[ -n "$pr_number" ]]; then
    local pr_meta
    if ! pr_meta=$(gh pr view "$pr_number" --repo "$repo" \
        --json number,title,headRefOid,headRefName,url,state \
        --jq '"\(.number)\t\(.headRefOid)\t\(.headRefName)\t\(.state)\t\(.url)\t\(.title)"' 2>/dev/null); then
      echo "rebuild-pr: PR #$pr_number not found in $repo" >&2
      return 1
    fi
    IFS=$'\t' read -r pr_number head_sha head_branch pr_state pr_url pr_title <<< "$pr_meta"

    if [[ "$pr_state" != "OPEN" ]]; then
      echo "rebuild-pr: Note: PR #$pr_number is $pr_state ($pr_url)" >&2
    fi
  fi

  # If we don't have run_id yet, find the pull_request Build workflow run for this PR
  if [[ -z "$run_id" ]]; then
    if [[ -z "$head_sha" ]]; then
      echo "rebuild-pr: could not determine commit SHA for $target" >&2
      return 1
    fi

    local run_meta
    local jq_run_filter='[
      .workflow_runs[]
      | select(
          (.event == "pull_request" or .event == "pull_request_target")
          and (
            ((.name | ascii_downcase) == "build")
            or (.path == ".github/workflows/on_propen_push_do_build.yml")
          )
        )
    ] | first // empty | "\(.id)\t\(.name)\t\(.display_title // .name)\t\(.status)\t\(.conclusion // "")\t\(.html_url)\t\(.head_branch // "")"'

    run_meta=$(gh api --method GET "repos/$repo/actions/runs" \
      -f "head_sha=$head_sha" -f per_page=100 \
      --jq "$jq_run_filter" 2>/dev/null || true)

    if [[ -z "$run_meta" ]]; then
      echo "rebuild-pr: no pull_request Build workflow run found on PR #${pr_number:-unknown} in $repo" >&2
      return 1
    fi

    IFS=$'\t' read -r run_id run_workflow_name run_title run_status run_conclusion run_html_url run_branch <<< "$run_meta"
    if [[ -z "$head_branch" ]]; then
      head_branch="$run_branch"
    fi
  fi

  # If we don't have job_id yet, find the build job within run_id
  if [[ -z "$job_id" ]]; then
    local jq_job_filter='[
      .jobs[]
      | select((.name | ascii_downcase) == "build")
    ] | first // empty | "\(.id)\t\(.name)\t\(.status)\t\(.conclusion // "")\t\(.html_url)"'

    local job_meta
    job_meta=$(gh api --method GET "repos/$repo/actions/runs/$run_id/jobs" \
      --jq "$jq_job_filter" 2>/dev/null || true)

    if [[ -z "$job_meta" ]]; then
      echo "rebuild-pr: build job not found in workflow run $run_id" >&2
      return 1
    fi

    IFS=$'\t' read -r job_id job_name job_status job_conclusion job_url <<< "$job_meta"
  else
    # If job_id was already known (from job URL), fetch its metadata
    local job_meta
    if job_meta=$(gh api --method GET "repos/$repo/actions/jobs/$job_id" \
        --jq '"\(.id)\t\(.name)\t\(.status)\t\(.conclusion // "")\t\(.html_url)\t\(.run_id)\t\(.head_branch // "")"' 2>/dev/null); then
      IFS=$'\t' read -r job_id job_name job_status job_conclusion job_url run_id job_branch <<< "$job_meta"
      if [[ -z "$head_branch" ]]; then
        head_branch="$job_branch"
      fi
    fi
  fi

  # If PR number or head_branch was not provided, look up run details
  if [[ (-z "$pr_number" || -z "$head_branch") && -n "$run_id" ]]; then
    local run_info
    if run_info=$(gh api --method GET "repos/$repo/actions/runs/$run_id" \
        --jq '"\(.head_branch // "")\t\(.display_title // .name // "")\t\(.pull_requests[0].number // "")"' 2>/dev/null); then
      local run_b run_t run_p
      IFS=$'\t' read -r run_b run_t run_p <<< "$run_info"
      if [[ -z "$head_branch" ]]; then head_branch="$run_b"; fi
      if [[ -z "$run_title" ]]; then run_title="$run_t"; fi
      if [[ -z "$pr_number" && -n "$run_p" ]]; then pr_number="$run_p"; fi
    fi
  fi

  # If PR number was not provided (e.g. bare run URL), try to locate PR by branch
  if [[ -z "$pr_number" && -n "$head_branch" ]]; then
    local pr_lookup
    pr_lookup=$(gh pr list --repo "$repo" --head "$head_branch" --json number,title,url --jq '.[0] | "\(.number)\t\(.url)\t\(.title)"' 2>/dev/null || true)
    if [[ -n "$pr_lookup" ]]; then
      IFS=$'\t' read -r pr_number pr_url pr_title <<< "$pr_lookup"
    fi
  fi

  # Determine canonical URL for display
  local display_job_url="https://github.com/$repo/actions/runs/$run_id/job/$job_id"
  if [[ -n "$pr_number" ]]; then
    display_job_url="${display_job_url}?pr=$pr_number"
  fi

  # Inform user if the job is already active
  if [[ "$job_status" == "in_progress" || "$job_status" == "queued" ]]; then
    echo "rebuild-pr: Notice: Job $job_id ($job_name) is already $job_status" >&2
  fi

  if [[ "$dry_run" == true ]]; then
    echo "[dry-run] Would requeue job $job_name (ID: $job_id) in run $run_id for ${pr_number:+PR #$pr_number in }$repo"
    echo "  Job URL: $display_job_url"
    if [[ "$post_comment" == true && -n "$pr_number" ]]; then
      echo "  Comment: Would post \"$comment_body\" to PR #$pr_number"
    fi
    return 0
  fi

  # Prepare API call to requeue job
  local rerun_args=( "repos/$repo/actions/jobs/$job_id/rerun" )
  if [[ "$debug" == true ]]; then
    rerun_args+=( "-F" "enable_debug_logging=true" )
  fi

  if ! gh api --method POST "${rerun_args[@]}" >/dev/null; then
    echo "rebuild-pr: failed to requeue job $job_id in $repo" >&2
    return 1
  fi

  echo "✓ Requeued build job in $repo${pr_number:+ for PR #$pr_number}"
  if [[ -n "$pr_title" ]]; then
    echo "  PR: $pr_title"
  fi
  echo "  Job: ${job_name:-build} (ID: $job_id)"
  echo "  Run: ${run_title:-Run #$run_id} (ID: $run_id)"
  echo "  URL: $display_job_url"

  # Post comment to PR if enabled and PR number is known
  if [[ "$post_comment" == true && -n "$pr_number" ]]; then
    local comment_res
    if comment_res=$(gh pr comment "$pr_number" --repo "$repo" --body "$comment_body" 2>/dev/null); then
      echo "  Comment: ${comment_res:-Posted comment to PR #$pr_number}"
    else
      echo "rebuild-pr: warning: failed to post comment to PR #$pr_number" >&2
    fi
  fi

  return 0
}

main() {
  check_gh

  local repo=""
  local comment_body="$DEFAULT_COMMENT"
  local post_comment=true
  local debug=false
  local dry_run=false
  local targets=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help)
        show_help
        exit 0
        ;;
      -R|--repo)
        if [[ $# -lt 2 || "$2" == -* ]]; then
          echo "rebuild-pr: --repo requires an OWNER/REPO argument" >&2
          exit 1
        fi
        repo="$2"
        shift 2
        ;;
      --repo=*)
        repo="${1#*=}"
        shift
        ;;
      -m|--comment)
        if [[ $# -lt 2 || "$2" == -* ]]; then
          echo "rebuild-pr: --comment requires comment text" >&2
          exit 1
        fi
        comment_body="$2"
        post_comment=true
        shift 2
        ;;
      --comment=*)
        comment_body="${1#*=}"
        post_comment=true
        shift
        ;;
      --no-comment)
        post_comment=false
        shift
        ;;
      -d|--debug)
        debug=true
        shift
        ;;
      -n|--dry-run)
        dry_run=true
        shift
        ;;
      --)
        shift
        while [[ $# -gt 0 ]]; do
          targets+=("$1")
          shift
        done
        break
        ;;
      -*)
        echo "rebuild-pr: unknown option: $1" >&2
        echo "Run 'rebuild-pr.sh --help' for usage." >&2
        exit 1
        ;;
      *)
        targets+=("$1")
        shift
        ;;
    esac
  done

  if [[ ${#targets[@]} -eq 0 ]]; then
    echo "rebuild-pr: missing PR number, PR URL, or job/run URL" >&2
    echo "Run 'rebuild-pr.sh --help' for usage." >&2
    exit 1
  fi

  local failure_count=0
  for target in "${targets[@]}"; do
    if ! rebuild_target "$target" "$repo" "$comment_body" "$post_comment" "$debug" "$dry_run"; then
      failure_count=$((failure_count + 1))
    fi
  done

  if [[ $failure_count -gt 0 ]]; then
    exit 1
  fi
}

main "$@"
