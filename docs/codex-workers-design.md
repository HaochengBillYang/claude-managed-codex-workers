# Codex worker visualizer — design

Goal: see Codex (GPT-6.2-Sol) workers live inside Claude Code, as a workflow of workers, like subagents/shells.

Two parts joined by a file contract:
1. **Wrapper** `~/.claude/skills/codex/scripts/codex-run.sh` writes a run record per worker and streams Codex JSON events to a file.
2. **Mod** `codex-workers` (Claude Code plugin) polls those files and draws a pane + a band above the prompt.

Claude launches workers with the Bash tool `run_in_background: true`, so each also appears natively as a background shell task.

## Contract A: run records

Directory: `$CODEX_RUNS_DIR`, default `~/.claude/codex-runs/`.
One file per run: `<id>.json`, where `id` = `YYYYMMDD-HHMMSS-<pid>`. It is written atomically (write `<id>.json.tmp`, then `mv`).

```json
{
  "id": "20261121-193012-4242",
  "name": "impl",                      // brief basename minus .md
  "batch": "rate-limiter smoke",       // $CODEX_BATCH, else "adhoc"
  "brief": "/abs/path/.codex-briefs/impl.md",
  "workdir": "/abs/path/repo",
  "effort": "low",                     // low | medium
  "sandbox": "workspace-write",        // read-only | workspace-write
  "pid": 4242,                         // pid of the codex process (or the wrapper while codex starts)
  "status": "running",                 // running | done | failed | killed
  "exit_code": null,                   // int once finished
  "started_at": 1795300212,            // epoch seconds
  "ended_at": null,                    // epoch seconds once finished
  "events": "/abs/path/.codex-briefs/impl.md.events.jsonl",
  "result": "/abs/path/.codex-briefs/impl.md.result",
  "log": "/abs/path/.codex-briefs/impl.md.log"
}
```
- `done` = exit 0, `failed` = nonzero exit, `killed` = wrapper got INT/TERM/HUP.
- The wrapper keeps the newest 50 records and deletes older `*.json`.

## Contract B: Codex event stream (`codex exec --json`, JSONL, one object per line)

Observed types:
- `{"type":"thread.started","thread_id":"…"}`
- `{"type":"turn.started"}`
- `{"type":"turn.completed","usage":{"input_tokens":…,"output_tokens":…}}`
- `{"type":"item.started"|"item.completed","item":{"id":"item_1","type":"command_execution","command":"/bin/zsh -lc ls","aggregated_output":"…","exit_code":null|0,"status":"in_progress"|"completed"}}`
- `{"type":"item.completed","item":{"type":"agent_message","text":"…"}}`

Other item types may appear (`reasoning`, `file_change` with `changes:[{path,kind}]`, `mcp_tool_call`, `web_search`, `todo_list`, `error`). Handle unknown types generically.

## Contract C: usage

`~/.claude/skills/codex/scripts/codex-usage.sh` prints:
```
Codex usage (snapshot N min old)
  5-hour window: 9% used, resets Sat Nov 21 23:10
  Weekly window: 16% used (60% of week elapsed), resets Tue Nov 24 14:49
STATUS=OK            (or THROTTLE REASON=… / BLOCKED UNTIL=<epoch> REASON=… / UNKNOWN)
```

## Mod UX

- **Pane** "Codex workers" (id `codex-workers`), a workflow view:
  ```
  ▸ rate-limiter smoke                    2 workers · 1 running
    ⠋ impl    low · ws   01:23   $ ruby -Ilib -e '…'
    ✓ tests   low · ws   00:58   Added 21 black-box tests…
  ▸ adhoc                                  1 worker · done
    ✗ gui     low · ws   00:12   exit 1
  ─────────────────────────────────────────────
  5h  ██░░░░░░░░  9%  resets 23:10   wk ██░░░░░░░░ 16%  resets Tue 14:49   OK
  ```
  - Groups: by `batch`, newest batch first. Workers in start order.
  - Shows runs that are running, or that ended within the last 30 min. If none, show the latest batch.
  - Glyphs: spinner for running, ✓ for done, ✗ for failed, ⊘ for killed, ? for lost (status running but pid dead).
  - Elapsed: mm:ss, or h:mm:ss. Live for running, frozen at `ended_at`.
  - Activity, from the tail of the events file, using the latest meaningful event:
    - `command_execution`: `$ <command>`, with the `/bin/zsh -lc ` prefix and surrounding quotes stripped.
    - `agent_message`: the first line of the text.
    - `file_change`: `edit <paths>`.
    - `reasoning`: `thinking…`.
    - otherwise: the item type.
    - Truncate to the width. When finished, show the first line of the `result` file if it exists, else `exit N`.
  - Usage footer from Contract C, with the THROTTLE/BLOCKED status colored.
- **Band above prompt**, shown while any run is running or ended within 60 s: `Codex ⠋ 2 running · 1 done │ 5h 9% · wk 16% │ /codex-workers`.
- **Command** `/codex-workers`: toggles the pane.
- **Auto-open:** the pane opens automatically when a run starts that the mod hasn't seen before.
- **Polling:**
  - `$.clock.every(1000)`: list the dir and read the records.
  - Tail events only for running runs: read at most the last 64 KiB by byte range, and drop a partial first line.
  - Liveness check every 5 s for running runs: `kill -0 <pid>` via `$.process.run`.
  - Usage via `$.process.run` every 30 s and immediately after any run finishes.
  - Never throw out of the timer, and tolerate missing or partial files.
- **State:** `$.state` atoms declared in `types/index.d.ts` (runs view-model, usage, seen ids, pane open).

## v0.2 changes (2026-11-21)

### Band is always visible
- The band above the prompt renders at all times (not only while workers run), unless `e.props.hasSurvey`.
- Layout, widest form:
  `Claude 5h 23% · wk 41% · ctx 38% │ Codex idle · 5h 17% · wk 17% │ /codex-workers`
  - While workers are current (running, or ended < 60 s ago), `idle` is replaced by the existing worker summary: `⠋ 2 running · 1 done`.
  - Missing figures show `—`. If Claude has no rate-limit windows (API key, not subscription), show only `ctx`.
- Narrowing order, applied until it fits `bodyColumns`:
  1. drop ` · ctx N%`;
  2. drop the `/codex-workers` hint;
  3. compact form `C 23%/41% │ X idle 17%/17%`;
  4. truncate.
- Color each percentage: yellow ≥ 70, red ≥ 90 (Codex `THROTTLE`/`BLOCKED` status also colors the `Codex` label yellow/red). Use separate `<Text>` segments inside a row `<Box>`.

### Claude usage source
- `$.session.usage()` (free) → `{ context: { percent? }, rateLimits: [{ kind: 'five_hour'|'seven_day'|…, percentUsed, resetsAt? (ISO) }], cost?: { … } }`. Read once at `session.start`, and on every `session.measure` event (observe, then `return next(e)`). Also refresh every 30 s on the existing timer as a fallback.
- Store it in a new `$.state` atom `claudeUsage` declared in `types/index.d.ts`: `{ fiveHour: { percent, resetsAt } | null, weekly: … | null, contextPercent: number | null, costUsd: number | null }`. Check the real `SessionCost` type for the cost field name.

### Pane footer
- Two usage rows under the rule:
  `Claude  5h ██░░░░░░░░ 23%  resets 23:10   wk ████░░░░░░ 41%  resets Tue 14:49   ctx 38%`
  `Codex   5h ██░░░░░░░░ 17%  resets 23:10   wk ██░░░░░░░░ 17%  resets Tue 14:49   OK`
- Claude reset times come from ISO timestamps. Format them in local time: `HH:MM` when within 24 h, else `Ddd HH:MM`. Use the same bar and colour rules as the band. If the pane is narrow, stack the windows vertically as it does today.

### Version
- `plugin.json` version `0.2.0`.

## v0.2.3 (banked resets)

Contract C can include a `Banked resets:` line with a count and optional expiry.
The status line can include `RESETS=N` and `ADVICE=` before `REASON=`. The
banked line takes precedence for the count. The band keeps the count as it
narrows, and the pane shows the count, expiry when available, and redemption
advice. Advice highlights the reset indicator in yellow.

## v0.2.4 (footer grid)

The pane footer uses fixed columns: an 8-character label, then window cells of fixed width (bar, percent padded to 4, reset text padded to 16). Missing values render as same-width placeholders, so the Claude and Codex rows align. Banked resets always get their own indented line, and on a narrow pane the advice moves to a further line instead of being clipped. Claude has no banked-reset credits: its usage data exposes only window reset times.

## v0.2.5 (drift notice)

The plugin checks the installed version every 60 seconds on its existing poll.
When a newer version is installed, the band and pane show a yellow reload
notice that stays visible until `/reload-plugins`.

## v0.2.6 (task queue)

### Contract D: queue
Directory `$CODEX_QUEUE_DIR`, default `~/.claude/codex-queue/`. One file per task, `<id>.json`, where `id` = `YYYYMMDD-HHMMSS-<rand4>`. Written atomically (tmp + mv).
```json
{ "id": "...", "name": "impl", "batch": "adhoc", "brief": "/abs/brief.md", "workdir": "/abs/dir",
  "effort": "low|medium|high", "sandbox": "read-only|workspace-write", "model": null,
  "priority": 0, "created_at": 1795300212, "status": "queued|launched", "launched_at": null, "run_log": null }
```
- `skills/codex/scripts/codex-queue.sh add <effort> <sandbox> <workdir> <brief> [--batch NAME] [--priority N] [--model M]`: validates that the brief exists and the workdir is a directory, then writes a `queued` entry and prints its id.
- `codex-queue.sh list [--json]`: queued entries, highest priority first, then oldest.
- `codex-queue.sh drain [--max N] [--dry-run]`: the only launcher. Runs `codex-usage.sh` and reads its STATUS:
  - `BLOCKED` or `UNKNOWN`: launch nothing.
  - `THROTTLE`: launch at most 1, and only `low`-effort entries.
  - `OK`: launch until running workers reach N (default 4).
  - Running workers are run records with `status=running` whose pid is alive.
  - Each launch runs `codex-run.sh` in the background with `CODEX_BATCH` (and `CODEX_MODEL` if set), nohup, output to `<brief>.queue.out`. The entry becomes `launched`, with `launched_at` and `run_log`.
  - Prints one line per launched id, then `DRAINED=<n> QUEUED=<remaining> STATUS=<status>`.
- `codex-queue.sh remove <id>`, and `prune` (deletes `launched` entries older than 7 days).
- Only Claude runs `drain`. The plugin never launches anything.

### Plugin
- Reads the queue dir on the existing poll. Counts `queued` entries.
- Band: Codex segment shows ` · ⧗N` when N > 0 (dropped before ↺ when narrowing). Pane: a `⧗N queued` line under the banked-resets line.
- Notifications (`$.ui.toast`), once per transition, kept in state:
  1. Codex status goes from `BLOCKED` to `OK` or `THROTTLE` while N > 0: "Codex limit reset: N queued task(s) ready, ask Claude to drain the queue".
  2. `ADVICE=` first appears or changes: "Codex: <advice in words> (↺K banked)".

## v0.2.7 (squeeze and fallback)

- `codex-usage.sh` gains `STATUS=SQUEEZE` when the 5h window is 90–97% used (`CODEX_SQUEEZE_MAX`, default 97) and weekly is below 95%. BLOCKED starts at 97%, or at 90%+ when Codex itself reports `rate_limit_reached_type`.
- `codex-queue.sh drain` under SQUEEZE: one worker at a time, only `low` effort entries with `priority < 0` (backlog). New `failed [--json]` (launched entries whose latest run failed, with the failure reason) and `requeue <id>`.
- `codex-run.sh` records `failure: "rate_limit" | "error"` (or null) in run records.
- Plugin: SQUEEZE parses and shows in yellow, and BLOCKED→SQUEEZE counts as runnable for the queue notification.

## Run watchdog (2026-11-25)

- `codex-run.sh` stops a worker whose event stream has been silent for `CODEX_IDLE_TIMEOUT` seconds (default 1200) and records `failure: "stalled"`. This happened after the Mac slept mid-run: hung workers held the THROTTLE slot for hours.
- Limit detection reads only Codex's stderr and its `error`/`turn.failed` events, never item output. A worker reading text that mentions "quota" was mislabelled `rate_limit`.
- `tests/test_codex_run.sh` covers both with stub binaries.

## Gemini lane (2026-12-01)

A second worker engine next to Codex: Google's Antigravity CLI `agy` (Gemini 4 Hydrogen), signed in once interactively. It uses the same run-record (Contract A), queue (Contract D) and pane, so the owner sees one workflow view.

### Contract E: Gemini runner and usage
- `skills/codex/scripts/gemini-run.sh <low|medium|high|xhigh> <read-only|workspace-write> <workdir> <brief-file>` has the same CLI shape and outputs as `codex-run.sh`:
  - Binary: `$AGY_BIN`, else `~/.local/bin/agy`, else `agy` on PATH. Model: `gemini-4-hydrogen-<effort>` (`$GEMINI_MODEL` overrides).
  - Runs in `<workdir>`: `agy --print "$(cat brief)" --model M --sandbox --settings '{"permissions":{"allow":["command(*)"]}}' --output-format stream-json --print-timeout 0`. Headless agy auto-denies every shell command that isn't allowed (verified 2026-12-01), so the per-run allow rule (never saved) is required. `--sandbox` blocks writes outside the workdir at the OS level (verified: "Operation not permitted").
  - `workspace-write` adds `--mode accept-edits` (file-edit tools auto-approved). `read-only` omits it: file-edit tools are denied, but shell commands could still write inside the workdir, which is weaker than Codex read-only. Use it for reports, not for untrusted workdirs.
  - Outputs: `<brief>.events.jsonl` (stdout), `<brief>.log` (stderr), `<brief>.result` = the final `result.response`. The run record matches Contract A, plus `"engine": "gemini"` and `"model"`. Codex records get `"engine": "codex"` (absent means codex).
  - Status: done when exit 0, `result.status == "SUCCESS"` and `result.denied_actions` is empty or absent. A SUCCESS with denied actions is a failure `denied` (verified: agy reports SUCCESS with an empty response when it was refused). Otherwise failed, with `failure` = `rate_limit` (limit or quota text in stderr or the result, or status ERROR with a quota message), `stalled` (same watchdog as codex-run: events silent for `CODEX_IDLE_TIMEOUT`), or `error`.
  - Same signal handling, atomic record writes and pruning rules as codex-run.sh (shared RUNS_DIR).
- `skills/codex/scripts/gemini-usage.sh`: runs `agy --print "/usage" --output-format json` (it answers instantly) and prints in the same format as `codex-usage.sh`:
  ```
  Gemini usage (live)
    5-hour window: N% used, resets <Ddd Mon DD HH:MM>
    Weekly window: N% used (E% of week elapsed), resets <…>
  STATUS=OK|THROTTLE|SQUEEZE|BLOCKED|UNKNOWN [UNTIL=epoch] [REASON=…]
  ```
  - used = round(100 × (1 − remaining_fraction)) per bucket (`window` "5h" / "weekly"), with the same thresholds as Codex (THROTTLE ≥70 or weekly ahead of pace by more than 15; SQUEEZE 90–96; BLOCKED ≥97 or weekly ≥95). No banked resets.
  - Any failure (not signed in, no answer, malformed JSON) prints `STATUS=UNKNOWN REASON=…`. Fail closed.

### Routing (queue)
- Queue entries get an optional `"engine": "codex" | "gemini" | "auto"` (`add --engine`, default `codex`).
- `drain` evaluates both budgets. An entry runs on its engine if that engine's budget allows it. An `auto` entry runs on Codex when Codex allows it, else on Gemini when Gemini allows it. Each engine has its own running-slot count (default max 4 each).

## Handoff on limit (2026-12-01)

Owner: "worker会在用超了的时候直接死掉 浪费之前的token … handoff给Claude或者gemini worker（gemini优先）… 同理Gemini也是". Approved design: **reactive continuation**. A running session cannot be moved between engines, but everything a worker already wrote stays in its workdir. When a worker stops because its engine hit the usage limit, a **continuation worker** on another engine picks up from the current workdir state.

### Trigger
- A run record finishes with `failure == "rate_limit"` (Codex or Gemini). Stalls, denials and plain errors don't trigger it; they keep their current handling (watchdog, retry, review).
- New work already stops starting near the limit (SQUEEZE from 90%). Running workers aren't stopped early: a worker at 95% often still finishes.

### Continuation brief (`skills/codex/scripts/handoff-brief.sh <run-record>`)
Prints a brief to stdout, built only from local files:
1. A header: `# Continuation` saying that the previous worker (engine, model) stopped at its usage limit after N minutes, and that the task must continue from the CURRENT state of the workdir without redoing finished parts.
2. The original brief, verbatim, under `# Original task`.
3. `# Progress so far`, compiled from the events file:
   - Codex: the last 8 `agent_message` texts (first 300 chars each) and the last 15 `command_execution` commands.
   - Gemini: the last 8 `agent_response` texts (concatenated `text_delta`s per step) and the last 15 tool steps (`tool_name` plus a short form of the parameters).
4. `# Workdir state`: if the workdir is a git repo, `git status --short` and `git diff --stat` (capped at 60 lines). Otherwise a listing of files modified after `started_at` (capped).
5. A closing instruction: verify what exists, finish the remaining acceptance criteria, report as the original brief asks, and say which parts were inherited.

### Who takes over (`codex-queue.sh handoff [--dry-run]`)
- It scans run records with `failure == "rate_limit"` that aren't yet handed off (marker: the queue entry or record gains `handed_off_to`).
- Each one gets a NEW queue entry: brief = `<orig>.cont.md` (the continuation brief), same workdir, sandbox and effort, batch `<batch> ↪`, priority unchanged, `continues` = original run id.
- Engine choice: from Codex, prefer `gemini` if Gemini's budget allows, else stay queued for Codex (it runs after the reset). From Gemini, prefer `codex` if allowed, else wait. The engine is set explicitly on the entry (not auto).
- **Claude fallback** (not automatic, since only a Claude session can spawn subagents): `handoff` prints `CLAUDE_CANDIDATES=<ids>` for continuations that neither engine can take now. Claude may run them as subagents under `claude-fallback-budget.sh` (10-point pool) when the work is wanted sooner.
- `drain` calls `handoff` first, so continuations are created and started by the normal budget-gated drain. `HANDOFF_BRIEF_CMD` (default sibling handoff-brief.sh) is overridable for tests.
- Each original run is handed off at most once. A continuation that fails on its limit again is not chained further; it stays for review.

### Pane
Continuation rows show `↪` before the name, and their batch is the original batch with ` ↪`, so they sit visually next to the original.

### Tests (stubs only)
Brief building for Codex and Gemini events, in git and non-git workdirs, with caps. Engine choice matrix (Codex → Gemini OK / Gemini BLOCKED; Gemini → Codex OK / BLOCKED). The once-only marker. No chaining. Drain creates and launches the continuation. Non-limit failures aren't handed off. Live (after landing): a stub limit-failure record with real workdir edits → the continuation brief contains the diff and the last messages.

Note (PM review): when several workers share one workdir, the "Workdir state" section also shows the other workers' changes. The continuation is told to verify what exists before continuing.
