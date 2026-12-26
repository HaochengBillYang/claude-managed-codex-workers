export type RunStatus = 'running' | 'done' | 'failed' | 'killed'

export type RunEngine = 'codex' | 'gemini' | 'colab' | 'kaggle'

export type RunRecord = {
  id: string
  name: string
  batch: string
  engine?: RunEngine
  effort?: 'low' | 'medium' | 'high' | 'xhigh'
  /** Model id (e.g. gpt-6.3-astra, gemini-4-hydrogen-low, T4, T4x2, V5E1, CPU); absent in older records. */
  model?: string
  sandbox?: 'read-only' | 'workspace-write'
  pid: number
  status: RunStatus
  exit_code: number | null
  started_at: number
  ended_at: number | null
  events?: string
  result?: string
  brief?: string
  failure?: string
  handed_off_to?: string
  out?: string
  quota?: string
  live_log?: string
  /** Total tokens the run used, as the engine reported them (gemini-run.sh records agy's usage); absent if unknown. */
  tokens?: number
}

export type ProgressInfo = {
  done: number | null
  total: number | null
  pct: number | null
  etaSeconds: number | null
  stage: string | null
}

export type Color = 'yellow' | 'red' | 'success' | 'warning' | 'error' | 'claude' | 'subtle' | 'inactive' | 'suggestion'

export type LogSegment = {
  text: string
  color?: Color
  dimColor?: boolean
  bold?: boolean
  inverse?: boolean
  meter?: { filled: number; width: number; color: Color }
}

export type WorkerLog = {
  lines: LogSegment[][]
  earlier: number
  basename: string
  waiting?: boolean
}

export type Worker = {
  record: RunRecord
  activity: string
  lostAt: number | null
  resultLine: string
  log?: WorkerLog
  progress?: ProgressInfo | null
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

export type KaggleQuotaWindow = {
  used_h: number | null
  remaining_h: number
  total_h: number | null
  refresh_at: string | null
}

export type KaggleCompute =
  | { gpu: KaggleQuotaWindow; tpu?: KaggleQuotaWindow | null; status: 'OK' | 'THROTTLE' | 'BLOCKED' }
  | { error: string }

export type ColabCompute =
  | {
      paid_units?: number
      rate_per_h?: number
      active_sessions?: number
      eligible_gpus?: string[]
      eligible_tpus?: string[]
      free_quota?: number
      free_refill_at?: number
    }
  | { error: string }

export type LocalCompute =
  | {
      cpus: number
      load1: number
      cpu_pct: number
      mem_used_pct: number
      cuda: boolean
      note?: string
    }
  | { error: string }

export type ComputeUsage = {
  fetched_at: number
  kaggle?: KaggleCompute
  colab?: ColabCompute
  local?: LocalCompute
}

declare module 'claude-code' {
  // offered by the local where-am-i plugin; placed at the top of the workers pane
  interface PluginComponents {
    'where-am-i': { summary: { columns: number } }
  }

  interface PluginState {
    'codex-workers': {
      runs: Shaped<WorkersSnapshot>
      usage: Shaped<CodexUsage>
      geminiUsage: Shaped<CodexUsage | null>
      claudeUsage: Shaped<ClaudeUsage>
      compute: Shaped<ComputeUsage | null>
      seenIds: Shaped<string[]>
      expanded: Shaped<string[]>
      paneOpen: boolean
      drift: VersionDrift | null
      queue: Shaped<{ queued: number }>
      notified: Shaped<Pick<CodexUsage, 'status' | 'advice'>>
    }
  }
}
