# Actual shell execution oracle

The adapter serializes the product's `agent_shell.Plan`; the Python driver runs
that exact plan in an isolated HOME. No user startup file is changed. Installed
shells are explicit opt-in test dependencies, not runtime bundle dependencies.

```sh
mise exec -- zig build-exe --dep agent_shell \
  -Mroot=tools/agent-shells/probe.zig -Magent_shell=src/agent_shell.zig \
  -femit-bin=/absolute/evidence/shell-plan-probe
python3 tools/agent-shells/run.py --probe /absolute/evidence/shell-plan-probe \
  --output /absolute/evidence/new-cohort --shell /bin/zsh --shell /bin/tcsh
```

Each cohort directory must be new. `--gate` measures absence of provider output
before readiness publication; `--dead-parent` instead requires exit 75 and no
provider output. `--keep-shell --pty` exercises return to an interactive login
shell in a controlling PTY. A command sent after the provider exits must write
`returned.json` without transport variables. The PTY fixture answers capability
and cursor queries so interactive shells can finish startup; this is fixture
terminal behavior, not a Maru-renderer verification. Pipe-only return-shell failures are not equivalent
to product terminal failures. `--shell` accepts repeated absolute paths.

The login wrapper uses `exec -l`, matching native startup. Payloads contain empty
arguments, newlines, quote characters, shell expansion syntax and Unicode.
The capture asserts byte-exact argv, no transport-only environment entries, and
absence of the injection marker. Keep stdout, stderr, plans, requests and results
from failed cohorts as well as successful ones. These checks are shell oracles;
they do not prove AppKit wiring or real Claude/Codex execution.

The supported-shell planner follows shell-owned command contracts:

- [fish exec](https://fishshell.com/docs/current/cmds/exec.html)
- [Nushell exec](https://www.nushell.sh/commands/docs/exec.html)
- [Nushell configuration](https://www.nushell.sh/book/configuration.html)
- [PowerShell Switch-Process](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/switch-process)

Unix PowerShell process replacement requires PowerShell 7.3 or newer. The macOS
csh/tcsh `-l` restriction is documented by the installed shell's `--help`. Its
`-c` loop behavior is covered by the actual gate oracle rather than assumed from
POSIX syntax. No external shell implementation source is used.
