"""Installation, legacy stdio, and shell-launcher checks; standard library only."""
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BINARY = ROOT / "build/llm-sandbox-mcp"


class InstallTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not BINARY.is_file():
            raise RuntimeError("Build the executable with ./share/build-mcp before running these tests")

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "source"
        self.source.mkdir()
        for name in ["bin", "backend", "images", "share", "rules", "skills", "systemd"]:
            shutil.copytree(ROOT / name, self.source / name)
        for name in ["install.sh", "justfile"]:
            shutil.copy(ROOT / name, self.source / name)
        (self.source / "deps").mkdir()
        for name in ["linux.sh", "darwin.sh"]:
            (self.source / "deps" / name).write_text("#!/usr/bin/env bash\nexit 0\n")
        self.install = self.root / "installed"
        self.links = self.root / "links"
        self.env = {**os.environ, "INSTALL_DIR": str(self.install), "BIN_DIR": str(self.links),
                    "UNIT_DIR": str(self.root / "units"), "XDG_CONFIG_HOME": str(self.root / "config"),
                    "LLM_SANDBOX_MCP_BINARY": str(BINARY)}
        for variable in ["BOB_DIR", "CLAUDE_DIR", "GEMINI_DIR", "CODEX_DIR", "ANTIGRAVITY_DIR"]:
            self.env[variable] = str(self.root / "missing-agent")

    def run_install(self, *arguments, check=True, services=False):
        options = [] if services else ["--no-service"]
        return subprocess.run(["bash", str(self.source / "install.sh"), *options, "--no-agent-config", *arguments],
                              env=self.env, capture_output=True, text=True, check=check)

    def stub_systemd(self):
        stubs = self.root / "stubs"
        stubs.mkdir()
        self.systemctl_log = self.root / "systemctl.log"
        self.env.update({"PATH": str(stubs) + os.pathsep + self.env["PATH"],
                         "SYSTEMCTL_LOG": str(self.systemctl_log)})
        for name, body in {
            "systemctl": 'printf "%s\\n" "$*" >> "$SYSTEMCTL_LOG"\n'
                         'if [ "$2" = show-environment ]; then exit "${SYSTEMD_UNAVAILABLE:-0}"; fi\n',
            "just": "exit 0\n",
        }.items():
            path = stubs / name
            path.write_text("#!/usr/bin/env bash\n" + body)
            path.chmod(0o755)

    def test_mcp_service_install_and_upgrade(self):
        self.stub_systemd()
        # Spaces and sed metacharacters in configured paths must survive rendering.
        self.install = self.root / "installed & tools"
        self.env["INSTALL_DIR"] = str(self.install)
        self.run_install(services=True)
        unit = (self.root / "units/llm-sandbox-mcp.service").read_text()
        self.assertIn(f'ExecStart="{self.install}/libexec/llm-sandbox-mcp" --listen ${{LLM_SANDBOX_MCP_LISTEN}}', unit)
        self.assertIn('Environment=LLM_SANDBOX_MCP_LISTEN=0.0.0.0:8080', unit)
        self.assertIn(f'EnvironmentFile=-{self.root}/config/llm-sandbox/mcp.env', unit)
        self.assertIn('KillMode=process', unit)
        self.assertNotIn('@INSTALL_DIR@', unit)
        if shutil.which("systemd-analyze"):
            verified = subprocess.run(["systemd-analyze", "verify", str(self.root / "units/llm-sandbox-mcp.service")],
                                      capture_output=True, text=True)
            self.assertEqual(verified.returncode, 0, verified.stderr)
            self.assertNotIn("ignoring", verified.stderr.lower())
        calls = self.systemctl_log.read_text()
        self.assertIn('--user enable --quiet llm-sandbox-mcp.service', calls)
        self.assertIn('--user restart llm-sandbox-mcp.service', calls)
        config = self.root / "config/llm-sandbox/mcp.env"
        config.parent.mkdir(parents=True)
        config.write_text('LLM_SANDBOX_MCP_LISTEN=0.0.0.0:9000\nLLM_SANDBOX_MCP_TOKEN=keep-me\n')
        # The installed executable may still be running when re-installing.
        process = subprocess.Popen([str(self.links / "llm-sandbox-mcp")], stdin=subprocess.PIPE,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.run_install(services=True)
            self.assertIsNone(process.poll())
        finally:
            process.stdin.close()
            process.wait(timeout=5)
        self.assertIn('LLM_SANDBOX_MCP_TOKEN=keep-me', config.read_text())

    def test_mcp_service_skip_and_remove(self):
        self.stub_systemd()
        self.run_install()
        unit = self.root / "units/llm-sandbox-mcp.service"
        self.assertFalse(unit.exists())
        self.run_install(services=True)
        self.systemctl_log.write_text("")
        self.run_install()
        self.assertTrue(unit.exists())
        self.assertNotIn('restart', self.systemctl_log.read_text())
        self.run_install("--no-mcp", services=True)
        self.assertFalse(unit.exists())
        self.assertFalse((self.links / "llm-sandbox-mcp").exists())
        self.assertIn('--user disable --now llm-sandbox-mcp.service', self.systemctl_log.read_text())

    def test_mcp_service_without_systemd(self):
        self.stub_systemd()
        self.env["SYSTEMD_UNAVAILABLE"] = "1"
        result = self.run_install(services=True)
        self.assertIn('no systemd user session', result.stdout)
        self.assertFalse((self.root / "units/llm-sandbox-mcp.service").exists())
        self.assertTrue((self.links / "llm-sandbox-mcp").exists())

    def test_mcp_service_uninstall(self):
        self.stub_systemd()
        self.run_install(services=True)
        self.run_install("--uninstall", services=True)
        for service in ["llm-sandbox-mcp.service", "llm-sandbox-update.service"]:
            self.assertFalse((self.root / "units" / service).exists())
            self.assertIn('--user disable --now ' + service, self.systemctl_log.read_text())

    def test_failed_build_preserves_service(self):
        self.stub_systemd()
        self.run_install(services=True)
        unit = self.root / "units/llm-sandbox-mcp.service"
        previous = unit.read_text()
        self.systemctl_log.write_text("")
        self.env["LLM_SANDBOX_MCP_BINARY"] = str(self.root / "does-not-exist")
        self.assertNotEqual(self.run_install(services=True, check=False).returncode, 0)
        self.assertEqual(unit.read_text(), previous)
        self.assertEqual(self.systemctl_log.read_text(), "")

    def test_install_compiled_binary_then_skip_mcp(self):
        self.run_install()
        command = self.links / "llm-sandbox-mcp"
        self.assertTrue(command.is_symlink())
        self.assertEqual(command.resolve(), self.install / "libexec/llm-sandbox-mcp")
        result = subprocess.run([str(command), "--version"], capture_output=True, text=True, check=True)
        self.assertIn("llm-sandbox-mcp 1.0.0", result.stdout)
        self.assertEqual((self.install / "libexec/llm-sandbox-mcp").read_bytes(), BINARY.read_bytes())
        self.env["LLM_SANDBOX_MCP_BINARY"] = str(self.root / "does-not-exist")
        self.run_install("--no-mcp")
        self.assertFalse(command.is_symlink())
        self.assertFalse((self.install / "libexec/llm-sandbox-mcp").exists())
        self.assertTrue((self.links / "review-pr").is_symlink())

    def test_failed_build_preserves_existing_installation(self):
        self.run_install()
        installed = self.install / "libexec/llm-sandbox-mcp"
        previous = installed.read_bytes()
        self.env["LLM_SANDBOX_MCP_BINARY"] = str(self.root / "does-not-exist")
        result = self.run_install(check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("MCP build failed", result.stderr)
        self.assertEqual(installed.read_bytes(), previous)
        self.assertTrue((self.links / "llm-sandbox-mcp").is_symlink())

    def test_legacy_stdio_protocol(self):
        self.run_install()
        self.env["LLM_SANDBOX_MCP_STATE_DIR"] = str(self.root / "state")
        process = subprocess.Popen([str(self.links / "llm-sandbox-mcp")], env=self.env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, text=True)
        def cleanup():
            process.stdin.close()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            process.stdout.close()
        self.addCleanup(cleanup)
        def send(value):
            process.stdin.write(json.dumps({"jsonrpc": "2.0", **value}) + "\n")
            process.stdin.flush()
        def receive():
            self.assertTrue(select.select([process.stdout], [], [], 10)[0], "MCP response timed out")
            return json.loads(process.stdout.readline())
        send({"id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-11-25", "capabilities": {},
            "clientInfo": {"name": "legacy-test", "version": "1.0.0"}}})
        initialized = receive()
        self.assertEqual(initialized["result"]["protocolVersion"], "2025-11-25")
        send({"method": "notifications/initialized"})
        send({"id": 2, "method": "tools/list", "params": {}})
        listed = receive()
        self.assertEqual({tool["name"] for tool in listed["result"]["tools"]},
                         {"review_pr", "pr_review_fix", "rebuild_pr", "job_status"})
        send({"id": 3, "method": "tools/call", "params": {
            "name": "job_status", "arguments": {"job_id": "../escape"}}})
        self.assertTrue(receive()["result"]["isError"])


class BuildTests(unittest.TestCase):
    def test_container_fallback_and_cleanup(self):
        for platform, arch, target_os, target_arch in [
            ("Linux", "x86_64", "linux", "amd64"), ("Darwin", "arm64", "darwin", "arm64")
        ]:
            with self.subTest(platform=platform), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                stubs = root / "stubs"
                stubs.mkdir()
                scripts = {
                    "go": "echo go1.24.0",  # An older host Go must also use the container.
                    "uname": f'if [[ "$1" == -s ]]; then echo {platform}; else echo {arch}; fi',
                    "podman": '''if [[ "$1" == info ]]; then exit 0; fi
printf '%s\\n' "$@" > "$TEST_BUILD_CAPTURE"
while [[ $# -gt 0 ]]; do
    if [[ "$1" == -v && "$2" == *:/out:* ]]; then
        output="${2%%:/out:*}"
    fi
    shift
done
cp "$TEST_MCP_BINARY" "$output/llm-sandbox-mcp"''',
                }
                for name, body in scripts.items():
                    path = stubs / name
                    path.write_text("#!/usr/bin/env bash\nset -eu\n" + body + "\n")
                    path.chmod(0o755)
                capture = root / "arguments"
                output = root / "compiled"
                env = {**os.environ, "PATH": str(stubs) + os.pathsep + os.environ["PATH"],
                       "LLM_SANDBOX_BACKEND": "podman", "TEST_MCP_BINARY": str(BINARY),
                       "TEST_BUILD_CAPTURE": str(capture)}
                env.pop("LLM_SANDBOX_MCP_BINARY", None)
                env.pop("SANDBOX_BACKEND", None)
                subprocess.run(["bash", str(ROOT / "share/build-mcp"), str(output)],
                               env=env, capture_output=True, text=True, check=True)
                arguments = capture.read_text().splitlines()
                for expected in ["--rm", "--userns=keep-id", "CGO_ENABLED=0", "GOOS=" + target_os,
                                 "GOARCH=" + target_arch, "docker.io/library/golang:1.25"]:
                    self.assertIn(expected, arguments)
                mount = next(value for value in arguments if ":/out:" in value)
                self.assertFalse(Path(mount.split(":/out:")[0]).exists(), "Build cache was not removed")
                self.assertEqual(output.read_bytes(), BINARY.read_bytes())
                if platform == "Darwin":
                    self.assertNotIn(",z", mount)


class LauncherTests(unittest.TestCase):
    def test_review_and_fix_merge_policies(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            repo = root / "repo"
            repo.mkdir()
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "-c", "user.name=Test", "-c", "user.email=test@example.com",
                            "commit", "--allow-empty", "-qm", "initial"], check=True)
            stub_bin = root / "stubs"
            stub_bin.mkdir()
            for name, body in {
                "gh": 'if [[ "$2" == view ]]; then echo pr-branch; fi',
                "codex-sandbox": 'printf "policy=%s headless=%s args=%s\\n" "${SANDBOX_EXIT_ACTION:-}" "${SANDBOX_NON_INTERACTIVE:-}" "$*"',
                "codex-isx": 'printf "policy=%s headless=%s args=%s\\n" "${SANDBOX_EXIT_ACTION:-}" "${SANDBOX_NON_INTERACTIVE:-}" "$*"',
            }.items():
                path = stub_bin / name
                path.write_text("#!/usr/bin/env bash\n" + body + "\n")
                path.chmod(0o755)
            env = {**os.environ, "PATH": str(stub_bin) + os.pathsep + os.environ["PATH"]}
            for script, policy in [("review-pr", "n"), ("pr-review-fix", "y")]:
                for isx in [False, True]:
                    with self.subTest(script=script, isx=isx):
                        arguments = ["bash", str(ROOT / "bin" / script), "--non-interactive"]
                        if isx:
                            arguments.append("--isx")
                        result = subprocess.run([*arguments, "42", "codex"], cwd=repo,
                                                env=env, capture_output=True, text=True, check=True)
                        self.assertIn("policy=" + policy, result.stdout)
                        self.assertIn("args=-n " if isx else "headless=1", result.stdout)


if __name__ == "__main__":
    unittest.main()
