# Claude ⇄ Codex delegation setup

Last updated: 2026-11-21. Source of truth if a chat is lost or compacted.

## Roles
- **Claude (Opus 5.5, Claude Code)** — project manager: scoping, system design, taste/UX calls, writing briefs, reviewing all output, final verdict. Never delegates a decision.
- **Codex (GPT-6.3-Astra, local Codex CLI)** — worker: implementation to spec, writing/running tests, mechanical refactors, GUI/computer-use. Effort `low` for everything; `high` only for a hard problem that `low` already failed on (be very stingy, see the skill). The owner-approved exception allows `high` for long-form writing (book chapters).

## Components
| What | Where |
|---|---|
| Codex CLI | Bundled in ChatGPT.app at `/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex` (not on PATH; v0.171.0-alpha.13 here). The wrapper uses `CODEX_BIN` first, then bundled Codex if executable, then `codex` on PATH. |
| Delegation skill (rules, brief template, review checklist) | `~/.claude/skills/codex/SKILL.md`. Source: `skills/codex/` in this repo; `install.sh` copies it over. |
| Run wrapper | `~/.claude/skills/codex/scripts/codex-run.sh <low\|medium\|high> <read-only\|workspace-write> <workdir> <brief-file>` → `<brief-file>.result`, `<brief-file>.log`, `<brief-file>.events.jsonl`, plus a run record in `~/.claude/codex-runs/` |
| Usage checker | `~/.claude/skills/codex/scripts/codex-usage.sh` (last line: `STATUS=OK\|THROTTLE\|SQUEEZE\|BLOCKED\|UNKNOWN` with optional `UNTIL`, `RESETS`, `ADVICE` and `REASON` fields) |
| Claude writer budget | `~/.claude/skills/codex/scripts/claude-budget.sh` commands: `reserve [label]`, `settle <label>` (use the reservation label), and `status`. Reads `~/.claude/claude-usage.json` (written by the `codex-workers` plugin) and keeps `~/.claude/claude-writer-ledger.json` |
| Permission allow rules for the four scripts (usage, run, Claude budget, Claude fallback budget) | `~/.claude/settings.json`. Added by the user or by `install.sh`; Claude may not edit its own permissions. |
| Worker visualizer plugin | `codex-workers`, installed at user scope from this repo's marketplace. Source: `plugins/codex-workers/`. |
| Colab lane (text-only, experimental) | `~/.claude/skills/codex/scripts/colab-llm.sh` — batch Ollama (`qwen3:14b`) on free Colab T4 for bulk text (summaries, first drafts, rewording, classification) reviewed by Claude; NOT for checks or verdicts (qwen3:14b caught 0/3 glossary violations without thinking, 2/3 with thinking); never send private/NDA material; ~3 min first-run setup (install + pull). |
| Colab GPU runner | `~/.claude/skills/codex/scripts/colab-gpu.sh` — fallback/quick-run Python GPU/TPU/compute runner on Colab (default T4; `--in`, `--out`, `--pip`, `--timeout`), sharing `colab-common.sh` (900 s allocation watchdog, retries, own-session stop); workers write the script + local CPU smoke test and Claude launches Colab; never send private/NDA material. |
| Kaggle GPU runner | `~/.claude/skills/codex/scripts/kaggle-gpu.sh` + `kaggle-usage.sh` — primary batch GPU runner on Kaggle (2× T4, ~30 GPU h/week; `--in` up to 450 KB compressed (bigger inputs: `--dataset`), `--dataset`, `--out`, `--pip`, `--no-internet`, `--timeout`); always private and deleted after each run; token stays in macOS keychain; personal/non-commercial use only, never Rivian or private/NDA data. |
| Live compute logs and progress | Colab and Kaggle GPU jobs write `<out>/live.log` while running. Colab LLM uses `<out>.live.log`. Run `~/.claude/skills/codex/scripts/job-progress.sh <log-file>` to summarize `[progress]` lines. |
| Claude memory | `~/.claude/projects/<project-key>/memory/` (`codex-delegation.md`, `github-account.md`) |
| GitHub | https://github.com/HaochengBillYang |

## Usage self-management
Codex writes rate limits into every session log (`~/.codex/sessions/**/*.jsonl`, `rate_limits` field): a 5-hour window and a weekly window, each with `used_percent` and `resets_at`. `codex-usage.sh` reads the newest one, treats a window as reset once `resets_at` passes, and decides:
- **BLOCKED**: 5h ≥ `CODEX_SQUEEZE_MAX` (default 97%), 5h ≥ 90% with a reported limit reached, or weekly ≥ 95% → no Codex; Claude does small work itself, queues the rest until reset.
- **SQUEEZE**: 5h ≥ 90% and below `CODEX_SQUEEZE_MAX` (default 97%), with weekly < 95% and no reported limit reached → backlog only (low effort, negative priority), one worker at a time.
- **THROTTLE**: 5h ≥ 70% or weekly use > 15 pts ahead of elapsed-week % → low effort only, batch tasks.
- **UNKNOWN**: usage snapshot missing or unreadable → queue drain launches nothing.
- **OK** otherwise.
- **`stalled` failure**: a worker whose event stream is silent for 20 minutes by default is stopped. Requeue it with `codex-queue.sh requeue <id>`.
- **Banked resets**: read live from the Codex app-server (`account/rateLimits/read` → `rateLimitResetCredits`: count, plus each credit's title, status and expiry) by `codex-resets-refresh.sh`, and cached in `~/.claude/codex-resets.json`. A cache older than 10 min is refreshed in the background, so the usage check never waits. The app-server also has a redeem method (`account/rateLimitResetCredit/consume`). Claude never calls it. On Plus, each one restores both windows. While any remain, the weekly-pace rule does not throttle. The script adds `RESETS=N` and `ADVICE=REDEEM_RECOMMENDED|REDEEM_OPTIONAL|REDEEM_BEFORE_EXPIRY`. Only the user redeems (Codex app → Settings → Usage → Redeem reset). Details are in `skills/codex/SKILL.md`.
- **Claude writer budget** (Claude Max, owner-approved 2026-11-23): Claude writer subagents may use at most 20 points of each Claude window (5h and weekly).
  - **Usage file:** from version 0.2.2, the `codex-workers` plugin writes `~/.claude/claude-usage.json` as `{"five_hour_pct","five_hour_resets_at","weekly_pct","weekly_resets_at","updated_at"}` (epoch seconds), from the same data as its band. It writes atomically (temp file, then `mv`), only when both windows are known, and on change or at least every 5 minutes.
  - **Ledger:** `claude-budget.sh reserve <label>` records a baseline, and `settle <label>` records the delta per window. Spend counts in the window whose reset time (±5 min) matches the current one.
  - **Status:** BLOCKED at ≥ 20 points in either window, or when the snapshot is more than 15 minutes old; THROTTLE at ≥ 15 points.
  - **Overrides:** `CLAUDE_WRITER_CAP`, `CLAUDE_WRITER_THROTTLE`, `CLAUDE_USAGE_STALE`, `CLAUDE_USAGE_FILE` and `CLAUDE_WRITER_LEDGER`.
  - The deltas include all other account activity, so the budget is conservative.

## Sandbox
- Use `workspace-write` (writes only inside the workdir) for coding and GUI work, and `read-only` for investigation.
- Never use `--dangerously-bypass-approvals-and-sandbox`. It isn't needed, and Claude's auto-mode safety check blocks it anyway.

## GUI / computer use (verified 2026-11-21)
- Headless `codex exec` can drive only apps on the **Always-allowed** list in the Codex app (Settings → Computer Use). A one-time "Allow" in an app chat does **not** carry over. Forking that thread doesn't help, and neither do `-c computer_use.macos.bundle_ids` overrides.
- Approve a new app: in the Codex app, type `@Computer open <App> …` and choose **Always allow**.
- Currently always-allowed: **Calculator**, **Google Chrome**.
- Browsers: Codex's Browser Use tool fails headless ("browser access host is unavailable"). Briefs must tell Codex to drive Chrome as a native app with `cua.getApp("/Applications/Google Chrome.app")` and keystrokes. Use the full path, because a mounted Chrome installer DMG makes the bundle ID ambiguous.
- Codex reads pages through the accessibility tree and can misreport content. For important checks, get exact text or a screenshot and verify it.

## Machine quirks
- No Xcode Command Line Tools: `python3`/`git`-adjacent dev tools may trigger an install prompt. Available: Ruby 2.6 (with minitest), Perl 5.34, bash/zsh, `jq`. Codex's bundled Node: `~/.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin/node`.

## Windows (verified 2026-11-21, Windows 10, Git Bash)
- The scripts and installer run under Git Bash. Claude Code's Bash tool is Git Bash, so the commands stay the same.
- Codex CLI: comes with the Codex app from the Microsoft Store, at `%LOCALAPPDATA%\OpenAI\Codex\bin\<hash>\codex.exe`. The hash directory changes with each app update, so the scripts (`codex-run.sh`, `codex-resets-refresh.sh`, `install.sh`) pick the newest one. Set `$CODEX_BIN` to override.
- jq: `winget install jqlang.jq`. Git Bash cannot see winget's `Links` alias, so the scripts also look under `%LOCALAPPDATA%\Microsoft\WinGet\Packages\jqlang.jq_*\jq.exe`. jq.exe writes CRLF, which the scripts strip.
- `.gitattributes` keeps `*.sh` files LF. With `core.autocrlf=true`, a clone made before that file existed has CRLF scripts that Git Bash rejects. Fix it with a fresh clone (or, in a clean worktree with nothing uncommitted, delete the `.sh` files and run `git checkout -- .` to rewrite them as LF).
- Run records store native `C:/...` paths (`cygpath -m`) so the plugin can read them. The pid is an MSYS pid. On Windows the plugin runs `codex-usage.sh` and its `kill -0` liveness check through Git Bash: `$CLAUDE_CODE_GIT_BASH_PATH`, else `C:/Program Files/Git/bin/bash.exe`, never WSL's `System32\bash.exe`.
- Why `bash -c 'kill -0 <pid>'` rather than recording the Windows PID for `tasklist`: every Git Bash process shares one MSYS process table, so a fresh `bash.exe` sees the wrapper's `$!` (verified). The record format stays the same on both platforms, the mac stderr parsing ("No such process") still applies, and the plugin avoids `tasklist`'s locale-dependent output. The cost is one `bash.exe` start per check, about 0.1 s, at most every 5 s while a worker runs.
- Verified on Windows with a stub `CODEX_BIN`: `$!`/`wait` pass the child's exit code through (`exit 3` gives `status=failed exit_code=3`), and killing the wrapper gives `status=killed exit_code=130` and terminates the child.
- Install the plugin from a local checkout with `./install.sh --local`. Use this while the Windows changes are not on GitHub `main`.
- **Synced with `main` on 2026-12-02** (plugin 0.3.1). The core scripts added on `main` run under Git Bash: `claude-budget.sh`, `claude-fallback-budget.sh`, `codex-queue.sh`, `codex-resets-refresh.sh`, `compute-usage.sh`, `handoff-brief.sh`, `job-live-log.sh`, `job-progress.sh`. Their test suites pass on Windows.
  - The new scripts that call jq (`claude-budget.sh`, `codex-queue.sh`, `codex-resets-refresh.sh`, `compute-usage.sh`, `handoff-brief.sh`) source `skills/codex/scripts/portable.sh`. On Windows it defines a `jq` function that finds winget's `jq.exe` and strips its CRLF. Elsewhere it does nothing. `codex-run.sh` and `codex-usage.sh` keep their own jq discovery and CRLF handling from the first port.
  - Paths that the queue stores or passes on come out in native `C:/...` form on Windows, as in run records.
  - `compute-usage.sh` reports **Local** stats on Windows. Cores and RAM come from Git Bash's `/proc`. CPU load comes from `Win32_Processor.LoadPercentage` via `powershell.exe`, because `/proc/loadavg` is always 0 under MSYS. RAM used is MemTotal minus MemAvailable, or minus MemFree when MSYS omits MemAvailable. CUDA is detected with `nvidia-smi`.
- **Gemini lane (2026-12-05):** runs on Windows with `agy.exe` (installer or winget location, or `AGY_BIN`), and `codex-queue.sh` routes to it by default. A tier with no 5h window is compared by weekly use in `--engine auto`. Run records carry the run's `tokens`. Details: `docs/windows-port.md`.
- **Not ported (backlog):** the Colab (`colab*`) and Kaggle (`kaggle*`) lanes. They ship unchanged from `main`, and their suites are skipped on Windows in `tests/review.sh`. On Windows the compute footer shows Kaggle and Colab as unavailable unless their CLIs are set up. See `docs/windows-port.md`.
- Ruby smoke test: minitest 6 moved `minitest/mock` into a separate gem, so run `gem install minitest-mock`. If minitest 5 is also installed, RubyGems can resolve `minitest/mock` to v5 and fail. In that case run `ruby -e 'gem "minitest-mock"; load "test/test_rate_limiter.rb"' -Ilib` or remove the old minitest.
- GUI/computer use (Codex app 26.1117, CLI 0.171.0-alpha.13), **verified headless on 2026-11-21**: Calculator 1234 × 56 gave `69,104`, read from a screenshot.
  - Headless `codex exec` uses the `@oai/sky` tool through `mcp__node_repl__js` (`sky.list_apps()`, `sky.launch_app({ app })`, `sky.list_windows()`, `sky.get_window`, `sky.activate_window`, `sky.press_key`, `sky.get_window_state`). Store apps are identified by AUMID, for example `Microsoft.WindowsCalculator_8wekyb3d8bbwe!App`; desktop apps by exe name, for example `chrome.exe`.
  - **Where approvals must go:** the Windows helper (`codex-computer-use.exe`) reads its own list in `%USERPROFILE%\.codex\computer-use\config.toml`:
    ```toml
    [apps]
    allowed = ["Microsoft.WindowsCalculator_8wekyb3d8bbwe!App", "chrome.exe"]
    ```
    The Codex app's Always-allow (Settings → Computer Use) writes the apps somewhere else instead: the `[computer_use.windows.always_allowed_app_ids]` table in the main `config.toml`, while this list stays `allowed = []`. The CLI ignores that table (openai/codex#49484): `codex exec` logs ``computer_use.windows.always_allowed_app_ids is ignored``. When the helper's list lacks an app, it returns an `approvalRequest`, which becomes an MCP elicitation that headless `exec` declines with `Computer Use was not approved to use <App>`.
  - **Setup:** always-allow the app in the Codex app, then copy the same ids into `computer-use\config.toml` as above. Back the file up first. Codex calls this file a migration source, so a Codex update or a new Always-allow may rewrite it. If the "not approved" error returns, check this file first.
  - These approaches do **not** help (all tried as one-off `-c` overrides): the documented array form of `always_allowed_app_ids`; `approval_policy="on-request"` or `granular{mcp_elicitations=true}` with `approvals_reviewer="auto_review"` or `"guardian_subagent"`, because no review fires for this prompt; and closing the Codex app. The valid `approval_policy` values are only `untrusted|on-failure|on-request|granular|never`.
  - The first `get_window_state` call can return null accessibility data until `activate_window` runs. Have workers verify results from a screenshot.

## Seeing workers live
- `codex-run.sh` writes a run record per worker to `~/.claude/codex-runs/<id>.json` (status, pid, effort, batch, timings) and streams Codex JSON events to `<brief-file>.events.jsonl`. Set `CODEX_BATCH="<name>"` to group parallel workers into one workflow.
- Launch each worker with the Bash tool's `run_in_background: true` so it shows as a native background shell.
- The `codex-workers` plugin (`plugins/codex-workers/`, design in `docs/codex-workers-design.md`) draws a workflow pane from those records. It also draws an always-on status row above the prompt with Claude usage (5h, weekly, context; from `$.session.usage()` and `session.measure`) and Codex usage (from `codex-usage.sh`). Numbers turn yellow at 70% and red at 90%. Versions: 0.1 added the pane and an active-only row; 0.2 made the row always on and added Claude usage; 0.2.1 shows high-effort workers and their model ("high · astra"); 0.2.2 writes `~/.claude/claude-usage.json` for `claude-budget.sh`; 0.2.12 adds the **Compute** footer section (polled every 300 s via `compute-usage.sh`) and the `GPU` band bucket for `kaggle`/`colab` runs. Toggle it with `/codex-workers`.
- **Compute footer rows:** `Kaggle GPU` and `Kaggle TPU` show remaining/total weekly hours and local refill time (colored by used% = used/total, or `Kaggle unavailable` on error); `Colab` shows paid units (`free` when 0) plus eligible GPUs/TPUs and active sessions from `colab-usage.py` (positional `ccu-info` fields `[5]`–`[7]` — free quota, refill epoch, eligible/ineligible TPUs — are inferred from live responses and omitted if the shape differs); `This Mac` (or `Local`) shows CPU load%, core count, RAM used%, and CUDA availability. Snapshots older than 15 min are marked `stale`.
- **Expandable worker logs (0.2.13):** Click or press Enter on any worker row in the pane (or use the `expand all` / `collapse all` button in the pane header) to toggle its live internal log: the last 12 entries from its Codex/Gemini `.events.jsonl` or Colab/Kaggle `colab.log` / `kaggle.log` tail, plus a summary line for finished runs.

## Workflow per task
1. Claude: `~/.claude/skills/codex/scripts/codex-usage.sh` → check status.
2. Claude: write the spec/design (in the repo), then one brief per worker (`.codex-briefs/<name>.md`) using the template in SKILL.md: task, context, constraints (files it may touch, no commits), acceptance criteria, report-back.
3. Run the workers. Independent workers run in parallel using `~/.claude/skills/codex/scripts/codex-run.sh` for each worker.
4. Claude review: run `tests/review.sh` first, run acceptance commands itself, read the diff, **mutation-test the tests** (plant bugs, confirm tests fail), fix small issues directly, and send real misses back with a new brief.
5. Claude reports a verdict to the user. Commit or push only when the user asks.

## Smoke-test record
2026-11-21, repo `claude-project-test`, branch `smoke/rate-limiter`: a token-bucket rate limiter (`DESIGN.md`, `lib/`, `test/`). Two parallel workers built the implementation and black-box tests. 21 tests passed on the first run, 8 of 8 planted bugs were caught, and one spec defect (Float-only `rate`) was fixed by Claude. The run cost about 1% of the 5-hour window.

## New machine
1. Install Claude Code and either the ChatGPT desktop app (it bundles Codex) or the standalone `codex` CLI. Sign in to Codex once.
2. `git clone https://github.com/HaochengBillYang/claude-managed-codex-workers.git && cd claude-managed-codex-workers && ./install.sh`. This installs the skill, the permission rules and the plugin (user scope); `--no-plugin` skips the plugin.
3. Check the model: run `~/.claude/skills/codex/scripts/codex-usage.sh` after one Codex run, and look in `~/.codex/models_cache.json` for `gpt-6.3-astra`. The wrapper defaults to `gpt-6.3-astra`. If the account lacks it, set `CODEX_MODEL` to an available model before running the wrapper.
4. GUI: in the Codex app, go to Settings → Computer Use → Always-allowed. Add Calculator and Google Chrome (or type `@Computer open <App>` and choose **Always allow**). Grant macOS Accessibility and Screen Recording to "Codex Computer Use". Smoke test: ask Claude to have Codex compute 1234 × 56 in Calculator (expected 69,104).
   Then verify the whole setup: `tests/e2e.sh --gui` (one real Codex run, plus one GUI run; about 1-2% of the 5h window).
5. Optional: tell Claude about the delegation preference so it is saved to memory. The skill's description already makes Claude pick it up.
6. If Xcode Command Line Tools are missing, avoid `python3` (it triggers an install prompt). The skill only needs bash, jq and the Codex CLI.

## Updating
- Edit the skill or plugin in this repo, then re-run `./install.sh`. For the plugin, once the change is pushed, run `claude plugin marketplace update claude-managed-codex-workers` to refresh the catalog, then `claude plugin update codex-workers@claude-managed-codex-workers` to update the installed plugin.
- Git operations (commit, push, repo settings) are handled by the separate **Github Repo Manager** Claude session.

## Gemini lane
- Antigravity CLI `agy` at `~/.local/bin/agy` (install: `curl -fsSL https://antigravity.google/cli/install.sh | bash`, then sign in once by running `agy` in Terminal.app; the login needs a real terminal). The owner's Google AI Pro is a trial-tier entitlement: Gemini 4 Hydrogen only (low/medium/high/xhigh).
- `gemini-usage.sh` (live from `agy /usage`) and `gemini-run.sh` mirror the Codex scripts. `gemini-run.sh` retries once on a stall or an agy auth failure (core: `gemini-run-once.sh`; 5-min awake-silence watchdog). `--engine auto` picks the engine with more 5h headroom (on by default since Gemini passed its gates on 2026-12-01; `GEMINI_AUTO=0` keeps it Codex-only). GUI stays Codex-only.
- Gates before going live: unit tests and the rate-limiter smoke test (passed 2026-12-01: 22/22 against Codex's suite, 7 of 8 planted bugs caught), then, after install, the live Gemini section of `tests/e2e.sh` and a demo batch through the queue.
- **Handoff on limit:** a queued worker that stops at its usage limit is continued automatically on the other engine (Gemini first for Codex work), from a continuation brief built by `handoff-brief.sh`. It applies only to recent (6 h) queue-started runs. Direct launches by other sessions are only reported. Set `CODEX_HANDOFF=0` to turn it off.

## Kaggle GPU lane
Setup steps (personal/non-commercial use only — never Rivian or private/NDA data):
1. Create a Kaggle account and verify the phone number.
2. Open `kaggle.com/settings/api` and generate an API token.
3. In Terminal.app, store it in the macOS keychain (never in a file):
   ```bash
   security add-generic-password -a "$USER" -s kaggle-api-token -w
   ```
   and paste the token at the prompt.
4. Install the Kaggle CLI:
   ```bash
   uv tool install --python 3.12 --with six kaggle
   ```
   (`kaggle` 2.2.5 is missing its `six` dependency, so `--with six` is required.)
