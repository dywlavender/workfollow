import { api } from '@/services/api'

export const DEFAULT_REVIEW_DAYS = 30

export interface Metrics {
  all_total: number
  pending: number
  adopted_total: number
  decided_total: number
  false_positive_total: number
  effective_rate: number | null
  all_rate: number | null
  false_rate: number | null
  coverage: number | null
}
export interface CategoryStats extends Metrics {
  label: string
  noise_alert?: boolean
}
export interface Stats extends Metrics {
  runs: number
  pending_topics: number
  my_pending?: number
  my_pending_topics?: number
  nudgeable_team_ids?: string[]
  topics: number
  teams: Record<string, string>
  noise_policy?: { min_decided: number; fp_threshold: number }
  weekly: (Metrics & { label: string })[]
  categories: CategoryStats[]
  missed: number
  questions: number
  closed: number
  question_rate: number | null
}
export interface EvalDataset {
  exported_at: string
  noise_policy: { min_decided: number; fp_threshold: number }
  positive_count: number
  negative_count: number
  positives: Record<string, unknown>[]
  negatives: Record<string, unknown>[]
}
export interface Run extends Metrics {
  id: string
  title: string
  story_id?: string | null
  branch?: string | null
  authors?: string[]
  is_mine?: boolean
  summary: string
  team_id: string
  topic_id: string
  team_note_id?: string
  review_type: string
  created_at: string
  round_no: number
  new_issue_count: number
  persisted_issue_count: number
  resolved_issue_count: number
  open_question_count: number
}
export type DecisionReason = 'PROJECT_CONTEXT' | 'FRAMEWORK_GUARD' | 'INTERNAL_STANDARD' | 'AI_MISREAD' | 'OTHER'

export interface Issue {
  id: string
  team_id: string
  topic_title: string
  story_id?: string | null
  topic_id: string
  last_seen_run_id: string
  item_kind: string
  status: string
  status_in_run: string
  title: string
  location: string
  author_name?: string | null
  author_email?: string | null
  source_branch?: string | null
  is_mine?: boolean
  severity: string
  category: string
  seen_rounds: number
  trigger_text: string
  mechanism_text: string
  impact_text: string
  suggestion_text: string
  decision_reason?: DecisionReason | null
  decision_note?: string
}
export interface Detail extends Run {
  env_code?: string | null
  items: Issue[]
  carried_pending?: Issue[]
  history: { id: string; round_no: number; branch?: string | null }[]
}
export interface TopicRound {
  id: string
  round_no: number
  branch?: string | null
  created_at: string
  summary: string
  authors?: string[]
  new_issue_count: number
  persisted_issue_count: number
  resolved_issue_count: number
  open_question_count: number
}
export interface TopicSummary extends Metrics {
  topic_id: string
  team_id: string
  review_type: string
  title: string
  story_id?: string | null
  env_code?: string | null
  branch?: string | null
  authors?: string[]
  is_mine?: boolean
  round_count: number
  total_rounds: number
  latest_run_id: string
  latest_round_no: number
  latest_created_at: string
  latest_summary: string
  latest_team_note_id?: string | null
  rounds: TopicRound[]
}
export interface CodeSnippet {
  repo: string
  path: string
  ref: string
  commit: string
  start_line: number
  end_line: number
  highlight_start: number
  highlight_end: number
  total_lines: number
  lines: { num: number; text: string }[]
}
export interface ConventionCandidate {
  id: string
  team_id: string
  team_name: string
  topic_id: string
  topic_title: string
  story_id?: string | null
  last_seen_run_id: string
  title: string
  location: string
  category: string
  severity: string
  status: string
  decision_reason?: DecisionReason | null
  decision_note: string
  author_name?: string | null
  decided_at?: string | null
}
export interface ConventionsData {
  total_rejected: number
  reason_counts: Record<string, number>
  candidates: ConventionCandidate[]
  markdown_draft: string
}
interface List<T> {
  items: T[]
  total: number
  topic_title?: string | null
}
const get = async <T>(path: string, params: object = {}) => (await api.get<T>('/reviews/' + path, { params })).data
export const ledger = {
  pendingTopicsCount: async () => (await get<{ count: number }>('pending-runs/count')).count,
  stats: (params: object) => get<Stats>('stats', params),
  topics: (params: object) => get<List<TopicSummary>>('topics', params),
  runs: (params: object) => get<List<Run>>('runs', params),
  issues: (params: object) => get<List<Issue>>('issues', params),
  detail: (id: string) => get<Detail>('runs/' + encodeURIComponent(id)),
  issueCode: (id: string, params: { run_id?: string; context?: number } = {}) =>
    get<CodeSnippet>('issues/' + encodeURIComponent(id) + '/code', params),
  decide: (
    id: string,
    status: string,
    decision_note: string,
    decision_reason?: DecisionReason | null,
    expectedStatus?: 'PENDING' | 'ADOPTED' | 'REJECTED' | 'FALSE_POSITIVE',
  ) =>
    api.patch('/reviews/issues/' + id + '/decision', {
      status,
      decision_note,
      ...(decision_reason ? { decision_reason } : {}),
      ...(expectedStatus ? { expected_status: expectedStatus } : {}),
    }),
  missed: (id: string, data: object) => api.post('/reviews/runs/' + id + '/missed', data),
  nudgeTopic: async (topicId: string) =>
    (await api.post<{ ok: boolean; notified_users: string[]; pending_count: number }>('/reviews/topics/' + encodeURIComponent(topicId) + '/nudge')).data,
  conventions: (params: object) => get<ConventionsData>('conventions', params),
  evalDataset: (params: object) => get<EvalDataset>('eval-dataset', params),
  publishConventions: (data: { team_id: string; title: string; markdown: string }) =>
    api.post<{ ok: boolean; note_id: string; team_id: string; path: string }>('/reviews/conventions/publish', data),
}
