package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
)

// The on-disk format also accepts jobs created by the earlier Python server.
type job struct {
	JobID     string   `json:"job_id"`
	Status    string   `json:"status"`
	ExitCode  *int     `json:"exit_code"`
	Command   []string `json:"command"`
	Directory string   `json:"directory"`
	PID       int      `json:"pid,omitempty"`
	Error     string   `json:"error,omitempty"`
}

type jobOutput struct {
	job
	Output     string `json:"output"`
	NextOffset int64  `json:"next_offset"`
	HasMore    bool   `json:"has_more"`
}

func saveJob(directory string, value job) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	temporary := filepath.Join(directory, "job.tmp")
	if err := os.WriteFile(temporary, data, 0o600); err != nil {
		return err
	}
	return os.Rename(temporary, filepath.Join(directory, "job.json"))
}

func loadJob(directory string) (job, error) {
	var value job
	data, err := os.ReadFile(filepath.Join(directory, "job.json"))
	if err != nil {
		return value, err
	}
	err = json.Unmarshal(data, &value)
	return value, err
}

func (app *application) startJob(script string, arguments []string, directory string) (jobStarted, error) {
	if err := validateDirectory(directory); err != nil {
		return jobStarted{}, err
	}
	var random [16]byte
	if _, err := rand.Read(random[:]); err != nil {
		return jobStarted{}, err
	}
	id := hex.EncodeToString(random[:])
	jobDir := filepath.Join(app.stateDir, id)
	if err := os.MkdirAll(jobDir, 0o700); err != nil {
		return jobStarted{}, err
	}
	cmd := []string{"bash", filepath.Join(app.binDir, script)}
	if _, err := exec.LookPath("systemd-inhibit"); err == nil {
		cmd = append([]string{"systemd-inhibit", "--what=idle:sleep", "--who=Background Script", "--why=Preventing sleep during execution"}, cmd...)
	}
	cmd = append(cmd, arguments...)
	value := job{JobID: id, Status: "starting", Directory: directory, Command: cmd}
	if err := saveJob(jobDir, value); err != nil {
		return jobStarted{}, err
	}
	output, err := os.OpenFile(filepath.Join(jobDir, "output.log"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return jobStarted{}, err
	}
	defer output.Close()
	worker := exec.Command(app.executable, "--run-job", jobDir)
	worker.Stdout, worker.Stderr = output, output
	worker.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := worker.Start(); err != nil {
		value.Status, value.Error = "failed", err.Error()
		_ = saveJob(jobDir, value)
		return jobStarted{}, err
	}
	// Only the worker writes job.json after launch, avoiding parent/child races.
	pidErr := os.WriteFile(filepath.Join(jobDir, "worker.pid"), []byte(strconv.Itoa(worker.Process.Pid)), 0o600)
	go func() { _ = worker.Wait() }()
	if pidErr != nil {
		return jobStarted{}, fmt.Errorf("job %s started but could not save worker PID: %w", id, pidErr)
	}
	return jobStarted{JobID: id, Status: "starting"}, nil
}

func runJob(directory, binDir string) error {
	value, err := loadJob(directory)
	if err != nil {
		return err
	}
	value.Status, value.PID = "running", os.Getpid()
	if err := saveJob(directory, value); err != nil {
		return err
	}
	if len(value.Command) == 0 {
		return fmt.Errorf("job has no command")
	}
	command := exec.Command(value.Command[0], value.Command[1:]...)
	command.Dir = value.Directory
	env := os.Environ()
	if credsDir := os.Getenv("CREDENTIALS_DIRECTORY"); credsDir != "" {
		if token, err := os.ReadFile(filepath.Join(credsDir, "github_pat")); err == nil {
			trimmed := strings.TrimSpace(string(token))
			if trimmed != "" {
				if os.Getenv("GH_TOKEN") == "" {
					env = append(env, "GH_TOKEN="+trimmed)
				}
				if os.Getenv("GITHUB_TOKEN") == "" {
					env = append(env, "GITHUB_TOKEN="+trimmed)
				}
			}
		}
	}
	command.Env = append(env, "PATH="+binDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	command.Stdout, command.Stderr = os.Stdout, os.Stderr
	err = command.Run()
	code := 0
	value.Status = "completed"
	if err != nil {
		code, value.Status, value.Error = -1, "failed", err.Error()
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			code = exit.ExitCode()
		}
		fmt.Fprintln(os.Stderr, err)
	}
	value.ExitCode = &code
	return saveJob(directory, value)
}

var jobIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

func (app *application) jobStatus(input statusInput) (jobOutput, error) {
	if !jobIDPattern.MatchString(input.JobID) {
		return jobOutput{}, fmt.Errorf("invalid job_id")
	}
	limit := 16384
	if input.Limit != nil {
		limit = *input.Limit
	}
	if input.Offset < 0 || limit < 1 || limit > 65536 {
		return jobOutput{}, fmt.Errorf("offset must be >= 0 and limit must be 1..65536")
	}
	directory := filepath.Join(app.stateDir, input.JobID)
	value, err := loadJob(directory)
	if errors.Is(err, os.ErrNotExist) {
		return jobOutput{}, fmt.Errorf("unknown job_id")
	}
	if err != nil {
		return jobOutput{}, err
	}
	if value.Status == "starting" || value.Status == "running" {
		data, err := os.ReadFile(filepath.Join(directory, "worker.pid"))
		if err != nil {
			return jobOutput{}, err
		}
		pid, err := strconv.Atoi(strings.TrimSpace(string(data)))
		if err != nil || pid <= 0 {
			return jobOutput{}, fmt.Errorf("invalid worker PID")
		}
		if errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) {
			// It may have finished between reading its state and checking its PID.
			value, err = loadJob(directory)
			if err != nil {
				return jobOutput{}, err
			}
			if value.Status == "starting" || value.Status == "running" {
				value.Status, value.Error = "interrupted", "worker exited without recording a result"
			}
		}
	}
	output, err := os.Open(filepath.Join(directory, "output.log"))
	if err != nil {
		return jobOutput{}, err
	}
	defer output.Close()
	if _, err := output.Seek(input.Offset, io.SeekStart); err != nil {
		return jobOutput{}, err
	}
	data, err := io.ReadAll(io.LimitReader(output, int64(limit)+1))
	if err != nil {
		return jobOutput{}, err
	}
	hasMore := len(data) > limit
	if hasMore {
		data = data[:limit]
	}
	return jobOutput{job: value, Output: strings.ToValidUTF8(string(data), "\uFFFD"),
		NextOffset: input.Offset + int64(len(data)), HasMore: hasMore}, nil
}
