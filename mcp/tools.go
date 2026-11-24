package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type application struct {
	executable string
	binDir     string
	stateDir   string
}

type reviewInput struct {
	Directory string  `json:"directory" jsonschema:"Absolute path to a local Git checkout"`
	PRNumber  int     `json:"pr_number" jsonschema:"Positive pull request number"`
	Agent     string  `json:"agent" jsonschema:"bob, gemini, claude, codex, antigravity, or enmaas"`
	Isx       bool    `json:"isx,omitempty" jsonschema:"Use an isx instance instead of a container"`
	BatchID   *string `json:"batch_id,omitempty" jsonschema:"Optional review batch identifier"`
}

type rebuildInput struct {
	Repository  string   `json:"repository" jsonschema:"Explicit GitHub repository OWNER/REPO"`
	Targets     []string `json:"targets" jsonschema:"PR numbers as strings, PR URLs, or Actions run/job URLs"`
	Debug       bool     `json:"debug,omitempty"`
	DryRun      bool     `json:"dry_run,omitempty" jsonschema:"Preview without changing GitHub"`
	PostComment bool     `json:"post_comment,omitempty" jsonschema:"Explicitly enable a PR comment; default false"`
	Comment     *string  `json:"comment,omitempty" jsonschema:"Override default comment text; requires post_comment"`
}

type statusInput struct {
	JobID  string `json:"job_id"`
	Offset int64  `json:"offset,omitempty" jsonschema:"Byte offset; default zero"`
	Limit  *int   `json:"limit,omitempty" jsonschema:"Bytes to read, 1..65536; default 16384"`
}

type jobStarted struct {
	JobID  string `json:"job_id"`
	Status string `json:"status"`
}

func (app *application) server() *mcp.Server {
	server := mcp.NewServer(&mcp.Implementation{Name: "llm-sandbox", Version: version}, nil)
	mcp.AddTool(server, &mcp.Tool{Name: "review_pr", Description: "Start an unattended PR review in an absolute local Git checkout. Session edits are discarded. Requires authenticated gh and the selected sandbox/isx launcher. Returns a job_id for job_status."},
		func(ctx context.Context, _ *mcp.CallToolRequest, input reviewInput) (*mcp.CallToolResult, jobStarted, error) {
			result, err := app.startReview(ctx, "review-pr", input)
			return nil, result, err
		})
	mcp.AddTool(server, &mcp.Tool{Name: "pr_review_fix", Description: "Review a PR and its comments, fix valid issues, and merge into its local PR branch without pushing. Runs unattended. On merge failure the launcher preserves the session; inspect output even on exit_code 0. Returns a job_id for job_status."},
		func(ctx context.Context, _ *mcp.CallToolRequest, input reviewInput) (*mcp.CallToolResult, jobStarted, error) {
			result, err := app.startReview(ctx, "pr-review-fix", input)
			return nil, result, err
		})
	mcp.AddTool(server, &mcp.Tool{Name: "rebuild_pr", Description: "Requeue GitHub Actions build jobs using rebuild-pr.sh. Requires explicit repository OWNER/REPO. Comments are off unless post_comment=true. dry_run previews without changing GitHub. Returns a job_id; completion means requeued, not build finished."},
		func(_ context.Context, _ *mcp.CallToolRequest, input rebuildInput) (*mcp.CallToolResult, jobStarted, error) {
			result, err := app.startRebuild(input)
			return nil, result, err
		})
	mcp.AddTool(server, &mcp.Tool{Name: "job_status", Description: "Read persistent job state, exit code, and combined stdout/stderr, including after reconnect. Use next_offset to continue reading bytes. completed, failed, and interrupted are terminal. Process success does not guarantee a merge or successful CI build.", Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true}},
		func(_ context.Context, _ *mcp.CallToolRequest, input statusInput) (*mcp.CallToolResult, jobOutput, error) {
			result, err := app.jobStatus(input)
			return nil, result, err
		})
	return server
}

var batchPattern = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)
var repositoryPattern = regexp.MustCompile(`^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$`)

func (app *application) startReview(ctx context.Context, script string, input reviewInput) (jobStarted, error) {
	if input.PRNumber <= 0 {
		return jobStarted{}, fmt.Errorf("pr_number must be a positive integer")
	}
	switch input.Agent {
	case "bob", "gemini", "claude", "codex", "antigravity", "enmaas":
	default:
		return jobStarted{}, fmt.Errorf("unknown agent %q", input.Agent)
	}
	if (input.Isx && input.Agent == "antigravity") || (!input.Isx && input.Agent == "enmaas") {
		return jobStarted{}, fmt.Errorf("antigravity requires containers; enmaas requires isx")
	}
	if input.BatchID != nil && !batchPattern.MatchString(*input.BatchID) {
		return jobStarted{}, fmt.Errorf("batch_id may contain only letters, digits, '.', '_' and '-'")
	}
	if err := validateDirectory(input.Directory); err != nil {
		return jobStarted{}, err
	}
	output, err := exec.CommandContext(ctx, "git", "-C", input.Directory, "rev-parse", "--is-inside-work-tree").Output()
	if err != nil || strings.TrimSpace(string(output)) != "true" {
		return jobStarted{}, fmt.Errorf("directory must be a local Git checkout")
	}
	arguments := []string{"--non-interactive"}
	if input.Isx {
		arguments = append(arguments, "--isx")
	}
	if input.BatchID != nil {
		arguments = append(arguments, "--batch", *input.BatchID)
	}
	arguments = append(arguments, strconv.Itoa(input.PRNumber), input.Agent)
	return app.startJob(script, arguments, input.Directory)
}

func (app *application) startRebuild(input rebuildInput) (jobStarted, error) {
	if !repositoryPattern.MatchString(input.Repository) {
		return jobStarted{}, fmt.Errorf("repository must be OWNER/REPO")
	}
	if len(input.Targets) == 0 {
		return jobStarted{}, fmt.Errorf("targets must contain PR numbers or PR/run/job URLs")
	}
	for _, target := range input.Targets {
		if target == "" || strings.HasPrefix(target, "-") {
			return jobStarted{}, fmt.Errorf("targets must contain PR numbers or PR/run/job URLs")
		}
	}
	if input.Comment != nil && !input.PostComment {
		return jobStarted{}, fmt.Errorf("comment requires post_comment=true")
	}
	arguments := []string{"--repo", input.Repository}
	if input.Debug {
		arguments = append(arguments, "--debug")
	}
	if input.DryRun {
		arguments = append(arguments, "--dry-run")
	}
	if !input.PostComment {
		arguments = append(arguments, "--no-comment")
	} else if input.Comment != nil {
		arguments = append(arguments, "--comment="+*input.Comment)
	}
	directory, err := os.Getwd()
	if err != nil {
		return jobStarted{}, err
	}
	arguments = append(arguments, "--")
	return app.startJob("rebuild-pr.sh", append(arguments, input.Targets...), directory)
}

func validateDirectory(directory string) error {
	info, err := os.Stat(directory)
	if !filepath.IsAbs(directory) || err != nil || !info.IsDir() {
		return fmt.Errorf("directory must be an existing absolute local directory")
	}
	return nil
}
