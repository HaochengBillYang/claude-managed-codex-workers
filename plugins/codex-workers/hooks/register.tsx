import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register, RenderElement, SessionUsage } from 'claude-code'

import type {
  ClaudeUsage,
  ClaudeUsageWindow,
  CodexUsage,
  ColabCompute,
  ComputeUsage,
  KaggleCompute,
  KaggleQuotaWindow,
  LocalCompute,
  LogSegment,
  ProgressInfo,
  RunRecord,
  RunStatus,
  UsageWindow,
  VersionDrift,
  Worker,
  WorkerLog,
} from '../types'

export type { ProgressInfo }

const PANE = 'codex-workers'
const TITLE = 'Codex workers'
// Resolved from $HOME at session.start so the mod works on any machine.
let RUNS_DIR = ''
let USAGE_SCRIPT = ''
let GEMINI_USAGE_SCRIPT = ''
let COMPUTE_USAGE_SCRIPT = ''
// Windows: .sh scripts and MSYS pids need Git Bash; elsewhere this stays empty.
let GIT_BASH = ''
const DEFAULT_GIT_BASH = 'C:/Program Files/Git/bin/bash.exe'
const RUN_FILE = /^\d{8}-\d{6}-\d+\.json$/
// Run records hold absolute paths: /Users/... on macOS, C:/Users/... on Windows.
const ABSOLUTE_PATH = /^(?:\/|[A-Za-z]:[\\/])/
/** argv for running a .sh script: direct on macOS, through Git Bash on Windows. */
function scriptArgv(script: string, ...args: string[]): string[] {
  return GIT_BASH ? [GIT_BASH, script, ...args] : [script, ...args]
}
/** Git Bash startup is slower than exec on macOS; give scripts more time there. */
function scriptTimeout(ms: number): number {
  return GIT_BASH ? Math.max(ms, 15000) : ms
}
const TAIL_BYTES = 64 * 1024
export const LOG_LINES = 12
const PANE_WINDOW = 30 * 60
const BAND_WINDOW = 60
const SPINNER = Array.from('⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏')
const WEEKDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat']
const DRIFT_INTERVAL = 60
const QUEUE_INTERVAL = 5
const COMPUTE_INTERVAL = 300
const COMPUTE_TIMEOUT_MS = 60_000
const COMPUTE_STALE_SECONDS = 15 * 60
const UNKNOWN_USAGE: CodexUsage = {
  fiveHour: null,
  weekly: null,
  resets: null,
  advice: null,
  status: 'UNKNOWN',
  until: null,
  reason: null,
}

const runs = atom({ plugin: 'codex-workers', key: 'runs' } as const,
  { now: 0, workers: [] }, { shape: 'runs-1' })
const usage = atom({ plugin: 'codex-workers', key: 'usage' } as const,
  UNKNOWN_USAGE, { shape: 'usage-2' })
const geminiUsage = atom({ plugin: 'codex-workers', key: 'geminiUsage' } as const,
  null as CodexUsage | null, { shape: 'gemini-usage-1' })
const claudeUsage = atom({ plugin: 'codex-workers', key: 'claudeUsage' } as const,
  { fiveHour: null, weekly: null, contextPercent: null, costUsd: null }, { shape: 'claude-usage-1' })
const compute = atom({ plugin: 'codex-workers', key: 'compute' } as const,
  null as ComputeUsage | null, { shape: 'compute-1' })
const seenIds = atom({ plugin: 'codex-workers', key: 'seenIds' } as const,
  [], { shape: 'seen-1' })
const expanded = atom({ plugin: 'codex-workers', key: 'expanded' } as const,
  [], { shape: 'expanded-1' })
const drift = atom({ plugin: 'codex-workers', key: 'drift' } as const, null)
const paneOpen = atom({ plugin: 'codex-workers', key: 'paneOpen' } as const, false)
const queue = atom({ plugin: 'codex-workers', key: 'queue' } as const,
  { queued: 0 }, { shape: 'queue-1' })
const notified = atom({ plugin: 'codex-workers', key: 'notified' } as const,
  { status: 'UNKNOWN', advice: null }, { shape: 'notified-1' })

async function openPane($: EngineInterface) {
  const opened = await $.ui.open({ id: PANE, title: TITLE })
  await update($, paneOpen, current => sameValue(current, true) ? current : true)
  return opened
}

/** Structural equality for state writes: returning the current value lets the engine skip a redraw. */
export function sameValue(a: unknown, b: unknown): boolean {
  if (a === b) return true
  try { return JSON.stringify(a) === JSON.stringify(b) } catch { return false }
}

async function readRenderState($: EngineInterface) {
  const [{ workers, now }, codex, gemini, claude, versionDrift, { queued }, computeSnapshot, expandedIds] = await Promise.all([
    read($, runs), read($, usage), read($, geminiUsage), read($, claudeUsage), read($, drift), read($, queue),
    read($, compute), read($, expanded),
  ])
  return { workers, now, codex, gemini, claude, versionDrift, queued, compute: computeSnapshot, expandedIds }
}

function object(value: unknown): Record<string, unknown> | undefined {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    ? value as Record<string, unknown>
    : undefined
}

function json(text: string): Record<string, unknown> | undefined {
  try {
    return object(JSON.parse(text))
  } catch {
    return undefined
  }
}

function version(value: unknown): string | undefined {
  return typeof value === 'string' && /^\d+(?:\.\d+)*$/.test(value) ? value : undefined
}

export function isNewerVersion(installed: unknown, loaded: unknown): boolean {
  const newer = version(installed)?.split('.').map(part => BigInt(part))
  const older = version(loaded)?.split('.').map(part => BigInt(part))
  if (!newer || !older) return false
  for (let i = 0; i < Math.max(newer.length, older.length); i += 1) {
    const a = newer[i] ?? 0n
    const b = older[i] ?? 0n
    if (a !== b) return a > b
  }
  return false
}

async function readJson(readFile: (path: string) => Promise<string>, path: string) {
  try {
    return json(await readFile(path))
  } catch {
    return undefined
  }
}

async function countQueued($: EngineInterface, dir: string): Promise<number> {
  const entries = await $.fs.list(dir).catch(() => [])
  const tasks = await Promise.all(entries.filter(entry => entry.kind === 'file' && entry.name.endsWith('.json'))
    .map(entry => readJson(path => $.fs.read(path), dir + '/' + entry.name)))
  return tasks.filter(task => task?.status === 'queued').length
}

export async function detectDrift(
  readFile: (path: string) => Promise<string>, home: string, loaded: string | undefined,
): Promise<VersionDrift | null> {
  if (!home || !loaded) return null
  const registry = await readJson(readFile, home + '/.claude/plugins/installed_plugins.json')
  const plugins = object(registry?.plugins)
  const key = plugins && Object.keys(plugins).find(name => name.startsWith('codex-workers@'))
  const entries = key ? plugins?.[key] : undefined
  if (!Array.isArray(entries)) return null
  const entry = entries.find(item => object(item)?.scope === 'user') ?? entries[0]
  const installed = version(object(entry)?.version)
  return installed && isNewerVersion(installed, loaded) ? { loaded, installed } : null
}

function isGpuEngine(engine: RunRecord['engine']): boolean {
  return engine === 'colab' || engine === 'kaggle'
}

export function parseRun(text: string, id: string): RunRecord | undefined {
  const run = json(text)
  if (!run || run.id !== id) return undefined
  const { name, batch, engine, effort, model, sandbox, pid, status, started_at, ended_at,
    exit_code, events, result, brief, failure, handed_off_to, out, quota, live_log, tokens } = run
  const validEngine = engine === 'codex' || engine === 'gemini' || engine === 'colab' || engine === 'kaggle'
  const isGpu = isGpuEngine(validEngine ? engine : undefined)
  const hasEffort = effort === 'low' || effort === 'medium' || effort === 'high' || effort === 'xhigh'
  const totalTokens = object(tokens)?.total_tokens
  const hasTokens = typeof totalTokens === 'number' && Number.isFinite(totalTokens) && totalTokens >= 0
  const hasSandbox = sandbox === 'read-only' || sandbox === 'workspace-write'
  const hasEvents = typeof events === 'string' && ABSOLUTE_PATH.test(events)
  const hasResult = typeof result === 'string' && ABSOLUTE_PATH.test(result)
  if (typeof name !== 'string' || typeof batch !== 'string'
    || (!isGpu && (!hasEffort || !hasSandbox || !hasEvents || !hasResult))
    || typeof pid !== 'number' || !Number.isSafeInteger(pid) || pid <= 0
    || (status !== 'running' && status !== 'done' && status !== 'failed' && status !== 'killed')
    || typeof started_at !== 'number' || !Number.isFinite(started_at)
    || (ended_at !== null && (typeof ended_at !== 'number' || !Number.isFinite(ended_at)))
    || (exit_code !== null && (typeof exit_code !== 'number' || !Number.isInteger(exit_code)))) return undefined
  return {
    id, name, batch,
    ...(validEngine ? { engine } : {}),
    ...(hasEffort ? { effort } : {}),
    // Older records have no model; keep them and simply omit it.
    ...(typeof model === 'string' && model ? { model } : {}),
    ...(hasSandbox ? { sandbox } : {}),
    pid, status, started_at, ended_at, exit_code,
    ...(hasEvents ? { events } : {}),
    ...(hasResult ? { result } : {}),
    ...(typeof brief === 'string' && brief ? { brief } : {}),
    ...(typeof failure === 'string' && failure ? { failure } : {}),
    ...(typeof handed_off_to === 'string' && handed_off_to ? { handed_off_to } : {}),
    ...(typeof out === 'string' && out ? { out } : {}),
    ...(typeof quota === 'string' && quota ? { quota } : {}),
    ...(typeof live_log === 'string' && live_log ? { live_log } : {}),
    ...(hasTokens ? { tokens: totalTokens } : {}),
  }
}

/** Compact model label for the pane: "gpt-6.3-astra" -> "astra", "gemini-4-hydrogen-low" -> "hyd-low". */
export function shortModel(model: string): string {
  const codex = model.match(/^gpt-6\.[23]-(.+)$/)
  if (codex) return codex[1]!
  if (/^gemini-4-hydrogen-./.test(model)) return 'hyd-' + model.slice('gemini-4-hydrogen-'.length)
  return model
}

function firstLine(text: string): string {
  return text.split(/\r?\n/, 1)[0]?.trim() ?? ''
}

function firstNonEmptyLine(text: string): string {
  return text.split(/\r?\n/).map(line => line.trim()).find(Boolean) ?? ''
}

function cleanLine(text: string): string {
  return text.replace(/[\u0000-\u001f\u007f-\u009f]/g, ' ').trimEnd()
}

function cleanCodexCommand(raw: string): string {
  const stripped = raw.trim().replace(/^\/bin\/zsh -lc\s+/, '').replace(/^(['"])([\s\S]*)\1$/, '$2')
  return stripped.replace(/\s*\r?\n\s*/g, ' ').trim()
}

function extractFilePaths(item: Record<string, unknown>): string[] {
  if (!Array.isArray(item.changes)) return []
  return item.changes.flatMap(change => {
    const path = object(change)?.path
    return typeof path === 'string' && path ? [path] : []
  })
}

function codexActivity(event: Record<string, unknown>): string | undefined {
  if (event.type !== 'item.started' && event.type !== 'item.updated'
    && event.type !== 'item.completed') return undefined
  const item = object(event.item)
  if (!item || typeof item.type !== 'string' || !item.type) return undefined

  switch (item.type) {
    case 'command_execution': {
      if (typeof item.command !== 'string') return undefined
      const command = cleanCodexCommand(item.command)
      return command ? '$ ' + command : undefined
    }
    case 'agent_message': {
      const line = typeof item.text === 'string' ? firstLine(item.text) : ''
      return line || undefined
    }
    case 'file_change': {
      const paths = extractFilePaths(item)
      return paths.length ? 'edit ' + paths.join(', ') : 'file_change'
    }
    case 'reasoning':
      return 'thinking…'
    default:
      return item.type
  }
}

function geminiActivity(event: Record<string, unknown>): string | undefined {
  if (event.event !== 'step_update') return undefined
  const step = object(event.step_update)
  if (!step || typeof step.step_type !== 'string') return undefined
  if (step.step_type === 'tool') {
    return typeof step.tool_name === 'string' && step.tool_name ? 'tool ' + step.tool_name : undefined
  }
  if (step.step_type === 'agent_response') {
    const line = typeof step.text_delta === 'string' ? firstLine(step.text_delta) : ''
    return line || undefined
  }
  return undefined
}

export function activityFromEvents(tail: string, cutAtStart = false): string | undefined {
  const lines = tail.split('\n')
  for (let index = lines.length - 1; index >= Number(cutAtStart); index -= 1) {
    const event = json(lines[index] ?? '')
    if (!event) continue
    const activity = codexActivity(event) ?? geminiActivity(event)
    if (activity) return activity
  }
  return undefined
}

function commandSegments(command: string, exitCode: number | null, running: boolean): Segment[] {
  const cmd = cleanLine(command)
  if (exitCode !== null) {
    if (exitCode !== 0) {
      return [{ text: '$ ' + cmd + ' ', dimColor: true }, { text: '→ exit ' + exitCode, color: 'red' }]
    }
    return [{ text: '$ ' + cmd + ' → exit 0', dimColor: true }]
  }
  return [{ text: '$ ' + cmd + (running ? ' → running' : ''), dimColor: true }]
}

function codexItemSegments(eventType: string, item: Record<string, unknown>): Segment[] | undefined {
  if (typeof item.type !== 'string' || !item.type) return undefined
  switch (item.type) {
    case 'command_execution': {
      if (typeof item.command !== 'string') return undefined
      const command = cleanCodexCommand(item.command)
      if (!command) return undefined
      const exitCode = typeof item.exit_code === 'number' && Number.isInteger(item.exit_code) ? item.exit_code : null
      const running = exitCode === null && (eventType === 'item.started' || item.status === 'in_progress')
      return commandSegments(command, exitCode, running)
    }
    case 'file_change': {
      const paths = extractFilePaths(item)
      return [{ text: cleanLine('✎ ' + (paths.length ? paths.join(', ') : 'file_change')), dimColor: true }]
    }
    case 'agent_message': {
      const line = typeof item.text === 'string' ? firstNonEmptyLine(item.text) : ''
      return line ? [{ text: cleanLine('“' + line + '”'), dimColor: true }] : undefined
    }
    case 'reasoning':
      return undefined
    default:
      return [{ text: cleanLine('· ' + item.type), dimColor: true }]
  }
}

export function codexLogEntries(tail: string, cutAtStart = false): Segment[][] {
  const lines = tail.split(/\r?\n/)
  const entries: Segment[][] = []
  const byId = new Map<string, number>()
  for (let index = Number(cutAtStart); index < lines.length; index += 1) {
    const event = json(lines[index] ?? '')
    if (!event) continue
    if (event.type !== 'item.started' && event.type !== 'item.updated' && event.type !== 'item.completed') continue
    const item = object(event.item)
    if (!item) continue
    const segments = codexItemSegments(event.type, item)
    if (!segments) continue
    const id = typeof item.id === 'string' && item.id ? item.id : undefined
    if (id !== undefined) {
      const existing = byId.get(id)
      if (existing !== undefined) {
        entries[existing] = segments
        continue
      }
      byId.set(id, entries.length)
    }
    entries.push(segments)
  }
  return entries
}

type GeminiStep =
  | { kind: 'tool'; toolName: string; commandLine: string; path: string; state: string; output: string }
  | { kind: 'agent_response'; text: string }

function parseGeminiExit(output: string): number | null {
  const match = output.match(/Command exited with code (-?\d+)\./)
  return match ? Number(match[1]) : null
}

function geminiStepSegments(step: GeminiStep): Segment[] | undefined {
  if (step.kind === 'agent_response') {
    const line = firstNonEmptyLine(step.text)
    return line ? [{ text: cleanLine('“' + line + '”'), dimColor: true }] : undefined
  }
  const name = step.toolName
  if (name === 'run_command') {
    if (!step.commandLine) return [{ text: '· run_command', dimColor: true }]
    const command = step.commandLine.replace(/\s*\r?\n\s*/g, ' ').trim()
    const exitCode = step.state === 'DONE' ? parseGeminiExit(step.output) : null
    return commandSegments(command, exitCode, step.state === 'ACTIVE')
  }
  if (name === 'edit_file') {
    return [{ text: cleanLine(step.path ? '✎ ' + step.path : '✎ edit_file'), dimColor: true }]
  }
  if (name === 'read_file') {
    return [{ text: cleanLine(step.path ? '· read ' + step.path : '· read_file'), dimColor: true }]
  }
  return name ? [{ text: cleanLine('· ' + name), dimColor: true }] : undefined
}

export function geminiLogEntries(tail: string, cutAtStart = false): Segment[][] {
  const lines = tail.split(/\r?\n/)
  const steps: GeminiStep[] = []
  const byStepIndex = new Map<number, number>()
  for (let index = Number(cutAtStart); index < lines.length; index += 1) {
    const event = json(lines[index] ?? '')
    if (!event || event.event !== 'step_update') continue
    const step = object(event.step_update)
    if (!step || typeof step.step_type !== 'string') continue
    const stepIndex = typeof step.step_index === 'number' && Number.isFinite(step.step_index)
      ? step.step_index
      : undefined
    if (step.step_type === 'agent_response') {
      const delta = typeof step.text_delta === 'string' ? step.text_delta : ''
      const existingIdx = stepIndex !== undefined ? byStepIndex.get(stepIndex) : undefined
      const existing = existingIdx !== undefined ? steps[existingIdx] : undefined
      if (existing && existing.kind === 'agent_response') {
        existing.text += delta
      } else {
        if (stepIndex !== undefined) byStepIndex.set(stepIndex, steps.length)
        steps.push({ kind: 'agent_response', text: delta })
      }
      continue
    }
    if (step.step_type === 'tool') {
      const toolInfo = object(step.tool_info)
      const toolName = typeof step.tool_name === 'string' && step.tool_name
        ? step.tool_name
        : typeof toolInfo?.name === 'string' ? toolInfo.name : ''
      const params = object(toolInfo?.parameters) ?? object(step.parameters)
      const commandLine = typeof params?.CommandLine === 'string' ? params.CommandLine : ''
      const path = typeof params?.Path === 'string' ? params.Path
        : typeof params?.path === 'string' ? params.path : ''
      const state = typeof step.state === 'string' ? step.state : ''
      const output = typeof toolInfo?.output === 'string' ? toolInfo.output : ''
      const existingIdx = stepIndex !== undefined ? byStepIndex.get(stepIndex) : undefined
      const existing = existingIdx !== undefined ? steps[existingIdx] : undefined
      if (existing && existing.kind === 'tool') {
        if (toolName) existing.toolName = toolName
        if (commandLine) existing.commandLine = commandLine
        if (path) existing.path = path
        if (state) existing.state = state
        if (output) existing.output = output
      } else {
        if (stepIndex !== undefined) byStepIndex.set(stepIndex, steps.length)
        steps.push({ kind: 'tool', toolName, commandLine, path, state, output })
      }
    }
  }
  return steps.flatMap(step => {
    const segments = geminiStepSegments(step)
    return segments ? [segments] : []
  })
}

const MARKER_LINE = /^\s*@@[^@]+@@/
const PROGRESS_TOKEN = /(?:^|\s)\[progress\]\s+(.+)$/

type ProgressPart = { done: number; total: number; s: number | null }

function parseIntField(value: string): number | undefined {
  if (!/^\d+$/.test(value)) return undefined
  const n = Number(value)
  return Number.isSafeInteger(n) ? n : undefined
}

function parseFloatField(value: string): number | undefined {
  if (!/^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/.test(value)) return undefined
  const n = Number(value)
  return Number.isFinite(n) && n >= 0 ? n : undefined
}

/** Parse `[progress]` status lines from a live log into aggregated progress and ETA. */
export function parseProgress(text: string, cutAtStart = false): ProgressInfo | null {
  const lines = text.split(/\r?\n/)
  const parts = new Map<string, ProgressPart>()
  let stage: string | null = null

  for (let index = Number(cutAtStart); index < lines.length; index += 1) {
    const raw = lines[index] ?? ''
    if (MARKER_LINE.test(raw)) continue
    const match = raw.match(PROGRESS_TOKEN)
    if (!match) continue
    const fieldsText = match[1]?.trim() ?? ''
    if (!fieldsText) continue

    let part = 'main'
    let doneRaw: string | undefined
    let totalRaw: string | undefined
    let sRaw: string | undefined
    let stageRaw: string | undefined

    for (const token of fieldsText.split(/\s+/)) {
      const eq = token.indexOf('=')
      if (eq <= 0) continue
      const key = token.slice(0, eq)
      const value = token.slice(eq + 1)
      switch (key) {
        case 'part': if (value) part = value; break
        case 'done': doneRaw = value; break
        case 'total': totalRaw = value; break
        case 's': sRaw = value; break
        case 'stage': if (value) stageRaw = value; break
      }
    }

    if (doneRaw === undefined && totalRaw === undefined) {
      if (sRaw === undefined && stageRaw !== undefined) stage = stageRaw
      continue
    }

    const done = doneRaw !== undefined ? parseIntField(doneRaw) : undefined
    const total = totalRaw !== undefined ? parseIntField(totalRaw) : undefined
    if (done === undefined || total === undefined || total <= 0) continue

    const s = sRaw !== undefined ? parseFloatField(sRaw) ?? null : null
    parts.set(part, { done, total, s })
    if (stageRaw !== undefined) stage = stageRaw
  }

  if (parts.size === 0) {
    return stage !== null ? { done: null, total: null, pct: null, etaSeconds: null, stage } : null
  }

  let done = 0
  let total = 0
  let maxEta: number | null = null
  for (const p of parts.values()) {
    done += p.done
    total += p.total
    if (p.s !== null) {
      const eta = Math.max(0, p.total - p.done) * p.s
      if (maxEta === null || eta > maxEta) maxEta = eta
    }
  }

  return {
    done,
    total,
    pct: Math.floor((100 * done) / total),
    etaSeconds: maxEta !== null ? Math.round(maxEta) : null,
    stage,
  }
}

function formatProgressEta(seconds: number): string {
  const total = Math.max(0, Math.round(seconds))
  if (total >= 3600) {
    const hours = Math.floor(total / 3600)
    const minutes = Math.floor((total % 3600) / 60)
    return hours + 'h' + String(minutes).padStart(2, '0') + 'm'
  }
  const minutes = Math.floor(total / 60)
  return minutes + ':' + String(total % 60).padStart(2, '0')
}

/** Format parsed progress as `"<stage> · <done>/<total> · <pct>% · ETA <m>:<ss>"`, omitting unknown parts. */
export function formatProgress(progress: ProgressInfo | null): string {
  if (!progress) return ''
  const parts: string[] = []
  if (progress.stage) parts.push(progress.stage)
  if (progress.done !== null && progress.total !== null) parts.push(`${progress.done}/${progress.total}`)
  if (progress.pct !== null) parts.push(`${progress.pct}%`)
  if (progress.etaSeconds !== null) parts.push('ETA ' + formatProgressEta(progress.etaSeconds))
  return parts.join(' · ')
}

/** Derive the single-line activity label for a running GPU worker from its live log tail. */
export function activityFromLiveLog(tail: string, cutAtStart = false): string | undefined {
  return formatProgress(parseProgress(tail, cutAtStart)) || lastLiveLine(tail, cutAtStart)
}

function lastLiveLine(tail: string, cutAtStart: boolean): string | undefined {
  const lines = tail.split(/\r?\n/)
  for (let index = lines.length - 1; index >= Number(cutAtStart); index -= 1) {
    const raw = lines[index] ?? ''
    if (MARKER_LINE.test(raw)) continue
    const line = cleanLine(raw).trim()
    if (line) return line
  }
  return undefined
}

function textToLogEntries(lines: string[]): Segment[][] {
  const entries: Segment[][] = []
  for (const raw of lines) {
    if (MARKER_LINE.test(raw)) continue
    const line = cleanLine(raw)
    if (!line.trim()) continue
    entries.push([{ text: line, dimColor: true }])
  }
  return entries
}

export function colabLogEntries(tail: string, cutAtStart = false): Segment[][] {
  const lines = tail.split(/\r?\n/)
  return textToLogEntries(cutAtStart ? lines.slice(1) : lines)
}

function parseKaggleObjects(tail: string, cutAtStart: boolean): Record<string, unknown>[] {
  if (!cutAtStart) {
    try {
      const parsed = JSON.parse(tail)
      if (Array.isArray(parsed)) return parsed.flatMap(item => { const o = object(item); return o ? [o] : [] })
    } catch {
      // Fall through to line-based parsing for streaming or partial arrays.
    }
  }
  const lines = tail.split(/\r?\n/)
  const objects: Record<string, unknown>[] = []
  for (let index = Number(cutAtStart); index < lines.length; index += 1) {
    const trimmed = (lines[index] ?? '').trim()
    if (!trimmed || trimmed === '[' || trimmed === ']') continue
    const stripped = trimmed.replace(/^\[/, '').replace(/\]$/, '').replace(/^,+|,+$/g, '').trim()
    if (!stripped) continue
    const single = json(stripped)
    if (single) {
      objects.push(single)
      continue
    }
    try {
      const array = JSON.parse('[' + stripped + ']')
      if (Array.isArray(array)) {
        for (const item of array) {
          const o = object(item)
          if (o) objects.push(o)
        }
      }
    } catch {
      // Drop partial or unparseable fragments.
    }
  }
  return objects
}

export function kaggleLogEntries(tail: string, cutAtStart = false): Segment[][] {
  const lines: string[] = []
  for (const obj of parseKaggleObjects(tail, cutAtStart)) {
    if (typeof obj.data !== 'string') continue
    lines.push(...obj.data.split(/\r?\n/))
  }
  return textToLogEntries(lines)
}

export function logFromTail(record: RunRecord, path: string, tail: string, cutAtStart: boolean): WorkerLog {
  const basename = path.split('/').pop() ?? path
  const isLivePlain = isGpuEngine(record.engine) && (path === record.live_log || basename === 'live.log')
  const entries = record.engine === 'colab' || isLivePlain ? colabLogEntries(tail, cutAtStart)
    : record.engine === 'kaggle' ? kaggleLogEntries(tail, cutAtStart)
    : record.engine === 'gemini' ? geminiLogEntries(tail, cutAtStart)
    : codexLogEntries(tail, cutAtStart)
  return {
    lines: entries.slice(-LOG_LINES),
    earlier: Math.max(0, entries.length - LOG_LINES),
    basename,
  }
}

export function toggleId(ids: string[], id: string): string[] {
  return ids.includes(id) ? ids.filter(item => item !== id) : [...ids, id]
}

export function pruneExpanded(ids: string[], workers: Worker[]): string[] {
  const present = new Set(workers.map(worker => worker.record.id))
  return ids.filter(id => present.has(id))
}

/** Token count for a pane row: 950 tok, 13.6k tok, 1.2M tok. */
export function formatTokens(tokens: number): string {
  if (tokens < 1000) return Math.round(tokens) + ' tok'
  if (tokens < 999_950) return (tokens / 1000).toFixed(1).replace(/\.0$/, '') + 'k tok'
  return (tokens / 1_000_000).toFixed(1).replace(/\.0$/, '') + 'M tok'
}

export function formatElapsed(startedAt: number, endedAt: number): string {
  const seconds = Math.max(0, Math.floor(endedAt - startedAt))
  const hours = Math.floor(seconds / 3600)
  const minutes = Math.floor(seconds / 60) % 60
  const clock = String(minutes).padStart(2, '0') + ':' + String(seconds % 60).padStart(2, '0')
  return hours > 0 ? hours + ':' + clock : clock
}

export function applyLiveness(
  record: RunRecord, previousLostAt: number | null, alive: boolean | undefined, now: number,
): number | null {
  if (record.status !== 'running' || alive === true) return null
  return alive === false ? previousLostAt ?? now : previousLostAt
}

export function workerStatus(worker: Worker): RunStatus | 'lost' {
  return worker.record.status === 'running' && worker.lostAt !== null
    ? 'lost'
    : worker.record.status
}

function finishedAt(worker: Worker): number | null {
  return worker.record.status === 'running' ? worker.lostAt : worker.record.ended_at
}

function isCurrent(worker: Worker, finishedRecently: (endedAt: number) => boolean): boolean {
  const endedAt = finishedAt(worker)
  return workerStatus(worker) === 'running' || (endedAt !== null && finishedRecently(endedAt))
}

export function groupWorkers(workers: Worker[], now: number): { batch: string; workers: Worker[] }[] {
  const newest = [...workers].sort((a, b) => b.record.started_at - a.record.started_at
    || b.record.id.localeCompare(a.record.id))
  const isCurrentInPane = (worker: Worker) => isCurrent(worker, endedAt => endedAt >= now - PANE_WINDOW)
  const hasCurrent = newest.some(isCurrentInPane)
  const fallbackBatch = newest[0]?.record.batch
  const groups = new Map<string, Worker[]>()
  for (const worker of newest) {
    const batch = worker.record.batch
    const members = groups.get(batch) ?? []
    if (hasCurrent ? isCurrentInPane(worker) : batch === fallbackBatch) {
      members.push(worker)
    }
    groups.set(batch, members)
  }
  const raw = [...groups].flatMap(([batch, members]) => members.length
    ? [{ batch, workers: members.reverse() }]
    : [])
  const present = new Set(raw.map(group => group.batch))
  const continuations = new Map<string, (typeof raw)[number]>()
  for (const group of raw) {
    if (group.batch.endsWith(' ↪')) {
      const base = group.batch.slice(0, -' ↪'.length)
      if (present.has(base)) continuations.set(base, group)
    }
  }
  const attached = new Set(continuations.values())
  const ordered: typeof raw = []
  for (const group of raw) {
    if (attached.has(group)) continue
    ordered.push(group)
    const cont = continuations.get(group.batch)
    if (cont) ordered.push(cont)
  }
  return ordered
}

function countStatuses(workers: Worker[]) {
  let running = 0
  let done = 0
  let failed = 0
  let killed = 0
  let lost = 0
  for (const worker of workers) {
    switch (workerStatus(worker)) {
      case 'running': running += 1; break
      case 'done': done += 1; break
      case 'failed': failed += 1; break
      case 'killed': killed += 1; break
      case 'lost': lost += 1; break
    }
  }
  return { running, done, failed, killed, lost }
}

function workerEngine(worker: Worker): 'codex' | 'gemini' | 'gpu' {
  if (worker.record.engine === 'gemini') return 'gemini'
  if (worker.record.engine === 'colab' || worker.record.engine === 'kaggle') return 'gpu'
  return 'codex'
}

export function bandCounts(workers: Worker[], now: number, engine?: 'codex' | 'gemini' | 'gpu') {
  return countStatuses(workers.filter(worker =>
    (engine === undefined || workerEngine(worker) === engine)
    && isCurrent(worker, endedAt => now - endedAt < BAND_WINDOW)))
}

function usageWindow(match: RegExpMatchArray | null): UsageWindow | null {
  if (!match) return null
  const percent = Number(match[1])
  return percent >= 0 && percent <= 100 ? { percent, resets: match[2]?.trim() ?? '' } : null
}

export function parseUsage(text: string): CodexUsage {
  const status = text.match(/^\s*STATUS=(OK|THROTTLE|SQUEEZE|BLOCKED|UNKNOWN)\b([^\r\n]*)/m)
  const details = status?.[2] ?? ''
  const metadata = details.split(/\bREASON=/, 1)[0] ?? ''
  const until = metadata.match(/\bUNTIL=(\d+)\b/)
  const banked = text.match(/^[ \t]*Banked resets:[ \t]*(\d+)\b(?:[ \t]+\(expire ([^)\r\n]+)\))?/m)
  const count = Number(banked?.[1] ?? metadata.match(/\bRESETS=(\d+)\b/)?.[1] ?? 0)
  return {
    fiveHour: usageWindow(text.match(/^\s*5-hour window:\s*(\d+(?:\.\d+)?)% used,\s*resets ([^\r\n]+)/m)),
    weekly: usageWindow(text.match(/^\s*Weekly window:\s*(\d+(?:\.\d+)?)% used(?: \([^\r\n]*?\))?,\s*resets ([^\r\n]+)/m)),
    resets: count > 0 ? { count, expires: banked?.[2]?.trim() ?? null } : null,
    advice: metadata.match(/\bADVICE=(REDEEM_RECOMMENDED|REDEEM_OPTIONAL|REDEEM_BEFORE_EXPIRY)\b/)?.[1] ?? null,
    status: (status?.[1] ?? 'UNKNOWN') as CodexUsage['status'],
    until: until ? Number(until[1]) : null,
    reason: details.match(/\bREASON=(.+)/)?.[1]?.trim() ?? null,
  }
}

function adviceInWords(advice: string | null): string {
  return advice?.toLowerCase().replace(/_/g, ' ') ?? ''
}

async function notifyUsage($: EngineInterface, snapshot: CodexUsage, queued: number) {
  const { status, advice } = snapshot
  const previous = await read($, notified)
  if (previous.status === status && previous.advice === advice) return
  const snapshotNotice = { status, advice }
  await update($, notified, current => sameValue(current, snapshotNotice) ? current : snapshotNotice)
  if (previous.status === 'BLOCKED' && (status === 'OK' || status === 'THROTTLE' || status === 'SQUEEZE') && queued > 0) {
    $.ui.toast(`Codex limit reset: ${queued} queued task(s) ready, ask Claude to drain the queue`)
  }
  if (advice && advice !== previous.advice) {
    $.ui.toast(`Codex: ${adviceInWords(advice)} (↺${snapshot.resets?.count ?? 0} banked)`)
  }
}

export function extractClaudeUsage(snapshot: Pick<SessionUsage, 'context' | 'rateLimits' | 'cost'>): ClaudeUsage {
  function window(kind: string): ClaudeUsageWindow | null {
    const limit = snapshot.rateLimits.find(item => item.kind === kind)
    return limit ? { percent: limit.percentUsed, resetsAt: limit.resetsAt ?? null } : null
  }
  return {
    fiveHour: window('five_hour'),
    weekly: window('seven_day'),
    contextPercent: snapshot.context.percent ?? null,
    costUsd: snapshot.cost?.usd ?? null,
  }
}

export function formatClaudeReset(resetsAt: string | null, nowMs: number): string {
  if (!resetsAt) return ''
  const reset = new Date(resetsAt)
  if (!Number.isFinite(reset.getTime())) return ''
  const time = String(reset.getHours()).padStart(2, '0') + ':' + String(reset.getMinutes()).padStart(2, '0')
  return Math.abs(reset.getTime() - nowMs) < 24 * 60 * 60 * 1000
    ? time : WEEKDAYS[reset.getDay()] + ' ' + time
}

function logPathForWorker(record: RunRecord): string | undefined {
  if (isGpuEngine(record.engine)) {
    if (record.status === 'running' && record.live_log) return record.live_log
    const file = record.engine === 'colab' ? '/colab.log' : '/kaggle.log'
    return record.out ? record.out.replace(/\/+$/, '') + file : undefined
  }
  return record.events
}

async function readTail(
  $: EngineInterface, path: string,
): Promise<{ tail: string; cutAtStart: boolean } | undefined> {
  const { size, kind } = await $.fs.stat(path)
  if (kind !== 'file' || size === 0) return undefined
  const offset = Math.max(0, size - TAIL_BYTES)
  const tail = await $.fs.read(path, { offset, length: size - offset })
  return { tail, cutAtStart: offset > 0 }
}

async function readActivity($: EngineInterface, path: string): Promise<string | undefined> {
  const chunk = await readTail($, path)
  return chunk ? activityFromEvents(chunk.tail, chunk.cutAtStart) : undefined
}

async function checkPid($: EngineInterface, pid: number): Promise<boolean | undefined> {
  const argv = GIT_BASH ? [GIT_BASH, '-c', 'kill -0 ' + String(pid)] : ['/bin/kill', '-0', String(pid)]
  const result = await $.process.run(argv, { timeoutMs: GIT_BASH ? 2000 : 1000 })
  if (result.exitCode === 0) return true
  // A permission error still establishes that the process exists.
  if (/operation not permitted|permission denied/i.test(result.stderr)) return true
  return /no such process/i.test(result.stderr) ? false : undefined
}

async function readWorker(
  $: EngineInterface, record: RunRecord, prior: Worker | undefined, now: number,
  checkLiveness: boolean, isExpanded: boolean,
): Promise<Worker> {
  const previous = prior?.record.pid === record.pid ? prior : undefined
  const isGpu = isGpuEngine(record.engine)
  const logPath = isExpanded ? logPathForWorker(record) : undefined

  if (record.status !== 'running') {
    const resultLine = !record.result
      ? ''
      : prior?.record.result === record.result && prior.resultLine
        ? prior.resultLine
        : await $.fs.read(record.result, { offset: 0, length: 4096 }).then(firstLine).catch(() => '')
    let log: WorkerLog | undefined
    if (isExpanded) {
      const chunk = logPath ? await readTail($, logPath).catch(() => undefined) : undefined
      log = chunk && logPath
        ? logFromTail(record, logPath, chunk.tail, chunk.cutAtStart)
        : { lines: [], earlier: 0, basename: '' }
    }
    return { record, resultLine, activity: '', lostAt: null, ...(log ? { log } : {}) }
  }

  const alive = checkLiveness
    ? await checkPid($, record.pid).catch(() => undefined)
    : undefined
  const lostAt = applyLiveness(record, previous?.lostAt ?? null, alive, now)

  let activity: string | undefined
  let log: WorkerLog | undefined
  const livePath = isGpu ? record.live_log : undefined
  let liveChunk: Awaited<ReturnType<typeof readTail>>
  if (isExpanded) {
    if (isGpu && !logPath) {
      log = { lines: [], earlier: 0, basename: '', waiting: true }
    } else if (logPath) {
      const chunk = await readTail($, logPath).catch(() => undefined)
      if (chunk) {
        log = logFromTail(record, logPath, chunk.tail, chunk.cutAtStart)
        if (lostAt === null && !isGpu) {
          activity = activityFromEvents(chunk.tail, chunk.cutAtStart)
        } else if (lostAt === null && livePath) liveChunk = chunk
      } else {
        log = { lines: [], earlier: 0, basename: '' }
      }
    } else {
      log = { lines: [], earlier: 0, basename: '' }
    }
  } else if (lostAt === null) {
    if (livePath) {
      liveChunk = await readTail($, livePath).catch(() => undefined)
    } else if (!isGpu && record.events) {
      activity = await readActivity($, record.events).catch(() => undefined)
    }
  }

  let progress = livePath === previous?.record.live_log ? previous?.progress : undefined
  if (liveChunk) {
    progress = parseProgress(liveChunk.tail, liveChunk.cutAtStart)
    activity = formatProgress(progress) || lastLiveLine(liveChunk.tail, liveChunk.cutAtStart)
  }

  return {
    record,
    activity: activity?.slice(0, 4096) ?? previous?.activity ?? '',
    lostAt,
    resultLine: '',
    ...(log ? { log } : {}),
    ...(progress !== undefined ? { progress } : {}),
  }
}

function summary(workers: Worker[]): string {
  const running = workers.filter(worker => workerStatus(worker) === 'running').length
  return running === 0 ? 'done' : running + ' running'
}

function cleanRowText(text: string): string {
  return text.replace(/[\u0000-\u001f\u007f-\u009f]/g, ' ')
}

function clip(text: string, columns: number): string {
  const characters = Array.from(cleanRowText(text))
  if (columns <= 0) return ''
  return characters.length <= columns ? characters.join('') : characters.slice(0, columns - 1).join('') + '…'
}

function glyph(status: ReturnType<typeof workerStatus>, now: number): string {
  if (status === 'running') return SPINNER[Math.floor(now) % SPINNER.length] ?? '⠋'
  return { done: '✓', failed: '✗', killed: '⊘', lost: '?' }[status]
}

function displayName(record: RunRecord): string {
  return (record.brief?.endsWith('.cont.md') ? '↪ ' : '') + record.name
}

export function workerRow(worker: Worker, now: number, columns: number, nameWidth: number): string {
  return workerRowSegments(worker, now, columns, nameWidth).map(segment => segment.text).join('')
}

const GLYPH_COLORS = {
  running: 'claude', done: 'success', failed: 'error', killed: 'warning', lost: 'warning',
} as const

export function workerRowSegments(worker: Worker, now: number, columns: number, nameWidth: number): Segment[] {
  const { record } = worker
  const status = workerStatus(worker)
  const elapsed = formatElapsed(record.started_at, finishedAt(worker) ?? now)
  const isGpu = record.engine === 'colab' || record.engine === 'kaggle'
  const activity = status === 'running' ? worker.activity
    : status === 'lost' ? 'pid ' + record.pid + ' gone'
    : record.failure === 'rate_limit' && record.handed_off_to
      ? `→ continued (${record.handed_off_to})`
      : worker.resultLine || (record.exit_code === null ? 'exit unknown' : 'exit ' + record.exit_code)
  const name = clip(displayName(record), nameWidth)
  const padding = ' '.repeat(nameWidth - Array.from(name).length + 2)
  let details: string
  if (isGpu) {
    const tag = record.model ? record.engine + ' ' + record.model : record.engine!
    details = tag + '  ' + elapsed
  } else {
    const sandbox = record.sandbox === 'workspace-write' ? 'ws' : 'ro'
    const effortBase = record.effort ?? ''
    const effort = record.model ? effortBase + ' · ' + shortModel(record.model) : effortBase
    details = effort + (record.sandbox ? ' · ' + sandbox : '') + '  ' + elapsed
      + (record.tokens !== undefined ? ' · ' + formatTokens(record.tokens) : '')
  }
  const segments: Segment[] = [
    { text: '  ' },
    { text: glyph(status, now), color: GLYPH_COLORS[status] },
    { text: ' ' },
    { text: name, bold: status === 'running' },
    { text: padding + cleanRowText(details), dimColor: true },
  ]
  if (activity) {
    const failed = status !== 'running' && status !== 'lost'
      && (Boolean(record.failure) || (/^exit -?\d+$/.test(activity) && Number(activity.slice(5)) !== 0))
    segments.push({
      text: '   ' + cleanRowText(activity),
      ...(failed ? { color: 'error' } : { dimColor: status !== 'running' }),
    })
  }
  return clipRow(segments, columns)
}

type UsageColor = 'yellow' | 'red'
export type Segment = LogSegment
type PaneElements = Pick<ReturnType<EngineInterface['ui']['resolve']>, 'Box' | 'Text'>

function renderTextSegment(Text: PaneElements['Text'], { text, color, dimColor, bold, inverse }: Segment) {
  return <Text color={color} dimColor={dimColor} bold={bold} inverse={inverse} wrap="truncate-end">{text}</Text>
}

function renderSegments({ Box, Text }: PaneElements, segments: Segment[]) {
  return segments.map(segment => {
    if (!segment.meter) return renderTextSegment(Text, segment)
    const { filled, width, color } = segment.meter
    return (
      <Box flexDirection="row" width={width} height={1} flexShrink={0}>
        {filled > 0 && <Box width={filled} height={1} backgroundColor={color} />}
        {filled < width && <Box width={width - filled} height={1} backgroundColor="subtle" />}
      </Box>
    )
  })
}

export function percentColor(percent: number | null): UsageColor | undefined {
  return percent === null ? undefined : percent >= 90 ? 'red' : percent >= 70 ? 'yellow' : undefined
}

function statusColor(status: CodexUsage['status']): UsageColor | undefined {
  return status === 'BLOCKED' ? 'red' : status === 'THROTTLE' || status === 'SQUEEZE' ? 'yellow' : undefined
}

function percentage(percent: number | null): Segment {
  return { text: percent === null ? '—' : percent + '%', color: percentColor(percent) }
}

function bankedResets(codex: CodexUsage): Segment[] {
  return codex.resets && codex.resets.count > 0
    ? [{ text: '↺' + codex.resets.count, color: codex.advice ? 'yellow' : undefined }]
    : []
}

function rowWidth(segments: Segment[]): number {
  return segments.reduce((width, segment) => width + Array.from(segment.text).length, 0)
}

export function clipRow(segments: Segment[], columns: number): Segment[] {
  if (rowWidth(segments) <= columns) return segments
  if (columns <= 0) return []
  const result: Segment[] = []
  let remaining = columns - 1
  for (const segment of segments) {
    const characters = Array.from(segment.text)
    if (characters.length > remaining) {
      if (segment.meter) {
        result.push(characters.length === remaining + 1 ? segment : { text: '…', dimColor: true })
      } else {
        result.push({ ...segment, text: characters.slice(0, remaining).join('') + '…' })
      }
      break
    }
    result.push(segment)
    remaining -= characters.length
  }
  return result
}

const LOG_INDENT = '    '

function finishedSummary(worker: Worker, now: number): string {
  const { record } = worker
  const status = workerStatus(worker)
  const elapsed = formatElapsed(record.started_at, finishedAt(worker) ?? now)
  const statusText = record.failure
    ? `${status} (${record.failure})`
    : status === 'failed' && record.exit_code !== null
      ? `failed (exit ${record.exit_code})`
      : status
  const parts = [statusText, elapsed]
  if (record.tokens !== undefined) parts.push(formatTokens(record.tokens))
  if (worker.resultLine) parts.push(cleanLine(worker.resultLine))
  return parts.join(' · ')
}

export function expandedLogRows(worker: Worker, now: number, columns: number): Segment[][] {
  try {
    const rows: Segment[][] = []
    const log = worker.log
    if (log?.waiting || (!log && worker.record.status === 'running'
      && isGpuEngine(worker.record.engine) && !worker.record.out && !worker.record.live_log)) {
      rows.push(clipRow([{ text: LOG_INDENT + 'waiting for output…', dimColor: true }], columns))
    } else if (!log || log.lines.length === 0) {
      rows.push(clipRow([{ text: LOG_INDENT + 'no log yet', dimColor: true }], columns))
    } else {
      for (const entry of log.lines.slice(-LOG_LINES)) {
        rows.push(clipRow([{ text: LOG_INDENT, dimColor: true }, ...entry], columns))
      }
      if (log.earlier > 0) {
        rows.push(clipRow([{
          text: `${LOG_INDENT}… ${log.earlier} earlier steps · full log: ${log.basename}`,
          dimColor: true,
        }], columns))
      }
    }
    if (workerStatus(worker) !== 'running') {
      rows.push(clipRow([{ text: LOG_INDENT + finishedSummary(worker, now), dimColor: true }], columns))
    }
    return rows
  } catch {
    return [clipRow([{ text: LOG_INDENT + 'no log yet', dimColor: true }], columns)]
  }
}

function summarizeCounts(counts: ReturnType<typeof bandCounts>, now: number): string {
  const labels = Object.entries(counts).filter(([, count]) => count > 0)
  const totals = labels.map(([status, count]) => count + ' ' + status).join(' · ')
  return totals ? (counts.running ? glyph('running', now) + ' ' : '') + totals : ''
}

export function layoutBand(
  workers: Worker[], now: number, claude: ClaudeUsage, codex: CodexUsage, columns: number,
  versionDrift: VersionDrift | null = null, queued = 0, gemini: CodexUsage | null = null,
): Segment[] {
  const codexSummary = summarizeCounts(bandCounts(workers, now, 'codex'), now) || 'idle'
  const geminiSummary = summarizeCounts(bandCounts(workers, now, 'gemini'), now)
  const gpuSummary = summarizeCounts(bandCounts(workers, now, 'gpu'), now)
  const context = [{ text: ' ctx ' }, percentage(claude.contextPercent)]
  const claudeFiveHour = percentage(claude.fiveHour?.percent ?? null)
  const claudeWeekly = percentage(claude.weekly?.percent ?? null)
  const claudeWindows = [
    { text: ' 5h ' }, claudeFiveHour,
    { text: ' · wk ' }, claudeWeekly,
  ]
  const codexFiveHour = percentage(codex.fiveHour?.percent ?? null)
  const codexWeekly = percentage(codex.weekly?.percent ?? null)
  const color = statusColor(codex.status)
  const hasClaudeWindows = claude.fiveHour !== null || claude.weekly !== null
  const claudeHead = [{ text: 'Claude' }, ...(hasClaudeWindows ? claudeWindows : context)]
  const resets = bankedResets(codex)
  const codexTail = [
    { text: ' │ ' }, { text: 'Codex', color }, { text: ' ' + codexSummary + ' · 5h ' },
    codexFiveHour, { text: ' · wk ' }, codexWeekly,
    ...(resets.length ? [{ text: ' · ' }, ...resets] : []),
  ]
  const geminiTail: Segment[] = gemini ? [
    { text: ' │ ' }, { text: 'Gemini', color: statusColor(gemini.status) },
    { text: (geminiSummary ? ' ' + geminiSummary + ' ·' : '') + ' 5h ' }, percentage(gemini.fiveHour?.percent ?? null),
    { text: ' · wk ' }, percentage(gemini.weekly?.percent ?? null),
  ] : []
  const gpuTail: Segment[] = gpuSummary ? [
    { text: ' │ ' }, { text: 'GPU ' + gpuSummary },
  ] : []
  const hint = { text: ' │ /codex-workers' }
  const notice: Segment[] = versionDrift ? [{ text: ' │ update ready: /reload-plugins', color: 'yellow' }] : []
  const full = [...claudeHead, ...(hasClaudeWindows ? [{ text: ' ·' }, ...context] : []), ...codexTail]
  const wide = [...full, ...geminiTail, ...gpuTail, hint, ...notice]
  if (queued > 0) {
    const withQueue = [...full, { text: ' · ⧗' + queued }, ...geminiTail, ...gpuTail, hint, ...notice]
    if (rowWidth(withQueue) <= columns) return withQueue
  }
  if (rowWidth(wide) <= columns) return wide
  if (versionDrift) {
    const withContext = [...full, ...geminiTail, ...gpuTail, ...notice]
    if (rowWidth(withContext) <= columns) return withContext
    if (geminiTail.length || gpuTail.length) {
      const withoutContext = [...claudeHead, ...codexTail, ...geminiTail, ...gpuTail, ...notice]
      if (rowWidth(withoutContext) <= columns) return withoutContext
      if (geminiTail.length && gpuTail.length) {
        const withoutGpu = [...claudeHead, ...codexTail, ...geminiTail, ...notice]
        if (rowWidth(withoutGpu) <= columns) return withoutGpu
      }
    }
  } else {
    if (geminiTail.length || gpuTail.length) {
      const withoutContext = [...claudeHead, ...codexTail, ...geminiTail, ...gpuTail, hint]
      if (rowWidth(withoutContext) <= columns) return withoutContext
      if (geminiTail.length && gpuTail.length) {
        const withoutGpu = [...claudeHead, ...codexTail, ...geminiTail, hint]
        if (rowWidth(withoutGpu) <= columns) return withoutGpu
      }
    }
    const withoutExtras = [...claudeHead, ...codexTail, hint]
    if (rowWidth(withoutExtras) <= columns) return withoutExtras
  }
  const withoutHint = [...claudeHead, ...codexTail, ...notice]
  if (rowWidth(withoutHint) <= columns) return withoutHint
  const compact = [
    ...(hasClaudeWindows ? [
      { text: 'C ' }, claudeFiveHour, { text: '/' }, claudeWeekly,
    ] : [{ text: 'C' }, ...context]),
    { text: ' │ ' }, { text: 'X', color }, { text: ' ' + codexSummary + ' ' },
    codexFiveHour, { text: '/' }, codexWeekly,
  ]
  const compactNotice: Segment[] = versionDrift ? [{ text: ' │ ⟳ reload', color: 'yellow' }] : []
  const compactResets = resets.length ? [{ text: ' ' }, ...resets] : []
  const tail = [...compactResets, ...compactNotice]
  const remaining = columns - rowWidth(tail)
  if (remaining > 0) return [...clipRow(compact, remaining), ...tail]
  return clipRow(versionDrift ? compactNotice : resets, columns)
}

function codexReset(label: string, resets: string): string {
  const parts = resets.split(/\s+/)
  return parts.length === 4 ? (label === 'wk' ? parts[0] + ' ' : '') + parts[3] : resets
}

type FooterWindow = { percent: number | null; reset: string }
type FooterWindows = [fiveHour: FooterWindow, weekly: FooterWindow]

const LABEL_WIDTH = 9
const USAGE_INDENT = { text: ' '.repeat(LABEL_WIDTH) }
const USAGE_METER_WIDTH = 10
const USAGE_GAP = { text: '  ' }
const DIM_DOT = { text: ' · ', dimColor: true }

export function meterSegment(percent: number | null, width: number): Segment {
  const used = Math.max(0, Math.min(100, percent ?? 0))
  const filled = Math.round(used * width / 100)
  const color = used >= 90 ? 'error' : used >= 70 ? 'warning' : 'success'
  return {
    text: '█'.repeat(filled) + '░'.repeat(width - filled),
    meter: { filled, width, color },
  }
}

function statusChip(status: CodexUsage['status']): Segment[] {
  if (status === 'OK') return []
  const color = status === 'BLOCKED' ? 'error' : status === 'UNKNOWN' ? 'inactive' : 'warning'
  return [{ text: ' ' + status + ' ', color, inverse: true }]
}

function resetLabel(window: FooterWindow): string {
  return window.percent !== null && window.reset ? '↻ ' + window.reset : ''
}

function windowSegments(window: FooterWindow, resetWidth = 0): Segment[] {
  const { percent } = window
  const bounded = percent === null ? null : Math.round(Math.max(0, Math.min(100, percent)))
  const value = percentage(bounded)
  const reset = resetLabel(window).padEnd(resetWidth)
  return [
    meterSegment(percent, USAGE_METER_WIDTH),
    { text: value.text.padStart(4), color: percentColor(percent), dimColor: percent === null },
    ...(reset ? [{ text: ' ' + reset, dimColor: true }] : []),
  ]
}

function sectionHeader(label: string, columns: number, right: Segment[] = []): Segment[] {
  const heading = { text: label, bold: true, dimColor: true }
  const gap = columns - label.length - rowWidth(right)
  if (gap < 2) return clipRow([heading, { text: ' ' }, ...right], columns)
  const rule = ' ' + '─'.repeat(gap - (right.length ? 2 : 1)) + (right.length ? ' ' : '')
  return [heading, { text: rule, dimColor: true }, ...right]
}

function workersHeader(workers: Worker[], queued: number, columns: number): Segment[] {
  const label = 'WORKERS'
  const counts = countStatuses(workers)
  const totals = Object.entries(counts).filter(([, count]) => count > 0)
    .flatMap(([status, count], index): Segment[] => [
      ...(index > 0 ? [DIM_DOT] : []),
      {
        text: count + ' ' + status,
        ...(status === 'running' || status === 'failed'
          ? { color: status === 'running' ? 'claude' : 'error' }
          : { dimColor: true }),
      },
    ])
  if (queued === 0) return sectionHeader(label, columns, totals)
  const queueCount = { text: '⧗' + queued + ' queued', dimColor: true }
  const available = columns - label.length - queueCount.text.length - DIM_DOT.text.length - 3
  const summary = clipRow(totals, available)
  return sectionHeader(label, columns, [...summary, ...(summary.length ? [DIM_DOT] : []), queueCount])
}

function usageHeader(columns: number, weeklyColumn: number): Segment[] {
  const first = '5-hour'
  const second = 'week'
  return sectionHeader('USAGE', columns, [
    { text: first, dimColor: true },
    { text: ' ' + '─'.repeat(weeklyColumn - LABEL_WIDTH - first.length - 2) + ' ', dimColor: true },
    { text: second, dimColor: true },
    { text: ' ' + '─'.repeat(columns - weeklyColumn - second.length - 1), dimColor: true },
  ])
}

function codexSpareResetRows(codex: CodexUsage, columns: number): Segment[][] {
  const resets = codex.resets
  if (!resets || resets.count <= 0) return []
  const count = '↺ ' + resets.count + (resets.count === 1 ? ' spare reset' : ' spare resets')
  const expiry = resets.expires ? ' · expires ' + resets.expires : ''
  const advice = { text: adviceInWords(codex.advice), color: 'yellow' as const }
  const base = [USAGE_INDENT, { text: count + expiry, dimColor: true }]
  const wide = advice.text ? [...base, DIM_DOT, advice] : base
  if (rowWidth(wide) <= columns || !advice.text) {
    return [clipRow(wide, columns)]
  }
  return [
    clipRow(base, columns),
    clipRow([USAGE_INDENT, advice], columns),
  ]
}

function usageFooterRows(
  claude: ClaudeUsage, codex: CodexUsage, gemini: CodexUsage | null, nowMs: number, columns: number,
): Segment[][] {
  const claudeWindow = (window: ClaudeUsageWindow | null): FooterWindow => ({
    percent: window?.percent ?? null, reset: formatClaudeReset(window?.resetsAt ?? null, nowMs),
  })
  const codexWindow = (window: UsageWindow | null, label: '5h' | 'wk'): FooterWindow => ({
    percent: window?.percent ?? null, reset: codexReset(label, window?.resets ?? ''),
  })
  const usageWindows = (snapshot: CodexUsage): FooterWindows => [
    codexWindow(snapshot.fiveHour, '5h'), codexWindow(snapshot.weekly, 'wk'),
  ]
  const claudeWindows: FooterWindows = [claudeWindow(claude.fiveHour), claudeWindow(claude.weekly)]
  const providers: { label: string; windows: FooterWindows; tail: Segment[]; extra?: Segment[][] }[] = [
    { label: 'Claude', windows: claudeWindows, tail: [
      { text: 'ctx ', dimColor: true }, { ...percentage(claude.contextPercent), dimColor: true },
    ] },
    { label: 'Codex', windows: usageWindows(codex), tail: statusChip(codex.status), extra: codexSpareResetRows(codex, columns) },
    ...(gemini ? [{ label: 'Gemini', windows: usageWindows(gemini), tail: statusChip(gemini.status) }] : []),
  ]
  const resetWidth = (index: 0 | 1, minimum: number) => Math.max(minimum, ...providers.map(provider =>
    Array.from(resetLabel(provider.windows[index])).length))
  const fiveHourResetWidth = resetWidth(0, 7)
  const weeklyResetWidth = resetWidth(1, 11)
  const weeklyColumn = LABEL_WIDTH + rowWidth(windowSegments(claudeWindows[0], fiveHourResetWidth)) + USAGE_GAP.text.length
  const wide = providers.map(({ label, windows: [fiveHour, weekly], tail, extra }) => ({
    row: [
      { text: label.padEnd(LABEL_WIDTH) },
      ...windowSegments(fiveHour, fiveHourResetWidth),
      USAGE_GAP,
      ...windowSegments(weekly, tail.length ? weeklyResetWidth : 0),
      ...(tail.length ? [{ text: ' ' }, ...tail] : []),
    ],
    extra,
  }))
  if (wide.every(({ row }) => rowWidth(row) <= columns)) {
    return [usageHeader(columns, weeklyColumn), ...wide.flatMap(({ row, extra }) => [row, ...(extra ?? [])])]
  }
  return [
    sectionHeader('USAGE', columns),
    ...providers.flatMap(({ label, windows, tail, extra }) => [
      clipRow([{ text: label }], columns),
      ...windows.map((window, index) => clipRow([
        USAGE_INDENT, { text: index === 0 ? '5h ' : 'wk ', dimColor: true }, ...windowSegments(window),
      ], columns)),
      ...(tail.length ? [clipRow([USAGE_INDENT, ...tail], columns)] : []),
      ...(extra ?? []),
    ]),
  ]
}

const COMPUTE_INDENT = { text: ' '.repeat(8) }

function finiteNum(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isFinite(value) ? value : undefined
}

function stringList(value: unknown): string[] | undefined {
  return Array.isArray(value) && value.every(item => typeof item === 'string')
    ? value as string[]
    : undefined
}

function parseQuotaWindow(raw: unknown): KaggleQuotaWindow | undefined {
  const win = object(raw)
  if (!win) return undefined
  const remaining = finiteNum(win.remaining_h)
  if (remaining === undefined || remaining < 0) return undefined
  const used = finiteNum(win.used_h) ?? null
  const total = finiteNum(win.total_h) ?? null
  const refreshAt = typeof win.refresh_at === 'string' && win.refresh_at ? win.refresh_at : null
  return { used_h: used, remaining_h: remaining, total_h: total, refresh_at: refreshAt }
}

function parseKaggleCompute(raw: unknown): KaggleCompute | undefined {
  const k = object(raw)
  if (!k) return undefined
  if (typeof k.error === 'string') return { error: k.error }
  const gpu = parseQuotaWindow(k.gpu)
  if (!gpu || (k.status !== 'OK' && k.status !== 'THROTTLE' && k.status !== 'BLOCKED')) return undefined
  const tpu = k.tpu === null || k.tpu === undefined ? null : parseQuotaWindow(k.tpu) ?? null
  return { gpu, ...(tpu !== null ? { tpu } : {}), status: k.status }
}

function parseColabCompute(raw: unknown): ColabCompute | undefined {
  const c = object(raw)
  if (!c) return undefined
  if (typeof c.error === 'string') return { error: c.error }
  const paidUnits = finiteNum(c.paid_units)
  const ratePerH = finiteNum(c.rate_per_h)
  const activeSessions = finiteNum(c.active_sessions)
  const eligibleGpus = stringList(c.eligible_gpus)
  const eligibleTpus = stringList(c.eligible_tpus)
  const freeQuota = finiteNum(c.free_quota)
  const freeRefillAt = finiteNum(c.free_refill_at)
  return {
    ...(paidUnits !== undefined ? { paid_units: paidUnits } : {}),
    ...(ratePerH !== undefined ? { rate_per_h: ratePerH } : {}),
    ...(activeSessions !== undefined ? { active_sessions: activeSessions } : {}),
    ...(eligibleGpus !== undefined ? { eligible_gpus: eligibleGpus } : {}),
    ...(eligibleTpus !== undefined ? { eligible_tpus: eligibleTpus } : {}),
    ...(freeQuota !== undefined ? { free_quota: freeQuota } : {}),
    ...(freeRefillAt !== undefined ? { free_refill_at: freeRefillAt } : {}),
  }
}

function parseLocalCompute(raw: unknown): LocalCompute | undefined {
  const l = object(raw)
  if (!l) return undefined
  if (typeof l.error === 'string') return { error: l.error }
  const cpus = finiteNum(l.cpus)
  const load1 = finiteNum(l.load1)
  const cpuPct = finiteNum(l.cpu_pct)
  const memUsedPct = finiteNum(l.mem_used_pct)
  if (cpus === undefined || load1 === undefined || cpuPct === undefined
    || memUsedPct === undefined || typeof l.cuda !== 'boolean') return undefined
  return {
    cpus, load1, cpu_pct: cpuPct, mem_used_pct: memUsedPct, cuda: l.cuda,
    ...(typeof l.note === 'string' && l.note ? { note: l.note } : {}),
  }
}

export function parseCompute(text: string): ComputeUsage | null {
  const data = json(text)
  if (!data) return null
  const fetchedAt = finiteNum(data.fetched_at)
  if (fetchedAt === undefined) return null
  const kaggle = parseKaggleCompute(data.kaggle)
  const colab = parseColabCompute(data.colab)
  const local = parseLocalCompute(data.local)
  return {
    fetched_at: fetchedAt,
    ...(kaggle ? { kaggle } : {}),
    ...(colab ? { colab } : {}),
    ...(local ? { local } : {}),
  }
}

function formatHours(hours: number): string {
  return String(Number(hours.toFixed(2)))
}

function formatTpuName(tpu: string): string {
  const match = tpu.match(/^V(\d+)E\d*$/i)
  return match ? 'TPU v' + match[1] + 'e' : 'TPU ' + tpu
}

function wrapComputeParts(label: Segment[], parts: Segment[][], columns: number, separator: Segment = DIM_DOT): Segment[][] {
  if (parts.length === 0) return []
  const labelGap = Math.max(1, LABEL_WIDTH - rowWidth(label))
  const wide = [
    ...label, { text: ' '.repeat(labelGap) },
    ...parts.flatMap((part, index) => index === 0 ? part : [separator, ...part]),
  ]
  if (rowWidth(wide) <= columns) return [wide]
  const rows = [clipRow(label, columns)]
  let current: Segment[] = [COMPUTE_INDENT]
  const separatorWidth = rowWidth([separator])
  for (const part of parts) {
    if (current.length > 1 && rowWidth(current) + separatorWidth + rowWidth(part) <= columns) {
      current.push(separator, ...part)
    } else {
      if (current.length > 1) rows.push(clipRow(current, columns))
      current = [COMPUTE_INDENT, ...part]
    }
  }
  if (current.length > 1) rows.push(clipRow(current, columns))
  return rows
}

function kaggleRows(kaggle: KaggleCompute, nowMs: number, columns: number): Segment[][] {
  if ('error' in kaggle) {
    return [unavailableComputeRow('Kaggle', columns)]
  }
  const entries: (readonly [string, KaggleQuotaWindow, 'OK' | 'THROTTLE' | 'BLOCKED'])[] = [
    ['GPU', kaggle.gpu, kaggle.status],
    ...(kaggle.tpu ? [['TPU', kaggle.tpu, 'OK'] as const] : []),
  ]
  return entries.flatMap(([label, win, status], index) => {
    const usedHours = win.used_h !== null ? win.used_h
      : win.total_h !== null ? Math.max(0, win.total_h - win.remaining_h) : null
    const usedPct = usedHours !== null && win.total_h !== null && win.total_h > 0
      ? (usedHours / win.total_h) * 100
      : null
    const quotaText = formatHours(win.remaining_h)
      + (win.total_h === null ? '' : ' of ' + formatHours(win.total_h)) + ' h left'
    const refillText = formatClaudeReset(win.refresh_at, nowMs)
    const name = [{ text: (index === 0 ? 'Kaggle' : '').padEnd(LABEL_WIDTH) }, { text: label, dimColor: true }]
    const parts: Segment[][] = [[meterSegment(usedPct, 8), { text: ' ' + quotaText, color: percentColor(usedPct) }]]
    if (refillText) parts.push([{ text: '↻ ' + refillText, dimColor: true }])
    const chip = statusChip(status)
    if (chip.length) parts.push(chip)
    return wrapComputeParts(name, parts, columns, { text: ' ' })
  })
}

function unavailableComputeRow(label: string, columns: number): Segment[] {
  return clipRow([{ text: label.padEnd(LABEL_WIDTH), dimColor: true }, { text: 'unavailable', dimColor: true }], columns)
}

export function computeFooterRows(
  snapshot: ComputeUsage | null, nowMs: number, columns: number,
): Segment[][] {
  if (!snapshot) return []
  const stale = nowMs / 1000 - snapshot.fetched_at > COMPUTE_STALE_SECONDS
  const staleSeg: Segment[] = stale ? [{ text: 'stale', color: 'yellow' }] : []
  const rows: Segment[][] = [sectionHeader('COMPUTE', columns, staleSeg)]
  if (snapshot.kaggle) rows.push(...kaggleRows(snapshot.kaggle, nowMs, columns))

  if (snapshot.colab) {
    if ('error' in snapshot.colab) {
      rows.push(unavailableComputeRow('Colab', columns))
    } else {
      const c = snapshot.colab
      const parts: Segment[][] = []
      const unitsText = typeof c.paid_units === 'number' && c.paid_units > 0
        ? 'units ' + formatHours(c.paid_units)
        : 'free'
      parts.push([{ text: unitsText }])
      if (c.eligible_gpus?.length) parts.push([{ text: c.eligible_gpus.join(', ') }])
      if (c.eligible_tpus?.length) parts.push([{ text: c.eligible_tpus.map(formatTpuName).join(', ') }])
      if (typeof c.active_sessions === 'number') {
        parts.push([{ text: c.active_sessions === 1 ? '1 session' : c.active_sessions + ' sessions' }])
      }
      rows.push(...wrapComputeParts([{ text: 'Colab' }], parts, columns))
    }
  }

  if (snapshot.local) {
    if ('error' in snapshot.local) {
      rows.push(unavailableComputeRow('Local', columns))
    } else {
      const l = snapshot.local
      const label = l.note?.includes('Apple') ? 'This Mac' : 'Local'
      const parts: Segment[][] = [
        [
          { text: 'CPU ', dimColor: true }, meterSegment(l.cpu_pct, 5),
          { text: ' ' + Math.round(l.cpu_pct) + '%', color: percentColor(l.cpu_pct) }, { text: ' of ' + l.cpus, dimColor: true },
        ],
        [{ text: 'RAM ', dimColor: true }, meterSegment(l.mem_used_pct, 5),
          { text: ' ' + Math.round(l.mem_used_pct) + '%', color: percentColor(l.mem_used_pct) }],
        [{ text: l.cuda ? 'CUDA' : 'no CUDA', dimColor: true }],
      ]
      rows.push(...wrapComputeParts([{ text: label }], parts, columns))
    }
  }

  return rows
}

/** On-disk Claude usage for budgeting scripts (claude-budget.sh): percentages and reset epochs. */
export type ClaudeUsageFile = {
  five_hour_pct: number
  five_hour_resets_at: number | null
  weekly_pct: number
  weekly_resets_at: number | null
}

function epochSeconds(iso: string | null): number | null {
  if (!iso) return null
  const ms = Date.parse(iso)
  return Number.isFinite(ms) ? Math.floor(ms / 1000) : null
}

/** Both windows, or undefined: a partial reading (e.g. a measure event with one limit) is never written. */
export function claudeUsageFile(snapshot: ClaudeUsage): ClaudeUsageFile | undefined {
  const { fiveHour, weekly } = snapshot
  if (!fiveHour || !weekly) return undefined
  return {
    five_hour_pct: fiveHour.percent,
    five_hour_resets_at: epochSeconds(fiveHour.resetsAt),
    weekly_pct: weekly.percent,
    weekly_resets_at: epochSeconds(weekly.resetsAt),
  }
}

/** Rewrite unchanged values at least this often, so `updated_at` shows the reading is current. */
const USAGE_FILE_HEARTBEAT = 5 * 60

/** Where the usage file goes and what was last written there. */
export type UsageFileState = { path: string; lastKey: string; lastWrite: number }

export function usageFileState(path: string): UsageFileState {
  return { path, lastKey: '', lastWrite: -Infinity }
}

/** A write to perform: `text` goes to `tmp`, which is then moved onto `path`. */
export type UsageFileWrite = { tmp: string; path: string; text: string; key: string; now: number }

/**
 * Decides whether a reading should be written: both windows present, and either changed or
 * past the heartbeat. `nowSeconds` is epoch seconds.
 */
export function planUsageFileWrite(
  state: UsageFileState, snapshot: ClaudeUsage, nowSeconds: number,
): UsageFileWrite | undefined {
  const values = claudeUsageFile(snapshot)
  if (!values) return undefined
  const now = Math.floor(nowSeconds)
  const key = JSON.stringify(values)
  if (key === state.lastKey && now - state.lastWrite < USAGE_FILE_HEARTBEAT) return undefined
  return { tmp: state.path + '.tmp', path: state.path, text: JSON.stringify({ ...values, updated_at: now }) + '\n', key, now }
}

/**
 * Keeps `state.path` (~/.claude/claude-usage.json) in step with the band's Claude usage.
 * Writes atomically (temp file, then mv), and never throws. A failed write is not remembered,
 * so the next reading retries it.
 */
async function writeClaudeUsageFile(
  $: EngineInterface, state: UsageFileState | undefined, snapshot: ClaudeUsage,
): Promise<void> {
  if (!state) return
  try {
    const plan = planUsageFileWrite(state, snapshot, (await $.clock.now()) / 1000)
    if (!plan) return
    await $.fs.write(plan.tmp, plan.text)
    const moved = await $.process.run(
      GIT_BASH ? [GIT_BASH, '-c', 'mv -f -- "$1" "$2"', 'mv', plan.tmp, plan.path] : ['/bin/mv', '-f', plan.tmp, plan.path],
      { timeoutMs: GIT_BASH ? 5000 : 2000 })
    if (moved.exitCode !== 0) return
    state.lastKey = plan.key
    state.lastWrite = plan.now
  } catch {
    // The band keeps working; the next reading retries.
  }
}

let usageFile: UsageFileState | undefined

async function refreshClaudeUsage($: EngineInterface, getMeasurement: () => number) {
  const before = getMeasurement()
  try {
    const snapshot = extractClaudeUsage(await $.session.usage())
    // A measurement may arrive while the snapshot is in flight.
    if (before !== getMeasurement()) return
    await update($, claudeUsage, current => before !== getMeasurement() || sameValue(current, snapshot) ? current : snapshot)
    await writeClaudeUsageFile($, usageFile, snapshot)
  } catch {
    // Keep the last snapshot until a measure event or the next refresh.
  }
}

/** How long the workers pane waits for the where-am-i panel, and how long it is left out after a miss. */
const WHERE_AM_I_LIMIT_MS = 2000
const WHERE_AM_I_RETRY_MS = 30_000

export const register: Register = on => {
  let whereAmIRetryAt = -Infinity
  let measurement = 0
  const getMeasurement = () => measurement

  on('session.measure', async ($, e, next) => {
    const observed = ++measurement
    const snapshot = extractClaudeUsage(e)
    await update($, claudeUsage, current => observed !== measurement || sameValue(current, snapshot) ? current : snapshot).catch(() => {})
    if (observed === measurement) await writeClaudeUsageFile($, usageFile, snapshot)
    return next(e)
  })

  on('session.start', async ($, e, next) => {
    const windows = await $.session.machine().then(m => m.sysname === 'Windows_NT', () => false)
    let home = ''
    if (windows) {
      const bash = await $.env.get('CLAUDE_CODE_GIT_BASH_PATH').catch(() => undefined)
      GIT_BASH = (bash || DEFAULT_GIT_BASH).replace(/\\/g, '/')
      const raw = (await $.env.get('HOME').catch(() => undefined)) || (await $.env.get('USERPROFILE').catch(() => undefined))
      home = (raw || '').replace(/\\/g, '/').replace(/\/+$/, '')
    } else {
      home = (await $.process.run(['/usr/bin/printenv', 'HOME'], { timeoutMs: 2000 })
        .then(r => r.stdout.trim(), () => ''))
    }
    const queueDir = home ? home + '/.claude/codex-queue' : ''
    if (home) {
      RUNS_DIR = home + '/.claude/codex-runs'
      USAGE_SCRIPT = home + '/.claude/skills/codex/scripts/codex-usage.sh'
      // Gemini runs on Windows too (agy.exe under %LOCALAPPDATA%\agy\bin or winget's package folder; gemini-usage.sh finds it).
      GEMINI_USAGE_SCRIPT = home + '/.claude/skills/codex/scripts/gemini-usage.sh'
      COMPUTE_USAGE_SCRIPT = home + '/.claude/skills/codex/scripts/compute-usage.sh'
      usageFile = usageFileState(home + '/.claude/claude-usage.json')
    }
    const manifest = await readJson(path => $.fs.read(path), $.plugin.root + '/.claude-plugin/plugin.json')
    const loaded = version(manifest?.version)
    await update($, drift, current => sameValue(current, null) ? current : null).catch(() => {})
    let lastDriftCheck = -Infinity
    await $.command.register({ name: 'codex-workers', description: 'Toggle the Codex workers pane' })
    let lastClaudeUsage = (await $.clock.now()) / 1000
    await refreshClaudeUsage($, getMeasurement)

    let polling = false
    let lastLiveness = -Infinity
    let lastUsage = -Infinity
    let pendingUsage = true
    let refreshingUsage = false
    let lastCompute = -Infinity
    let refreshingCompute = false
    let lastQueue = -Infinity
    let queued = 0

    async function refreshCompute(now: number) {
      if (!COMPUTE_USAGE_SCRIPT || refreshingCompute || now - lastCompute < COMPUTE_INTERVAL) return
      refreshingCompute = true
      lastCompute = now
      try {
        const result = await $.process.run(scriptArgv(COMPUTE_USAGE_SCRIPT), { timeoutMs: scriptTimeout(COMPUTE_TIMEOUT_MS) })
        const parsed = result.exitCode === 0 ? parseCompute(result.stdout) : null
        if (parsed) await update($, compute, current => sameValue(current, parsed) ? current : parsed)
      } catch {
        // Keep the last good compute snapshot; it will render as stale after 15 min.
      } finally {
        refreshingCompute = false
      }
    }

    async function refreshUsage(now: number) {
      if (!USAGE_SCRIPT || refreshingUsage || (!pendingUsage && now - lastUsage < 30)) return
      refreshingUsage = true
      pendingUsage = false
      lastUsage = now
      try {
        const [snapshot, geminiSnapshot] = await Promise.all([
          $.process.run(scriptArgv(USAGE_SCRIPT), { timeoutMs: scriptTimeout(5000) })
            .then(result => parseUsage(result.stdout), () => UNKNOWN_USAGE),
          GEMINI_USAGE_SCRIPT
            ? $.process.run(scriptArgv(GEMINI_USAGE_SCRIPT), { timeoutMs: scriptTimeout(5000) })
                .then(result => result.stdout.trim() ? parseUsage(result.stdout) : null, () => null)
            : Promise.resolve(null),
        ])
        await notifyUsage($, snapshot, queued)
        await update($, usage, current => sameValue(current, snapshot) ? current : snapshot)
        await update($, geminiUsage, current => sameValue(current, geminiSnapshot) ? current : geminiSnapshot)
      } catch {
        pendingUsage = true
      } finally {
        refreshingUsage = false
      }
    }

    async function poll() {
      if (polling) return
      polling = true
      try {
        const now = (await $.clock.now()) / 1000
        if (now - lastDriftCheck >= DRIFT_INTERVAL) {
          lastDriftCheck = now
          const detected = await detectDrift(path => $.fs.read(path), home, loaded)
          // Keep a detected update visible until the plugin reloads.
          if (detected) await update($, drift, current => sameValue(current, detected) ? current : detected).catch(() => {})
        }
        if (now - lastClaudeUsage >= 30) {
          lastClaudeUsage = now
          await refreshClaudeUsage($, getMeasurement)
        }
        if (queueDir && now - lastQueue >= QUEUE_INTERVAL) {
          lastQueue = now
          queued = await countQueued($, queueDir)
          const snapshot = { queued }
          await update($, queue, current => sameValue(current, snapshot) ? current : snapshot)
        }
        if (!RUNS_DIR) return
        const previous = await read($, runs)
        const byId = new Map(previous.workers.map(worker => [worker.record.id, worker]))
        const entries = await $.fs.list(RUNS_DIR).catch(() => undefined)
        const records = entries === undefined
          ? previous.workers.map(worker => worker.record)
          : await Promise.all(entries.filter(entry => entry.kind === 'file' && RUN_FILE.test(entry.name))
            .map(async entry => {
              const id = entry.name.slice(0, -5)
              const text = await $.fs.read(RUNS_DIR + '/' + entry.name, { length: 64 * 1024 }).catch(() => '')
              return parseRun(text, id) ?? byId.get(id)?.record
            }))
        const checkLiveness = now - lastLiveness >= 5
        const expandedIds = await read($, expanded)
        const expandedSet = new Set(expandedIds)
        const workers = await Promise.all(records.flatMap(record => record
          ? [readWorker($, record, byId.get(record.id), now, checkLiveness, expandedSet.has(record.id))]
          : []))
        if (checkLiveness && workers.some(worker => worker.record.status === 'running')) lastLiveness = now

        const seen = await read($, seenIds)
        const known = new Set(seen)
        const newRun = workers.some(worker => workerStatus(worker) === 'running' && !known.has(worker.record.id))
        pendingUsage ||= workers.some(worker => {
          const prior = byId.get(worker.record.id)
          return (prior?.record.status === 'running' && worker.record.status !== 'running')
            || (prior?.lostAt == null && worker.lostAt !== null)
            || (!prior && isCurrent(worker, endedAt => endedAt >= now - BAND_WINDOW) && worker.record.status !== 'running')
        })
        // Idle and unchanged: keep the current value, so the pane is not redrawn every second.
        // Running workers need the new `now` (spinner, elapsed time).
        const snapshot = { now, workers }
        const hasRunningRecord = workers.some(worker => worker.record.status === 'running')
        await update($, runs, current =>
          (!hasRunningRecord || current.now === now) && sameValue(current.workers, workers) ? current : snapshot)
        if (pruneExpanded(expandedIds, workers).length !== expandedIds.length) {
          await update($, expanded, current => {
            const ids = pruneExpanded(current, workers)
            return sameValue(current, ids) ? current : ids
          })
        }
        void refreshUsage(now)
        void refreshCompute(now)
        if (newRun && (!(await read($, paneOpen)) || !(await $.ui.panes()).some(pane => pane.id === PANE))) {
          await openPane($)
        }
        const unseen = workers.map(worker => worker.record.id).filter(id => !known.has(id))
        if (unseen.length) await update($, seenIds, current => {
          const ids = [...new Set([...current, ...unseen])]
          return sameValue(current, ids) ? current : ids
        })
      } catch {
        // A failed host call leaves the next tick free to try again.
      } finally {
        polling = false
      }
    }

    $.clock.every(1000, () => { void poll() })
    return next(e)
  })

  on('command.run', { command: 'codex-workers' }, async $ => {
    const pane = (await $.ui.panes()).find(item => item.id === PANE)
    if (pane?.isPlaced) {
      await $.ui.close({ id: PANE })
      return { text: 'Codex workers pane closed.' }
    }
    const opened = await openPane($)
    return { text: opened.isPlaced ? 'Codex workers pane opened.' : 'Codex workers pane is waiting for a surface.' }
  })

  on('ui.close', { id: 'codex-workers' }, async ($, e, next) => {
    const result = await next(e)
    await update($, paneOpen, current => sameValue(current, false) ? current : false)
    return result
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Text, Button, Progress } = $.ui.resolve(e)
    const [{ workers, now, codex, gemini, claude, versionDrift, queued, compute: computeSnapshot, expandedIds }, nowMs] = await Promise.all([
      readRenderState($), $.clock.now(),
    ])
    const groups = groupWorkers(workers, now)
    const visibleWorkers = groups.flatMap(group => group.workers)
    const visibleIds = visibleWorkers.map(worker => worker.record.id)
    const expandedSet = new Set(expandedIds)
    const allExpanded = visibleIds.length > 0 && visibleIds.every(id => expandedSet.has(id))
    const columns = e.props.bodyColumns
    const focused = e.props.isFocused === true
    const longestName = Math.max(1, ...visibleWorkers.map(worker => Array.from(displayName(worker.record)).length))
    const nameWidth = Math.max(1, Math.min(14, longestName, columns - 25))
    const footer = [
      ...usageFooterRows(claude, codex, gemini, nowMs, columns),
      ...computeFooterRows(computeSnapshot, nowMs, columns),
    ]
    // where-am-i (local plugin, optional): "This conversation" + "Projects" sections at the top; an empty Box without it.
    // A stuck where-am-i must not hold this pane: after the limit, draw without it and leave it out for a while.
    let whereAmI: RenderElement | null = null
    if (nowMs >= whereAmIRetryAt) {
      const panel = $.ui.render({ plugin: 'where-am-i', component: 'summary', props: { columns } }).catch(() => null)
      const timer = new AbortController()
      const late = $.clock.sleep(WHERE_AM_I_LIMIT_MS, { signal: timer.signal }).then(() => 'late' as const, () => panel)
      const answer = await Promise.race([panel, late])
      timer.abort()
      if (answer === 'late') whereAmIRetryAt = nowMs + WHERE_AM_I_RETRY_MS
      else whereAmI = answer
    }
    return (
      <Box flexDirection="column">
        {whereAmI}
        {versionDrift && (
          <Text color="yellow" wrap="truncate-end">
            {`codex-workers ${versionDrift.loaded} loaded, ${versionDrift.installed} installed — run /reload-plugins`}
          </Text>
        )}
        <Box flexDirection="row">
          {renderSegments({ Box, Text }, workersHeader(visibleWorkers, queued, columns))}
        </Box>
        {groups.length === 0 && <Text dimColor>No Codex workers yet.</Text>}
        {groups.map(group => {
          const count = group.workers.length
          const stats = count + (count === 1 ? ' worker · ' : ' workers · ') + summary(group.workers)
          const batch = clip(group.batch, Math.max(3, columns - stats.length - 2))
          const gap = Math.max(2, columns - Array.from(batch).length - stats.length)
          const batchRow = clipRow([{ text: batch, bold: true }, { text: ' '.repeat(gap) + stats, dimColor: true }], columns)
          return (
            <Box flexDirection="column">
              <Text wrap="truncate-end">{batchRow.map(segment => renderTextSegment(Text, segment))}</Text>
              {group.workers.map(worker => {
                const id = worker.record.id
                const isExpanded = expandedSet.has(id)
                const toggleGlyph = isExpanded ? '▾ ' : '▸ '
                const row = clipRow([
                  { text: '  ' }, { text: toggleGlyph, dimColor: true },
                  ...workerRowSegments(worker, now, columns, nameWidth).slice(1),
                ], columns)
                const rowText = <Text wrap="truncate-end">{row.map(segment => renderTextSegment(Text, segment))}</Text>
                const progress = columns >= 40 && workerStatus(worker) === 'running' && isGpuEngine(worker.record.engine)
                  ? worker.progress : undefined
                const done = progress?.done ?? null
                const total = progress?.total ?? null
                const valueText = `${done}/${total}`
                return (
                  <Box flexDirection="column">
                    {/* Unfocused rows stay plain to avoid flashing during periodic redraws. */}
                    {focused ? (
                      <Button
                        key={id}
                        plain
                        onPress={() => update($, expanded, current => {
                          const ids = toggleId(current, id)
                          return sameValue(current, ids) ? current : ids
                        })}
                      >
                        {rowText}
                      </Button>
                    ) : rowText}
                    {done !== null && total !== null && (
                      <Box flexDirection="row" paddingLeft={5} height={1} overflow="hidden">
                        {/* The terminal Progress draws its caption above the track. Keep the track on a single row. */}
                        <Box flexDirection="column" justifyContent="flex-end" width={22} height={1} overflow="hidden">
                          <Box flexShrink={0}>
                            <Progress
                              label={progress?.stage || worker.record.name.trim() || id}
                              value={done}
                              max={total}
                              valueText={valueText}
                              color="claude"
                            />
                          </Box>
                        </Box>
                        <Text dimColor wrap="truncate-end">{'  ' + valueText}</Text>
                      </Box>
                    )}
                    {isExpanded && expandedLogRows(worker, now, columns).map(logRow => (
                      <Box flexDirection="row">
                        {logRow.map(segment => renderTextSegment(Text, segment))}
                      </Box>
                    ))}
                  </Box>
                )
              })}
            </Box>
          )
        })}
        {visibleIds.length > 0 && (focused ? (
          <Button
            key="expand-all"
            plain
            label={clip(allExpanded ? '▾ collapse all' : '▸ expand all', columns)}
            onPress={() => update($, expanded, current => {
              const ids = allExpanded ? [] : visibleIds
              return sameValue(current, ids) ? current : ids
            })}
          />
        ) : (
          <Text dimColor wrap="truncate-end">{clip('click the pane (ctrl+x tab), then a row to expand its log', columns)}</Text>
        ))}
        {footer.map(row => (
          <Box flexDirection="row">
            {renderSegments({ Box, Text }, row)}
          </Box>
        ))}
      </Box>
    )
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    // The band is asked once per plugin (e.plugin): draw only this plugin's row and pass the others on,
    // or every other plugin's row (e.g. where-am-i) is drawn over with this band.
    if (e.props.hasSurvey || e.plugin !== 'codex-workers') return next(e)
    const { Box, Text } = $.ui.resolve(e)
    const { workers, now, codex, gemini, claude, versionDrift, queued } = await readRenderState($)
    const row = layoutBand(workers, now, claude, codex, e.props.bodyColumns, versionDrift, queued, gemini)
    return (
      <Box flexDirection="row">
        {row.map(segment => renderTextSegment(Text, segment))}
      </Box>
    )
  })
}
