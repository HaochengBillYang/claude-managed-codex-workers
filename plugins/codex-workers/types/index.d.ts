export type RunStatus = 'running' | 'done' | 'failed' | 'killed'

export type RunEngine = 'codex' | 'gemini'

export type RunRecord = {
  id: string
  name: string
  batch: string
  engine?: RunEngine
  effort: 'low' | 'medium' | 'high'
  /** Model id (e.g. gpt-6.2-sol, gemini-4-hydrogen-low); absent in older records. */
  model?: string
  sandbox: 'read-only' | 'workspace-write'
  pid: number
  status: RunStatus
  exit_code: number | null
  started_at: number
  ended_at: number | null
  events: string
  result: string
  brief?: string
  failure?: string
  handed_off_to?: string
}

export type Worker = {
  record: RunRecord
  activity: string
  lostAt: number | null
  resultLine: string
}

export type WorkersSnapshot = { now: number; workers: Worker[] }

export type UsageWindow = { percent: number; resets: string }

export type CodexUsage = {
  fiveHour: UsageWindow | null
  weekly: UsageWindow | null
  resets: { count: number; expires: string | null } | null
  advice: string | null
  status: 'OK' | 'THROTTLE' | 'SQUEEZE' | 'BLOCKED' | 'UNKNOWN'
  until: number | null
  reason: string | null
}

export type ClaudeUsageWindow = { percent: number; resetsAt: string | null }

export type ClaudeUsage = {
  fiveHour: ClaudeUsageWindow | null
  weekly: ClaudeUsageWindow | null
  contextPercent: number | null
  costUsd: number | null
}

export type VersionDrift = { loaded: string; installed: string }

declare module 'claude-code' {
  interface PluginState {
    'codex-workers': {
      runs: Shaped<WorkersSnapshot>
      usage: Shaped<CodexUsage>
      geminiUsage: Shaped<CodexUsage | null>
      claudeUsage: Shaped<ClaudeUsage>
      seenIds: Shaped<string[]>
      paneOpen: boolean
      drift: VersionDrift | null
      queue: Shaped<{ queued: number }>
      notified: Shaped<Pick<CodexUsage, 'status' | 'advice'>>
    }
  }
}
