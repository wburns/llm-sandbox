// llm-sandbox-mcp exposes the PR scripts over stdio or Streamable HTTP.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

const version = "1.0.0"

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run() error {
	if len(os.Args) == 2 && os.Args[1] == "--version" {
		fmt.Println("llm-sandbox-mcp " + version)
		return nil
	}
	executable, err := os.Executable()
	if err != nil {
		return err
	}
	executable, err = filepath.EvalSymlinks(executable)
	if err != nil {
		return err
	}
	// Source builds live in build/; installed binaries live in libexec/.
	binDir := filepath.Join(filepath.Dir(executable), "..", "bin")
	if len(os.Args) == 3 && os.Args[1] == "--run-job" {
		return runJob(os.Args[2], binDir)
	}
	flags := flag.NewFlagSet("llm-sandbox-mcp", flag.ContinueOnError)
	listen := flags.String("listen", "", "serve Streamable HTTP at /mcp on HOST:PORT (e.g. 0.0.0.0:8080); default: stdio")
	if err := flags.Parse(os.Args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return err
	}
	if flags.NArg() != 0 {
		return fmt.Errorf("unexpected arguments: %v", flags.Args())
	}
	stateDir := os.Getenv("LLM_SANDBOX_MCP_STATE_DIR")
	if stateDir == "" {
		base := os.Getenv("XDG_STATE_HOME")
		if base == "" {
			home, err := os.UserHomeDir()
			if err != nil {
				return err
			}
			base = filepath.Join(home, ".local", "state")
		}
		stateDir = filepath.Join(base, "llm-sandbox", "mcp")
	}
	stateDir, err = filepath.Abs(stateDir)
	if err != nil {
		return err
	}
	app := &application{executable: executable, binDir: binDir, stateDir: stateDir}
	if *listen != "" {
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		return app.serveHTTP(ctx, *listen, os.Getenv("LLM_SANDBOX_MCP_TOKEN"))
	}
	return app.server().Run(context.Background(), &mcp.StdioTransport{})
}
