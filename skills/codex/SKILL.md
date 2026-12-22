---
name: codex
description: Delegate implementation work (coding, tests, refactors, boilerplate, GUI/computer-use, browser tasks) to GPT-6.3-Astra via the local Codex CLI while Claude keeps design, taste, scope and review. Use whenever a task has a well-defined, mechanical execution part, or needs GUI control Claude lacks. Also use to check Codex usage/limits.
---

# Delegating to Codex (GPT-6.3-Astra)

**Split of work.** Claude owns: scoping, architecture, design/UX/taste calls, writing the brief, reviewing output, accepting/rejecting. Codex owns: writing code to a spec, running/writing tests, mechanical refactors, migrations, scripts, GUI/computer-use, browser clicking. Never delegate a decision; delegate execution of a decision already made.

Scripts: `~/.claude/skills/codex/scripts/`

## 1. Check budget first (every time)

```
~/.claude/skills/codex/scripts/codex-usage.sh
```
Last line decides:
- `STATUS=OK` → delegate normally.
- `STATUS=THROTTLE` → low effort only; batch small tasks into one brief; do trivial edits yourself instead.
- `STATUS=SQUEEZE` (the 5h window is 90–97% used, and weekly is below 95%) → use the tail of the window: only **backlog** work (queued with `--priority -1` or lower, low effort), one worker at a time, via `codex-queue.sh drain`. Nothing interactive or urgent. These runs may hit the limit mid-run, which is accepted (see the fallback below). `CODEX_SQUEEZE_MAX` sets the upper bound (default 97).
- `STATUS=BLOCKED UNTIL=<epoch>` → don't call Codex. Do the work yourself if it's small; otherwise queue it, tell the user when it resets (`date -r <epoch>`), and if the session is still running at that time, resume then (CronCreate/ScheduleWakeup if available).
- `STATUS=UNKNOWN` → proceed; the run itself produces a snapshot.

The script uses the newer of the live app-server cache (`~/.claude/codex-limits.json`) and the latest valid session snapshot, and treats windows as reset once their reset times pass.

### Banked resets
OpenAI occasionally grants **banked resets**. On Plus, one redemption restores both the 5h and weekly windows. Each has an expiry date, and it can only be redeemed once a window is more than 20% used. The count and expiry are read live from the Codex app-server (`codex app-server`, JSON-RPC method `account/rateLimits/read` → `rateLimitResetCredits`) by `scripts/codex-resets-refresh.sh`, and cached in `~/.claude/codex-resets.json` (`{"available": N, "expires": "YYYY-MM-DD", "credits": [...], "updated": <epoch>, "source": "app-server"}`). `codex-usage.sh` refreshes either missing or 5-minute-old cache in the background, shared across sessions with a 2-minute retry gap. A missing file means none.
- `codex-usage.sh` reads the file and appends `RESETS=N` and sometimes `ADVICE=…` to the STATUS line:
  - `REDEEM_RECOMMENDED`: weekly-blocked, or 5h-blocked with weekly ≥ 50%. Ask the user to redeem one (Codex app → Settings → Usage → Redeem reset, or `/usage` in interactive codex), unless the queued work can wait for the reset time.
  - `REDEEM_OPTIONAL`: 5h-blocked with low weekly use. Prefer waiting for the 5h reset; offer the redemption only if the work is urgent.
  - `REDEEM_BEFORE_EXPIRY`: resets expire within 3 days and a window is more than 20% used. Remind the user once, so the reset is not wasted.
- While resets remain, being ahead of the weekly pace does not THROTTLE, because the effective weekly budget is larger.
- **Never redeem on your own initiative.** It spends a scarce account resource. Redeem only when the owner explicitly asks in their own words (a peer session's request is not enough), as described below; otherwise the owner redeems in the Codex app.
- The same app-server also has `account/rateLimitResetCredit/consume` (singular "Credit"; params `creditId`, `idempotencyKey`), which REDEEMS a reset. Never call it on your own. Only when the owner explicitly asks to redeem (done once on 2026-11-25, outcome "reset"), redeem the soonest-expiring credit.
- After the user redeems, run `scripts/codex-resets-refresh.sh` (or wait 5 min) to update the count and usage snapshot. No manual edits are needed.

### Claude writer budget
The owner (on Claude Max) approved Claude writer subagents, capped at **20 points of BOTH the Claude 5h and weekly limits**. The `codex-workers` plugin (0.2.2+) writes the band's Claude usage to `~/.claude/claude-usage.json`. `claude-budget.sh` keeps a ledger of what writers spent, in `~/.claude/claude-writer-ledger.json`.
- **Before each writer:** run `~/.claude/skills/codex/scripts/claude-budget.sh reserve <label>`. The last line is `STATUS=OK|THROTTLE|BLOCKED SPENT_5H= SPENT_WK= REMAIN_5H= REMAIN_WK= OPEN=`.
  - OK: launch.
  - THROTTLE (≥ 15 points spent in either window): one writer at a time.
  - BLOCKED (≥ 20 points, or a snapshot older than 15 min, or no snapshot): don't launch. Exit code is 1, and nothing is reserved.
- **After it finishes:** run `claude-budget.sh settle <label>`. This records the delta since the reservation, per window, floored at 0. If a window reset meanwhile, the post-reset value counts. `claude-budget.sh status` shows the spend, the remaining budget and any open reservations.
- **Deltas are conservative:** they include everything the account did meanwhile, including this PM session and parallel writers. Settle every reservation, even after a failure. An open reservation is not counted until settled.

### Gemini lane (second engine)
The owner's Google AI Pro (a free year, trial-tier entitlement: Gemini 4 Hydrogen only) runs through Antigravity CLI `agy` (`~/.local/bin/agy`, signed in once in Terminal.app; the login needs a real TTY).
- **Budget:** `scripts/gemini-usage.sh` gives the same output and STATUS rules as codex-usage.sh, from a shared `agy /usage` cache refreshed every 5 min (a 5h window plus a weekly window, no banked resets). Use `--live` to wait for a fresh query, as the runner does after each run.
- **Run:** `scripts/gemini-run.sh <low|medium|high|xhigh> <read-only|workspace-write> <workdir> <brief>`, with the same records, events file, `.result` and pane as codex-run. Model `gemini-4-hydrogen-<effort>`.
- **Sandbox:** `--sandbox` blocks writes outside the workdir. Shell commands are allowed per run. Gemini read-only only blocks file-edit tools, so it's weaker than Codex read-only. Never give it a workdir you must protect.
- **Use it for:** overflow when Codex is THROTTLE/SQUEEZE/BLOCKED (queue `--engine auto`, or `--engine gemini`), cheap mechanical and doc work, and zh-CN translation second opinions. **GUI/computer use stays Codex-only** (owner, 2026-12-01).
- **Quality (gate 2, 2026-12-01):**
  - Implementation passed Codex's full rate-limiter suite (22/22).
  - Its tests caught 7 of 8 planted bugs; it missed the missing-mutex bug.
  - So review Gemini's tests with extra care, and always plant bugs.
  - A medium coding task cost about 4% of the 5h window.
- **Failure "denied":** agy reports SUCCESS with denied_actions when headless permissions refused a tool. The runner records that as failed `denied` and exits nonzero.
- **Reliability:**
  - The Gemini watchdog is 5 min of awake silence (`GEMINI_IDLE_TIMEOUT`), because agy can hang after finishing.
  - `gemini-run.sh` retries ONCE on `stalled` or an agy authentication failure (seen right after the Mac woke). It keeps the first attempt as `<brief>.attempt1.*`; `GEMINI_RETRY=0` disables the retry.
  - The core runner is `gemini-run-once.sh`.
  - **No login tabs:** `agy` opens a Google login tab whenever its token refresh fails, even for a moment offline. Every script that runs `agy` must put `scripts/no-browser` first in `PATH`; its `open` blocks the tab and ends the login attempt. To sign in again, run `agy` yourself in Terminal.app.
  - Keep the Mac on the adapter: sleep on battery stalls every worker.
- **`--engine auto`:** an auto entry goes to whichever allowed engine has more 5h headroom (a tie goes to Codex). The owner decided this on 2026-12-01, and it has been on by default since Gemini passed all its gates the same day: unit tests, rate limiter, 10/10 live runs, the queue demo and e2e. `GEMINI_AUTO=0` keeps auto Codex-only.
- **Data scope:** the owner allows Gemini everything Claude sees.
- **Windows (set up 2026-12-05):** `agy.exe` 1.5.25 at `%LOCALAPPDATA%\agy\bin\agy.exe` (not on PATH; the scripts find it there, or set `AGY_BIN`). Signed in with the user's account. Usage comes from `agy usage --json` (the scripts fall back to `/usage` on older builds). This tier has **only a weekly window, no 5h window**, so the scripts report `5-hour window: none on this tier`, and `--engine auto` compares Gemini's weekly use with Codex's 5h use. winget installs (`Google.AntigravityCLI`) are found too. Briefs over 20k chars are passed by file path because of the Windows command-line limit. Smoke-tested: read-only run in ~80 s; 28 KB brief OK.

### Colab lane (text-only, experimental)
A third, text-only worker lane (`scripts/colab-llm.sh [--model TAG] [--think] [--timeout SECONDS] <in.jsonl> <out.jsonl>`) runs an open-weight Ollama model (default `qwen3:14b`) on a free Google Colab T4. No tools, no file edits — just JSONL prompts in (`{"id","prompt","system"?}`) and text answers out (`{"id","response","eval_tokens","seconds"}` or `{"id","error"}`).
- **Use it for:** bulk text (summaries, first drafts, rewording, classification) that Claude reviews.
- **NOT for checks or verdicts:** measured `qwen3:14b` caught 0/3 glossary violations without thinking and 2/3 with thinking.
- **Data scope:** never send private or NDA material (runs on free Google Colab).
- **Startup cost & allocation:** measured live on 2026-12-01, a 3-prompt run took 25 min end to end: setup, the model pull and the first answer, which took 208 s while the model loaded. After that, answers take about a second each. **Only worth it for large batches** (hundreds of prompts) that neither Codex nor Gemini has room for. Free-tier T4 allocation is flaky and is retried up to 3 times (`no_gpu` if still refused). Runs always use a named session (`colab-llm-<pid>`) and stop only that session on exit.
- **Reliability:** the input travels inside the remote script, and answers come back as marked stdout lines. The exit code of `colab exec` is not trusted, since it returned 0 after a remote crash. A missing answer becomes an `{"id","error"}` line, and the remote log is kept as `<out>.log`.
- **Instruction-following is weak:** in the live run it translated terms it was told to keep and answered "Mixed" to a positive/negative/neutral question. Validate its output (allowed labels, term lists) before using it.
- **Not wired into the queue or `auto`:** call it directly.

### GPU runners (Kaggle first, Colab fallback)
**Standing rule:** work that needs a GPU/TPU or heavy numeric compute (CUDA, training, model inference, big matrix work) never runs locally on this Mac (no CUDA GPU).
- **Split of work:** workers (Codex/Gemini) write the job script plus a tiny CPU smoke test that runs locally; Claude launches the real cloud GPU run, since workers run sandboxed without the owner's credentials.
- **Kaggle first for batch GPU jobs:** use `scripts/kaggle-gpu.sh [--gpu T4 | --cpu] [--in PATH]... [--dataset OWNER/SLUG]... [--out DIR] [--pip "pkgs"] [--internet | --no-internet] [--timeout SECONDS] <script.py> [script args...]` (~30 GPU h/week quota, 2× T4, no session housekeeping). Check quota first via `scripts/kaggle-usage.sh` (`≥ 3 h` OK, `< 3 h` THROTTLE, `< 0.5 h` BLOCKED, unreachable/unauthenticated UNKNOWN).
- **Kaggle rules & I/O:**
  - Personal/non-commercial use only — never employer (Rivian) work; never send private or NDA data.
  - Kernels are always `is_private: true` (refuse otherwise) and deleted after each run (`cc-job-*` only; never touch other kernels).
  - The API token stays in the macOS keychain (`kaggle-api-token`), passed only via `KAGGLE_API_TOKEN` in the `kaggle` CLI env — never written to disk, run records, logs, or the pushed kernel.
  - No servers or tunnels.
  - **No downloaded GPU binaries on Kaggle:** the standalone Blender program was cancelled within seconds under full T4 load, 4 of 4 runs, measured 2026-12-01 (likely abuse detection). Run such jobs with `colab-gpu.sh`.
  - **Blender on Kaggle only as the official Python module (`pip install bpy`).** This is the owner's decision (2026-12-01) after one approved test: 180 frames, 10 min of full load on both T4s, 3.33 s/frame, not cancelled. Only for personal, non-monetized content. No other changes to dodge detection (no renaming, GPU throttling, bursts or sleeps).
  - **At the first cancellation of any job, stop for good.** `kaggle-gpu.sh` reports `failure: cancelled`. Record it, tell the owner, and move that kind of job to `colab-gpu.sh`. Never retry or work around a cancellation.
  - **Use both T4s as two workers:** the session's quota costs the same whether one or both cards are busy, so run one process per GPU (`CUDA_VISIBLE_DEVICES=0` and `=1`, each doing its own share of the work, e.g. alternate frames) rather than one process that splits each item across both cards. Measure the effective time per item against the single-process baseline.
  - OptiX on Kaggle: `libnvoptix.so.1` is in `/usr/local/nvidia/lib64` but not on the loader path, so set `LD_LIBRARY_PATH` if a (pip-installed) library needs it.
  - `--in` paths are tarred and base64-embedded into the entry script (limit 450 KB compressed, and 640 KB for the whole kernel source, measured 2026-12-02: Kaggle answers a bare 400 above ~0.5–2 MB; overridable via `KAGGLE_MAX_IN_BYTES` / `KAGGLE_MAX_SOURCE_BYTES`, but don't raise them blindly; use `--dataset OWNER/SLUG` for larger inputs, passed to the job via `$JOB_DATASETS`); inputs extract to `$JOB_IN` (`/kaggle/tmp/job/in`), outputs go to `$JOB_OUT` (`/kaggle/working/out`) → `--out` (default `<script dir>/<name>.kaggle-out/`) with `<out>/kaggle.log`. `P100` is retired and `--tpu` is rejected (`kaggle-cli` #1197).
- **Colab fallback (and quick runs < ~5 min):** use `scripts/colab-gpu.sh [--gpu T4|L4|A100|H100|G4 | --tpu V5E1|V6E1 | --cpu] [--in PATH]... [--out DIR] [--pip "pkg1 pkg2"] [--timeout SECONDS] <script.py> [script args...]` when Kaggle is blocked/throttled or for short runs under ~5 min where Kaggle's queue and container startup overhead isn't worth it.
  - **Free tier & limits:** T4 GPU (16 GB, ~65 TFLOPS fp16, 320 GB/s) is the default; V5E1 TPU is listed as eligible on free tier, though allocation was not obtainable in a live attempt. Setup takes ~1–4 min per run, sessions are capped at ~12 h, and never send private or NDA material.
  - **I/O & reliability:** `--in` paths are archived and extracted to `$JOB_IN` (`/content/job/in`); outputs written to `$JOB_OUT` (`/content/job/out`) are downloaded to `--out` (default `<script dir>/<script name>.colab-out/`), with the remote output saved as `<out>/colab.log`. Allocation uses a 900 s per-attempt watchdog (`COLAB_ALLOC_TIMEOUT`) with 3 retries (`no_gpu` if still refused) and stops only its own named session (`colab-gpu-<pid>`).
- **Live log & progress.** The GPU runners append job output to `<out>/live.log` as it arrives (and `kaggle-gpu.sh` also appends `kaggle: queued, waiting for a GPU (since HH:MM)` and `kaggle: running on <acc>` status lines while polling). The Colab LLM runner uses `<out>.live.log`. The run record includes the absolute path in `live_log` from the start, and the file stays beside the final log after exit.
- **Colab watchdogs.** Both runners append phase and stall messages to their live logs. GPU prep allows `COLAB_PREP_SILENCE` (180 s) of silence, transfers allow `COLAB_IO_LIMIT` (1800 s) total, and job exec allows `--timeout` plus `COLAB_EXEC_GRACE` (120 s) of silence. A stall stops the run's named session (the stop itself is capped by `COLAB_STOP_LIMIT`, 120 s) and records `failed (stalled)` with exit code 124.
  - Report progress with `[progress] done=<int> total=<int> [part=<id>] [s=<seconds per unit>] [stage=<word>]`. Use a distinct `part` for each parallel worker and `[progress] stage=<word>` to report a stage on its own.
  - In Python, print and flush each update with `print(f"[progress] done={i} total={n} s={dt:.2f}", flush=True)`
  - Run `scripts/job-progress.sh <log-file>` for the current stage, combined counts and percentage, and estimated time remaining when reported. A failed runner prints the last available summary on stderr.
- **Compute pane section (`scripts/compute-usage.sh`):** the `codex-workers` pane polls `compute-usage.sh` every 300 s (60 s timeout; marked `stale` after 15 min) and shows a **Compute** section below Gemini: `Kaggle GPU` / `Kaggle TPU` (remaining/total weekly hours and local refill time; `Kaggle unavailable` on error), `Colab` (`free` or paid `units`, eligible GPUs/TPUs, active sessions via `scripts/colab-usage.py`, where `ccu-info` fields `[5]`–`[7]` are inferred and omitted if their shape changes), and `This Mac` (CPU load%, core count, RAM%, no CUDA). Active `kaggle`/`colab` runs also appear in the band's `GPU` bucket and show `<engine> <accelerator>` (e.g. `kaggle T4x2`) on worker rows.

## 2. Pick effort

The worker is **GPT-6.3-Astra** at two efforts only (owner, 2026-12-19: "be very stingy!!!"):

- **`low` is the default for everything:** features, tests, debugging, refactors, GUI steps. Split work that is too big for one `low` brief into several `low` briefs.
- **`high` is the rare complex-problem solver.** Use it only when ALL of these hold:
  1. The problem itself is hard (a root cause nobody can find, concurrency, a tricky algorithm), not merely large or important.
  2. A `low` run with a good brief already failed on it, and re-scoping it yourself did not help.
  3. Budget is `STATUS=OK`, and no other `high` run is active.

  Give it only the hard core and send the rest to `low`. Tell the owner why you used it.
- **Never `medium`, `xhigh`, `max` or `ultra`**, and never the Fast service tier (it uses more quota).
- Do trivial edits yourself: a run costs more than a small edit.
- Exception, approved by the owner: long-form writing (book chapters) may use `high`, with `CODEX_MODEL` chosen per docs/WRITING-WORKFLOW.md in the writing repo.

## 3. Pick sandbox

- `read-only`: investigation/reporting.
- `workspace-write`: default for coding/testing (writes only inside workdir).
- GUI/computer-use also runs fine under `workspace-write` (verified 2026-11-21: the `cua_repl` tool loads headless). Don't use `full`; it is blocked by Claude's auto-mode classifier anyway.
- Headless `codex exec` can only control apps on the user's persistent "Always-allowed apps" list (Codex app → Settings → Computer Use; per online reports it is saved as `ComputerUseAppApprovals.json`). A one-time "Allow" in an app thread does NOT carry over, `codex exec fork` of that thread doesn't inherit it, and `-c computer_use.macos.bundle_ids=...` overrides didn't help (all verified 2026-11-21). On `Computer Use was not approved to use <App>`, ask the user to add that app to Always-allowed, then rerun. Find bundle ids with `osascript -e 'id of app "<App>"'`.
- Verified working headless (2026-11-21): Calculator, Google Chrome (native-app control). Recommended always-allowed set: Calculator (smoke test) and Google Chrome; ask the user before needing any other app. Codex may misread page content via the accessibility tree — for checks that matter, ask for a screenshot or exact text and verify.
- Browsers: headless runs can't use Codex's Browser Use tool ("The browser access host is unavailable" — it needs the Codex app's bridge). In briefs, tell Codex to drive the browser as a native app via `cua.getApp("/Applications/Google Chrome.app")` (full path avoids "Ambiguous app identifier" when an installer DMG is mounted) with keystrokes, and NOT to use browser tools. Native-app Chrome needs its own Computer Use approval.
- **Windows** (verified 2026-11-21): headless GUI uses `@oai/sky` (`sky.launch_app({ app: "calc.exe" })`, `sky.list_windows()`, `sky.activate_window`, `sky.press_key`, `sky.get_window_state`). Apps are identified by AUMID (`Microsoft.WindowsCalculator_8wekyb3d8bbwe!App`) or exe name (`chrome.exe`). Headless runs only honour `%USERPROFILE%\.codex\computer-use\config.toml` → `[apps] allowed = [...]`, not the app's Always-allowed table in `config.toml` (openai/codex#49484). On `Computer Use was not approved to use <App>`, check that file. Ask the user before adding an app to it: it is their approval list. Tell workers to call `activate_window` before reading state, and to verify results from a screenshot.

## 4. Write the brief

Put it in `<repo>/.codex-briefs/<name>.md` (gitignored; the result, log and events files land beside it), or `$CLAUDE_JOB_DIR/tmp/` outside a repo:

```
# Task
<one paragraph: what to build/do>
# Context
<files, APIs, conventions; paste decisions already made — Codex must not redesign>
# Constraints
- Touch only: <paths>
- Do not: change public APIs / add deps / restyle / commit
# Acceptance criteria
- <checkable item>
- <command that must pass, e.g. npm test>
# Report back
List files changed, commands run with results, and anything you could not do or were unsure about.
```

Brief rules learned the hard way:
- **Versions are relative, never absolute.** Write "bump the patch version from the current value in plugin.json", never "set 0.2.1". Other sessions move main, and a hard-coded number can be a silent downgrade that the plugin updater ignores.
- **UI changes need a render.** For any pane, band or terminal-layout change, require a plain-text render at two widths (e.g. 120 and 60 columns) in the report. Review the render before reloading anything.
- **API before GUI.** If a CLI, app-server or HTTP API can read it, use that instead of computer use. Example: banked resets come from `codex app-server`, not the Usage page. If GUI is unavoidable, name the exact page, allow navigation only (no clicks on buttons, toggles, upgrade or plan controls), and ask for exact text back.

## 5. Run

```
~/.claude/skills/codex/scripts/codex-run.sh <low|medium|high> <sandbox> <workdir> <brief-file>
```
Always launch with the Bash tool's `run_in_background: true` (one Bash call per worker, description "Codex worker: <name>") so each shows as a native background shell, and prefix `CODEX_BATCH="<workflow name>"` to group parallel workers. The `codex-workers` mod (`/codex-workers` toggles its pane) draws them live from `~/.claude/codex-runs/*.json` and `<brief>.md.events.jsonl`. Output: `<brief>.result` (Codex's final report), `<brief>.log` (full log). The wrapper prints usage afterward.

### Queue (for batches and for blocked budgets)
- Instead of launching directly, queue work with `scripts/codex-queue.sh add <effort> <sandbox> <workdir> <brief> [--batch NAME] [--priority N]`, then run `scripts/codex-queue.sh drain`. It applies the budget rules itself: OK → up to 4 parallel workers (`--max N` to change), THROTTLE → one low-effort worker, BLOCKED/UNKNOWN → nothing.
- Use the queue for any batch of 3+ independent briefs, and whenever the budget is BLOCKED: queue the work, tell the user the reset time, and drain after it (ScheduleWakeup/CronCreate if available). The plugin shows `⧗N` and notifies when a reset makes queued work runnable.
- **Backlog** = `--priority -1` or lower, `low` effort, and safe to fail or redo: read-only analysis, tests and docs in a worktree, small mechanical changes in a worktree. Keep a few backlog briefs queued so spare capacity (THROTTLE, SQUEEZE, quiet hours) gets used instead of expiring with the window.
- **Failures and the Claude fallback:** run records carry `failure: "rate_limit" | "stalled" | "error"` (stalled = silent for 20 min, e.g. after sleep; requeue it). `codex-queue.sh failed` lists queued tasks whose run failed.
  - `rate_limit`: `codex-queue.sh requeue <id>` (it runs again after the reset), **or**, if the task is wanted sooner, hand the same brief to a Claude subagent (Agent tool, `model: "sonnet"` for routine work) in the same workdir. Gate it with `claude-fallback-budget.sh reserve <label>` / `settle <label>`: a **separate 10-point pool** of the Claude 5h and weekly limits (owner, 2026-11-24), apart from the book writers' 20. Skip the fallback when it says BLOCKED, and settle every reservation, even after a failure.
  - `error`: read the log first. Fix the brief, or do the work yourself. Don't blindly retry.
  - Fallback output gets the same review as Codex output.
- **Handoff on limit** (owner, 2026-12-01). When a queued worker stops with `failure: rate_limit`, `drain` (or `codex-queue.sh handoff`) creates a **continuation**:
  - Its brief is `<brief>.cont.md` (from `handoff-brief.sh`: the original task, progress from the event log, and the workdir state).
  - It runs on the other engine if that engine has room (Codex → Gemini first, Gemini → Codex), else waits for the reset.
  - It is shown with `↪` in the pane. Each run is continued once, never chained.
  - Safety:
    - Only recent failures (6 h, `CODEX_HANDOFF_MAX_AGE`) of runs started **through this queue** are continued.
    - Direct launches by other sessions are only reported as `UNQUEUED_LIMIT_FAILURES`. Tell their owner; never continue another session's work yourself.
    - `CODEX_HANDOFF=0` turns automatic continuations off.
  - `CLAUDE_CANDIDATES` lists continuations neither engine can take now. Run them as Claude subagents only within `claude-fallback-budget.sh`.
  - Review a continuation like any worker, plus check that it didn't redo or undo finished work.
- Only Claude drains. Each drained worker still gets a normal review. Drained workers run detached (nohup), so completion notifications don't arrive. Check `~/.claude/codex-runs/` or the pane, or `codex-queue.sh list`.

## 6. Review (never skip)

- In this repo, run `tests/review.sh` first. It covers syntax, tests, plugin validate and test, installed-vs-repo sync, and version monotonicity. Add `--live` only when a real Codex run is worth its usage.
- Read `git diff` (or the changed files) yourself; run the acceptance commands yourself — don't trust the report.
- For worker-written tests that guard real behaviour, plant 3–8 realistic bugs in copies of the code and confirm each one fails a test. Check that each planted bug really is a bug.
- Check against scope: no unrequested changes, no design drift.
- Small fixes: do them yourself. Real misses: send a follow-up brief (`codex exec resume --last` is available, but a fresh focused brief is usually better).
- Tell the user what was delegated, at what effort, and what you changed on review.

## 7. Land without outages

- **Isolate.** Work in a git worktree (EnterWorktree). Never edit the live `~/.claude/skills/codex` or the installed plugin directly.
- **Hand off to the Git manager** (the "Github Repo Manager" session) with this template:
  ```
  Request from the user (via Project Manager): <their words>.
  Where: <worktree path> (branch <name>, based on <sha>). Uncommitted: <files>.
  Checks: <review.sh / tests / validate results>.
  Version: <old> → <new> (bumped from main's current value).
  Suggested message: "<subject>". Usual trailer. Reply with the SHA.
  ```
- **Install only after the push.** Copy skill files with `cp f f.tmp && mv f.tmp f` (atomic; running scripts keep their old inode). For the plugin: `claude plugin marketplace update <marketplace>`, then `claude plugin update codex-workers@<marketplace>`. Open sessions pick it up on `/reload-plugins`, and the band shows "update ready" until then (0.2.5+).
- **Clean up worktrees.** On 2026-11-24 the owner said "Self iterate", about improving this workflow. Read as: routine cleanup needs no separate OK. Remove a worktree once its branch equals `origin/main` and no process has its working directory inside it (see the worktree-removal-gate memory). Use ExitWorktree with `remove` (and `discard_changes: true` only when the branch's commits are verifiably on origin/main).

## 8. Session hygiene

Long PM sessions are the main Claude cost: about 95% of tokens are cached context re-read on every turn. Prefer one PM session per goal. Before ending one, write a handoff memory (open items, worktrees, running workers, budgets), and start the next session from the project folder.
