package main

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type bearerTransport struct {
	token string
}

func (b bearerTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	r.Header.Set("Authorization", "Bearer "+b.token)
	return http.DefaultTransport.RoundTrip(r)
}

func TestHTTPTools(t *testing.T) {
	for _, token := range []string{"", "test-secret"} {
		t.Run("token="+token, func(t *testing.T) {
			f := setup(t)
			f.stub(t, "review-pr", `printf '%s\n' "$@"`)
			server := httptest.NewServer(f.app.httpHandler(token))
			t.Cleanup(server.Close)
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			connect := func() *mcp.ClientSession {
				t.Helper()
				client := mcp.NewClient(&mcp.Implementation{Name: "http-test", Version: "1.0.0"}, nil)
				session, err := client.Connect(ctx, &mcp.StreamableClientTransport{
					Endpoint:   server.URL + "/mcp",
					HTTPClient: &http.Client{Transport: bearerTransport{token: token}},
				}, nil)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { _ = session.Close() })
				return session
			}
			session := connect()
			listed, err := session.ListTools(ctx, nil)
			if err != nil || len(listed.Tools) != 4 {
				t.Fatalf("ListTools: %v, %v", listed, err)
			}
			started := call(t, session, "review_pr", reviewInput{Directory: f.repo, PRNumber: 42, Agent: "codex"})
			id := started["job_id"].(string)
			status := f.wait(t, id)
			if status.Status != "completed" || status.Output != "--non-interactive\n42\ncodex\n" {
				t.Fatalf("unexpected job: %+v", status)
			}
			if err := session.Close(); err != nil {
				t.Fatal(err)
			}
			wire := call(t, connect(), "job_status", statusInput{JobID: id})
			if wire["status"] != "completed" || wire["output"] != status.Output {
				t.Fatalf("unexpected reconnected status: %v", wire)
			}
		})
	}
}

func TestHTTPAccess(t *testing.T) {
	f := setup(t)
	for _, test := range []struct {
		name, token, authorization, origin, method, path string
		want                                             int
	}{
		{"missing token", "secret", "", "", "POST", "/mcp", http.StatusUnauthorized},
		{"wrong token", "secret", "Bearer wrong", "", "POST", "/mcp", http.StatusUnauthorized},
		{"cross origin", "", "", "https://other.example", "POST", "/mcp", http.StatusForbidden},
		{"authenticated cross origin", "secret", "Bearer secret", "https://other.example", "POST", "/mcp", http.StatusForbidden},
		{"wrong endpoint", "", "", "", "POST", "/", http.StatusNotFound},
		{"authenticate GET", "secret", "", "", "GET", "/mcp", http.StatusUnauthorized},
		{"authenticate DELETE", "secret", "", "", "DELETE", "/mcp", http.StatusUnauthorized},
	} {
		t.Run(test.name, func(t *testing.T) {
			req := httptest.NewRequest(test.method, "http://localhost"+test.path, nil)
			req.Header.Set("Authorization", test.authorization)
			req.Header.Set("Origin", test.origin)
			response := httptest.NewRecorder()
			f.app.httpHandler(test.token).ServeHTTP(response, req)
			if response.Code != test.want {
				t.Fatalf("status %d, want %d: %s", response.Code, test.want, response.Body.String())
			}
		})
	}
}

func TestHTTPCommand(t *testing.T) {
	f := setup(t)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, f.app.executable, "--listen", "127.0.0.1:0")
	command.Env = append(os.Environ(), "LLM_SANDBOX_MCP_STATE_DIR="+f.app.stateDir, "LLM_SANDBOX_MCP_TOKEN=")
	stderr, err := command.StderrPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = command.Process.Kill(); _ = command.Wait() })
	scanner := bufio.NewScanner(stderr)
	if !scanner.Scan() {
		t.Fatalf("missing startup message: %v", scanner.Err())
	}
	endpoint := strings.TrimPrefix(scanner.Text(), "llm-sandbox-mcp listening on ")
	client := mcp.NewClient(&mcp.Implementation{Name: "cli-http-test", Version: "1.0.0"}, nil)
	session, err := client.Connect(ctx, &mcp.StreamableClientTransport{Endpoint: endpoint}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	// Shutdown must also finish with the client's SSE connection still open.
	if err := command.Process.Signal(os.Interrupt); err != nil {
		t.Fatal(err)
	}
	if err := command.Wait(); err != nil {
		t.Fatal(err)
	}
}

func TestHTTPListenFailure(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	if err := setup(t).app.serveHTTP(context.Background(), listener.Addr().String(), ""); err == nil {
		t.Fatal("expected occupied address to fail")
	}
}
