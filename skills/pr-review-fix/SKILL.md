---
name: pr-review-fix
description: Review a GitHub Pull Request by ID (code diff and reviewer comments), fix valid issues, and log every finding, comment triage decision, and resolution in Logseq format via logseq-tracker. Use when the user provides a PR number/ID and asks to review, triage PR comments, and fix issues on a PR.
---

Review the changes and reviewer comments on a GitHub Pull Request (given by PR ID), **fix** valid problems, and record each finding, comment decision, and resolution in a Logseq-format log with `logseq-tracker` as you go.

## 1. Fetch the PR and pin the changes

Read the PR number/ID provided by the user (`<PR_ID>`). Fetch PR metadata, branch names, diff, and all reviewer comments via `gh`:

```bash
gh pr view <PR_ID> --json number,title,baseRefName,headRefName,url,body,reviews,comments
gh api repos/{owner}/{repo}/pulls/<PR_ID>/comments
gh pr diff <PR_ID>
```

Check out or verify you are on the PR's head branch (`<BRANCH>` = `headRefName`) with a clean working tree before making edits (`gh pr checkout <PR_ID>` if not already checked out). If there are no code changes and no unresolved reviewer comments to address, say so and stop. Do not start a log.

## 2. Start the log

Use `pr-<PR_ID>` (or `<BRANCH>`) as `--ref`, and `pr-review-fix` as the action:

```bash
logseq-tracker init --ref "pr-<PR_ID>" --action pr-review-fix --repo "<OWNER/REPO>" --title "PR #<PR_ID> review and fix (<BRANCH>)"
```

If `logseq-tracker` is missing, say so and carry on without logging.

## 3. Triage PR reviewer comments

Go through every review comment, review summary, and inline diff comment from the PR (ignore resolved/outdated threads unless still applicable). For **each** reviewer comment:

1. Evaluate whether the comment identifies a real bug, edge case, design/style violation, or valid improvement against the actual code.
2. Record the comment in `logseq-tracker` with `path:line` first (or `PR#<PR_ID>` if general), summarizing the reviewer's point and your decision:
   `logseq-tracker update --ref "pr-<PR_ID>" --action pr-review-fix --finding "path/file.ext:42 [PR Comment by @author] <summary of comment> | Decision: <Fix / Won't fix / Needs input> - <rationale>" --severity <high|medium|low|info>`
   The command prints `Added finding #N`.
3. **If the comment requires a fix and is clear/safe:** make the minimal fix, then mark it done and record the file:
   `logseq-tracker update --ref "pr-<PR_ID>" --action pr-review-fix --resolve N --file "path/file.ext"`
4. **If the comment is invalid, already addressed, or strictly stylistic/subjective:** leave it unresolved or mark resolved with rationale in the finding text depending on whether follow-up is needed (if no action is required, note why in the decision and either `--resolve N` with a note or leave `TODO` if it needs human discussion).

## 4. Review the PR code diff and fix

Go through the remaining PR diff file by file (focusing on lines not already covered by reviewer comments). Look for: bugs and logic errors, unhandled errors and edge cases, resource leaks, concurrency problems, security issues (injection, secrets, unsafe input), broken or missing tests, and violations of documented repo standards (`CONTRIBUTING.md`, `CODING_STANDARDS.md`, etc.). Only review lines this PR changed (and what they directly affect). Do not review or refactor unrelated code.

For **each** problem found during your own review, as soon as you find it:

1. Record it, with `path:line` first:
   `logseq-tracker update --ref "pr-<PR_ID>" --action pr-review-fix --finding "path/file.ext:42 <what is wrong and why>" --severity <high|medium|low|info>`
   The command prints `Added finding #N`.
2. If the fix is clear and safe, make the minimal fix, then mark it done and record the file:
   `logseq-tracker update --ref "pr-<PR_ID>" --action pr-review-fix --resolve N --file "path/file.ext"`
3. If it needs a decision, a bigger refactor, or is only a judgement call, **leave it unresolved** (it stays `TODO` in the log) and do not change code.

Add a short running synopsis now and then:
`logseq-tracker update --ref "pr-<PR_ID>" --action pr-review-fix --synopsis "Triaged 4 PR comments, reviewed 3 of 7 files; 3 fixed"`

To correct or drop a finding you already logged:
`logseq-tracker update --ref "pr-<PR_ID>" --action pr-review-fix --edit N --finding "path/file.ext:42 <corrected text>" [--severity <level>]`
`logseq-tracker update --ref "pr-<PR_ID>" --action pr-review-fix --remove N`

Keep fixes small and in the existing style. Do not commit or push unless the user asked.

## 5. Verify

Run the project's relevant build/tests/lint for the files you changed, and record the result as soon as you have it:
`logseq-tracker update --ref "pr-<PR_ID>" --action pr-review-fix --verify "<command> -> <result>"`

If checks fail because of your fixes, repair them or revert that fix and update the finding/synopsis to leave it unresolved.

## 6. Finish the log and report

```bash
logseq-tracker finish --ref "pr-<PR_ID>" --action pr-review-fix --status completed --synopsis "<comments triaged / findings found / fixed / left open>" --verify "<test command and result>" --branch "<BRANCH>"
```

Use `--status failed` with the reason if the review could not be completed.

Then print the final log with `logseq-tracker show --ref "pr-<PR_ID>" --action pr-review-fix` and summarize for the user:
- Each PR reviewer comment and the decision made (fixed vs. skipped and why)
- Additional issues found in code review (fixed vs. left open)
- The log file path
