import { api } from '@/services/api'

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
export interface Stats extends Metrics {
  runs: number
  topics: number
  teams: Record<string, string>
  weekly: (Metrics & { label: string })[]
  categories: (Metrics & { label: string })[]
  missed: number
  questions: number
  closed: number
  question_rate: number | null
}
export interface Run extends Metrics {
  id: string
  title: string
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
export interface Issue {
  id: string
  team_id: string
  topic_title: string
  topic_id: string
  last_seen_run_id: string
  item_kind: string
  status: string
  status_in_run: string
  title: string
  location: string
  severity: string
  category: string
  seen_rounds: number
  trigger_text: string
  mechanism_text: string
  impact_text: string
  suggestion_text: string
  decision_note?: string
}
export interface Detail extends Run {
  items: Issue[]
  history: { id: string; round_no: number }[]
}
interface List<T> {
  items: T[]
  total: number
}
const get = async <T>(path: string, params: object = {}) => (await api.get<T>('/reviews/' + path, { params })).data
export const ledger = {
  stats: (params: object) => get<Stats>('stats', params),
  runs: (params: object) => get<List<Run>>('runs', params),
  issues: (params: object) => get<List<Issue>>('issues', params),
  detail: (id: string) => get<Detail>('runs/' + encodeURIComponent(id)),
  decide: (id: string, status: string, decision_note: string) =>
    api.patch('/reviews/issues/' + id + '/decision', { status, decision_note }),
  missed: (id: string, data: object) => api.post('/reviews/runs/' + id + '/missed', data),
}
