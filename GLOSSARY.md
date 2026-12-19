# Dotfiles

Personal and work workstation configuration managed declaratively from a single chezmoi source tree, including packages, shell environment, and the sandboxed multi-harness AI coding stack.

## Language

### Host & Configuration

**Profile**:
A named configuration bundle defining a machine's **Account** list, **Toolchain** set, personal-app toggle, restriction level, and optional encryption recipient.
_Avoid_: Host config, preset, environment

**Keyless Profile**:
A **Profile** that ships no age key, leaving encrypted targets ignored while still rendering plain host configuration.
_Avoid_: Public profile, unencrypted host

**Ephemeral Host**:
A disposable container or CI runner that skips interactive apps and **Control App** daemons.
_Avoid_: CI runner, container

**Toolchain**:
An opt-in capability group (such as `ai`, `kubernetes`, `claude`, `pi`, `agy`, `codex`, `paseo`, or `bb`) that gates packages, scripts, and managed config files.
_Avoid_: Feature flag, bundle, stack

**XDG Migration**:
A state-gated pre-apply move that relocates legacy tool state into XDG directories and leaves a managed symlink behind only when two live trees do not collide.
_Avoid_: Dotfile move, cleanup script

### AI Stack

**Harness**:
An AI coding agent CLI and its configuration root (`claude`, `pi`, `agy`, or `codex`).
_Avoid_: Client, CLI, agent binary

**Account**:
A model vendor or inference endpoint (`home-ai`, `github-copilot`, `cursor`, `opencode-go`, etc.) that gates available models and egress grants.
_Avoid_: Provider, vendor, subscription

**Role**:
A harness-neutral job definition (`orchestrator`, `worker`, `checker`, `reviewer`, `explorer`, `researcher`) specifying description, permissions, skills, MCPs, and `runs_on` **Harness** priority.
_Avoid_: Subagent, persona, worker type

**Preset**:
A named six-**Role** model mapping for `pi` that can be switched at runtime via `/preset` when the host lists every **Account** it uses.
_Avoid_: Profile, route table, model config

**Baseline**:
The derived default **Role** mapping a `pi` host boots with, chosen from `pi.roles` or the first runnable **Preset** in `preset_order`.
_Avoid_: Fallback, default config

**Control App**:
A local loopback daemon (`paseo` or `bb`) used by an `orchestrator` to spawn, wait on, inspect, and cancel isolated worker, checker, and reviewer threads.
_Avoid_: Orchestrator UI, daemon, wrapper

**Thread**:
One **Role**'s isolated session inside a **Control App**, working in its own worktree and named for its role and ticket.
_Avoid_: Workflow thread, ship thread, job

**Native Subagent**:
An in-session child agent spawned natively by a **Harness** (without a **Control App** or separate worktree) to run a **Role** or ad-hoc in-session task.
_Avoid_: Subagent, inline worker, child thread

**Lane**:
A worktrunk worktree beside the primary checkout where a terminal-launched **Harness** works on one branch, so the primary checkout is never switched or merged into by an agent.
_Avoid_: Worktree, sandbox dir, workspace

**Role Brief**:
The harness-neutral instructions of a **Role** that open every **Thread**'s prompt, readable by whichever **Harness** orchestrates.
_Avoid_: Agent file, persona prompt, system prompt

**Gate**:
The repository's declared verification command (`Gate: <command>` in `AGENTS.md`), executed by the orchestrator in a detached worktree whose exit code decides pass or fail.
_Avoid_: Verification role, CI check, test step

**Sandbox**:
The `nono` OS-level process boundary (Seatbelt on macOS, Landlock on Linux) that enforces filesystem, network, env-var, and phantom-credential isolation.
_Avoid_: Guard, policy hook, container

**Accident Guard**:
The fail-closed DCG command and file-write hook layer that catches destructive mistakes inside a **Sandbox** without acting as a security boundary.
_Avoid_: Sandbox, security boundary, allowlist

**Local Tracker**:
An uncommitted feature spec and ticket directory kept in the repository's shared git directory, for repositories that publish no specs, so every **Lane** and **Thread** of that repository reads the same copy.
_Avoid_: Scratchpad, issue board
