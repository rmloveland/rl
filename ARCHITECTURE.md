# Architecture: rl (readline wrapper)

updated: 2026-02-10
sha: 22caf2e

## Overview

`rl` is a lightweight `rlwrap`-like utility that wraps interactive command-line programs with GNU readline functionality. It provides line editing, command history, and filename completion to programs that lack these features natively.

## Design Philosophy

- **Single-file distribution**: All code lives in `rl.pl` for easy deployment
- **Testability via dependency injection**: Core logic is separated from I/O concerns
- **Graceful degradation**: Falls back to simpler backends when preferred ones are unavailable
- **Best-effort behavior**: Platform-specific features fail silently rather than crashing

## Component Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│                          RL::CLI                                │
│                    (Option parsing, setup)                      │
└─────────────────────────────────────────────────────────────────┘
                                │
                                ▼
┌─────────────────────────────────────────────────────────────────┐
│                         RL::Core                                │
│                  (Event loop, testable core)                    │
│                                                                 │
│  Protocol:                                                      │
│  - next_event() → {type: 'line'|'pty'|'child_exit', ...}       │
│  - send_to_child($bytes)                                        │
│  - write_output($bytes)                                         │
│  - add_history($line)                                           │
└─────────────────────────────────────────────────────────────────┘
                                │
                                ▼
┌─────────────────────────────────────────────────────────────────┐
│                       RL::IO::Real                              │
│              (Wires PTY + readline into Core)                   │
│                                                                 │
│  Responsibilities:                                              │
│  - Multiplexes PTY output and user input                        │
│  - Detects prompts (trailing output without newline)            │
│  - Manages readline callback installation                       │
│  - Handles blocking vs interleaved modes                        │
└─────────────────────────────────────────────────────────────────┘
                    │                       │
                    ▼                       ▼
┌───────────────────────────┐   ┌───────────────────────────────┐
│         RL::PTY           │   │      RL::Readline::*          │
│  (PTY allocation, fork)   │   │   (Backend abstraction)       │
│                           │   │                               │
│  - Spawns child process   │   │  RL::Readline::Gnu            │
│  - PTY master/slave mgmt  │   │  - Callback-based (preferred) │
│  - Window size cloning    │   │  - Interleaved I/O            │
│  - Echo disabled on slave │   │                               │
│                           │   │  RL::Readline::Perl5          │
│                           │   │  - Blocking readline          │
│                           │   │  - Output pump process        │
└───────────────────────────┘   └───────────────────────────────┘
```

## Key Abstractions

### Event Protocol (RL::Core ↔ IO Driver)

The `RL::Core` event loop communicates with its I/O driver through a simple protocol:

| Event Type    | Payload           | Description                          |
|---------------|-------------------|--------------------------------------|
| `line`        | `{line => $str}`  | User entered a line (no trailing \n) |
| `pty`         | `{data => $bytes}`| Child process output                 |
| `child_exit`  | `{status => $st}` | Child process terminated             |

This abstraction enables unit testing `RL::Core` with a fake I/O driver (`FakeIO` in tests).

### Prompt Detection

`rl` treats any child output **not terminated by a newline** as the program's prompt:

1. Output with newlines is forwarded to STDOUT immediately
2. Trailing fragments are captured in `_promptbuf`
3. The prompt is passed to readline so user input appears after it

This heuristic works well for typical REPLs but may behave unexpectedly with very chatty programs.

### Backend Modes

| Backend | Module | Mode | Characteristics |
|---------|--------|------|-----------------|
| GNU | `Term::ReadLine::Gnu` | Interleaved | Callback-based, best UX, single process |
| Perl5 | `Term::ReadLine::Perl5` | Blocking | Uses output pump process, may garble output |

In **interleaved mode** (GNU), `IO::Select` monitors both PTY output and STDIN simultaneously. Prompt updates call `set_prompt()` to reinstall the readline callback with the new prompt.

In **blocking mode** (Perl5), a forked output pump process forwards PTY output to the terminal while the main process blocks on `readline()`. The pump sends prompt fragments back via a pipe.

## Data Flow

### Interleaved Mode (GNU)
```
User Input → STDIN → IO::Select → read_char_callback() → completed line
                                                              ↓
Child Output → PTY Master → IO::Select → _process_child_output()
                                              ↓
                                    Split on \n, detect prompt
                                              ↓
                                    Events queue → Core → write_output()
```

### Blocking Mode (Perl5)
```
                    ┌─────────────────────────────┐
                    │     Output Pump Process     │
                    │                             │
Child Output ──────►│  PTY Master → STDOUT        │
                    │       ↓                     │
                    │  Prompt fragment → Pipe ────┼──► Parent reads prompt
                    └─────────────────────────────┘

User Input ─────────────────────────────────────────► readline() (blocking)
```

## Signal Handling

- **SIGINT**: Ignored in parent; child receives Ctrl-C via PTY
- **SIGWINCH**: Parent clones terminal window size to PTY slave
- **SIGHUP/SIGTERM**: Output pump exits cleanly
- **SIGPIPE**: Ignored in output pump

## Exit Status Propagation

`rl` attempts to propagate the wrapped program's exit status:

- Normal exit: `exit($status >> 8)`
- Signal-based exit: `exit(128 + $signal_number)`

## File Structure

```
rl.pl           # Single-file distribution with all packages
├── RL::Core        # Event loop (lines 27-80)
├── RL::PTY         # PTY management (lines 82-210)
├── RL::Readline::* # Backend abstraction (lines 212-470)
├── RL::IO::Real    # Core driver (lines 472-780)
└── RL::CLI         # Entry point (lines 782-920)

t/
├── core.t      # RL::Core unit tests with FakeIO
├── io_real.t   # Prompt detection and \r handling tests
├── ctrl_c.t    # Signal handling behavior tests
└── pump.t      # Output pump logic tests
```

## Testing Strategy

- **Unit tests** (`t/core.t`): Test `RL::Core` with mocked I/O driver
- **Component tests** (`t/io_real.t`, `t/pump.t`): Test `RL::IO::Real` subsystems with mocks
- **Behavior tests** (`t/ctrl_c.t`): Verify signal handling setup and exit status propagation
- **No PTY tests**: Avoid actual PTY allocation in tests for CI compatibility

## Known Limitations

1. Prompt detection is heuristic-based (relies on no trailing newline)
2. Perl5 backend may interleave output with the edit line
3. No support for rlwrap's filtering or completion word lists
4. ANSI escape sequences in prompts may cause display issues

## Dependencies

| Module | Purpose | Required |
|--------|---------|----------|
| `IO::Pty` | PTY allocation | Yes |
| `Term::ReadLine::Gnu` | Preferred readline backend | No (recommended) |
| `Term::ReadLine::Perl5` | Fallback readline backend | No (one backend required) |
| `IO::Stty` | Disable PTY echo | No (best-effort) |

<!-- eof -->
