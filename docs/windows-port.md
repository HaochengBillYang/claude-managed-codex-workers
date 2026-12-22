# Windows port: scope

Branch: `windows`. Goal: the same Claude ⇄ Codex setup (see `setup.md`) works on Windows 10/11, and macOS keeps working unchanged. Merge to `main` by pull request. The project manager (Claude) reviews before merge.

## Approach (decided)
- **Keep the bash scripts and make them portable. Don't rewrite them in PowerShell.** Claude Code on Windows already needs Git for Windows, and its Bash tool runs in Git Bash. One set of scripts then serves both platforms.
- New dependency on Windows: `jq` (`winget install jqlang.jq`).
- Add an `install.ps1` that does the same as `install.sh`. A bash `install.sh` run from Git Bash is also acceptable if it handles Windows paths.

## Work items
1. **`skills/codex/scripts/codex-usage.sh`**: replace BSD-only commands with portable ones (detect via `date --version`):
   - `stat -f %m` → `stat -c %Y` on GNU;
   - `date -r <epoch>` → `date -d @<epoch>`;
   - `date -j -f … +%s` → `date -d … +%s`.
2. **`skills/codex/scripts/codex-run.sh`**:
   - Find the Codex binary on Windows. Order: `CODEX_BIN`, then the Codex/ChatGPT desktop app's bundled CLI (find where it lives), then `codex` / `codex.exe` on PATH.
   - Check that `$!` and `wait` capture the child process and its exit code under Git Bash.
   - Run records must still be valid JSON with absolute paths. Pick one path style and document it; the plugin must be able to read it.
3. **`plugins/codex-workers`** (bump to `0.3.0`). Every host call goes through `$.process.run` / `$.fs`, with no shell:
   - Home dir: `/usr/bin/printenv HOME` doesn't exist on Windows. Detect the platform, fall back to `USERPROFILE`, and normalise the path separator.
   - Usage: Windows can't execute a `.sh` directly. Run `bash <codex-usage.sh>` (Git Bash's `bash.exe`) on Windows.
   - Liveness: `/bin/kill -0 <pid>` is mac-only. The pid in the run record is a Git Bash pid on Windows, so either check it via `bash -c 'kill -0 <pid>'`, or have the wrapper record the Windows PID and use `tasklist /FI "PID eq <pid>"`. Pick one and justify it.
   - Keep the existing mac behaviour. Add tests for the Windows branches (mock the platform and the process results).
4. **Computer use (GUI)**: document how to always-allow apps on Windows. The docs point to `[computer_use.windows] always_allowed_app_ids` in `%USERPROFILE%\.codex\config.toml`, but openai/codex#49484 says the desktop app writes a different shape. Verify which one headless `codex exec` actually honours, and record the result in `setup.md`.
5. **Docs**: add a Windows section to `README.md` (install) and `setup.md` (paths, quirks, verified GUI apps).

## Acceptance (on a real Windows machine)
- `install.ps1` (or `install.sh` in Git Bash) installs the skill, the permission rules and the plugin. Running it twice is safe.
- `codex-usage.sh` prints correct windows and reset times in local time.
- A two-worker batch (`CODEX_BATCH=… codex-run.sh low read-only …`, launched as background shells) shows live in the `codex-workers` pane, with the always-on row showing Claude and Codex usage. A killed worker shows ⊘, and a worker whose process disappears shows `?`.
- GUI smoke test: Codex computes 1234 × 56 in Calculator headlessly (expected 69,104).
- On macOS: `claude plugin test plugins/codex-workers` passes, `claude plugin validate .` passes, and a mac run still works.
- The PR description lists what was verified on Windows, with screenshots of the pane.

## Out of scope
- Linux (welcome later, but it isn't required).
- Changing the delegation policy, the effort/sandbox rules or the usage thresholds. Raise an issue instead.

## Sync with `main` (2026-12-02)
`origin/main` (b151b77) was merged into `windows` and the new core features were ported:
- `codex-run.sh` / `codex-usage.sh`: `main`'s logic (model flag, failure records, background resets refresh), plus the portable pieces of this branch (jq discovery, CRLF strip, GNU/BSD `date`/`stat` helpers).
- New core scripts run under Git Bash through `portable.sh`, the jq shim. `compute-usage.sh` gained a Windows branch for local CPU, RAM and CUDA.
- Plugin 0.3.1: `main`'s pane (compute footer, expandable logs) plus the Windows host calls (Git Bash argv, `kill -0` via Git Bash, `mv` via Git Bash, `USERPROFILE` home, `C:/` absolute paths). It has 45 plugin tests, including Windows ones.
- Codex-verify follow-ups: `codex-resets-refresh.sh` finds the Windows app's CLI under `%LOCALAPPDATA%` like `codex-run.sh`; `codex-run.sh` strips jq.exe's CR from PIDs before `kill -0` when pruning records; `codex-queue.sh` reports the Gemini lane UNKNOWN on Windows unless `GEMINI_USAGE_CMD` is set.
- Test fixes, all for Windows only: `test_codex_usage.sh` treats MINGW as GNU; `test_codex_queue.sh` expects native `C:/` paths; `test_install.sh` isolates `%LOCALAPPDATA%` so it finds its Codex stub.

## Gemini lane on Windows (done 2026-12-05)
- agy.exe 1.5.25 installs to `%LOCALAPPDATA%\agy\bin` (Antigravity installer) or under `%LOCALAPPDATA%\Microsoft\WinGet\Packages\Google.AntigravityCLI_*` (`winget install Google.AntigravityCLI`). Neither is visible to Git Bash by default; `gemini-run-once.sh`, `gemini-usage.sh` and `tests/e2e.sh` look in both, or use `AGY_BIN`.
- Usage comes from `agy usage --json` (fallback `/usage`). Some Google AI Pro tiers (Gemini 4 Hydrogen only) have **only a weekly window**; `gemini-usage.sh` then prints `5-hour window: none on this tier`.
- **Routing fix (client report: Gemini never picked):** `codex-queue.sh` read a missing 5h figure as 100% used, so `--engine auto` sent everything to Codex until Codex throttled, and on Windows the lane was also forced UNKNOWN (`gemini_lane_off`) unless `GEMINI_USAGE_CMD` was set. Both are gone: the lane is on by default, and a tier with no 5h window is compared by its weekly use. Tests: `test_codex_queue.sh` (weekly-only, CRLF usage output).
- **Token accounting fix (client report: can't tell how much Gemini uses):** account usage is a whole-percent share of the window, too coarse to see one run (a low-effort run moved it 1–2 points). Each Gemini run record now has `tokens` from agy's own counts (`input_tokens`, `output_tokens`, `thinking_tokens`, `cache_read_tokens`, `total_tokens`; the result event, or the sum of finished steps for a killed or stalled run). `gemini-run.sh` prints `tokens=N`, and the pane (0.3.2) shows it on finished rows. The pane also accepts `xhigh` effort, which it used to drop.
- Briefs over 20k chars go by file path (Windows command-line limit). The plugin polls `GEMINI_USAGE_SCRIPT` on Windows.
- `test_gemini_*.sh` run on Windows again. The test stub now answers `agy usage` too (it used to hang the watchdog test for 30 s and overwrite the argument checks). The symlinked-workdir case is skipped where `ln -s` makes a copy (Git Bash without Windows symlinks).
- **Pulling `windows` onto a `main` checkout:** `main` has no `.gitattributes`, so with `core.autocrlf=true` the `.sh` files that `main` and `windows` share stay CRLF after `git checkout windows`, and Git Bash rejects them. Use a fresh clone, or, with nothing uncommitted, `git rm -q --cached -r . && git reset -q --hard`.

## Sync with `main` (2026-12-21)
`origin/main` (d1aa719) was merged into `windows`. What needed Windows work:
- **Shared usage cache** (`usage-cache.sh`, `gemini-usage.sh`): `main`'s cache, lock and time limit now wrap this branch's free `agy usage --json` call (with the `/usage` fallback). The cache accepts a tier with only a weekly window. There is no fallback call after a timeout or a failed sign-in. With no cache yet, a check waits up to 10 s for `agy.exe` (4 s elsewhere), or `codex-queue.sh` would see UNKNOWN and skip Gemini. A rename onto a cache file is retried briefly, because Windows refuses it while `jq.exe` has the file open.
- **No login tabs** (`no-browser/`): `main` blocks macOS `open`; `agy.exe` uses `rundll32 url.dll,FileProtocolHandler` instead, so `rundll32.bat` blocks that, and ends `agy.exe` at once on a Google login URL. Checked with a stand-in `agy.exe`, not with a real signed-out agy.
- **Line endings:** `no-browser/open` has no `.sh` extension, so `.gitattributes` names it; otherwise a Windows checkout gives it CRLF.
- **Colab runners:** the watchdogs work as written under Git Bash. Fixed around them: `/content/...` arguments are no longer rewritten to `C:/Program Files/Git/content/...`, jq output has no CR, and the live-log relay strips CR so the markers match. `test_colab_*.sh` now run on Windows.
- Plugin 0.3.3.

## Backlog: Colab / Kaggle lanes (set up later)
They are optional, and the Codex lane does not need them.
- **Colab** (`colab-llm.sh`, `colab-gpu.sh`, `colab-common.sh`, `colab-usage.py`): the runners pass their stub tests on Windows (2026-12-21), but have never run against the real Colab CLI here. That needs a `colab_cli` Python environment and Google sign-in. Check the Python path (`COLAB_PYTHON`) and its quoting under Git Bash.
- **Kaggle** (`kaggle-*.sh`): needs the `kaggle` CLI and a token (`KAGGLE_TOKEN_CMD`). Check its `date`/`stat` use and its CRLF output, then un-skip `test_kaggle_*.sh`.
- Until then, `tests/review.sh` prints `SKIP … (Windows backlog)` for the two Kaggle suites. CI (ubuntu and macOS) still runs them.
- Known from `main`, not Windows-specific: `codex-usage.sh` lists session files with word splitting, so a `$HOME` containing spaces hides snapshots (STATUS=UNKNOWN). This machine's home path has no spaces; fix it upstream.
- Local-only issue: Ruby 3.4 with both minitest 5 and 6 plus `minitest-mock` fails `test/test_rate_limiter.rb` on load. That is the environment, not the port (see setup.md).
