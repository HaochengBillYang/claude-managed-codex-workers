import { expect, test } from 'claude-code/testing'
import type { Engine, Plugin } from 'claude-code/testing'
import type { On, SessionUsage } from 'claude-code'
import {
  LOG_LINES,
  activityFromEvents,
  activityFromLiveLog,
  applyLiveness,
  bandCounts,
  claudeUsageFile,
  clipRow,
  codexLogEntries,
  colabLogEntries,
  computeFooterRows,
  detectDrift,
  expandedLogRows,
  formatProgress,
  geminiLogEntries,
  isNewerVersion,
  kaggleLogEntries,
  logFromTail,
  meterSegment,
  pruneExpanded,
  sameValue,
  toggleId,
  usageFileState,
  planUsageFileWrite,
  extractClaudeUsage,
  formatClaudeReset,
  formatElapsed,
  formatTokens,
  groupWorkers,
  layoutBand,
  parseCompute,
  parseProgress,
  parseRun,
  parseUsage,
  percentColor,
  shortModel,
  workerRow,
  workerRowSegments,
  workerStatus,
} from './register'
import type { ComputeUsage, RunRecord, Worker } from '../types'

// The test engine resolves fixture paths against the host. On a Windows host "/Users/test/x" reaches the
// fs hooks as "C:\\Users\\test\\x", so give fs hooks POSIX paths again. No-op on macOS/Linux hosts.
const posixPath = (path: string) => path.replace(/\\/g, '/').replace(/^[A-Za-z]:(?=\/)/, '')
function posixFsHooks<T extends (...args: any[]) => any>(on: T): T {
  return ((name: string, handler: (...args: any[]) => any) => on(name, (ctx: unknown, e: any) =>
    handler(ctx, name.startsWith('fs.') && e && typeof e.path === 'string' ? { ...e, path: posixPath(e.path) } : e))) as unknown as T
}

const RUN: RunRecord = {
  id: '20261121-193012-4242',
  name: 'impl',
  batch: 'rate-limiter smoke',
  effort: 'low',
  sandbox: 'workspace-write',
  pid: 4242,
  status: 'running',
  exit_code: null,
  started_at: 4200,
  ended_at: null,
  events: '/fixtures/impl.md.events.jsonl',
  result: '/fixtures/impl.md.result',
}

const CLAUDE_USAGE: SessionUsage = {
  startedAt: 4200000,
  context: { window: 200000, percent: 38 },
  rateLimits: [{ kind: 'five_hour', percentUsed: 23 }, { kind: 'seven_day', percentUsed: 41 }],
}

function worker(record: Partial<RunRecord>, lostAt: number | null = null): Worker {
  return { record: { ...RUN, ...record }, activity: '', lostAt, resultLine: '' }
}

function event(item: object, type = 'item.completed'): string {
  return JSON.stringify({ type, item })
}

test('a tail uses the latest meaningful item through partial and lifecycle lines', () => {
  const tail = [
    'tail of an earlier line}',
    event({ type: 'reasoning' }),
    event({ type: 'command_execution', command: "/bin/zsh -lc 'ruby -Ilib -e test'" }, 'item.started'),
    '{"type":"turn.completed","usage":{"input_tokens":12,"output_tokens":2}}',
    event({ type: 'agent_message', text: '' }),
    '{"type":"item.comp',
  ].join('\n')
  expect(activityFromEvents(tail, true)).toBe('$ ruby -Ilib -e test')
  expect(activityFromEvents(event({ type: 'reasoning' }), true)).toBe(undefined)
})

test('activity formats messages, edits, reasoning and arbitrary item types', () => {
  expect(activityFromEvents(event({ type: 'agent_message', text: 'Added tests\r\nSecond line' }))).toBe('Added tests')
  expect(activityFromEvents(event({
    type: 'file_change',
    changes: [{ path: 'lib/a.rb', kind: 'update' }, { path: 'test/a.rb', kind: 'add' }],
  }))).toBe('edit lib/a.rb, test/a.rb')
  expect(activityFromEvents(event({ type: 'reasoning' }))).toBe('thinking…')
  expect(activityFromEvents(event({ type: 'mcp_tool_call' }, 'item.updated'))).toBe('mcp_tool_call')
  expect(activityFromEvents(event({ type: 'command_execution', command: "printf 'hello'" }))).toBe("$ printf 'hello'")
})

test('activity extracts Gemini tool and agent_response events and ignores result', () => {
  const tool = JSON.stringify({
    event: 'step_update',
    step_update: { step_type: 'tool', tool_name: 'read_file', tool_info: { parameters: { path: 'a.ts' } } },
  })
  const response = JSON.stringify({
    event: 'step_update',
    step_update: { step_type: 'agent_response', text_delta: 'Checked types\nMore details' },
  })
  const result = JSON.stringify({ event: 'result', result: { status: 'SUCCESS', response: 'Done' } })
  expect(activityFromEvents(tool)).toBe('tool read_file')
  expect(activityFromEvents(response)).toBe('Checked types')
  expect(activityFromEvents([tool, result].join('\n'))).toBe('tool read_file')
  expect(activityFromEvents(result)).toBe(undefined)
})

test('elapsed clocks pad mm:ss, add hours as needed and clamp negative differences', () => {
  expect(formatElapsed(100, 183.99)).toBe('01:23')
  expect(formatElapsed(100, 3699)).toBe('59:59')
  expect(formatElapsed(100, 3700)).toBe('1:00:00')
  expect(formatElapsed(100, 99)).toBe('00:00')
})

test('the pane filters on the 30-minute boundary and sorts batches and workers', () => {
  const old = worker({ name: 'old', started_at: 2900, ended_at: 3199, status: 'done' })
  const atBoundary = worker({ name: 'tests', started_at: 3100, ended_at: 3200, status: 'done' })
  const live = worker({ name: 'impl', started_at: 4400 })
  const newest = worker({ name: 'gui', batch: 'adhoc', started_at: 4600, ended_at: 4612, status: 'failed' })
  const groups = groupWorkers([live, old, newest, atBoundary], 5000)
  expect(groups.map(group => [group.batch, group.workers.map(item => item.record.name)])).toEqual([
    ['adhoc', ['gui']],
    ['rate-limiter smoke', ['tests', 'impl']],
  ])
})

test('when all runs are old, the pane shows all members of the latest batch', () => {
  const first = worker({ name: 'first', started_at: 100, ended_at: 110, status: 'done' })
  const second = worker({ name: 'second', started_at: 300, ended_at: 330, status: 'killed' })
  const other = worker({ batch: 'other', started_at: 200, ended_at: 210, status: 'failed' })
  const groups = groupWorkers([other, second, first], 5000)
  expect(groups.map(group => [group.batch, group.workers.map(item => item.record.name)])).toEqual([
    ['rate-limiter smoke', ['first', 'second']],
  ])
  expect(groupWorkers([], 5000)).toEqual([])
})

test('the band counts running workers and outcomes less than 60 seconds old', () => {
  const done = worker({ status: 'done', ended_at: 4941 })
  const old = worker({ status: 'failed', ended_at: 4940 })
  const killed = worker({ status: 'killed', ended_at: 4999 })
  const lost = worker({}, 4998)
  expect(bandCounts([worker({}), done, old, killed, lost], 5000)).toEqual({
    running: 1, done: 1, failed: 0, killed: 1, lost: 1,
  })
})

test('the band drops context, drops the hint, compacts and then truncates', () => {
  const claude = extractClaudeUsage(CLAUDE_USAGE)
  const codex = parseUsage('5-hour window: 17% used, resets 23:10\nWeekly window: 17% used, resets Tue 14:49\nSTATUS=OK')
  const layout = (columns: number) => layoutBand([], 5000, claude, codex, columns).map(segment => segment.text).join('')
  const wide = 'Claude 5h 23% · wk 41% · ctx 38% │ Codex idle · 5h 17% · wk 17% │ /codex-workers'
  const noContext = 'Claude 5h 23% · wk 41% │ Codex idle · 5h 17% · wk 17% │ /codex-workers'
  const noHint = 'Claude 5h 23% · wk 41% │ Codex idle · 5h 17% · wk 17%'
  const compact = 'C 23%/41% │ X idle 17%/17%'
  expect(layout(wide.length)).toBe(wide)
  expect(layout(wide.length - 1)).toBe(noContext)
  expect(layout(noContext.length - 1)).toBe(noHint)
  expect(layout(noHint.length - 1)).toBe(compact)
  expect(layout(compact.length)).toBe(compact)
  expect(layout(compact.length - 1)).toBe('C 23%/41% │ X idle 17%/1…')
  expect(layout(1)).toBe('…')
  expect(layout(0)).toBe('')

  const withResets = parseUsage('5-hour window: 17% used, resets 23:10\nWeekly window: 17% used, resets Tue 14:49\nSTATUS=OK RESETS=2 ADVICE=REDEEM_OPTIONAL')
  const resetLayout = (columns: number) => layoutBand([], 5000, claude, withResets, columns)
  const wideWithResets = wide.replace(' │ /codex-workers', ' · ↺2 │ /codex-workers')
  for (const [columns, expected] of [
    [wideWithResets.length, wideWithResets],
    [wide.length, noContext.replace(' │ /codex-workers', ' · ↺2 │ /codex-workers')],
    [noContext.length - 1, noHint + ' · ↺2'],
    [noHint.length - 1, compact + ' ↺2'],
    [compact.length, 'C 23%/41% │ X idle 17%… ↺2'],
  ] as const) {
    const row = resetLayout(columns)
    expect(row.map(segment => segment.text).join('')).toBe(expected)
    expect(row.find(segment => segment.text === '↺2')?.color).toBe('yellow')
  }
})

test('the band keeps worker summaries and displays missing figures', () => {
  const claude = extractClaudeUsage({ ...CLAUDE_USAGE, rateLimits: [CLAUDE_USAGE.rateLimits[0]!] })
  const codex = parseUsage('')
  const active = [worker({}), worker({}), worker({ status: 'done', ended_at: 4999 })]
  const text = (row: ReturnType<typeof layoutBand>) => row.map(segment => segment.text).join('')
  expect(text(layoutBand(active, 5000, claude, codex, 100)))
    .toBe('Claude 5h 23% · wk — · ctx 38% │ Codex ⠋ 2 running · 1 done · 5h — · wk — │ /codex-workers')
  expect(text(layoutBand(active, 5000, claude, codex, 40))).toBe('C 23%/— │ X ⠋ 2 running · 1 done —/—')
  const api = extractClaudeUsage({ ...CLAUDE_USAGE, rateLimits: [] })
  expect(text(layoutBand([], 5000, api, codex, 84)))
    .toBe('Claude ctx 38% │ Codex idle · 5h — · wk — │ /codex-workers')
  expect(text(layoutBand([], 5000, api, codex, 28))).toBe('C ctx 38% │ X idle —/—')
})

test('usage thresholds color every percentage and the Codex status label', () => {
  expect([null, 0, 69.9, 70, 89.9, 90, 100].map(percentColor))
    .toEqual([undefined, undefined, undefined, 'yellow', 'yellow', 'red', 'red'])
  const claude = extractClaudeUsage({
    ...CLAUDE_USAGE,
    context: { window: 200000, percent: 91 },
    rateLimits: [{ kind: 'five_hour', percentUsed: 70 }, { kind: 'seven_day', percentUsed: 69.9 }],
  })
  const codex = parseUsage('5-hour window: 90% used, resets 23:10\nWeekly window: 89% used, resets Tue 14:49\nSTATUS=THROTTLE')
  const colored = (row: ReturnType<typeof layoutBand>) => row.filter(segment => segment.color)
    .map(({ text, color }) => [text, color])
  expect(colored(layoutBand([], 5000, claude, codex, 100))).toEqual([
    ['70%', 'yellow'], ['91%', 'red'], ['Codex', 'yellow'], ['90%', 'red'], ['89%', 'yellow'],
  ])
  expect(colored(layoutBand([], 5000, claude, { ...codex, status: 'BLOCKED' }, 35))).toEqual([
    ['70%', 'yellow'], ['X', 'red'], ['90%', 'red'], ['89%', 'yellow'],
  ])
})

test('the band adds Gemini after Codex and drops it right after ctx before the hint', () => {
  const claude = extractClaudeUsage(CLAUDE_USAGE)
  const codex = parseUsage('5-hour window: 17% used, resets 23:10\nWeekly window: 17% used, resets Tue 14:49\nSTATUS=OK')
  const gemini = parseUsage([
    'Gemini usage (live)',
    '  5-hour window: 4% used, resets Wed Dec 02 06:49',
    '  Weekly window: 2% used (15% of week elapsed), resets Tue Dec 08 01:49',
    'STATUS=OK',
  ].join('\n'))
  expect(gemini.resets).toBe(null)
  expect(gemini.fiveHour).toEqual({ percent: 4, resets: 'Wed Dec 02 06:49' })
  expect(gemini.weekly).toEqual({ percent: 2, resets: 'Tue Dec 08 01:49' })

  const layout = (columns: number, g = gemini as typeof gemini | null) =>
    layoutBand([], 5000, claude, codex, columns, null, 0, g).map(segment => segment.text).join('')

  const wide = 'Claude 5h 23% · wk 41% · ctx 38% │ Codex idle · 5h 17% · wk 17% │ Gemini 5h 4% · wk 2% │ /codex-workers'
  const noCtx = 'Claude 5h 23% · wk 41% │ Codex idle · 5h 17% · wk 17% │ Gemini 5h 4% · wk 2% │ /codex-workers'
  const noGemini = 'Claude 5h 23% · wk 41% │ Codex idle · 5h 17% · wk 17% │ /codex-workers'
  const noHint = 'Claude 5h 23% · wk 41% │ Codex idle · 5h 17% · wk 17%'
  const compact = 'C 23%/41% │ X idle 17%/17%'

  expect(layout(160, gemini)).toBe(wide)
  expect(layout(wide.length, gemini)).toBe(wide)
  expect(layout(wide.length - 1, gemini)).toBe(noCtx)
  expect(layout(noCtx.length - 1, gemini)).toBe(noGemini)
  expect(layout(80, gemini)).toBe(noGemini)
  expect(layout(noGemini.length - 1, gemini)).toBe(noHint)
  expect(layout(noHint.length - 1, gemini)).toBe(compact)

  const warnGemini = parseUsage('5-hour window: 72% used, resets 06:49\nWeekly window: 91% used, resets Tue 01:49\nSTATUS=THROTTLE')
  const colored = layoutBand([], 5000, claude, codex, 160, null, 0, warnGemini)
    .filter(segment => segment.color)
    .map(({ text, color }) => [text, color])
  expect(colored).toEqual([['Gemini', 'yellow'], ['72%', 'yellow'], ['91%', 'red']])
})

test('the band counts codex and gemini workers per engine and defaults missing engine to codex', () => {
  const claude = extractClaudeUsage(CLAUDE_USAGE)
  const codex = parseUsage('5-hour window: 17% used, resets 23:10\nWeekly window: 17% used, resets Tue 14:49\nSTATUS=OK')
  const gemini = parseUsage('5-hour window: 16% used, resets 06:49\nWeekly window: 5% used, resets Tue 01:49\nSTATUS=OK')
  const text = (row: ReturnType<typeof layoutBand>) => row.map(segment => segment.text).join('')

  // 3 gemini running + 0 codex running at now = 5003 (spinner '⠸')
  const onlyGemini = [
    worker({ id: 'g1', engine: 'gemini' }),
    worker({ id: 'g2', engine: 'gemini' }),
    worker({ id: 'g3', engine: 'gemini' }),
  ]
  expect(text(layoutBand(onlyGemini, 5003, claude, codex, 160, null, 0, gemini)))
    .toBe('Claude 5h 23% · wk 41% · ctx 38% │ Codex idle · 5h 17% · wk 17% │ Gemini ⠸ 3 running · 5h 16% · wk 5% │ /codex-workers')
  expect(text(layoutBand(onlyGemini, 5003, claude, codex, 35, null, 0, gemini)))
    .toBe('C 23%/41% │ X idle 17%/17%')

  // Mixed codex (explicit + omitted engine) and gemini workers are counted separately.
  const mixed = [
    worker({ id: 'c1' }),
    worker({ id: 'c2', engine: 'codex', status: 'done', ended_at: 5001 }),
    worker({ id: 'g1', engine: 'gemini' }),
    worker({ id: 'g2', engine: 'gemini', status: 'failed', ended_at: 5002 }),
  ]
  expect(bandCounts(mixed, 5003, 'codex')).toEqual({ running: 1, done: 1, failed: 0, killed: 0, lost: 0 })
  expect(bandCounts(mixed, 5003, 'gemini')).toEqual({ running: 1, done: 0, failed: 1, killed: 0, lost: 0 })
  expect(text(layoutBand(mixed, 5003, claude, codex, 160, null, 0, gemini)))
    .toBe('Claude 5h 23% · wk 41% · ctx 38% │ Codex ⠸ 1 running · 1 done · 5h 17% · wk 17% │ Gemini ⠸ 1 running · 1 failed · 5h 16% · wk 5% │ /codex-workers')
})

test('Claude usage extracts the supported windows, context and USD cost', () => {
  const snapshot: SessionUsage = {
    ...CLAUDE_USAGE,
    rateLimits: [
      { kind: 'spend_limit', percentUsed: 102 },
      { kind: 'seven_day', percentUsed: 0, resetsAt: '2026-11-24T20:49:00Z' },
    ],
    cost: { usd: 1.25, hasUnknownPrice: true },
  }
  expect(extractClaudeUsage(snapshot)).toEqual({
    fiveHour: null, weekly: { percent: 0, resetsAt: '2026-11-24T20:49:00Z' }, contextPercent: 38, costUsd: 1.25,
  })
  expect(extractClaudeUsage(CLAUDE_USAGE)).toEqual({
    fiveHour: { percent: 23, resetsAt: null }, weekly: { percent: 41, resetsAt: null }, contextPercent: 38, costUsd: null,
  })
  expect(extractClaudeUsage({ context: { window: 200000 }, rateLimits: [] })).toEqual({
    fiveHour: null, weekly: null, contextPercent: null, costUsd: null,
  })
})

test('Claude resets use local time and add the weekday at 24 hours', () => {
  const reset = new Date(2026, 10, 24, 4, 9)
  const iso = reset.toISOString()
  const day = 24 * 60 * 60 * 1000
  expect(formatClaudeReset(iso, reset.getTime() - day + 1)).toBe('04:09')
  expect(formatClaudeReset(iso, reset.getTime() - day)).toBe('Tue 04:09')
  expect(formatClaudeReset(iso, reset.getTime() - 2 * day)).toBe('Tue 04:09')
  expect(formatClaudeReset('invalid', reset.getTime())).toBe('')
  expect(formatClaudeReset(null, reset.getTime())).toBe('')
})

test('usage reads percentages, reset labels and machine status details', () => {
  const windows = [
    'Codex usage (snapshot 2 min old)',
    '  5-hour window: 9% used, resets Sat Nov 21 23:10',
    '  Weekly window: 16% used (60% of week elapsed), resets Tue Nov 24 14:49',
  ].join('\n')
  expect(parseUsage(windows + '\nSTATUS=OK\n')).toEqual({
    fiveHour: { percent: 9, resets: 'Sat Nov 21 23:10' },
    weekly: { percent: 16, resets: 'Tue Nov 24 14:49' },
    resets: null,
    advice: null,
    status: 'OK',
    until: null,
    reason: null,
  })
  expect(parseUsage('STATUS=THROTTLE REASON=weekly ahead').status).toBe('THROTTLE')
  expect(parseUsage('STATUS=THROTTLE REASON=weekly ahead').reason).toBe('weekly ahead')
  expect(parseUsage('STATUS=BLOCKED UNTIL=1795300212 REASON=5h_limit')).toEqual({
    fiveHour: null, weekly: null, resets: null, advice: null,
    status: 'BLOCKED', until: 1795300212, reason: '5h_limit',
  })
  expect(parseUsage('No snapshot available\nSTATUS=UNKNOWN').status).toBe('UNKNOWN')
  expect(parseUsage('truncated output').status).toBe('UNKNOWN')
})

test('usage reads the SQUEEZE status', () => {
  const usage = parseUsage('5-hour window: 93% used, resets 20:27\nSTATUS=SQUEEZE UNTIL=1795573632 RESETS=2 ADVICE=REDEEM_OPTIONAL REASON=5h=93%')
  expect(usage.status).toBe('SQUEEZE')
  expect(usage.until).toBe(1795573632)
  expect(usage.advice).toBe('REDEEM_OPTIONAL')
})

test('usage reads banked resets, optional expiry and redemption advice', () => {
  const usage = parseUsage([
    '  Banked resets: 2 (expire Tue Dec 01) - restore 5h + weekly; user redeems via Codex Usage settings or /usage',
    'STATUS=BLOCKED UNTIL=1795300212 RESETS=3 ADVICE=REDEEM_BEFORE_EXPIRY REASON=5h limit',
  ].join('\n'))
  expect(usage.resets).toEqual({ count: 2, expires: 'Tue Dec 01' })
  expect(usage.advice).toBe('REDEEM_BEFORE_EXPIRY')
  expect(usage.until).toBe(1795300212)
  expect(usage.reason).toBe('5h limit')
  expect(parseUsage('  Banked resets: 1 - restore 5h + weekly\nSTATUS=OK').resets)
    .toEqual({ count: 1, expires: null })
  expect(parseUsage('STATUS=OK RESETS=3').resets).toEqual({ count: 3, expires: null })
  expect(parseUsage('STATUS=OK RESETS=0').resets).toBe(null)
  const reasonOnly = parseUsage('STATUS=OK REASON=mentions RESETS=3 ADVICE=REDEEM_OPTIONAL')
  expect(reasonOnly.resets).toBe(null)
  expect(reasonOnly.advice).toBe(null)
})

test('a dead running pid becomes lost until a live check or a final record supersedes it', () => {
  const lostAt = applyLiveness(RUN, null, false, 5000)
  expect(lostAt).toBe(5000)
  expect(workerStatus(worker({}, lostAt))).toBe('lost')
  expect(applyLiveness(RUN, lostAt, undefined, 5001)).toBe(5000)
  expect(applyLiveness(RUN, lostAt, false, 5005)).toBe(5000)
  expect(applyLiveness(RUN, lostAt, true, 5010)).toBe(null)
  const finished = { ...RUN, status: 'done', ended_at: 5011 } as const
  expect(applyLiveness(finished, lostAt, false, 5012)).toBe(null)
  expect(workerStatus(worker(finished, lostAt))).toBe('done')
})

test('run records reject partial data, mismatched ids and unsafe pids', () => {
  expect(parseRun(JSON.stringify(RUN), RUN.id)).toEqual(RUN)
  expect(parseRun('{"id":', RUN.id)).toBe(undefined)
  expect(parseRun(JSON.stringify(RUN), '20261121-193012-1111')).toBe(undefined)
  expect(parseRun(JSON.stringify({ ...RUN, pid: -1 }), RUN.id)).toBe(undefined)
})

test('high-effort records show their model compactly; records without a model still load', () => {
  const high = parseRun(JSON.stringify({ ...RUN, effort: 'high', model: 'gpt-6.2-astra' }), RUN.id)
  expect(high).toEqual({ ...RUN, effort: 'high', model: 'gpt-6.2-astra' })
  const highRow = workerRow({ record: high!, activity: 'drafting', lostAt: null, resultLine: '' }, 4260, 120, 8)
  expect(highRow).toMatch(/impl\s+high · astra · ws\s+01:00\s+drafting/)

  // RUN predates codex-run.sh recording the model: it has no model key at all.
  const old = parseRun(JSON.stringify(RUN), RUN.id)
  expect(old).toEqual(RUN)
  expect(old && 'model' in old).toBe(false)
  const oldRow = workerRow({ record: old!, activity: '', lostAt: null, resultLine: '' }, 4260, 120, 8)
  expect(oldRow).toMatch(/impl\s+low · ws\s+01:00/)
  expect(oldRow).not.toMatch(/·\s*·/)

  expect(shortModel('gpt-6.2-sol')).toBe('sol')
  expect(shortModel('gpt-6.3-astra')).toBe('astra')
  expect(shortModel('gpt-6.2-')).toBe('gpt-6.2-')
  expect(shortModel('gemini-4-hydrogen-low')).toBe('hyd-low')
  expect(shortModel('gemini-4-hydrogen-medium')).toBe('hyd-medium')
  expect(shortModel('gemini-4-hydrogen-')).toBe('gemini-4-hydrogen-')
  expect(shortModel('o5-mini')).toBe('o5-mini')
  const gem = parseRun(JSON.stringify({ ...RUN, engine: 'gemini', model: 'gemini-4-hydrogen-low' }), RUN.id)
  expect(gem).toEqual({ ...RUN, engine: 'gemini', model: 'gemini-4-hydrogen-low' })
  const gemRow = workerRow({ record: gem!, activity: 'tool read_file', lostAt: null, resultLine: '' }, 4260, 120, 8)
  expect(gemRow).toMatch(/impl\s+low · hyd-low · ws\s+01:00\s+tool read_file/)
  expect(parseRun(JSON.stringify({ ...RUN, effort: 'max' }), RUN.id)).toBe(undefined)
  expect(parseRun(JSON.stringify({ ...RUN, model: 42 }), RUN.id)).toEqual(RUN)
})

test('Gemini xhigh runs parse and finished rows show the tokens the run used', () => {
  const xhigh = parseRun(JSON.stringify({ ...RUN, engine: 'gemini', effort: 'xhigh', model: 'gemini-4-hydrogen-xhigh' }), RUN.id)
  expect(xhigh?.effort).toBe('xhigh')
  const usage = { input_tokens: 13362, output_tokens: 261, thinking_tokens: 198, cache_read_tokens: 8992, total_tokens: 13623 }
  const done = parseRun(JSON.stringify({
    ...RUN, engine: 'gemini', model: 'gemini-4-hydrogen-low', status: 'done', exit_code: 0, ended_at: RUN.started_at + 80, tokens: usage,
  }), RUN.id)
  expect(done?.tokens).toBe(13623)
  const row = workerRow({ record: done!, activity: '', lostAt: null, resultLine: 'DONE' }, 4300, 120, 8)
  expect(row).toMatch(/impl\s+low · hyd-low · ws\s+01:20 · 13\.6k tok\s+DONE/)
  // Missing, null, malformed or negative usage leaves tokens out (older records, runs with no usage yet).
  for (const tokens of [undefined, null, {}, { total_tokens: '5' }, { total_tokens: -1 }, 42]) {
    expect(parseRun(JSON.stringify({ ...RUN, tokens }), RUN.id)).toEqual(RUN)
  }
  expect(formatTokens(950)).toBe('950 tok')
  expect(formatTokens(13623)).toBe('13.6k tok')
  expect(formatTokens(20000)).toBe('20k tok')
  expect(formatTokens(999_960)).toBe('1M tok')
  expect(formatTokens(1_250_000)).toBe('1.3M tok')
  const rows = expandedLogRows({ record: done!, activity: '', lostAt: null, resultLine: 'DONE' }, 4300, 120)
  expect(rows.map(r => r.map(s => s.text).join('')).join('\n')).toMatch(/done · 01:20 · 13\.6k tok · DONE/)
})

test('the Claude usage file plan needs both windows, skips unchanged values and refreshes on a heartbeat', () => {
  const reset5h = '2026-11-23T10:00:00.000Z'
  const resetWk = '2026-11-28T00:00:00.000Z'
  const usage = (fivePct: number) => extractClaudeUsage({
    context: { window: 200000, percent: 10 },
    rateLimits: [
      { kind: 'five_hour', percentUsed: fivePct, resetsAt: reset5h },
      { kind: 'seven_day', percentUsed: 30, resetsAt: resetWk },
    ],
  })
  const state = usageFileState('/home/u/.claude/claude-usage.json')
  // What writeClaudeUsageFile records after a successful mv.
  const written = (plan: ReturnType<typeof planUsageFileWrite>) => {
    state.lastKey = plan!.key
    state.lastWrite = plan!.now
    return JSON.parse(plan!.text)
  }

  const first = planUsageFileWrite(state, usage(12), 1000.7)
  expect(first?.tmp).toBe('/home/u/.claude/claude-usage.json.tmp')
  expect(first?.path).toBe('/home/u/.claude/claude-usage.json')
  expect(first?.text.endsWith('\n')).toBe(true)
  expect(written(first)).toEqual({
    five_hour_pct: 12, five_hour_resets_at: Date.parse(reset5h) / 1000,
    weekly_pct: 30, weekly_resets_at: Date.parse(resetWk) / 1000, updated_at: 1000,
  })

  expect(planUsageFileWrite(state, usage(12), 1100)).toBe(undefined)   // unchanged, inside the heartbeat
  expect(written(planUsageFileWrite(state, usage(13), 1100)).five_hour_pct).toBe(13)   // changed
  expect(planUsageFileWrite(state, usage(13), 1399)).toBe(undefined)
  expect(written(planUsageFileWrite(state, usage(13), 1400)).updated_at).toBe(1400)   // heartbeat due

  // Without a recorded success (a failed mv), the same values are planned again.
  expect(planUsageFileWrite(state, usage(14), 1401)).not.toBe(undefined)
  expect(planUsageFileWrite(state, usage(14), 1402)).not.toBe(undefined)

  // A partial reading (one window) is never written; unparseable resets become null.
  const partial = extractClaudeUsage({ context: { window: 1, percent: 1 }, rateLimits: [{ kind: 'five_hour', percentUsed: 99 }] })
  expect(planUsageFileWrite(state, partial, 2000)).toBe(undefined)
  expect(claudeUsageFile(extractClaudeUsage({
    context: { window: 1, percent: 1 },
    rateLimits: [{ kind: 'five_hour', percentUsed: 1, resetsAt: 'soon' }, { kind: 'seven_day', percentUsed: 2 }],
  }))).toEqual({ five_hour_pct: 1, five_hour_resets_at: null, weekly_pct: 2, weekly_resets_at: null })
})

test('plugin versions compare dotted numeric components', () => {
  expect(isNewerVersion('0.2.10', '0.2.9')).toBe(true)
  expect(isNewerVersion('0.2.9', '0.2.10')).toBe(false)
  expect(isNewerVersion('0.2.5', '0.2.5')).toBe(false)
  expect(isNewerVersion(undefined, '0.2.5')).toBe(false)
  expect(isNewerVersion('0.2.5', undefined)).toBe(false)
  expect(isNewerVersion('garbage', '0.2.5')).toBe(false)
  expect(isNewerVersion('0.2.5', '0.2.x')).toBe(false)
})

test('drift reads the installed registry and prefers the user scope', async () => {
  let registry: string | undefined
  let pathRead = ''
  const fs = {
    async read(path: string) {
      pathRead = path
      if (registry === undefined) throw new Error('File missing')
      return registry
    },
  }
  const check = () => detectDrift(fs.read, '/home/u', '0.2.9')
  expect(await check()).toBe(null)
  expect(pathRead).toBe('/home/u/.claude/plugins/installed_plugins.json')
  registry = '{'
  expect(await check()).toBe(null)
  registry = JSON.stringify({ plugins: { 'another-plugin@market': [{ version: '9.0.0' }] } })
  expect(await check()).toBe(null)
  const project = { scope: 'project', version: '0.2.11' }
  const user = { scope: 'user', version: '0.2.10' }
  registry = JSON.stringify({ plugins: { 'codex-workers@market': [project, user] } })
  expect(await check()).toEqual({ loaded: '0.2.9', installed: '0.2.10' })
  registry = JSON.stringify({ plugins: { 'codex-workers@market': [project, { ...user, version: 'bad' }] } })
  expect(await check()).toBe(null)
  registry = JSON.stringify({ plugins: { 'codex-workers@market': [project, { scope: 'local', version: '0.2.12' }] } })
  expect(await check()).toEqual({ loaded: '0.2.9', installed: '0.2.11' })
})

test('the live poll drives the terminal pane, band, auto-open and command toggle', async ($, rawOn) => {
  const on = posixFsHooks(rawOn)
  const pane = {
    plugin: 'codex-workers',
    component: 'Pane',
    requestId: 'codex-workers',
    surface: 'terminal',
    props: {
      title: 'Codex workers', bodyColumns: 120, isFocused: false, placement: 'dock',
      scroll: { offset: 0, bodyRows: 20 }, view: {},
    },
  } as const
  const band = {
    plugin: 'codex-workers',
    component: 'AbovePrompt',
    surface: 'terminal',
    props: {
      bodyColumns: 84, hasSurvey: false, isCollapsed: false, isWorking: false,
      maxRows: 4, scroll: { offset: 0, bodyRows: 4 }, view: {},
    },
  } as const
  let record = RUN
  let now = 5000
  let isOpen = false
  let opens = 0
  let usageCalls = 0
  let geminiUsageCalls = 0
  let geminiInstalled = false
  let computeCalls = 0
  let computeInstalled = false
  let computeStdout = ''
  let geminiStdout = [
    'Gemini usage (live)',
    '  5-hour window: 4% used, resets Wed Dec 02 06:49',
    '  Weekly window: 2% used (15% of week elapsed), resets Tue Dec 08 01:49',
    'STATUS=OK',
  ].join('\n')
  let claudeUsageCalls = 0
  let measured = 0
  let claudeSnapshot = CLAUDE_USAGE
  let pidChecks = 0
  let manifestReads = 0
  let registryReads = 0
  let queueReads = 0
  let queueExists = true
  let usageStatus: string | undefined
  const toasts: string[] = []
  const queueDir = '/Users/test/.claude/codex-queue'
  const queueFiles: Record<string, string> = {
    'first.json': '{"status":"queued"}',
    'second.json': '{"status":"queued"}',
    'third.json': '{"status":"queued"}',
    'launched.json': '{"status":"launched"}',
    'partial.json': '{"status":',
    'invalid.json': 'invalid',
    'pending.tmp': '{"status":"queued"}',
  }
  let installed = '0.2.4'
  const tailReads: { offset?: number; length?: number }[] = []
  const usageFileWrites: { path: string; text: string }[] = []
  const moves: string[][] = []
  let tick = () => {}
  let timerRegistered = () => {}
  let paneOpened = () => {}
  const firstTimer = new Promise<void>(resolve => { timerRegistered = resolve })
  const firstOpen = new Promise<void>(resolve => { paneOpened = resolve })
  on('command.register', () => ({ value: { command: 'codex-workers' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.usage', () => {
    claudeUsageCalls += 1
    return { value: claudeSnapshot }
  })
  on('session.measure', (_, e) => {
    measured += 1
    expect(e.context.percent).toBe(91)
    return { changed: e.changed }
  })
  on('clock.every', (_, e) => {
    expect(e.ms).toBe(1000)
    return new Promise<{ value: undefined }>(resolve => {
      tick = () => resolve({ value: undefined })
      timerRegistered()
    })
  })
  on('clock.now', () => ({ value: now * 1000 }))
  on('fs.list', (_, e) => {
    if (e.path === queueDir) {
      queueReads += 1
      if (!queueExists) throw new Error('Directory missing')
      return { value: Object.keys(queueFiles).map(name => ({
        name, kind: 'file' as const, size: 1, mtimeMs: 0, isLink: false,
      })) }
    }
    expect(e.path).toBe('/Users/test/.claude/codex-runs')
    return { value: [{ name: RUN.id + '.json', kind: 'file', size: 1, mtimeMs: 0, isLink: false }] }
  })
  on('fs.stat', (_, e) => {
    expect(e.path).toBe(RUN.events)
    return { value: { kind: 'file', size: 70000, mtimeMs: 0, isLink: false } }
  })
  on('fs.read', (_, e) => {
    if (e.path.startsWith(queueDir + '/')) {
      expect(e.path.endsWith('.json')).toBe(true)
      return { value: queueFiles[e.path.slice(queueDir.length + 1)] ?? '' }
    }
    if (e.path.endsWith('/.claude-plugin/plugin.json')) {
      manifestReads += 1
      return { value: JSON.stringify({ version: '0.2.4' }) }
    }
    if (e.path === '/Users/test/.claude/plugins/installed_plugins.json') {
      registryReads += 1
      return { value: JSON.stringify({ plugins: { 'codex-workers@market': [{ scope: 'user', version: installed }] } }) }
    }
    if (e.path === RUN.events) {
      tailReads.push({ offset: e.offset, length: e.length })
      return { value: 'partial\n' + event({ type: 'command_execution', command: '/bin/zsh -lc "ls"' }) + '\n' }
    }
    if (e.path === RUN.result) return { value: 'Added fixture tests\nFurther details' }
    expect(e.path.endsWith('/' + RUN.id + '.json')).toBe(true)
    return { value: JSON.stringify(record) }
  })
  on('fs.write', (_, e) => {
    usageFileWrites.push({ path: e.path, text: e.text })
    return { value: undefined }
  })
  on('process.run', (_, e) => {
    if (e.argv[0] === '/usr/bin/printenv') {
      return { value: { exitCode: 0, stdout: '/Users/test\n', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
    }
    if (e.argv[0] === '/bin/mv') {
      moves.push([...e.argv])
      return { value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
    }
    const isKill = e.argv[0] === '/bin/kill'
    if (isKill) {
      expect(e.argv.slice(1)).toEqual(['-0', '4242'])
      pidChecks += 1
    } else if (e.argv[0]?.endsWith('/gemini-usage.sh')) {
      geminiUsageCalls += 1
      if (!geminiInstalled) throw new Error('ENOENT: no such file')
      return { value: { exitCode: 0, stdout: geminiStdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
    } else if (e.argv[0]?.endsWith('/compute-usage.sh')) {
      computeCalls += 1
      expect(e.init?.timeoutMs).toBe(60_000)
      if (!computeInstalled) throw new Error('ENOENT: no such file')
      return { value: { exitCode: 0, stdout: computeStdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
    } else {
      expect(e.argv[0]?.endsWith('/codex-usage.sh')).toBe(true)
      usageCalls += 1
    }
    const stdout = isKill ? '' : [
      '5-hour window: 9% used, resets Sat Nov 21 23:10',
      'Weekly window: 16% used, resets Tue Nov 24 14:49',
      ...(usageStatus !== undefined ? [usageStatus] : record.status === 'running' ? [
        '  Banked resets: 2 (expire Tue Dec 01) - restore 5h + weekly',
        'STATUS=THROTTLE RESETS=2 ADVICE=REDEEM_BEFORE_EXPIRY REASON=weekly pace',
      ] : ['STATUS=OK RESETS=1']),
    ].join('\n')
    return { value: { exitCode: 0, stdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('ui.toast', (_, e) => {
    toasts.push(e.text)
    return { value: undefined }
  })
  on('ui.open', () => {
    isOpen = true
    opens += 1
    paneOpened()
    return { value: { isPlaced: true } }
  })
  on('ui.close', () => {
    isOpen = false
    return { value: undefined }
  })
  on('ui.panes', () => ({
    value: isOpen ? [{
      id: 'codex-workers', title: 'Codex workers', isShown: true, isFocused: false, isPlaced: true,
    }] : [],
  }))
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  expect(claudeUsageCalls).toBe(1)
  // The start-up reading has both windows, so it lands on disk via a temp file and mv.
  expect(usageFileWrites).toEqual([{
    path: '/Users/test/.claude/claude-usage.json.tmp',
    text: JSON.stringify({ five_hour_pct: 23, five_hour_resets_at: null, weekly_pct: 41, weekly_resets_at: null, updated_at: 5000 }) + '\n',
  }])
  expect(moves).toEqual([['/bin/mv', '-f', '/Users/test/.claude/claude-usage.json.tmp', '/Users/test/.claude/claude-usage.json']])
  const bandUi = await $.ui.mount(band)
  async function bandText() {
    return (await bandUi.findAll({ type: 'Text' })).map(item => item.text).join('')
  }
  expect(await bandText()).toBe('Claude 5h 23% · wk 41% · ctx 38% │ Codex idle · 5h — · wk — │ /codex-workers')
  await bandUi.redraw({ ...band.props, hasSurvey: true })
  expect(await bandUi.find({ type: 'Text', text: /Codex/ })).toBe(undefined)
  await bandUi.redraw(band.props)

  const measure = {
    context: { window: 200000, percent: 91 },
    rateLimits: [
      { kind: 'five_hour', percentUsed: 70, resetsAt: new Date((now + 600) * 1000).toISOString() },
      { kind: 'seven_day', percentUsed: 90, resetsAt: new Date((now + 2 * 86400) * 1000).toISOString() },
    ],
    cost: { usd: 1 },
    changed: ['context', 'rateLimits', 'cost'],
  } satisfies Parameters<typeof $.session.measure>[0]
  expect(await $.session.measure(measure)).toEqual({ changed: measure.changed })
  expect(measured).toBe(1)
  expect(claudeUsageCalls).toBe(1)
  await bandUi.redraw()
  expect(await bandText()).toBe('Claude 5h 70% · wk 90% · ctx 91% │ Codex idle · 5h — · wk — │ /codex-workers')
  expect((await bandUi.find({ type: 'Text', text: /^70%$/ }))?.props.color).toBe('yellow')
  expect((await bandUi.find({ type: 'Text', text: /^91%$/ }))?.props.color).toBe('red')

  await firstTimer
  tick()
  const paneUi = await $.ui.mount(pane)
  async function waitForRow(text: RegExp) {
    for (let attempt = 0; attempt < 20; attempt += 1) {
      const row = await paneUi.find({ type: 'Text', text })
      if (row) return row.text
      await paneUi.redraw()
    }
    throw new Error('Missing pane row ' + text)
  }
  expect(await waitForRow(/THROTTLE/)).toBe(' THROTTLE ')
  expect(await waitForRow(/\$ ls/)).toMatch(/impl.*low · ws.*13:20/)
  const headerRow = (await paneUi.find({ type: 'Box', text: /^USAGE ─+ 5-hour ─+ week ─+$/ }))?.text ?? ''
  const claudeRow = (await paneUi.find({ type: 'Box', text: /^Claude {3}/ }))?.text ?? ''
  const codexRow = (await paneUi.find({ type: 'Box', text: /^Codex {4}/ }))?.text ?? ''
  const resetsRow = '         ↺ 2 spare resets · expires Tue Dec 01 · redeem before expiry'
  // Meter cells are background-only Boxes and do not appear in the engine's text query.
  expect(claudeRow).toMatch(/^Claude {4}70% ↻ \d{2}:\d{2} {3}90% ↻ [A-Za-z]{3} \d{2}:\d{2} ctx 91%$/)
  expect(codexRow).toBe('Codex      9% ↻ 23:10   16% ↻ Tue 14:49  THROTTLE ')
  expect(headerRow.indexOf('5-hour')).toBe(claudeRow.indexOf('%') - 3)
  expect(headerRow.indexOf('week')).toBe(claudeRow.indexOf('%', claudeRow.indexOf('%') + 1) - 3 + 10)
  expect((await paneUi.find({ type: 'Text', text: /^5-hour$/ }))?.props.dimColor).toBe(true)
  expect((await paneUi.find({ type: 'Text', text: /^week$/ }))?.props.dimColor).toBe(true)
  expect(claudeRow.indexOf('%')).toBe(codexRow.indexOf('%'))
  expect(claudeRow.indexOf('%', claudeRow.indexOf('%') + 1)).toBe(codexRow.lastIndexOf('%'))
  expect((await paneUi.find({ type: 'Box', text: /^ {9}↺/ }))?.text).toBe(resetsRow)
  expect((await paneUi.find({ type: 'Box', text: /^WORKERS ─+ 1 running · ⧗3 queued$/ }))?.text.length).toBe(120)
  expect((await paneUi.find({ type: 'Text', text: /^WORKERS$/ }))?.props.bold).toBe(true)
  expect((await paneUi.find({ type: 'Text', text: /^1 running$/ }))?.props.color).toBe('claude')
  expect((await paneUi.findAll({ type: 'Box' })).filter(item => item.props.backgroundColor)
    .map(item => [item.props.width, item.props.height, item.props.backgroundColor])).toEqual([
    [7, 1, 'warning'], [3, 1, 'subtle'], [9, 1, 'error'], [1, 1, 'subtle'],
    [1, 1, 'success'], [9, 1, 'subtle'], [2, 1, 'success'], [8, 1, 'subtle'],
  ])
  expect(toasts).toEqual(['Codex: redeem before expiry (↺2 banked)'])
  expect(queueReads).toBe(1)
  expect((await paneUi.find({ type: 'Text', text: /^↺ 2 spare resets/ }))?.props.dimColor).toBe(true)
  expect((await paneUi.find({ type: 'Text', text: /^redeem before expiry$/ }))?.props.color).toBe('yellow')
  expect((await paneUi.find({ type: 'Text', text: /^ 70%$/ }))?.props.color).toBe('yellow')
  const throttle = await paneUi.find({ type: 'Text', text: /^ THROTTLE $/ })
  expect(throttle?.props.color).toBe('warning')
  expect(throttle?.props.inverse).toBe(true)
  expect((await paneUi.find({ type: 'Text', text: /^ 90%$/ }))?.props.color).toBe('red')

  await paneUi.redraw({ ...pane.props, bodyColumns: 70 })
  expect((await paneUi.find({ type: 'Box', text: /^USAGE ─+ 5-hour ─+ week ─+$/ }))?.text.length).toBe(70)
  expect((await paneUi.find({ type: 'Box', text: /^Codex {4}/ }))?.text).toBe(codexRow)
  await paneUi.redraw({ ...pane.props, bodyColumns: 60 })
  expect((await paneUi.find({ type: 'Box', text: /^USAGE ─+$/ }))?.text.length).toBe(60)
  expect(await paneUi.find({ type: 'Text', text: /^5-hour$|^week$/ })).toBe(undefined)
  const stackedRows = await paneUi.findAll({ type: 'Box', text: /^(?:Claude|Codex)$|^ {9}(?:5h|wk|ctx| THROTTLE|↺|redeem)/ })
  expect(stackedRows.map(row => row.text)).toEqual([
    'Claude',
    '         5h ' + claudeRow.slice(9, 21),
    '         wk ' + claudeRow.slice(23, 39),
    '         ctx 91%',
    'Codex',
    '         5h   9% ↻ 23:10',
    '         wk  16% ↻ Tue 14:49',
    '          THROTTLE ',
    '         ↺ 2 spare resets · expires Tue Dec 01',
    '         redeem before expiry',
  ])
  await paneUi.redraw(pane.props)
  await firstOpen
  expect(opens).toBe(1)
  expect(pidChecks).toBe(1)
  expect(tailReads).toEqual([{ offset: 4464, length: 65536 }])
  await bandUi.redraw({ ...band.props, bodyColumns: 140 })
  expect(await bandText()).toBe('Claude 5h 70% · wk 90% · ctx 91% │ Codex ⠋ 1 running · 5h 9% · wk 16% · ↺2 · ⧗3 │ /codex-workers')
  await bandUi.redraw({ ...band.props, bodyColumns: 70 })
  expect(await bandText()).toBe('Claude 5h 70% · wk 90% │ Codex ⠋ 1 running · 5h 9% · wk 16% · ↺2')
  expect((await bandUi.find({ type: 'Text', text: /^Codex$/ }))?.props.color).toBe('yellow')
  await bandUi.redraw(band.props)

  // Let the first tick see a terminal record only one second later.
  record = { ...RUN, status: 'done', exit_code: 0, ended_at: 5001 }
  queueExists = false
  now = 5001
  tick()
  expect(await waitForRow(/Added fixture tests/)).toMatch(/✓.*13:21/)
  expect(await waitForRow(/^↺ 1 spare reset$/)).toBe('↺ 1 spare reset')
  expect(await paneUi.find({ type: 'Text', text: /^ (?:OK|THROTTLE) $/ })).toBe(undefined)
  expect((await paneUi.find({ type: 'Box', text: /^ {9}↺/ }))?.text).toBe('         ↺ 1 spare reset')
  expect((await paneUi.find({ type: 'Text', text: /^↺ 1 spare reset$/ }))?.props.color).toBe(undefined)
  expect(pidChecks).toBe(1)
  expect(tailReads.length).toBe(1)
  expect(usageCalls).toBe(2)
  expect(queueReads).toBe(1)
  expect(await paneUi.find({ type: 'Box', text: /^WORKERS ─+ 1 done · ⧗3 queued$/ })).not.toBe(undefined)
  await bandUi.redraw()
  expect(await bandText()).toMatch(/Codex 1 done/)
  expect(claudeUsageCalls).toBe(1)

  installed = '0.2.5'
  now = 5030
  claudeSnapshot = { ...CLAUDE_USAGE, context: { window: 200000, percent: 42 }, rateLimits: [] }
  tick()
  expect(await waitForRow(/^42%$/)).toBe('42%')
  expect(queueReads).toBe(2)
  expect(await paneUi.find({ type: 'Text', text: /⧗\d+ queued/ })).toBe(undefined)
  expect((await paneUi.find({ type: 'Box', text: /^Claude {3}/ }))?.text)
    .toBe('Claude      —' + ' '.repeat(13) + '—' + ' '.repeat(13) + 'ctx 42%')
  expect(claudeUsageCalls).toBe(2)
  await bandUi.redraw()
  expect(await bandText()).toBe('Claude ctx 42% │ Codex 1 done · 5h 9% · wk 16% · ↺1 │ /codex-workers')
  expect((await paneUi.find({ type: 'Text', text: /^   —$/ }))?.props.dimColor).toBe(true)
  // Only the initial and measured snapshots have both windows.
  expect(usageFileWrites.length).toBe(2)

  expect(manifestReads).toBe(1)
  expect(registryReads).toBe(1)
  now = 5060
  claudeSnapshot = CLAUDE_USAGE
  tick()
  const notice = 'codex-workers 0.2.4 loaded, 0.2.5 installed — run /reload-plugins'
  expect(await waitForRow(/^codex-workers /)).toBe(notice)
  const [firstLine] = await paneUi.findAll({ type: 'Text' })
  expect(firstLine?.text).toBe(notice)
  expect(firstLine?.props.color).toBe('yellow')
  expect(await waitForRow(/^38%$/)).toBe('38%')
  expect(registryReads).toBe(2)

  await bandUi.redraw({ ...band.props, bodyColumns: 140 })
  expect(await bandText()).toBe('Claude 5h 23% · wk 41% · ctx 38% │ Codex 1 done · 5h 9% · wk 16% · ↺1 │ /codex-workers │ update ready: /reload-plugins')
  expect((await bandUi.find({ type: 'Text', text: /update ready/ }))?.props.color).toBe('yellow')
  await bandUi.redraw({ ...band.props, bodyColumns: 105 })
  expect(await bandText()).toBe('Claude 5h 23% · wk 41% · ctx 38% │ Codex 1 done · 5h 9% · wk 16% · ↺1 │ update ready: /reload-plugins')
  await bandUi.redraw({ ...band.props, bodyColumns: 70 })
  expect(await bandText()).toBe('C 23%/41% │ X 1 done 9%/16% ↺1 │ ⟳ reload')
  expect((await bandUi.find({ type: 'Text', text: /⟳ reload/ }))?.props.color).toBe('yellow')

  installed = 'invalid'
  now = 5120
  claudeSnapshot = { ...CLAUDE_USAGE, context: { window: 200000, percent: 42 } }
  tick()
  expect(await waitForRow(/^42%$/)).toBe('42%')
  expect(registryReads).toBe(3)
  expect(await waitForRow(/^codex-workers /)).toBe(notice)

  const command = {
    command: 'codex-workers', args: '', origin: { kind: 'composer' },
    presentation: { isFullscreen: true, columns: 160 },
  } as const
  expect((await $.command.run(command)).text).toBe('Codex workers pane closed.')
  expect(isOpen).toBe(false)
  expect((await $.command.run(command)).text).toBe('Codex workers pane opened.')
  expect(opens).toBe(2)

  queueExists = true
  const firstAdvice = 'Codex: redeem before expiry (↺2 banked)'
  const changedAdvice = 'Codex: redeem recommended (↺2 banked)'
  const reset = 'Codex limit reset: 3 queued task(s) ready, ask Claude to drain the queue'
  async function advance(status: string, paneText: RegExp) {
    usageStatus = status
    now += 30
    tick()
    await waitForRow(paneText)
  }
  await advance('STATUS=BLOCKED RESETS=2 ADVICE=REDEEM_BEFORE_EXPIRY', /^ BLOCKED $/)
  expect(toasts).toEqual([firstAdvice, firstAdvice])
  await advance('STATUS=OK RESETS=2 ADVICE=REDEEM_RECOMMENDED', /^redeem recommended$/)
  expect((await paneUi.find({ type: 'Box', text: /^ {9}↺/ }))?.text).toBe('         ↺ 2 spare resets · redeem recommended')
  expect(await paneUi.find({ type: 'Text', text: /^ (?:OK|BLOCKED) $/ })).toBe(undefined)
  expect(toasts).toEqual([firstAdvice, firstAdvice, reset, changedAdvice])
  await advance('STATUS=OK RESETS=3 ADVICE=REDEEM_RECOMMENDED', /^↺ 3 spare resets$/)
  expect(toasts).toEqual([firstAdvice, firstAdvice, reset, changedAdvice])
  await advance('STATUS=BLOCKED', /^ BLOCKED $/)
  expect(await paneUi.find({ type: 'Box', text: /^ {9}↺/ })).toBe(undefined)
  expect(await paneUi.find({ type: 'Box', text: /^WORKERS ─+ 1 done · ⧗3 queued$/ })).not.toBe(undefined)
  await advance('STATUS=THROTTLE', /^ THROTTLE $/)
  expect(toasts).toEqual([firstAdvice, firstAdvice, reset, changedAdvice, reset])

  queueExists = false
  await advance('STATUS=BLOCKED', /^ BLOCKED $/)
  await advance('STATUS=OK RESETS=2 ADVICE=REDEEM_RECOMMENDED', /^↺ 2 spare resets$/)
  expect(await paneUi.find({ type: 'Text', text: /^ (?:OK|BLOCKED) $/ })).toBe(undefined)
  const expectedToasts = [firstAdvice, firstAdvice, reset, changedAdvice, reset, changedAdvice]
  expect(toasts).toEqual(expectedToasts)

  // Restart the polling hook with the same host state, as on a reload.
  const restartedTimer = new Promise<void>(resolve => { timerRegistered = resolve })
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await restartedTimer
  await advance('STATUS=OK RESETS=4 ADVICE=REDEEM_RECOMMENDED', /^↺ 4 spare resets$/)
  expect(toasts).toEqual(expectedToasts)

  // Missing gemini-usage.sh renders nothing Gemini-related.
  expect(geminiUsageCalls).toBeGreaterThan(0)
  expect(await paneUi.find({ type: 'Box', text: /^Gemini/ })).toBe(undefined)
  expect(await bandText()).not.toContain('Gemini')

  // With Gemini installed, all three providers align and the queue count stays in the workers header.
  geminiInstalled = true
  queueExists = true
  now += 30
  tick()
  const geminiRow = await waitForRow(/^Gemini/)
  const geminiFullRow = (await paneUi.find({ type: 'Box', text: /^Gemini {3}/ }))?.text ?? ''
  expect(geminiRow).toBe('Gemini   ')
  expect(geminiFullRow).toBe('Gemini     4% ↻ 06:49    2% ↻ Tue 01:49')
  const headerNow = (await paneUi.find({ type: 'Box', text: /^USAGE ─+ 5-hour ─+ week ─+$/ }))?.text ?? ''
  const claudeRowNow = (await paneUi.find({ type: 'Box', text: /^Claude {3}/ }))?.text ?? ''
  const codexRowNow = (await paneUi.find({ type: 'Box', text: /^Codex {4}/ }))?.text ?? ''
  const claudeWeeklyPercent = claudeRowNow.indexOf('%', claudeRowNow.indexOf('%') + 1)
  expect(headerNow.indexOf('5-hour')).toBe(claudeRowNow.indexOf('%') - 3)
  expect(headerNow.indexOf('week')).toBe(claudeWeeklyPercent - 3 + 10)
  for (const row of [codexRowNow, geminiFullRow]) {
    expect(row.indexOf('%')).toBe(claudeRowNow.indexOf('%'))
    expect(row.lastIndexOf('%')).toBe(claudeWeeklyPercent)
  }
  const paneRows = (await paneUi.findAll({
    type: 'Box',
    text: /^(?:WORKERS ─+ 1 done · ⧗3 queued$|USAGE ─+|Claude {3}|Codex {4}| {9}↺|Gemini {3})/,
  })).map(row => row.text)
  const queueIdx = paneRows.findIndex(text => text.startsWith('WORKERS '))
  const usageIdx = paneRows.findIndex(text => text.startsWith('USAGE '))
  const codexIdx = paneRows.findIndex(text => text.startsWith('Codex    '))
  const spareIdx = paneRows.findIndex(text => text.startsWith('         ↺'))
  const geminiIdx = paneRows.findIndex(text => text.startsWith('Gemini   '))
  expect(queueIdx).toBeGreaterThanOrEqual(0)
  expect(usageIdx).toBeGreaterThan(queueIdx)
  expect(codexIdx).toBeGreaterThan(usageIdx)
  expect(spareIdx).toBe(codexIdx + 1)
  expect(geminiIdx).toBe(spareIdx + 1)
  for (const line of [claudeRowNow, codexRowNow, geminiFullRow]) {
    expect(line).not.toMatch(/\b(?:refills|resets)\b/)
  }
  await paneUi.redraw({ ...pane.props, bodyColumns: 60 })
  const geminiStacked = await paneUi.findAll({ type: 'Box', text: /^Gemini$|^ {9}(?:5h|wk|↺)/ })
  expect(geminiStacked.slice(-3).map(row => row.text)).toEqual([
    'Gemini', '         5h   4% ↻ 06:49', '         wk   2% ↻ Tue 01:49',
  ])
  expect(await paneUi.find({ type: 'Text', text: /^\s*OK\s*$/ })).toBe(undefined)
  const narrowSpareIdx = geminiStacked.findIndex(row => row.text.startsWith('         ↺'))
  const narrowGeminiIdx = geminiStacked.findIndex(row => row.text === 'Gemini')
  expect(narrowSpareIdx).toBeGreaterThanOrEqual(0)
  expect(narrowSpareIdx).toBeLessThan(narrowGeminiIdx)
  await paneUi.redraw(pane.props)

  await bandUi.redraw({ ...band.props, bodyColumns: 160 })
  expect(await bandText()).toContain(' │ Gemini 5h 4% · wk 2% │ /codex-workers')
  await bandUi.redraw({ ...band.props, bodyColumns: 80 })
  expect(await bandText()).not.toContain('Gemini')

  // Compute usage polls every 300s, renders the Compute footer section, and retains last good value on error.
  const callsBeforeCompute = computeCalls
  computeInstalled = true
  computeStdout = JSON.stringify({
    fetched_at: now + 300,
    kaggle: {
      gpu: { used_h: 0.01, remaining_h: 29.99, total_h: 30, refresh_at: new Date((now + 2 * 86400) * 1000).toISOString() },
      tpu: { used_h: 0, remaining_h: 20, total_h: 20, refresh_at: new Date((now + 2 * 86400) * 1000).toISOString() },
      status: 'OK',
    },
    colab: { paid_units: 0, rate_per_h: 0.08, active_sessions: 1, eligible_gpus: ['T4'], eligible_tpus: ['V5E1'] },
    local: { cpus: 10, load1: 2.33, cpu_pct: 23, mem_used_pct: 63, cuda: false, note: 'Apple GPU, no CUDA' },
  })
  now += 300
  tick()
  expect(await waitForRow(/^COMPUTE$/)).toBe('COMPUTE')
  expect(computeCalls).toBe(callsBeforeCompute + 1)
  expect((await paneUi.find({ type: 'Box', text: /^Colab/ }))?.text).toBe('Colab    free · T4 · TPU v5e · 1 session')
  expect((await paneUi.find({ type: 'Box', text: /^This Mac/ }))?.text).toBe('This Mac CPU  23% of 10 · RAM  63% · no CUDA')

  // Subsequent poll at +1000s fails, keeps last good value and marks it stale (> 15 min old).
  computeInstalled = false
  now += 1000
  tick()
  expect(await waitForRow(/^stale$/)).toBe('stale')
  expect(await paneUi.find({ type: 'Box', text: /^COMPUTE ─+ stale$/ })).not.toBe(undefined)
  expect((await paneUi.find({ type: 'Box', text: /^Colab/ }))?.text).toBe('Colab    free · T4 · TPU v5e · 1 session')

  await paneUi.unmount()
  await bandUi.unmount()
})

test('continuation rows prefix ↪, align columns and show handoff activity', () => {
  const original = worker({
    name: 'impl',
    status: 'failed',
    exit_code: 1,
    started_at: 4200,
    ended_at: 4260,
    failure: 'rate_limit',
    handed_off_to: 'gemini-cont-1',
  })
  original.resultLine = 'Rate limit reached'
  const cont = worker({
    name: 'impl',
    batch: 'rate-limiter smoke ↪',
    engine: 'gemini',
    model: 'gemini-4-hydrogen-low',
    brief: '/fixtures/impl.cont.md',
    started_at: 4270,
  })
  cont.activity = 'tool read_file'

  const origRow = workerRow(original, 4300, 120, 8)
  const contRow = workerRow(cont, 4300, 120, 8)
  expect(origRow).toBe('  ✗ impl      low · ws  01:00   → continued (gemini-cont-1)')
  expect(contRow).toBe('  ⠋ ↪ impl    low · hyd-low · ws  00:30   tool read_file')
  expect(origRow.indexOf('low')).toBe(contRow.indexOf('low'))

  // Clipping respects nameWidth even with the ↪ prefix.
  const longCont = worker({ name: 'very-long-worker-name', brief: '/fixtures/a.cont.md' })
  expect(workerRow(longCont, 4210, 120, 8)).toMatch(/^  ⠋ ↪ very-…  low · ws/)

  // Non-rate_limit or missing handed_off_to still shows resultLine / exit code.
  const plainFail = worker({ status: 'failed', exit_code: 2, failure: 'error', handed_off_to: 'x' })
  plainFail.resultLine = 'Boom'
  expect(workerRow(plainFail, 4210, 120, 8)).toMatch(/Boom$/)
  const noTarget = worker({ status: 'failed', exit_code: 2, failure: 'rate_limit' })
  expect(workerRow(noTarget, 4210, 120, 8)).toMatch(/exit 2$/)

  // parseRun preserves brief, failure and handed_off_to when present.
  const parsed = parseRun(JSON.stringify({
    ...RUN, brief: '/fixtures/impl.cont.md', failure: 'rate_limit', handed_off_to: 'g-1',
  }), RUN.id)
  expect(parsed).toEqual({
    ...RUN, brief: '/fixtures/impl.cont.md', failure: 'rate_limit', handed_off_to: 'g-1',
  })
})

test('continuation batches sort directly after their original batch regardless of start time', () => {
  const origA = worker({ name: 'a', batch: 'alpha', started_at: 4000, ended_at: 4050, status: 'failed' })
  const otherB = worker({ name: 'b', batch: 'beta', started_at: 4500, ended_at: 4520, status: 'done' })
  const contA = worker({ name: 'a', batch: 'alpha ↪', brief: '/fixtures/a.cont.md', started_at: 4800 })
  const groups = groupWorkers([origA, otherB, contA], 5000)
  expect(groups.map(g => g.batch)).toEqual(['beta', 'alpha', 'alpha ↪'])

  // If the original batch is absent (e.g. aged out), the ↪ batch stays in its normal position.
  const agedOrig = worker({ name: 'a', batch: 'alpha', started_at: 1000, ended_at: 1050, status: 'failed' })
  const orphanCont = groupWorkers([agedOrig, otherB, contA], 5000)
  expect(orphanCont.map(g => g.batch)).toEqual(['alpha ↪', 'beta'])
})

test('worker row segments preserve the plain string and style status, details and activity', () => {
  const cases = [
    { item: { ...worker({}), activity: 'editing\nregister.tsx' }, glyph: '⠋', color: 'claude', running: true },
    { item: worker({ status: 'done', exit_code: 0, ended_at: 4250 }), glyph: '✓', color: 'success', running: false },
    { item: worker({ status: 'failed', exit_code: 2, ended_at: 4250 }), glyph: '✗', color: 'error', running: false },
    { item: worker({ status: 'killed', ended_at: 4250 }), glyph: '⊘', color: 'warning', running: false },
    { item: worker({}, 4280), glyph: '?', color: 'warning', running: false },
    { item: worker({ engine: 'kaggle', model: 'T4x2', name: 'gpu-job' }), glyph: '⠋', color: 'claude', running: true },
    { item: worker({ engine: 'gemini', brief: '/fixtures/impl.cont.md' }), glyph: '⠋', color: 'claude', running: true },
  ]
  for (const { item, glyph, color, running } of cases) {
    for (const columns of [0, 4, 31, 120]) {
      const segments = workerRowSegments(item, 4300, columns, 8)
      expect(segments.map(segment => segment.text).join('')).toBe(workerRow(item, 4300, columns, 8))
    }
    const segments = workerRowSegments(item, 4300, 120, 8)
    expect(segments.find(segment => segment.text === glyph)?.color).toBe(color)
    expect(segments.find(segment => segment.text.endsWith(item.record.name))?.bold).toBe(running)
    expect(segments.find(segment => /\d\d:\d\d$/.test(segment.text))?.dimColor).toBe(true)
  }
  expect(workerRow(cases[0]!.item, 4300, 120, 8)).toBe('  ⠋ impl      low · ws  01:40   editing register.tsx')
  expect(workerRowSegments(cases[1]!.item, 4300, 120, 8).find(segment => segment.text === '   exit 0')?.dimColor).toBe(true)
  expect(workerRowSegments(cases[2]!.item, 4300, 120, 8).find(segment => segment.text === '   exit 2')?.color).toBe('error')
  const failed = { ...worker({ status: 'failed', failure: 'timeout', ended_at: 4250 }), resultLine: 'timeout' }
  expect(workerRowSegments(failed, 4300, 120, 8).find(segment => segment.text === '   timeout')?.color).toBe('error')
})

test('meters use threshold colors and clip only as whole segments', () => {
  const meters = [0, 55, 75, 95, null].map(value => meterSegment(value, 10))
  expect(meters.map(({ text, meter }) => [text, meter])).toEqual([
    ['░░░░░░░░░░', { filled: 0, width: 10, color: 'success' }],
    ['██████░░░░', { filled: 6, width: 10, color: 'success' }],
    ['████████░░', { filled: 8, width: 10, color: 'warning' }],
    ['██████████', { filled: 10, width: 10, color: 'error' }],
    ['░░░░░░░░░░', { filled: 0, width: 10, color: 'success' }],
  ])
  const meter = meters[1]!
  const row = [{ text: 'GPU ' }, meter, { text: ' 55%' }]
  expect(clipRow(row, 18)).toEqual(row)
  expect(clipRow(row, 14)).toEqual(row.slice(0, 2))
  expect(clipRow(row, 13)).toEqual([{ text: 'GPU ' }, { text: '…', dimColor: true }])
})

test('compute footer rows render OK, THROTTLE, error and stale states', () => {
  const refill = new Date(2026, 11, 3, 16, 0)
  const refillIso = refill.toISOString()
  const nowMs = refill.getTime() - 2 * 86400 * 1000
  const fetchedAt = Math.floor(nowMs / 1000)
  const rowText = (rows: ReturnType<typeof computeFooterRows>) =>
    rows.map(row => row.map(seg => seg.text).join(''))

  const okSnapshot: ComputeUsage = {
    fetched_at: fetchedAt,
    kaggle: {
      gpu: { used_h: 0.01, remaining_h: 29.99, total_h: 30, refresh_at: refillIso },
      tpu: { used_h: 0, remaining_h: 20, total_h: 20, refresh_at: refillIso },
      status: 'OK',
    },
    colab: { paid_units: 0, rate_per_h: 0.08, active_sessions: 1, eligible_gpus: ['T4'], eligible_tpus: ['V5E1'] },
    local: { cpus: 10, load1: 2.33, cpu_pct: 23, mem_used_pct: 63, cuda: false, note: 'Apple GPU, no CUDA' },
  }
  const okRows = computeFooterRows(okSnapshot, nowMs, 120)
  const heading = 'COMPUTE ' + '─'.repeat(112)
  expect(rowText(okRows)).toEqual([
    heading,
    'Kaggle   GPU ░░░░░░░░ 29.99 of 30 h left ↻ Thu 16:00',
    '         TPU ░░░░░░░░ 20 of 20 h left ↻ Thu 16:00',
    'Colab    free · T4 · TPU v5e · 1 session',
    'This Mac CPU █░░░░ 23% of 10 · RAM ███░░ 63% · no CUDA',
  ])
  expect(okRows.flat().filter(seg => seg.color)).toEqual([])

  // Paid Colab units show "units N" only when paid_units > 0.
  const paidRows = computeFooterRows({
    ...okSnapshot,
    colab: { paid_units: 12.5, active_sessions: 2, eligible_gpus: ['L4'] },
  }, nowMs, 120)
  expect(rowText(paidRows).find(line => line.startsWith('Colab'))).toBe('Colab    units 12.5 · L4 · 2 sessions')

  // THROTTLE is an inverse warning chip and quota text uses percentColor(used/total).
  const throttleRows = computeFooterRows({
    ...okSnapshot,
    kaggle: {
      gpu: { used_h: 27.5, remaining_h: 2.5, total_h: 30, refresh_at: refillIso },
      status: 'THROTTLE',
    },
  }, nowMs, 120)
  expect(rowText(throttleRows)[1]).toBe('Kaggle   GPU ███████░ 2.5 of 30 h left ↻ Thu 16:00  THROTTLE ')
  expect(throttleRows[1]!.filter(seg => seg.color).map(s => [s.text.trim(), s.color])).toEqual([
    ['2.5 of 30 h left', 'red'],
    ['THROTTLE', 'warning'],
  ])
  expect(throttleRows[1]!.find(seg => seg.text.trim() === 'THROTTLE')?.inverse).toBe(true)

  // Error renders dim "Kaggle ... unavailable" without crashing and keeps Colab + Local.
  const errRows = computeFooterRows({
    ...okSnapshot,
    kaggle: { error: 'not signed in' },
  }, nowMs, 120)
  expect(rowText(errRows)).toEqual([
    heading,
    'Kaggle   unavailable',
    'Colab    free · T4 · TPU v5e · 1 session',
    'This Mac CPU █░░░░ 23% of 10 · RAM ███░░ 63% · no CUDA',
  ])
  expect(errRows[1]!.every(seg => seg.dimColor)).toBe(true)

  // Stale marks the Compute header when older than 15 min (900s), not at exact 900s.
  expect(computeFooterRows(okSnapshot, (fetchedAt + 900) * 1000, 120)[0]!.some(s => s.text.includes('stale'))).toBe(false)
  const staleRows = computeFooterRows(okSnapshot, (fetchedAt + 901) * 1000, 120)
  expect(staleRows[0]!.find(seg => seg.text.includes('stale'))?.color).toBe('yellow')
  expect(parseCompute('not json')).toBe(null)
  expect(parseCompute(JSON.stringify(okSnapshot))).toEqual(okSnapshot)
})

test('compute footer wraps cleanly in narrow panes', () => {
  const refillIso = new Date(2026, 11, 3, 16, 0).toISOString()
  const nowMs = Date.parse(refillIso) - 2 * 86400 * 1000
  const snapshot: ComputeUsage = {
    fetched_at: Math.floor(nowMs / 1000),
    kaggle: {
      gpu: { used_h: 0.01, remaining_h: 29.99, total_h: 30, refresh_at: refillIso },
      status: 'OK',
    },
    colab: { paid_units: 0, active_sessions: 1, eligible_gpus: ['T4'], eligible_tpus: ['V5E1'] },
    local: { cpus: 10, load1: 2.33, cpu_pct: 23, mem_used_pct: 63, cuda: false, note: 'Apple GPU, no CUDA' },
  }
  const lines = computeFooterRows(snapshot, nowMs, 35).map(row => row.map(s => s.text).join(''))
  for (const line of lines) {
    expect(Array.from(line).length).toBeLessThanOrEqual(35)
  }
  expect(lines).toEqual([
    'COMPUTE ' + '─'.repeat(27),
    'Kaggle   GPU',
    '        ░░░░░░░░ 29.99 of 30 h left',
    '        ↻ Thu 16:00',
    'Colab',
    '        free · T4 · TPU v5e',
    '        1 session',
    'This Mac',
    '        CPU █░░░░ 23% of 10',
    '        RAM ███░░ 63% · no CUDA',
  ])
})

test('the band counts colab and kaggle workers in the gpu bucket separately from codex', () => {
  const claude = extractClaudeUsage(CLAUDE_USAGE)
  const codex = parseUsage('5-hour window: 17% used, resets 23:10\nWeekly window: 17% used, resets Tue 14:49\nSTATUS=OK')
  const text = (row: ReturnType<typeof layoutBand>) => row.map(segment => segment.text).join('')

  // No GPU workers: nothing GPU-related appears in the band.
  expect(text(layoutBand([worker({})], 5003, claude, codex, 160))).not.toContain('GPU')

  const mixed = [
    worker({ id: 'c1' }),
    worker({ id: 'k1', engine: 'kaggle', model: 'T4x2' }),
    worker({ id: 'l1', engine: 'colab', model: 'V5E1', status: 'done', ended_at: 5001 }),
  ]
  expect(bandCounts(mixed, 5003, 'codex')).toEqual({ running: 1, done: 0, failed: 0, killed: 0, lost: 0 })
  expect(bandCounts(mixed, 5003, 'gpu')).toEqual({ running: 1, done: 1, failed: 0, killed: 0, lost: 0 })
  expect(text(layoutBand([worker({ id: 'k1', engine: 'kaggle', model: 'T4x2' })], 5003, claude, codex, 160)))
    .toBe('Claude 5h 23% · wk 41% · ctx 38% │ Codex idle · 5h 17% · wk 17% │ GPU ⠸ 1 running │ /codex-workers')
})

test('gpu worker records parse without codex fields and display engine and accelerator', () => {
  const kaggleJson = JSON.stringify({
    id: '20261201-140000-8888',
    name: 'train',
    batch: 'gpu-exp',
    brief: '/tmp/train.py',
    workdir: '/tmp',
    engine: 'kaggle',
    model: 'T4x2',
    pid: 8888,
    status: 'running',
    exit_code: null,
    started_at: 4200,
    ended_at: null,
    failure: null,
    out: '/tmp/train.kaggle-out',
  })
  const parsed = parseRun(kaggleJson, '20261201-140000-8888')
  expect(parsed).toEqual({
    id: '20261201-140000-8888',
    name: 'train',
    batch: 'gpu-exp',
    brief: '/tmp/train.py',
    engine: 'kaggle',
    model: 'T4x2',
    pid: 8888,
    status: 'running',
    exit_code: null,
    started_at: 4200,
    ended_at: null,
    out: '/tmp/train.kaggle-out',
  })
  const row = workerRow({ record: parsed!, activity: '', lostAt: null, resultLine: '' }, 4260, 120, 8)
  expect(row).toBe('  ⠋ train     kaggle T4x2  01:00')

  const colab = worker({ name: 'tpu-job', engine: 'colab', model: 'V5E1', status: 'done', exit_code: 0, ended_at: 4230 })
  expect(workerRow(colab, 4260, 120, 8)).toBe('  ✓ tpu-job   colab V5E1  00:30   exit 0')
})

test('codex log formats exit 0, red exit != 0, file changes, messages, running commands and skips reasoning', () => {
  const tail = [
    '{"cut":',
    JSON.stringify({ type: 'item.completed', item: { id: 'r1', type: 'reasoning', text: 'thinking...' } }),
    JSON.stringify({ type: 'item.started', item: { id: 'c1', type: 'command_execution', command: "/bin/zsh -lc 'cat docs/STYLE.md'", status: 'in_progress' } }),
    JSON.stringify({ type: 'item.completed', item: { id: 'c1', type: 'command_execution', command: "/bin/zsh -lc 'cat docs/STYLE.md'", exit_code: 0, status: 'completed' } }),
    JSON.stringify({ type: 'item.completed', item: { id: 'c2', type: 'command_execution', command: "/bin/zsh -lc 'npm test'", exit_code: 2, status: 'completed' } }),
    JSON.stringify({ type: 'item.completed', item: { id: 'f1', type: 'file_change', changes: [{ path: 'src/a.ts' }, { path: 'src/b.ts' }] } }),
    JSON.stringify({ type: 'item.completed', item: { id: 'm1', type: 'agent_message', text: 'Updated tests\nSecond line' } }),
    JSON.stringify({ type: 'item.started', item: { id: 'c3', type: 'command_execution', command: "/bin/zsh -lc 'sleep 5'", status: 'in_progress' } }),
  ].join('\n')

  const entries = codexLogEntries(tail, true)
  expect(entries).toEqual([
    [{ text: '$ cat docs/STYLE.md → exit 0', dimColor: true }],
    [{ text: '$ npm test ', dimColor: true }, { text: '→ exit 2', color: 'red' }],
    [{ text: '✎ src/a.ts, src/b.ts', dimColor: true }],
    [{ text: '“Updated tests”', dimColor: true }],
    [{ text: '$ sleep 5 → running', dimColor: true }],
  ])
})

test('gemini log concatenates deltas per step, merges ACTIVE->DONE with exit code and formats edit/read paths', () => {
  const tail = [
    JSON.stringify({ event: 'init', session_id: 's1' }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 1, state: 'ACTIVE', step_type: 'tool', tool_name: 'read_file', tool_info: { name: 'read_file', parameters: { Path: 'src/app.ts' } } } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 1, state: 'DONE', step_type: 'tool', tool_name: 'read_file', tool_info: { name: 'read_file', parameters: { Path: 'src/app.ts' } } } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 2, state: 'ACTIVE', step_type: 'tool', tool_name: 'run_command', tool_info: { name: 'run_command', parameters: { CommandLine: 'find . -maxdepth 4' } } } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 2, state: 'DONE', step_type: 'tool', tool_name: 'run_command', tool_info: { name: 'run_command', parameters: { CommandLine: 'find . -maxdepth 4' }, output: 'Created At: 1\nCompleted At: 2\nCommand exited with code 0.\n\nCommand output:\nok' } } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 3, state: 'DONE', step_type: 'tool', tool_name: 'edit_file', tool_info: { name: 'edit_file', parameters: { Path: 'src/app.ts' } } } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 4, state: 'ACTIVE', step_type: 'agent_response', text_delta: 'Checked ' } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 4, state: 'ACTIVE', step_type: 'agent_response', text_delta: 'all files\nMore details' } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 4, state: 'DONE', step_type: 'agent_response', text_delta: '' } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 5, state: 'DONE', step_type: 'tool', tool_name: 'run_command', tool_info: { name: 'run_command', parameters: { CommandLine: 'make check' }, output: 'Command exited with code 2.\n' } } }),
    JSON.stringify({ event: 'step_update', step_update: { step_index: 6, state: 'DONE', step_type: 'tool', tool_name: 'grep_search' } }),
  ].join('\n')

  expect(geminiLogEntries(tail, false)).toEqual([
    [{ text: '· read src/app.ts', dimColor: true }],
    [{ text: '$ find . -maxdepth 4 → exit 0', dimColor: true }],
    [{ text: '✎ src/app.ts', dimColor: true }],
    [{ text: '“Checked all files”', dimColor: true }],
    [{ text: '$ make check ', dimColor: true }, { text: '→ exit 2', color: 'red' }],
    [{ text: '· grep_search', dimColor: true }],
  ])
})

test('kaggle and colab logs parse JSON arrays with leading commas, plain text and drop markers', () => {
  const kaggleTail = [
    'partial cut line}',
    ',{"stream_name":"stdout","time":16.1,"data":"epoch 1 loss=0.5\\n"}',
    ',{"stream_name":"stdout","time":16.2,"data":"@@KAGGLE_JOB_EXIT@@ 0\\n"}',
    ',{"stream_name":"stderr","time":16.3,"data":"saved model\\n"}',
    ']',
  ].join('\n')
  expect(kaggleLogEntries(kaggleTail, true)).toEqual([
    [{ text: 'epoch 1 loss=0.5', dimColor: true }],
    [{ text: 'saved model', dimColor: true }],
  ])

  const colabTail = [
    'cut first line',
    '@@COLAB_GPU_READY@@',
    '[setup] installing deps',
    'training finished',
    '@@COLAB_GPU_EXIT@@ 0',
    '@@COLAB_GPU_OUT@@ 4096',
  ].join('\n')
  expect(colabLogEntries(colabTail, true)).toEqual([
    [{ text: '[setup] installing deps', dimColor: true }],
    [{ text: 'training finished', dimColor: true }],
  ])
})

test('log truncation keeps the last 12 entries, clips narrow lines and formats finished summaries', () => {
  const events = Array.from({ length: 15 }, (_, idx) =>
    JSON.stringify({ type: 'item.completed', item: { id: `m${idx}`, type: 'agent_message', text: `step ${idx + 1} with some extra details` } }),
  ).join('\n')
  const log = logFromTail(RUN, RUN.events!, events, false)
  expect(LOG_LINES).toBe(12)
  expect(log.lines).toHaveLength(12)
  expect(log.earlier).toBe(3)
  expect(log.basename).toBe('impl.md.events.jsonl')

  const finished: Worker = {
    record: { ...RUN, status: 'failed', failure: 'rate_limit', exit_code: 1, started_at: 4200, ended_at: 4290 },
    activity: '',
    lostAt: null,
    resultLine: 'Limit reached',
    log,
  }
  const rows = expandedLogRows(finished, 4300, 120)
  const textRows = rows.map(row => row.map(seg => seg.text).join(''))
  expect(textRows[0]).toBe('    “step 4 with some extra details”')
  expect(textRows[11]).toBe('    “step 15 with some extra details”')
  expect(textRows[12]).toBe('    … 3 earlier steps · full log: impl.md.events.jsonl')
  expect(textRows[13]).toBe('    failed (rate_limit) · 01:30 · Limit reached')
  expect(rows.every(row => row.every(seg => seg.dimColor === true))).toBe(true)

  const narrowRows = expandedLogRows(finished, 4300, 24).map(row => row.map(seg => seg.text).join(''))
  for (const line of narrowRows) {
    expect(Array.from(line).length).toBeLessThanOrEqual(24)
    expect(line.endsWith('…')).toBe(true)
  }

  expect(expandedLogRows(worker({}), 4300, 80).map(row => row.map(s => s.text).join(''))).toEqual([
    '    no log yet',
  ])
  expect(expandedLogRows(worker({ engine: 'kaggle', out: undefined }), 4300, 80).map(row => row.map(s => s.text).join(''))).toEqual([
    '    waiting for output…',
  ])
  expect(toggleId(['a', 'b'], 'c')).toEqual(['a', 'b', 'c'])
  expect(toggleId(['a', 'b'], 'a')).toEqual(['b'])
  expect(pruneExpanded(['a', 'stale', 'b'], [worker({ id: 'a' }), worker({ id: 'b' })])).toEqual(['a', 'b'])

  // Collapsed row formatting snapshot stays unchanged.
  expect(workerRow(worker({ status: 'done', exit_code: 0, ended_at: 4260 }), 4260, 120, 8))
    .toBe('  ✓ impl      low · ws  01:00   exit 0')
})

test('pane toggles rows on press, refreshes only expanded logs, supports expand-all and prunes stale ids', async ($, rawOn) => {
  const on = posixFsHooks(rawOn)
  const codexRun: RunRecord = { ...RUN, id: '20261201-120000-1001', name: 'codex-a', events: '/fixtures/codex-a.events.jsonl' }
  const geminiRun: RunRecord = {
    ...RUN,
    id: '20261201-120001-1002',
    name: 'gem-b',
    engine: 'gemini',
    model: 'gemini-4-hydrogen-low',
    status: 'done',
    exit_code: 0,
    started_at: 4950,
    ended_at: 4985,
    events: '/fixtures/gem-b.events.jsonl',
    result: '/fixtures/gem-b.result',
  }
  let listedRuns = [codexRun, geminiRun]
  const statCalls: string[] = []
  let now = 5000
  let tick = () => {}
  let timerReady = () => {}
  const firstTimer = new Promise<void>(resolve => { timerReady = resolve })

  on('command.register', () => ({ value: { command: 'codex-workers' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.usage', () => ({ value: CLAUDE_USAGE }))
  on('clock.every', () => new Promise<{ value: undefined }>(resolve => {
    tick = () => resolve({ value: undefined })
    timerReady()
  }))
  on('clock.now', () => ({ value: now * 1000 }))
  on('fs.list', (_, e) => {
    if (e.path === '/Users/test/.claude/codex-queue') return { value: [] }
    return {
      value: listedRuns.map(run => ({ name: run.id + '.json', kind: 'file' as const, size: 1, mtimeMs: 0, isLink: false })),
    }
  })
  on('fs.stat', (_, e) => {
    statCalls.push(e.path)
    return { value: { kind: 'file', size: 200, mtimeMs: 0, isLink: false } }
  })
  on('fs.read', (_, e) => {
    if (e.path.endsWith('/.claude-plugin/plugin.json')) return { value: JSON.stringify({ version: '0.2.13' }) }
    if (e.path === '/Users/test/.claude/plugins/installed_plugins.json') return { value: '{}' }
    if (e.path === codexRun.events) {
      return {
        value: [
          JSON.stringify({ type: 'item.completed', item: { id: 'c1', type: 'command_execution', command: "/bin/zsh -lc 'npm test'", exit_code: 2 } }),
          JSON.stringify({ type: 'item.completed', item: { id: 'm1', type: 'agent_message', text: 'Tests failing' } }),
        ].join('\n'),
      }
    }
    if (e.path === geminiRun.events) {
      return {
        value: [
          JSON.stringify({ event: 'step_update', step_update: { step_index: 1, state: 'DONE', step_type: 'tool', tool_name: 'edit_file', tool_info: { parameters: { Path: 'src/lib.ts' } } } }),
          JSON.stringify({ event: 'step_update', step_update: { step_index: 2, state: 'ACTIVE', step_type: 'agent_response', text_delta: 'Patched ' } }),
          JSON.stringify({ event: 'step_update', step_update: { step_index: 2, state: 'DONE', step_type: 'agent_response', text_delta: 'bug' } }),
        ].join('\n'),
      }
    }
    if (e.path === geminiRun.result) return { value: 'Patched bug cleanly\nDetails' }
    const found = listedRuns.find(run => e.path.endsWith('/' + run.id + '.json'))
    return { value: found ? JSON.stringify(found) : '' }
  })
  on('fs.write', () => ({ value: undefined }))
  on('process.run', (_, e) => {
    if (e.argv[0] === '/usr/bin/printenv') {
      return { value: { exitCode: 0, stdout: '/Users/test\n', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
    }
    return { value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('ui.panes', () => ({ value: [{ id: 'codex-workers', title: 'Codex workers', isShown: true, isFocused: false, isPlaced: true }] }))

  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await firstTimer
  const paneUi = await $.ui.mount({
    plugin: 'codex-workers',
    component: 'Pane',
    requestId: 'codex-workers',
    surface: 'terminal',
    props: {
      title: 'Codex workers', bodyColumns: 120, isFocused: true, placement: 'dock',
      scroll: { offset: 0, bodyRows: 30 }, view: {},
    },
  })

  // What a button shows: a worker row's Text child, or the header button's label.
  async function buttonText(pattern: RegExp) {
    const texts = await paneUi.findAll({ type: 'Text' })
    const row = texts.find(item => pattern.test(item.text))
    if (row) return row.text
    const buttons = await paneUi.findAll({ type: 'Button' })
    const button = buttons.find(item => pattern.test(String(item.props.label ?? '')))
    return button ? String(button.props.label) : undefined
  }

  // The engine's own press, by the Button's key (a row's key is its run id).
  async function press(key: string) {
    expect(await paneUi.press({ key })).not.toBe(undefined)
    await paneUi.redraw()
  }

  async function waitForBox(text: RegExp) {
    for (let attempt = 0; attempt < 20; attempt += 1) {
      const box = await paneUi.find({ type: 'Box', text })
      if (box) return box.text
      await paneUi.redraw()
    }
    throw new Error('Missing pane box ' + text)
  }

  tick()
  expect(await waitForBox(/codex-a/)).toContain('▸')
  // Finished collapsed gemini row did not read its events log.
  expect(statCalls).toEqual([codexRun.events!])
  expect(await paneUi.find({ type: 'Box', text: /→ exit 2/ })).toBe(undefined)

  // Press codex-a to expand: glyph flips ▸ -> ▾; next poll fetches its log.
  await press(codexRun.id)
  expect(String(await buttonText(/codex-a/))).toMatch(/▾.*codex-a/)
  statCalls.length = 0
  now += 1
  tick()
  expect(await waitForBox(/\$ npm test → exit 2/)).toContain('$ npm test → exit 2')
  expect((await paneUi.find({ type: 'Text', text: /^→ exit 2$/ }))?.props.color).toBe('red')
  expect(await waitForBox(/“Tests failing”/)).toContain('“Tests failing”')
  // Collapsed geminiRun still wasn't read.
  expect(statCalls).toEqual([codexRun.events!])

  // Press codex-a again to collapse: glyph flips ▾ -> ▸ and log hides.
  await press(codexRun.id)
  expect(String(await buttonText(/codex-a/))).toMatch(/▸.*codex-a/)
  expect(await paneUi.find({ type: 'Box', text: /→ exit 2/ })).toBe(undefined)

  // Expand all -> both expand and next poll loads both logs.
  await press('expand-all')
  expect(String(await buttonText(/collapse all/))).toContain('collapse all')
  now += 1
  tick()
  expect(await waitForBox(/✎ src\/lib\.ts/)).toContain('✎ src/lib.ts')
  expect(await waitForBox(/“Patched bug”/)).toContain('“Patched bug”')
  expect(await waitForBox(/done · 00:35 · Patched bug cleanly/)).toContain('done · 00:35 · Patched bug cleanly')

  // Collapse all -> both collapse.
  await press('expand-all')
  expect(String(await buttonText(/expand all/))).toContain('expand all')
  expect(await paneUi.find({ type: 'Box', text: /✎ src\/lib\.ts/ })).toBe(undefined)

  // Expand both, remove geminiRun from disk, poll -> stale id is pruned so reappearing stays collapsed.
  await press('expand-all')
  listedRuns = [codexRun]
  now += 1
  tick()
  for (let attempt = 0; attempt < 20; attempt += 1) {
    if (!(await paneUi.find({ type: 'Box', text: /gem-b/ }))) break
    await paneUi.redraw()
  }
  expect(await paneUi.find({ type: 'Box', text: /gem-b/ })).toBe(undefined)
  listedRuns = [codexRun, geminiRun]
  now += 1
  tick()
  expect(await waitForBox(/gem-b/)).toContain('▸')
  expect(String(await buttonText(/codex-a/))).toMatch(/▾/)
  expect(String(await buttonText(/gem-b/))).toMatch(/▸/)

  await paneUi.unmount()
})

test('an unfocused pane draws plain rows and no Buttons (flicker fix)', async ($, rawOn) => {
  const on = posixFsHooks(rawOn)
  const codexRun: RunRecord = { ...RUN, id: '20261201-120000-1001', name: 'codex-a', events: '/fixtures/codex-a.events.jsonl' }
  const geminiRun: RunRecord = {
    ...RUN,
    id: '20261201-120001-1002',
    name: 'gem-b',
    engine: 'gemini',
    model: 'gemini-4-hydrogen-low',
    status: 'done',
    exit_code: 0,
    started_at: 4950,
    ended_at: 4985,
    events: '/fixtures/gem-b.events.jsonl',
    result: '/fixtures/gem-b.result',
  }
  let listedRuns = [codexRun, geminiRun]
  const statCalls: string[] = []
  let now = 5000
  let tick = () => {}
  let timerReady = () => {}
  const firstTimer = new Promise<void>(resolve => { timerReady = resolve })

  on('command.register', () => ({ value: { command: 'codex-workers' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.usage', () => ({ value: CLAUDE_USAGE }))
  on('clock.every', () => new Promise<{ value: undefined }>(resolve => {
    tick = () => resolve({ value: undefined })
    timerReady()
  }))
  on('clock.now', () => ({ value: now * 1000 }))
  on('fs.list', (_, e) => {
    if (e.path === '/Users/test/.claude/codex-queue') return { value: [] }
    return {
      value: listedRuns.map(run => ({ name: run.id + '.json', kind: 'file' as const, size: 1, mtimeMs: 0, isLink: false })),
    }
  })
  on('fs.stat', (_, e) => {
    statCalls.push(e.path)
    return { value: { kind: 'file', size: 200, mtimeMs: 0, isLink: false } }
  })
  on('fs.read', (_, e) => {
    if (e.path.endsWith('/.claude-plugin/plugin.json')) return { value: JSON.stringify({ version: '0.2.13' }) }
    if (e.path === '/Users/test/.claude/plugins/installed_plugins.json') return { value: '{}' }
    if (e.path === codexRun.events) {
      return {
        value: [
          JSON.stringify({ type: 'item.completed', item: { id: 'c1', type: 'command_execution', command: "/bin/zsh -lc 'npm test'", exit_code: 2 } }),
          JSON.stringify({ type: 'item.completed', item: { id: 'm1', type: 'agent_message', text: 'Tests failing' } }),
        ].join('\n'),
      }
    }
    if (e.path === geminiRun.events) {
      return {
        value: [
          JSON.stringify({ event: 'step_update', step_update: { step_index: 1, state: 'DONE', step_type: 'tool', tool_name: 'edit_file', tool_info: { parameters: { Path: 'src/lib.ts' } } } }),
          JSON.stringify({ event: 'step_update', step_update: { step_index: 2, state: 'ACTIVE', step_type: 'agent_response', text_delta: 'Patched ' } }),
          JSON.stringify({ event: 'step_update', step_update: { step_index: 2, state: 'DONE', step_type: 'agent_response', text_delta: 'bug' } }),
        ].join('\n'),
      }
    }
    if (e.path === geminiRun.result) return { value: 'Patched bug cleanly\nDetails' }
    const found = listedRuns.find(run => e.path.endsWith('/' + run.id + '.json'))
    return { value: found ? JSON.stringify(found) : '' }
  })
  on('fs.write', () => ({ value: undefined }))
  on('process.run', (_, e) => {
    if (e.argv[0] === '/usr/bin/printenv') {
      return { value: { exitCode: 0, stdout: '/Users/test\n', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
    }
    return { value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('ui.panes', () => ({ value: [{ id: 'codex-workers', title: 'Codex workers', isShown: true, isFocused: false, isPlaced: true }] }))

  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await firstTimer
  const paneUi = await $.ui.mount({
    plugin: 'codex-workers',
    component: 'Pane',
    requestId: 'codex-workers',
    surface: 'terminal',
    props: {
      title: 'Codex workers', bodyColumns: 120, isFocused: false, placement: 'dock',
      scroll: { offset: 0, bodyRows: 30 }, view: {},
    },
  })

  // What a button shows: a worker row's Text child, or the header button's label.
  async function buttonText(pattern: RegExp) {
    const texts = await paneUi.findAll({ type: 'Text' })
    const row = texts.find(item => pattern.test(item.text))
    if (row) return row.text
    const buttons = await paneUi.findAll({ type: 'Button' })
    const button = buttons.find(item => pattern.test(String(item.props.label ?? '')))
    return button ? String(button.props.label) : undefined
  }

  // The engine's own press, by the Button's key (a row's key is its run id).
  async function press(key: string) {
    expect(await paneUi.press({ key })).not.toBe(undefined)
    await paneUi.redraw()
  }

  async function waitForBox(text: RegExp) {
    for (let attempt = 0; attempt < 20; attempt += 1) {
      const box = await paneUi.find({ type: 'Box', text })
      if (box) return box.text
      await paneUi.redraw()
    }
    throw new Error('Missing pane box ' + text)
  }

  tick()
  expect(await waitForBox(/codex-a/)).toContain('▸')
  expect(await paneUi.findAll({ type: 'Button' })).toEqual([])
  expect(await paneUi.find({ type: 'Text', text: /codex-a/ })).not.toBe(undefined)
  expect(await paneUi.find({ type: 'Box', text: /^WORKERS ─+ 1 running · 1 done$/ })).not.toBe(undefined)
  const hint = await paneUi.find({ type: 'Text', text: /^click the pane \(ctrl\+x tab\), then a row to expand its log$/ })
  expect(hint?.props.dimColor).toBe(true)
  await paneUi.unmount()
})

test('sameValue lets unchanged state writes keep the current value (no redraw)', () => {
  expect(sameValue({ a: 1, b: [1, 2] }, { a: 1, b: [1, 2] })).toBe(true)
  expect(sameValue({ a: 1 }, { a: 2 })).toBe(false)
  expect(sameValue(null, null)).toBe(true)
  expect(sameValue(null, { a: 1 })).toBe(false)
})

test('parseProgress and formatProgress handle the shared fixture and edge cases', () => {
  const sharedFixture = [
    'setup line',
    '[progress] stage=bake',
    '[progress] part=gpu0 done=10 total=90 s=2.0 stage=render',
    '[progress] part=gpu1 done=12 total=90 s=1.5 stage=render',
    'noise [progress] broken done=x',
    '[progress] part=gpu0 done=30 total=90 s=1.8 stage=render',
  ].join('\n')
  const parsed = parseProgress(sharedFixture)
  expect(parsed).toEqual({ done: 42, total: 180, pct: 23, etaSeconds: 117, stage: 'render' })
  expect(formatProgress(parsed)).toBe('render · 42/180 · 23% · ETA 1:57')

  // None / no progress lines
  expect(parseProgress('')).toBe(null)
  expect(parseProgress('plain line\nanother line')).toBe(null)
  expect(formatProgress(null)).toBe('')

  // No s (ETA unknown) and unknown keys ignored
  const noEta = parseProgress('[progress] part=gpu0 frame=61 done=30 total=90 stage=render')
  expect(noEta).toEqual({ done: 30, total: 90, pct: 33, etaSeconds: null, stage: 'render' })
  expect(formatProgress(noEta)).toBe('render · 30/90 · 33%')

  // No stage and no s
  expect(formatProgress(parseProgress('[progress] done=1 total=3'))).toBe('1/3 · 33%')

  // Part updates without s drop s for that part; ETA only counts parts with s
  const mixedEta = parseProgress([
    '[progress] part=a done=10 total=50 s=2.0 stage=train',
    '[progress] part=b done=10 total=50 s=1.0 stage=train',
    '[progress] part=a done=20 total=50',
  ].join('\n'))
  expect(mixedEta).toEqual({ done: 30, total: 100, pct: 30, etaSeconds: 40, stage: 'train' })
  expect(formatProgress(mixedEta)).toBe('train · 30/100 · 30% · ETA 0:40')

  // ETA >= 1 hour uses <h>h<mm>m
  const oneHour = parseProgress('[progress] done=10 total=100 s=40 stage=train')
  expect(oneHour).toEqual({ done: 10, total: 100, pct: 10, etaSeconds: 3600, stage: 'train' })
  expect(formatProgress(oneHour)).toBe('train · 10/100 · 10% · ETA 1h00m')

  const multiHour = parseProgress('[progress] done=0 total=100 s=45.6')
  expect(multiHour).toEqual({ done: 0, total: 100, pct: 0, etaSeconds: 4560, stage: null })
  expect(formatProgress(multiHour)).toBe('0/100 · 0% · ETA 1h16m')

  // Stage only
  const stageOnly = parseProgress('setup\n[progress] stage=bake\nwarming up')
  expect(stageOnly).toEqual({ done: null, total: null, pct: null, etaSeconds: null, stage: 'bake' })
  expect(formatProgress(stageOnly)).toBe('bake')

  // Junk / malformed lines are ignored
  const junk = [
    '[progress]',
    '[progress]   ',
    'foo[progress] done=1 total=2',
    '[progress] broken done=x',
    '[progress] done=10',
    '[progress] total=90',
    '[progress] done=10 total=0',
    '[progress] done=-1 total=10',
    '[progress] done=1.5 total=10',
    '[progress] done=x stage=bad',
    '[progress] s=1.5 stage=bad',
    '@@COLAB_GPU_READY@@ [progress] done=1 total=2',
  ].join('\n')
  expect(parseProgress(junk)).toBe(null)

  // Invalid s is ignored without dropping valid done/total
  expect(parseProgress('[progress] done=10 total=20 s=-2 stage=eval')).toEqual({
    done: 10, total: 20, pct: 50, etaSeconds: null, stage: 'eval',
  })

  // cutAtStart drops a truncated first line
  expect(parseProgress('[progress] done=99 total=100\n[progress] done=1 total=10', true)).toEqual({
    done: 1, total: 10, pct: 10, etaSeconds: null, stage: null,
  })
})

test('parseRun preserves live_log and live log helpers format plain tail entries and fallback activity', () => {
  const kaggleRun = parseRun(JSON.stringify({
    id: '20261201-150000-7777',
    name: 'train_tiny',
    batch: 'gpu-exp',
    engine: 'kaggle',
    model: 'T4x2',
    pid: 7777,
    status: 'running',
    exit_code: null,
    started_at: 4200,
    ended_at: null,
    out: '/tmp/train_tiny.kaggle-out',
    live_log: '/tmp/train_tiny.kaggle-out/live.log',
  }), '20261201-150000-7777')
  expect(kaggleRun?.live_log).toBe('/tmp/train_tiny.kaggle-out/live.log')
  expect(parseRun(JSON.stringify({ ...RUN, live_log: '' }), RUN.id)?.live_log).toBe(undefined)

  const liveLines = [
    '@@KAGGLE_JOB_START@@',
    ...Array.from({ length: 13 }, (_, i) => `step ${i + 1}`),
    '[progress] part=gpu0 done=30 total=90 s=1.8 stage=render',
    '@@KAGGLE_KEEPALIVE@@',
  ].join('\n')
  const log = logFromTail(kaggleRun!, kaggleRun!.live_log!, liveLines, false)
  expect(log.basename).toBe('live.log')
  expect(log.earlier).toBe(2)
  expect(log.lines).toHaveLength(LOG_LINES)
  expect(log.lines[log.lines.length - 1]).toEqual([
    { text: '[progress] part=gpu0 done=30 total=90 s=1.8 stage=render', dimColor: true },
  ])
  expect(log.lines.flat().some(seg => seg.text.includes('@@'))).toBe(false)

  expect(activityFromLiveLog('@@MARKER@@\nloading weights\n\n@@END@@\n')).toBe('loading weights')
  expect(activityFromLiveLog('@@MARKER@@\n')).toBe(undefined)
})

test('live pane shows progress and last live line for running GPU workers, tails live.log on expand, and keeps sameValue on unchanged live.log', async ($, rawOn) => {
  const on = posixFsHooks(rawOn)
  const fixtureLog = [
    'setup line',
    '[progress] stage=bake',
    '[progress] part=gpu0 done=10 total=90 s=2.0 stage=render',
    '[progress] part=gpu1 done=12 total=90 s=1.5 stage=render',
    'noise [progress] broken done=x',
    '[progress] part=gpu0 done=30 total=90 s=1.8 stage=render',
  ].join('\n')
  const kaggleRun: RunRecord = {
    id: '20261201-160000-2001',
    name: 'train_tiny',
    batch: 'gpu-progress',
    engine: 'kaggle',
    model: 'T4x2',
    pid: 2001,
    status: 'running',
    exit_code: null,
    started_at: 4820,
    ended_at: null,
    out: '/fixtures/train_tiny',
    live_log: '/fixtures/train_tiny/live.log',
  }
  const colabRun: RunRecord = {
    id: '20261201-160001-2002',
    name: 'prep_data',
    batch: 'gpu-progress',
    engine: 'colab',
    model: 'V5E1',
    pid: 2002,
    status: 'running',
    exit_code: null,
    started_at: 4940,
    ended_at: null,
    out: '/fixtures/prep_data',
    live_log: '/fixtures/prep_data/live.log',
  }

  let runsList: RunRecord[] = [kaggleRun, colabRun]
  let kaggleLiveLog = [
    '@@KAGGLE_START@@',
    ...Array.from({ length: 10 }, (_, i) => `warmup ${i + 1}`),
    fixtureLog,
  ].join('\n')
  let colabLiveLog = '@@COLAB_GPU_READY@@\nepoch 0 downloading checkpoint\n\n'
  const kaggleFinalLog = JSON.stringify([
    { stream_name: 'stdout', time: 1, data: 'final kaggle summary\n' },
  ])
  const colabFinalLog = 'colab finished cleanly\n'

  const statCalls: string[] = []
  let now = 5003
  let tick = () => {}
  let timerReady = () => {}
  const firstTimer = new Promise<void>(resolve => { timerReady = resolve })

  on('command.register', () => ({ value: { command: 'codex-workers' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.usage', () => ({ value: CLAUDE_USAGE }))
  on('clock.every', () => new Promise<{ value: undefined }>(resolve => {
    tick = () => resolve({ value: undefined })
    timerReady()
  }))
  on('clock.now', () => ({ value: now * 1000 }))
  on('fs.list', (_, e) => {
    if (e.path === '/Users/test/.claude/codex-queue') return { value: [] }
    return {
      value: runsList.map(run => ({ name: run.id + '.json', kind: 'file' as const, size: 1, mtimeMs: 0, isLink: false })),
    }
  })
  on('fs.stat', (_, e) => {
    statCalls.push(e.path)
    return { value: { kind: 'file', size: 512, mtimeMs: 0, isLink: false } }
  })
  on('fs.read', (_, e) => {
    if (e.path.endsWith('/.claude-plugin/plugin.json')) return { value: JSON.stringify({ version: '0.2.15' }) }
    if (e.path === '/Users/test/.claude/plugins/installed_plugins.json') return { value: '{}' }
    if (e.path === kaggleRun.live_log) return { value: kaggleLiveLog }
    if (e.path === colabRun.live_log) return { value: colabLiveLog }
    if (e.path === '/fixtures/train_tiny/kaggle.log') return { value: kaggleFinalLog }
    if (e.path === '/fixtures/prep_data/colab.log') return { value: colabFinalLog }
    const found = runsList.find(run => e.path.endsWith('/' + run.id + '.json'))
    return { value: found ? JSON.stringify(found) : '' }
  })
  on('fs.write', () => ({ value: undefined }))
  on('process.run', (_, e) => {
    if (e.argv[0] === '/usr/bin/printenv') {
      return { value: { exitCode: 0, stdout: '/Users/test\n', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
    }
    return { value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('ui.panes', () => ({ value: [{ id: 'codex-workers', title: 'Codex workers', isShown: true, isFocused: true, isPlaced: true }] }))

  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await firstTimer
  const paneProps = {
    title: 'Codex workers', bodyColumns: 120, isFocused: true, placement: 'dock',
    scroll: { offset: 0, bodyRows: 40 }, view: {},
  } as const
  const paneUi = await $.ui.mount({
    plugin: 'codex-workers',
    component: 'Pane',
    requestId: 'codex-workers',
    surface: 'terminal',
    props: paneProps,
  })

  async function waitForBox(text: RegExp) {
    for (let attempt = 0; attempt < 20; attempt += 1) {
      const box = await paneUi.find({ type: 'Box', text })
      if (box) return box.text
      await paneUi.redraw()
    }
    throw new Error('Missing pane box ' + text)
  }

  async function buttonText(pattern: RegExp) {
    const texts = await paneUi.findAll({ type: 'Text' })
    return texts.find(item => pattern.test(item.text))?.text
  }

  async function press(key: string) {
    expect(await paneUi.press({ key })).not.toBe(undefined)
    await paneUi.redraw()
  }

  // Collapsed running workers: kaggle shows progress summary, colab shows last live line.
  tick()
  expect(await waitForBox(/render · 42\/180 · 23% · ETA 1:57/)).toContain('render · 42/180 · 23% · ETA 1:57')
  expect(await buttonText(/train_tiny/)).toBe('  ▸ ⠸ train_tiny  kaggle T4x2  03:03   render · 42/180 · 23% · ETA 1:57')
  expect(await buttonText(/prep_data/)).toBe('  ▸ ⠸ prep_data   colab V5E1  01:03   epoch 0 downloading checkpoint')
  expect(statCalls).toEqual([kaggleRun.live_log!, colabRun.live_log!])
  async function expectProgress() {
    const bars = await paneUi.findAll({ type: 'Progress' })
    if (bars.length) {
      expect(bars.map(({ props }) => [props.label, props.value, props.max, props.valueText, props.color])).toEqual([
        ['render', 42, 180, '42/180', 'claude'],
      ])
    } else {
      // Claude Code 2.1.334 lowers Progress to terminal Boxes before the test query sees it.
      expect(await paneUi.find({ type: 'Text', text: /^render 42\/180$/ })).not.toBe(undefined)
      const fill = (await paneUi.findAll({ type: 'Box' })).filter(item => item.props.backgroundColor === 'claude')
      expect(fill.map(item => item.props.width)).toEqual(['23%'])
    }
    const wrappers = (await paneUi.findAll({ type: 'Box' })).filter(item => item.props.paddingLeft === 5)
    expect(wrappers.map(item => item.props.height)).toEqual([1])
    expect(await paneUi.find({ type: 'Text', text: /^  42\/180$/ })).not.toBe(undefined)
  }
  async function expectNoProgress() {
    expect(await paneUi.findAll({ type: 'Progress' })).toEqual([])
    expect((await paneUi.findAll({ type: 'Box' })).filter(item => item.props.paddingLeft === 5)).toEqual([])
  }
  await expectProgress()
  await paneUi.redraw({ ...paneProps, bodyColumns: 40 })
  await expectProgress()
  await paneUi.redraw({ ...paneProps, bodyColumns: 39 })
  await expectNoProgress()
  await paneUi.redraw(paneProps)

  // Press train_tiny on the focused pane to expand: next poll reads live.log once (not twice) and renders dim lines.
  await press(kaggleRun.id)
  expect(await buttonText(/train_tiny/)).toMatch(/^  ▾ .*train_tiny/)
  statCalls.length = 0
  now = 5004
  tick()
  expect(await waitForBox(/\[progress\] part=gpu0 done=30 total=90 s=1\.8 stage=render/)).toContain('stage=render')
  expect(statCalls).toEqual([kaggleRun.live_log!, colabRun.live_log!])
  expect((await paneUi.find({ type: 'Text', text: /^\[progress\] part=gpu0 done=30/ }))?.props.dimColor).toBe(true)
  expect(await paneUi.find({ type: 'Box', text: /@@KAGGLE_START@@/ })).toBe(undefined)
  expect(await waitForBox(/full log: live\.log/)).toContain('… 4 earlier steps · full log: live.log')

  // Unchanged live.log produces structurally equal worker state (sameValue keeps the current value).
  const firstSnapshot: Worker = {
    record: kaggleRun,
    activity: activityFromLiveLog(kaggleLiveLog) ?? '',
    lostAt: null,
    resultLine: '',
    log: logFromTail(kaggleRun, kaggleRun.live_log!, kaggleLiveLog, false),
    progress: parseProgress(kaggleLiveLog),
  }
  const secondSnapshot: Worker = {
    record: kaggleRun,
    activity: activityFromLiveLog(kaggleLiveLog) ?? '',
    lostAt: null,
    resultLine: '',
    log: logFromTail(kaggleRun, kaggleRun.live_log!, kaggleLiveLog, false),
    progress: parseProgress(kaggleLiveLog),
  }
  expect(sameValue(firstSnapshot, secondSnapshot)).toBe(true)

  // When finished, expanded kaggle worker falls back to final kaggle.log and shows finished summary;
  // an identical subsequent poll leaves state unchanged via sameValue.
  runsList = [
    { ...kaggleRun, status: 'done', exit_code: 0, ended_at: 5005 },
    { ...colabRun, status: 'done', exit_code: 0, ended_at: 5005 },
  ]
  statCalls.length = 0
  now = 5005
  tick()
  expect(await waitForBox(/final kaggle summary/)).toContain('final kaggle summary')
  expect(await waitForBox(/done · 03:05/)).toContain('done · 03:05')
  expect(statCalls).toEqual(['/fixtures/train_tiny/kaggle.log'])
  expect(await buttonText(/prep_data/)).toBe('  ▸ ✓ prep_data   colab V5E1  01:05   exit 0')
  await expectNoProgress()

  // Subsequent idle poll with unchanged logs keeps the current state (sameValue).
  const finishedA = { ...firstSnapshot, record: runsList[0]!, activity: '', progress: undefined, log: logFromTail(runsList[0]!, '/fixtures/train_tiny/kaggle.log', kaggleFinalLog, false) }
  const finishedB = { ...secondSnapshot, record: runsList[0]!, activity: '', progress: undefined, log: logFromTail(runsList[0]!, '/fixtures/train_tiny/kaggle.log', kaggleFinalLog, false) }
  expect(sameValue([finishedA], [finishedB])).toBe(true)

  await paneUi.unmount()
})

// ---- Windows port ----------------------------------------------------------------------------

test('run records accept absolute POSIX and Windows drive paths only', () => {
  for (const path of ['/x', 'C:/x', 'C:\\x']) {
    const record = { ...RUN, events: path, result: path }
    expect(parseRun(JSON.stringify(record), RUN.id)).toEqual(record)
  }
  for (const path of ['x', 'C:x']) {
    expect(parseRun(JSON.stringify({ ...RUN, events: path }), RUN.id)).toBe(undefined)
    expect(parseRun(JSON.stringify({ ...RUN, result: path }), RUN.id)).toBe(undefined)
  }
})

for (const bashOverride of [false, true]) test(
  `on Windows, scripts, liveness and the usage-file move run through Git Bash (override: ${bashOverride})`,
  async ($, rawOn) => {
    const on = posixFsHooks(rawOn)
    const GIT_BASH = bashOverride ? 'D:/Git/bin/bash.exe' : 'C:/Program Files/Git/bin/bash.exe'
    const home = 'C:/Users/test'
    const record = { ...RUN, events: 'C:' + RUN.events, result: 'C:' + RUN.result }
    const calls: string[][] = []
    const ok = (stdout = '') => ({ value: { exitCode: 0, stdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } })
    let tick = () => {}
    let timerRegistered = () => {}
    const firstTimer = new Promise<void>(resolve => { timerRegistered = resolve })
    on('session.machine', () => ({
      value: { sysname: 'Windows_NT', release: '10.0', machine: 'x86_64', packageManagers: [], runtimes: [] },
    }))
    on('env.get', (_, e) => {
      // Windows sessions often have no HOME; the plugin falls back to USERPROFILE.
      const env: Record<string, string> = { USERPROFILE: 'C:\\Users\\test' }
      if (bashOverride) env.CLAUDE_CODE_GIT_BASH_PATH = 'D:\\Git\\bin\\bash.exe'
      return { value: env[e.name] }
    })
    on('command.register', () => ({ value: { command: 'codex-workers' } }))
    on('session.start', (_, e) => ({ cwd: e.cwd }))
    on('session.usage', () => ({ value: CLAUDE_USAGE }))
    on('session.measure', (_, e) => ({ changed: e.changed }))
    on('clock.every', () => new Promise<{ value: undefined }>(resolve => {
      tick = () => resolve({ value: undefined })
      timerRegistered()
    }))
    on('clock.now', () => ({ value: 5000 * 1000 }))
    on('fs.list', (_, e) => {
      if (e.path.endsWith('/codex-queue')) return { value: [] }
      expect(e.path).toBe(posixPath(home + '/.claude/codex-runs'))
      return { value: [{ name: RUN.id + '.json', kind: 'file', size: 1, mtimeMs: 0, isLink: false }] }
    })
    on('fs.stat', () => ({ value: { kind: 'file', size: 100, mtimeMs: 0, isLink: false } }))
    on('fs.read', (_, e) => {
      if (e.path.endsWith('/.claude-plugin/plugin.json')) return { value: JSON.stringify({ version: '0.3.1' }) }
      if (e.path.endsWith('/installed_plugins.json')) return { value: '{}' }
      if (e.path === posixPath(record.events)) return { value: event({ type: 'command_execution', command: 'ls' }) + '\n' }
      if (e.path === posixPath(record.result)) return { value: 'Done' }
      expect(e.path).toBe(posixPath(home + '/.claude/codex-runs/' + RUN.id + '.json'))
      return { value: JSON.stringify(record) }
    })
    on('fs.write', () => ({ value: undefined }))
    on('ui.panes', () => ({ value: [] }))
    on('ui.open', () => ({ value: { isPlaced: true } }))
    on('process.run', (_, e) => {
      calls.push([...e.argv])
      expect(e.argv[0]).toBe(GIT_BASH)
      if (e.argv[1] === '-c' && e.argv[2]?.startsWith('kill -0')) return ok()
      if (e.argv[1]?.endsWith('/codex-usage.sh')) return ok('5-hour window: 9% used, resets Sat Nov 21 23:10\nSTATUS=OK')
      if (e.argv[1]?.endsWith('/compute-usage.sh')) return ok('')
      return ok()
    })

    await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
    await firstTimer
    for (let i = 0; i < 3; i++) {
      tick()
      for (let j = 0; j < 50 && !calls.some(c => c[2] === 'kill -0 4242'); j++) await new Promise(r => setTimeout(r, 10))
    }

    // No macOS-only binaries on Windows.
    expect(calls.some(c => /^\/(usr\/)?bin\//.test(c[0] ?? ''))).toBe(false)
    // claude-usage.json is renamed into place by Git Bash's mv.
    expect(calls).toContainEqual([GIT_BASH, '-c', 'mv -f -- "$1" "$2"', 'mv',
      home + '/.claude/claude-usage.json.tmp', home + '/.claude/claude-usage.json'])
    // codex-usage.sh runs through Git Bash, from USERPROFILE.
    expect(calls).toContainEqual([GIT_BASH, home + '/.claude/skills/codex/scripts/codex-usage.sh'])
    // The recorded pid is an MSYS pid, so liveness asks Git Bash.
    expect(calls).toContainEqual([GIT_BASH, '-c', 'kill -0 4242'])
    // Gemini runs on Windows too: gemini-usage.sh is polled through Git Bash, from USERPROFILE.
    expect(calls).toContainEqual([GIT_BASH, home + '/.claude/skills/codex/scripts/gemini-usage.sh'])
  })

// --- The optional where-am-i panel at the top of the pane, and the band beside another plugin's row ---

const PANEL_NOW = 5000
const SUMMARY = { plugin: 'where-am-i', component: 'summary' } as const

/** Everything beneath the plugin for a pane with one running worker. `sleeps` holds each wait's length and its release. */
function panelFixture(rawOn: On) {
  const on = posixFsHooks(rawOn)
  const sleeps: { ms: number; release: () => void }[] = []
  const clock = { now: PANEL_NOW }
  let tick = () => {}
  let sleepStarted = () => {}
  let timerReady = () => {}
  const firstTimer = new Promise<void>(resolve => { timerReady = resolve })
  on('command.register', () => ({ value: { command: 'codex-workers' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.usage', () => ({ value: CLAUDE_USAGE }))
  on('clock.every', () => new Promise<{ value: undefined }>(resolve => {
    tick = () => resolve({ value: undefined })
    timerReady()
  }))
  on('clock.now', () => ({ value: clock.now * 1000 }))
  on('clock.sleep', (_, e) => new Promise<{ value: undefined }>(resolve => {
    sleeps.push({ ms: e.ms, release: () => resolve({ value: undefined }) })
    sleepStarted()
  }))
  on('fs.list', (_, e) => ({
    value: e.path === '/Users/test/.claude/codex-queue' ? []
      : [{ name: RUN.id + '.json', kind: 'file' as const, size: 1, mtimeMs: 0, isLink: false }],
  }))
  on('fs.stat', () => ({ value: { kind: 'file', size: 200, mtimeMs: 0, isLink: false } }))
  on('fs.read', (_, e) => {
    if (e.path.endsWith('/.claude-plugin/plugin.json')) return { value: JSON.stringify({ version: '0.3.4' }) }
    if (e.path === '/Users/test/.claude/plugins/installed_plugins.json') return { value: '{}' }
    return { value: e.path.endsWith('/' + RUN.id + '.json') ? JSON.stringify(RUN) : '' }
  })
  on('fs.write', () => ({ value: undefined }))
  on('process.run', (_, e) => ({
    value: {
      exitCode: 0, stdout: e.argv[0] === '/usr/bin/printenv' ? '/Users/test\n' : '', stderr: '',
      isStdoutTruncated: false, isStderrTruncated: false,
    },
  }))
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('ui.panes', () => ({ value: [{ id: 'codex-workers', title: 'Codex workers', isShown: true, isFocused: false, isPlaced: true }] }))
  return {
    clock, sleeps,
    nextSleep: () => new Promise<void>(resolve => { sleepStarted = resolve }),
    async start($: Engine) {
      await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
      await firstTimer
      tick()
    },
  }
}

function panelPane(bodyColumns: number) {
  return {
    plugin: 'codex-workers', component: 'Pane', requestId: 'codex-workers', surface: 'terminal',
    props: {
      title: 'Codex workers', bodyColumns, isFocused: false, placement: 'dock',
      scroll: { offset: 0, bodyRows: 30 }, view: {},
    },
  } as const
}

type Drawn = { find: (query: { type: string; text?: RegExp }) => Promise<{ text: string } | undefined>; redraw: () => Promise<unknown> }

/** The pane's whole text, once the poll has put the worker's row in it. */
async function paneText(ui: Drawn) {
  for (let attempt = 0; attempt < 20; attempt += 1) {
    if (await ui.find({ type: 'Box', text: /impl/ })) return (await ui.find({ type: 'Box' }))?.text ?? ''
    await ui.redraw()
  }
  throw new Error('The worker row never appeared')
}

for (const columns of [100, 44]) {
  test(`the where-am-i panel sits above the unchanged workers pane at width ${columns}`, async ($, rawOn) => {
    const fixture = panelFixture(rawOn)
    let isInstalled = false
    const asked: unknown[] = []
    rawOn('ui.render', SUMMARY, ($, e, next) => {
      if (!isInstalled) return next(e)
      asked.push(e.props)
      const { Box, Text } = $.ui.resolve(e)
      return <Box flexDirection="column"><Text>This conversation</Text><Text>Projects</Text></Box>
    })
    await fixture.start($)
    const ui = await $.ui.mount(panelPane(columns))
    const without = await paneText(ui)
    expect(without).toMatch(/^WORKERS /)
    expect(without).toMatch(/impl[\s\S]*USAGE /)

    isInstalled = true
    await ui.redraw()
    expect(await paneText(ui)).toBe('This conversationProjects' + without)
    expect(asked.length > 0).toBe(true)
    for (const props of asked) expect(props).toEqual({ columns })
    await ui.unmount()
  })
}

test('a where-am-i that never answers is left out after the limit and asked again later', async ($, rawOn) => {
  const { clock, sleeps, nextSleep, start } = panelFixture(rawOn)
  let mode: 'answers' | 'hangs' = 'answers'
  let asks = 0
  rawOn('ui.render', SUMMARY, ($, e) => {
    asks += 1
    if (mode === 'hangs') return new Promise<never>(() => {})
    const { Text } = $.ui.resolve(e)
    return <Text>This conversation</Text>
  })
  await start($)
  const ui = await $.ui.mount(panelPane(100))
  const withPanel = await paneText(ui)
  expect(withPanel).toMatch(/^This conversationWORKERS /)

  mode = 'hangs'
  asks = 0
  sleeps.length = 0
  const waiting = nextSleep()
  let isDrawn = false
  const stuck = ui.redraw().then(() => { isDrawn = true })
  await waiting
  expect(sleeps.map(sleep => sleep.ms)).toEqual([2000])
  expect(isDrawn).toBe(false)
  sleeps[0]?.release()
  await stuck
  expect(await paneText(ui)).toBe(withPanel.replace('This conversation', ''))
  expect(asks).toBe(1)

  // Within the pause the pane draws at once, without asking or waiting again.
  clock.now = PANEL_NOW + 29
  await ui.redraw()
  expect(asks).toBe(1)
  expect(sleeps.length).toBe(1)
  expect(await paneText(ui)).toMatch(/^WORKERS /)

  // After it, a where-am-i that recovered comes back.
  mode = 'answers'
  clock.now = PANEL_NOW + 30
  await ui.redraw()
  expect(asks).toBe(2)
  expect(await paneText(ui)).toMatch(/^This conversationWORKERS /)
  await ui.unmount()
})

// Runs in its own environment, so it uses nothing from this file.
const NEIGHBOUR: Plugin = {
  name: 'where-am-i',
  register: on => {
    on('ui.render', { component: 'AbovePrompt' }, async ($, e) => {
      const { Text } = $.ui.resolve(e)
      return <Text>neighbour row</Text>
    })
  },
}

test("the band keeps its own row and leaves another plugin's row alone", { plugins: [NEIGHBOUR] }, async ($, rawOn) => {
  await panelFixture(rawOn).start($)
  for (const plugin of ['codex-workers', 'where-am-i']) {
    const ui = await $.ui.mount({
      plugin, component: 'AbovePrompt', surface: 'terminal',
      props: {
        bodyColumns: 100, hasSurvey: false, isCollapsed: false, isWorking: false,
        maxRows: 4, scroll: { offset: 0, bodyRows: 4 }, view: {},
      },
    })
    const text = (await ui.findAll({ type: 'Text' })).map(item => item.text).join('')
    expect(text.split('neighbour row').length - 1).toBe(1)
    expect(text.split('Claude 5h 23%').length - 1).toBe(1)
    await ui.unmount()
  }
})
