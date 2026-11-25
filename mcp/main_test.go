package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

var testExecutable string

func TestMain(m *testing.M) {
	directory, err := os.MkdirTemp("", "pr-mcp-tests-*")
	if err != nil {
		panic(err)
	}
	testExecutable = filepath.Join(directory, "llm-sandbox-mcp")
	command := exec.Command(filepath.Join(runtime.GOROOT(), "bin", "go"), "build", "-o", testExecutable, ".")
	command.Stdout, command.Stderr = os.Stdout, os.Stderr
	if err := command.Run(); err != nil {
		_ = os.RemoveAll(directory)
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	code := m.Run()
	_ = os.RemoveAll(directory)
	os.Exit(code)
}

type fixture struct {
	app  *application
	repo string
}

func setup(t *testing.T) fixture {
	t.Helper()
	root := t.TempDir()
	binDir := filepath.Join(root, "bin")
	libexec := filepath.Join(root, "libexec")
	for _, directory := range []string{binDir, libexec} {
		if err := os.Mkdir(directory, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	data, err := os.ReadFile(testExecutable)
	if err != nil {
		t.Fatal(err)
	}
	executable := filepath.Join(libexec, "llm-sandbox-mcp")
	if err := os.WriteFile(executable, data, 0o755); err != nil {
		t.Fatal(err)
	}
	repo := filepath.Join(root, "repo with spaces")
	if err := os.Mkdir(repo, 0o755); err != nil {
		t.Fatal(err)
	}
	if out, err := exec.Command("git", "-C", repo, "init", "-q").CombinedOutput(); err != nil {
		t.Fatalf("git init: %s: %v", out, err)
	}
	return fixture{app: &application{executable: executable, binDir: binDir, stateDir: filepath.Join(root, "state")}, repo: repo}
}

func (f fixture) stub(t *testing.T, name, body string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(f.app.binDir, name), []byte("#!/usr/bin/env bash\nset -eu\n"+body+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
}

func (f fixture) connect(t *testing.T) *mcp.ClientSession {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	t.Cleanup(cancel)
	command := exec.Command(f.app.executable)
	command.Env = append(os.Environ(), "LLM_SANDBOX_MCP_STATE_DIR="+f.app.stateDir)
	command.Stderr = os.Stderr
	client := mcp.NewClient(&mcp.Implementation{Name: "test-client", Version: "1.0.0"}, nil)
	session, err := client.Connect(ctx, &mcp.CommandTransport{Command: command}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = session.Close() })
	return session
}

func call(t *testing.T, session *mcp.ClientSession, name string, input any) map[string]any {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	result, err := session.CallTool(ctx, &mcp.CallToolParams{Name: name, Arguments: input})
	if err != nil {
		t.Fatal(err)
	}
	if result.IsError || len(result.Content) == 0 {
		t.Fatalf("%s failed: %+v", name, result)
	}
	var value map[string]any
	if err := json.Unmarshal([]byte(result.Content[0].(*mcp.TextContent).Text), &value); err != nil {
		t.Fatal(err)
	}
	return value
}

func (f fixture) wait(t *testing.T, id string) jobOutput {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		value, err := f.app.jobStatus(statusInput{JobID: id})
		if err != nil {
			t.Fatal(err)
		}
		if value.Status == "completed" || value.Status == "failed" || value.Status == "interrupted" {
			return value
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("worker did not finish")
	return jobOutput{}
}

func TestStdioTools(t *testing.T) {
	f := setup(t)
	for _, script := range []string{"review-pr", "pr-review-fix", "rebuild-pr.sh"} {
		f.stub(t, script, `printf '%s\n' "$@"`)
	}
	session := f.connect(t)
	listed, err := session.ListTools(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	names := map[string]bool{}
	for _, tool := range listed.Tools {
		names[tool.Name] = true
	}
	if !reflect.DeepEqual(names, map[string]bool{"review_pr": true, "pr_review_fix": true, "rebuild_pr": true, "job_status": true}) {
		t.Fatalf("unexpected tools: %v", names)
	}
	batch := "batch-1"
	for _, test := range []struct {
		name   string
		input  any
		output string
	}{
		{"review_pr", reviewInput{Directory: f.repo, PRNumber: 42, Agent: "codex", BatchID: &batch}, "--non-interactive\n--batch\nbatch-1\n42\ncodex\n"},
		{"pr_review_fix", reviewInput{Directory: f.repo, PRNumber: 8, Agent: "enmaas", Isx: true}, "--non-interactive\n--isx\n8\nenmaas\n"},
		{"rebuild_pr", rebuildInput{Repository: "owner/repo", Targets: []string{"42"}, Debug: true, DryRun: true}, "--repo\nowner/repo\n--debug\n--dry-run\n--no-comment\n--\n42\n"},
	} {
		t.Run(test.name, func(t *testing.T) {
			started := call(t, session, test.name, test.input)
			id := started["job_id"].(string)
			status := f.wait(t, id)
			if status.Status != "completed" || status.ExitCode == nil || *status.ExitCode != 0 || status.Output != test.output {
				t.Fatalf("unexpected job: %+v", status)
			}
			wire := call(t, session, "job_status", statusInput{JobID: id})
			if wire["output"] != test.output || wire["status"] != "completed" {
				t.Fatalf("unexpected wire status: %v", wire)
			}
		})
	}
}

func TestReconnectAndPagination(t *testing.T) {
	f := setup(t)
	f.stub(t, "review-pr", "sleep 0.15; echo survived")
	session := f.connect(t)
	started := call(t, session, "review_pr", reviewInput{Directory: f.repo, PRNumber: 42, Agent: "codex"})
	if err := session.Close(); err != nil {
		t.Fatal(err)
	}
	id := started["job_id"].(string)
	status := f.wait(t, id)
	if status.Status != "completed" || status.Output != "survived\n" {
		t.Fatalf("job did not survive disconnect: %+v", status)
	}
	reconnected := f.connect(t)
	limit := 4
	chunk := call(t, reconnected, "job_status", statusInput{JobID: id, Limit: &limit})
	rest := call(t, reconnected, "job_status", statusInput{JobID: id, Offset: int64(chunk["next_offset"].(float64))})
	if chunk["has_more"] != true || chunk["output"].(string)+rest["output"].(string) != status.Output {
		t.Fatalf("incorrect pagination: %v, %v", chunk, rest)
	}
}

func TestFailureAndLiteralArguments(t *testing.T) {
	f := setup(t)
	f.stub(t, "pr-review-fix", "echo problem >&2; exit 7")
	started, err := f.app.startReview(context.Background(), "pr-review-fix", reviewInput{Directory: f.repo, PRNumber: 42, Agent: "codex"})
	if err != nil {
		t.Fatal(err)
	}
	status := f.wait(t, started.JobID)
	if status.Status != "failed" || status.ExitCode == nil || *status.ExitCode != 7 || !strings.Contains(status.Output, "problem") {
		t.Fatalf("incorrect failure: %+v", status)
	}
	f.stub(t, "rebuild-pr.sh", `printf '%s\n' "$@"`)
	comment := "--literal $(false); `false`"
	target := "https://github.com/owner/repo/actions/runs/1/job/2?pr=3&literal=$(false)"
	started, err = f.app.startRebuild(rebuildInput{Repository: "owner/repo", Targets: []string{target}, PostComment: true, Comment: &comment})
	if err != nil {
		t.Fatal(err)
	}
	status = f.wait(t, started.JobID)
	if status.Output != "--repo\nowner/repo\n--comment="+comment+"\n--\n"+target+"\n" {
		t.Fatalf("arguments were altered: %q", status.Output)
	}
}

func TestValidation(t *testing.T) {
	f := setup(t)
	session := f.connect(t)
	for _, test := range []struct {
		name  string
		input any
	}{
		{"review_pr", reviewInput{Directory: f.repo, PRNumber: 0, Agent: "codex"}},
		{"review_pr", reviewInput{Directory: f.repo, PRNumber: 1, Agent: "enmaas"}},
		{"review_pr", reviewInput{Directory: f.repo, PRNumber: 1, Agent: "antigravity", Isx: true}},
		{"review_pr", reviewInput{Directory: "relative/path", PRNumber: 1, Agent: "codex"}},
		{"rebuild_pr", rebuildInput{Repository: "--bad", Targets: []string{"1"}}},
		{"rebuild_pr", rebuildInput{Repository: "owner/repo", Targets: []string{"--debug"}}},
		{"job_status", statusInput{JobID: "../escape"}},
	} {
		result, err := session.CallTool(context.Background(), &mcp.CallToolParams{Name: test.name, Arguments: test.input})
		if err == nil && !result.IsError {
			t.Errorf("invalid input accepted: %+v", test)
		}
	}
	if _, err := os.Stat(f.app.stateDir); !os.IsNotExist(err) {
		t.Fatalf("invalid requests created job state: %v", err)
	}
}

func TestReadPreviousJobFormat(t *testing.T) {
	f := setup(t)
	id := strings.Repeat("a", 32)
	directory := filepath.Join(f.app.stateDir, id)
	if err := os.MkdirAll(directory, 0o700); err != nil {
		t.Fatal(err)
	}
	for name, contents := range map[string]string{
		"job.json":   `{"job_id":"` + id + `","status":"completed","exit_code":0,"command":["bash","review-pr"],"directory":"/tmp","pid":123}`,
		"output.log": "previous output\n",
	} {
		if err := os.WriteFile(filepath.Join(directory, name), []byte(contents), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	result := call(t, f.connect(t), "job_status", statusInput{JobID: id})
	if result["output"] != "previous output\n" || result["status"] != "completed" {
		t.Fatalf("previous job unreadable: %v", result)
	}
}

func TestSystemdInhibitWrapping(t *testing.T) {
	f := setup(t)
	f.stub(t, "review-pr", "echo executed")
	fakeBin := t.TempDir()
	fakeInhibit := filepath.Join(fakeBin, "systemd-inhibit")
	script := "#!/usr/bin/env bash\nwhile [ $# -gt 0 ]; do\n  case \"$1\" in\n    --what=*|--who=*|--why=*) shift ;;\n    *) break ;;\n  esac\ndone\nexec \"$@\"\n"
	if err := os.WriteFile(fakeInhibit, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", fakeBin+string(os.PathListSeparator)+os.Getenv("PATH"))

	started, err := f.app.startReview(context.Background(), "review-pr", reviewInput{Directory: f.repo, PRNumber: 123, Agent: "codex"})
	if err != nil {
		t.Fatal(err)
	}
	jobData, err := loadJob(filepath.Join(f.app.stateDir, started.JobID))
	if err != nil {
		t.Fatal(err)
	}
	expectedPrefix := []string{"systemd-inhibit", "--what=idle:sleep", "--who=Background Script", "--why=Preventing sleep during execution", "bash", filepath.Join(f.app.binDir, "review-pr")}
	if len(jobData.Command) < len(expectedPrefix) || !reflect.DeepEqual(jobData.Command[:len(expectedPrefix)], expectedPrefix) {
		t.Fatalf("unexpected command: %v", jobData.Command)
	}
	status := f.wait(t, started.JobID)
	if status.Status != "completed" || status.Output != "executed\n" {
		t.Fatalf("unexpected status: %+v", status)
	}
}

func TestCredentialsDirectoryTokenInjection(t *testing.T) {
	f := setup(t)
	f.stub(t, "review-pr", `echo "GH_TOKEN=${GH_TOKEN:-none} GITHUB_TOKEN=${GITHUB_TOKEN:-none}"`)
	credsDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(credsDir, "github_pat"), []byte("secret-pat-123\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("CREDENTIALS_DIRECTORY", credsDir)
	t.Setenv("GH_TOKEN", "")
	t.Setenv("GITHUB_TOKEN", "")

	started, err := f.app.startReview(context.Background(), "review-pr", reviewInput{Directory: f.repo, PRNumber: 123, Agent: "codex"})
	if err != nil {
		t.Fatal(err)
	}
	status := f.wait(t, started.JobID)
	if status.Status != "completed" || status.Output != "GH_TOKEN=secret-pat-123 GITHUB_TOKEN=secret-pat-123\n" {
		t.Fatalf("unexpected output: %+v", status)
	}
}
