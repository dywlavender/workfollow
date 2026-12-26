<script setup lang="ts">
import { computed, reactive, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { IconRefresh } from '@tabler/icons-vue'
import { NButton, NInput, NModal, NPagination, NSelect, useMessage } from 'naive-ui'
import {
  ledger,
  type CodeSnippet,
  type ConventionsData,
  type DecisionReason,
  type Detail,
  type Issue,
  type Run,
  type Stats,
  type TopicSummary,
} from '@/api/reviews'
import { useRealtimeStore } from '@/stores/realtime'

const router = useRouter()
const route = useRoute()
const message = useMessage()
const realtime = useRealtimeStore()
const filters = reactive({ team_id: '', review_type: '', days: 30, q: '' })
const searchInput = ref('')
let searchTimer: ReturnType<typeof setTimeout> | undefined
watch(searchInput, (val) => {
  clearTimeout(searchTimer)
  const trimmed = val.trim()
  if (trimmed === filters.q) return
  searchTimer = setTimeout(() => {
    filters.q = trimmed
  }, 220)
})
const query = reactive({ status: 'PENDING', category: '', topic_id: '', branch: '', item_kind: 'FINDING' })
const topicName = ref('')
const page = ref(1)
const pageSize = ref(20)
const pageSizeOptions = [10, 20, 50, 100]
const total = ref(0)
const rangeStart = computed(() => (total.value ? (page.value - 1) * pageSize.value + 1 : 0))
const rangeEnd = computed(() => Math.min(total.value, page.value * pageSize.value))
const tab = ref<'runs' | 'issues' | 'analytics'>('runs')
const runsView = ref<'grouped' | 'flat'>('grouped')
const expandedTopics = ref<Record<string, boolean>>({})
const stats = ref<Stats>()
const topics = ref<TopicSummary[]>([])
const runs = ref<Run[]>([])
const issues = ref<Issue[]>([])
const conventions = ref<ConventionsData>()
const publishTeamId = ref('')
const publishingConventions = ref(false)
const detail = ref<Detail>()
const kind = ref('FINDING')
const notes = ref<Record<string, string>>({})
const busy = ref(false)
const loading = ref(false)
const error = ref('')

const statuses: Record<string, string> = {
  PENDING: '待处理',
  AUTO_FIXED: '自动已修',
  ADOPTED: '已采纳',
  REJECTED: '不采纳',
  FALSE_POSITIVE: '误报',
}
const actionLabels: Record<string, string> = {
  ADOPTED: '采纳',
  REJECTED: '不采纳',
  FALSE_POSITIVE: '误报',
}
const reasonOptions: { value: DecisionReason; label: string; short: string }[] = [
  { value: 'FRAMEWORK_GUARD', label: '上游/网关/框架已统一兜底', short: '上游/框架已兜底' },
  { value: 'INTERNAL_STANDARD', label: '符合内部设计规范', short: '符合内部规范' },
  { value: 'PROJECT_CONTEXT', label: '项目背景 / 业务有意为之', short: '项目背景' },
  { value: 'AI_MISREAD', label: 'AI 误读了代码', short: 'AI 误读代码' },
  { value: 'OTHER', label: '其他原因', short: '其他' },
]
const reasonShortMap: Record<string, string> = Object.fromEntries(reasonOptions.map((r) => [r.value, r.short]))
const kinds: Record<string, string> = { FINDING: '确认缺陷', OPEN_QUESTION: '待确认项', HUMAN_MISSED: '人工漏检' }
const occurrences: Record<string, string> = {
  NEW: '新增',
  PERSISTED: '延续',
  AUTO_RESOLVED: '自动闭环',
  CARRIED: '前序遗留',
}
const choices = (values: Record<string, string>) =>
  Object.entries(values).map(([value, label]) => ({ value, label }))
const pct = (n: number | null | undefined) => (n == null ? '—' : +(n * 100).toFixed(1) + '%')
const dates = [7, 30, 90, 0].map((value) => ({ value, label: value ? '近' + value + '天' : '全部时间' }))
const draft = reactive({ title: '', location: '', severity: 'P1', mechanism_text: '', suggestion_text: '' })
const series = ['effective_rate', 'false_rate'] as const

const points = computed(() => {
  const rows = stats.value?.weekly ?? []
  return rows.map((r, i) => ({ ...r, x: rows.length === 1 ? 200 : 40 + (348 * i) / (rows.length - 1) }))
})

const categoryOptions = computed(() => {
  const map: Record<string, string> = { '': '全部类别' }
  for (const c of stats.value?.categories ?? []) map[c.label] = c.label
  return choices(map)
})

function formatAuthors(authors?: string[]): string {
  if (!authors?.length) return '—'
  if (authors.length <= 2) return authors.join('、')
  return `${authors.slice(0, 2).join('、')} 等 ${authors.length} 人`
}

function showBranchTag(title: string, branch?: string | null): boolean {
  return Boolean(branch && branch !== title && !title.includes(branch))
}

function runIssueSummary(r: {
  new_issue_count: number
  persisted_issue_count: number
  resolved_issue_count: number
}): string {
  const active = r.new_issue_count + r.persisted_issue_count
  if (!active && r.resolved_issue_count) return `已自动闭环 ${r.resolved_issue_count} 条`
  if (!active) return '无问题'
  const parts: string[] = []
  if (r.new_issue_count) parts.push(`新 ${r.new_issue_count}`)
  if (r.persisted_issue_count) parts.push(`延续 ${r.persisted_issue_count}`)
  if (r.resolved_issue_count) parts.push(`闭环 ${r.resolved_issue_count}`)
  return `共 ${active} 条（${parts.join('，')}）`
}

function toggleTopicRounds(topicId: string) {
  expandedTopics.value = { ...expandedTopics.value, [topicId]: !expandedTopics.value[topicId] }
}

let version = 0
async function refresh() {
  const n = ++version
  loading.value = true
  error.value = ''
  try {
    const params = { ...filters, page: page.value, size: pageSize.value }
    if (tab.value === 'analytics') {
      const [data, conv] = await Promise.all([ledger.stats({ ...filters }), ledger.conventions({ ...filters })])
      if (n !== version) return
      stats.value = data
      conventions.value = conv
      const teamIds = Object.keys(data.teams)
      if (!publishTeamId.value || !(publishTeamId.value in data.teams)) {
        publishTeamId.value = filters.team_id || (teamIds.length === 1 ? teamIds[0] : '')
      }
    } else if (tab.value === 'runs' && runsView.value === 'grouped') {
      const [data, list] = await Promise.all([ledger.stats({ ...filters }), ledger.topics(params)])
      if (n !== version) return
      stats.value = data
      total.value = list.total
      topics.value = list.items
    } else {
      const [data, list] = await Promise.all([
        ledger.stats({ ...filters }),
        tab.value === 'runs' ? ledger.runs(params) : ledger.issues({ ...params, ...query }),
      ])
      if (n !== version) return
      stats.value = data
      total.value = list.total
      if (tab.value === 'runs') runs.value = list.items as Run[]
      else {
        issues.value = list.items as Issue[]
        if (query.topic_id && !topicName.value) {
          topicName.value = list.topic_title || issues.value[0]?.topic_title || '当前分支'
        }
      }
    }
    void realtime.refreshPendingReviewRunsCount()
  } catch {
    if (n === version) error.value = '无法加载评审数据，请检查团队权限或重试。'
  } finally {
    if (n === version) loading.value = false
  }
}

const singleQuery = (val: unknown) => (typeof val === 'string' ? val.trim() : '')
let syncingRoute = false

function applyRouteQuery() {
  if (route.path !== '/reviews') return
  const nextTab = singleQuery(route.query.tab)
  const teamId = singleQuery(route.query.team_id)
  const reviewType = singleQuery(route.query.review_type)
  const daysRaw = singleQuery(route.query.days)
  const qVal = singleQuery(route.query.q)
  const hasStatus = route.query.status !== undefined
  const statusVal = singleQuery(route.query.status)
  const categoryVal = singleQuery(route.query.category)
  const topicId = singleQuery(route.query.topic_id)
  const branchVal = singleQuery(route.query.branch)
  const itemKind = singleQuery(route.query.item_kind)
  const hasAny = Boolean(
    nextTab || teamId || reviewType || daysRaw || qVal || hasStatus || categoryVal || topicId || branchVal || itemKind,
  )
  if (!hasAny) return

  syncingRoute = true
  try {
    filters.team_id = teamId
    filters.review_type = reviewType === 'CODE' || reviewType === 'DESIGN' ? reviewType : ''
    if (daysRaw && [0, 7, 30, 90].includes(Number(daysRaw))) {
      filters.days = Number(daysRaw)
    } else if (topicId) {
      filters.days = 0
    } else {
      filters.days = 30
    }
    filters.q = qVal
    searchInput.value = qVal
    if (nextTab === 'runs' || nextTab === 'issues' || nextTab === 'analytics') {
      tab.value = nextTab
    } else if (topicId || branchVal) {
      tab.value = 'issues'
    }
    if (hasStatus && (statusVal === '' || statusVal in statuses)) {
      query.status = statusVal
    }
    query.category = categoryVal
    if (topicId !== query.topic_id) topicName.value = ''
    query.topic_id = topicId
    query.branch = branchVal
    query.item_kind = itemKind in kinds ? itemKind : 'FINDING'
  } finally {
    syncingRoute = false
  }
}

const filterRouteKey = computed(() =>
  JSON.stringify([
    route.path,
    singleQuery(route.query.tab),
    singleQuery(route.query.team_id),
    singleQuery(route.query.review_type),
    singleQuery(route.query.days),
    singleQuery(route.query.q),
    route.query.status !== undefined ? singleQuery(route.query.status) : null,
    singleQuery(route.query.category),
    singleQuery(route.query.topic_id),
    singleQuery(route.query.branch),
    singleQuery(route.query.item_kind),
  ]),
)

applyRouteQuery()
watch(filterRouteKey, () => {
  applyRouteQuery()
})

watch(
  () => [filters.team_id, filters.review_type, filters.days, filters.q],
  () => {
    if (syncingRoute) return
    query.topic_id = ''
    query.branch = ''
    topicName.value = ''
  },
  { flush: 'sync' },
)
watch(
  [filters, tab, runsView, query],
  () => {
    page.value = 1
    void refresh()
  },
  { immediate: true },
)
watch(page, refresh)
watch(pageSize, () => {
  if (page.value !== 1) {
    page.value = 1
    return
  }
  void refresh()
})

async function manualRefresh() {
  await Promise.all([refresh(), runId.value ? loadDetail() : Promise.resolve()])
}

function switchTab(next: 'runs' | 'issues' | 'analytics') {
  if (next === 'issues' && tab.value !== 'issues' && !query.topic_id && !query.branch) {
    query.item_kind = 'FINDING'
    query.status = stats.value?.pending ? 'PENDING' : ''
  }
  tab.value = next
}

const runId = computed(() => (typeof route.query.run === 'string' ? route.query.run : ''))
const focusedIssueId = computed(() => (typeof route.query.issue === 'string' ? route.query.issue : ''))
const expandedAnalysis = ref<Record<string, boolean>>({})
const noteEditorOpen = ref<Record<string, boolean>>({})
const showOtherIssues = ref(false)

const GENERIC_ROOT_DIRS = new Set([
  'src',
  'app',
  'lib',
  'pkg',
  'internal',
  'cmd',
  'test',
  'tests',
  'docs',
  'scripts',
  'config',
  'public',
  'assets',
])

function shortLocation(location?: string | null, includeSymbol = true): string {
  const raw = (location ?? '').trim().replaceAll('\\', '/').replace(/^\.\//, '')
  if (!raw) return ''
  let body = raw
  let lineSuffix = ''
  const lineMatch = /:L?(\d+(?:-L?\d+)?)$/i.exec(body)
  if (lineMatch) {
    lineSuffix = ':' + lineMatch[1].replace(/l/gi, '')
    body = body.slice(0, lineMatch.index)
  }
  const hashIdx = body.indexOf('#')
  const filePart = hashIdx >= 0 ? body.slice(0, hashIdx) : body
  const rawSymbol = hashIdx >= 0 ? body.slice(hashIdx) : ''
  const symbol = includeSymbol && rawSymbol.length <= 36 ? rawSymbol : ''
  const parts = filePart.split('/').filter(Boolean)
  const base = parts.at(-1) || ''
  if (!base) return raw
  const appPrefix = parts.length >= 2 && !GENERIC_ROOT_DIRS.has(parts[0].toLowerCase()) ? parts[0] : ''
  return appPrefix ? `${appPrefix} / ${base}${symbol}${lineSuffix}` : `${base}${symbol}${lineSuffix}`
}

function copyLocation(location?: string | null) {
  if (!location) return
  if (navigator.clipboard?.writeText) {
    void navigator.clipboard.writeText(location).then(
      () => message.success('已复制完整位置'),
      () => message.info(location),
    )
  } else {
    message.info(location)
  }
}

const filteredItems = computed(() => detail.value?.items.filter((i) => i.item_kind === kind.value) ?? [])
const carriedPending = computed(() =>
  (detail.value?.carried_pending ?? []).filter((i) => i.item_kind === kind.value),
)
const focusedItem = computed(() =>
  focusedIssueId.value ? filteredItems.value.find((i) => i.id === focusedIssueId.value) : undefined,
)
const otherItems = computed(() =>
  focusedItem.value ? filteredItems.value.filter((i) => i.id !== focusedItem.value!.id) : filteredItems.value,
)
const displayedItems = computed(() => {
  if (!focusedItem.value) return filteredItems.value
  return showOtherIssues.value ? [focusedItem.value, ...otherItems.value] : [focusedItem.value]
})

const codeOpen = ref<Record<string, boolean>>({})
const codeSnippets = ref<Record<string, CodeSnippet>>({})
const codeLoading = ref<Record<string, boolean>>({})
const codeErrors = ref<Record<string, string>>({})
const codeContext = ref<Record<string, number>>({})
const pendingDecision = ref<Record<string, { status: 'REJECTED' | 'FALSE_POSITIVE'; reason: DecisionReason | null }>>(
  {},
)

function isCodeLocation(location?: string | null): boolean {
  if (!detail.value || detail.value.review_type !== 'CODE') return false
  const raw = (location ?? '').trim()
  return Boolean(raw && (raw.includes('/') || raw.includes('.')))
}

async function fetchIssueCode(issue: Issue, context = 15) {
  codeLoading.value = { ...codeLoading.value, [issue.id]: true }
  codeErrors.value = { ...codeErrors.value, [issue.id]: '' }
  try {
    const snippet = await ledger.issueCode(issue.id, { run_id: detail.value?.id, context })
    codeSnippets.value = { ...codeSnippets.value, [issue.id]: snippet }
    codeContext.value = { ...codeContext.value, [issue.id]: context }
  } catch (err: any) {
    const detailMsg = err?.response?.data?.detail
    codeErrors.value = {
      ...codeErrors.value,
      [issue.id]: typeof detailMsg === 'string' && detailMsg ? detailMsg : '暂无法读取对应分支的代码片段',
    }
  } finally {
    codeLoading.value = { ...codeLoading.value, [issue.id]: false }
  }
}

function toggleCode(issue: Issue) {
  if (!isCodeLocation(issue.location)) {
    copyLocation(issue.location)
    return
  }
  const next = !codeOpen.value[issue.id]
  codeOpen.value = { ...codeOpen.value, [issue.id]: next }
  if (next && !codeSnippets.value[issue.id] && !codeLoading.value[issue.id]) {
    void fetchIssueCode(issue, codeContext.value[issue.id] ?? 15)
  }
}

function expandMoreCode(issue: Issue) {
  const nextCtx = Math.min(60, (codeContext.value[issue.id] ?? 15) + 25)
  void fetchIssueCode(issue, nextCtx)
}

function startDecision(issue: Issue, status: string) {
  if (status === 'ADOPTED') {
    const rest = { ...pendingDecision.value }
    delete rest[issue.id]
    pendingDecision.value = rest
    void save(issue, 'ADOPTED', null)
    return
  }
  if (status === 'REJECTED' || status === 'FALSE_POSITIVE') {
    pendingDecision.value = {
      ...pendingDecision.value,
      [issue.id]: {
        status,
        reason: pendingDecision.value[issue.id]?.reason ?? issue.decision_reason ?? null,
      },
    }
  }
}

function selectPendingReason(issueId: string, reason: DecisionReason) {
  const current = pendingDecision.value[issueId]
  if (!current) return
  pendingDecision.value = {
    ...pendingDecision.value,
    [issueId]: { ...current, reason: current.reason === reason ? null : reason },
  }
}

function cancelPendingDecision(issueId: string) {
  const rest = { ...pendingDecision.value }
  delete rest[issueId]
  pendingDecision.value = rest
}

async function confirmPendingDecision(issue: Issue) {
  const pending = pendingDecision.value[issue.id]
  if (!pending) return
  await save(issue, pending.status, pending.reason)
  cancelPendingDecision(issue.id)
}

function copyConventionsDraft() {
  const text = conventions.value?.markdown_draft
  if (!text) return
  if (navigator.clipboard?.writeText) {
    void navigator.clipboard.writeText(text).then(
      () => message.success('已复制 Markdown 约定草稿，可直接粘贴进知识库'),
      () => message.error('复制失败，请手动选中复制'),
    )
  }
}

async function publishConventionsToTeam() {
  const text = conventions.value?.markdown_draft
  const targetTeam = filters.team_id || publishTeamId.value
  if (!text || !targetTeam || publishingConventions.value) {
    if (!targetTeam) message.warning('请先选择要保存到的目标团队')
    return
  }
  publishingConventions.value = true
  try {
    const today = new Date().toISOString().slice(0, 10)
    const teamLabel = stats.value?.teams[targetTeam] || ''
    const res = await ledger.publishConventions({
      team_id: targetTeam,
      title: `评审背景与免检约定汇总（${teamLabel ? `${teamLabel} · ` : ''}${today}）`,
      markdown: text,
    })
    message.success('已保存到团队知识库「评审背景约定」分类')
    if (res.data?.path) {
      await router.push(res.data.path)
    }
  } catch (err: any) {
    message.error(err?.response?.data?.detail ?? '保存团队知识库失败')
  } finally {
    publishingConventions.value = false
  }
}

function hasCoreSummary(i: Issue): boolean {
  return Boolean(i.mechanism_text?.trim() || i.impact_text?.trim() || i.suggestion_text?.trim())
}
function shouldCollapseTrigger(i: Issue): boolean {
  const trigger = i.trigger_text?.trim() ?? ''
  if (!trigger || !hasCoreSummary(i)) return false
  const coreLen = (i.mechanism_text?.trim().length ?? 0) + (i.impact_text?.trim().length ?? 0)
  return trigger.length > 60 || coreLen > 160
}
function isTriggerOpen(i: Issue): boolean {
  return !shouldCollapseTrigger(i) || Boolean(expandedAnalysis.value[i.id])
}
function toggleTrigger(id: string) {
  expandedAnalysis.value = { ...expandedAnalysis.value, [id]: !expandedAnalysis.value[id] }
}
function isNoteOpen(i: Issue): boolean {
  return Boolean(noteEditorOpen.value[i.id] || notes.value[i.id]?.trim())
}
function toggleNote(id: string) {
  noteEditorOpen.value = { ...noteEditorOpen.value, [id]: !noteEditorOpen.value[id] }
}

function open(id: string, section = 'FINDING', issueId = '') {
  kind.value = section
  showOtherIssues.value = false
  const nextQuery = { ...route.query }
  if (id) nextQuery.run = id
  else delete nextQuery.run
  if (id && issueId) nextQuery.issue = issueId
  else delete nextQuery.issue
  void router.replace({ path: '/reviews', query: nextQuery })
}
let request = 0
async function loadDetail() {
  const n = ++request
  if (!runId.value) return
  try {
    const data = await ledger.detail(runId.value)
    if (n !== request) return
    detail.value = data
    const allItems = [...data.items, ...(data.carried_pending ?? [])]
    notes.value = Object.fromEntries(allItems.map((i) => [i.id, i.decision_note ?? '']))
    if (focusedIssueId.value) {
      const target = allItems.find((i) => i.id === focusedIssueId.value)
      if (target) kind.value = target.item_kind
    }
  } catch {
    if (n === request) {
      message.error('无法查看本次评审，请核对团队权限')
      open('')
    }
  }
}
watch(
  runId,
  () => {
    detail.value = undefined
    expandedAnalysis.value = {}
    noteEditorOpen.value = {}
    codeOpen.value = {}
    codeSnippets.value = {}
    codeLoading.value = {}
    codeErrors.value = {}
    codeContext.value = {}
    pendingDecision.value = {}
    showOtherIssues.value = false
    Object.assign(draft, { title: '', location: '', severity: 'P1', mechanism_text: '', suggestion_text: '' })
    void loadDetail()
  },
  { immediate: true },
)
watch(focusedIssueId, () => {
  showOtherIssues.value = false
})

async function save(item?: Issue, status = '', reason: DecisionReason | null = null) {
  if (!detail.value || busy.value) return
  busy.value = true
  try {
    if (item) await ledger.decide(item.id, status, notes.value[item.id] ?? '', reason)
    else {
      await ledger.missed(detail.value.id, { ...draft })
      Object.assign(draft, { title: '', location: '', mechanism_text: '', suggestion_text: '' })
    }
    message.success(item ? '裁决已记录' : '已补充漏检')
    await Promise.all([loadDetail(), refresh(), realtime.refreshPendingReviewRunsCount()])
  } catch {
    message.error('保存失败，请检查输入和团队权限')
  } finally {
    busy.value = false
  }
}

function showTopic(target: { title: string; topic_id: string }) {
  topicName.value = target.title
  query.topic_id = target.topic_id
  query.branch = ''
  query.item_kind = 'FINDING'
  query.status = ''
  tab.value = 'issues'
}

function clearTopic() {
  query.topic_id = ''
  topicName.value = ''
}

function clearBranch() {
  query.branch = ''
}

function exportStats(s: Stats) {
  const rows = [
    [
      '分组',
      '评审次数',
      '主题数',
      '独立缺陷',
      '采纳',
      '已裁决',
      '有效采纳率',
      '全量采纳率',
      '误报率',
      '覆盖率',
      '待确认项',
      '闭环率',
      '漏检',
    ],
    ...[{ ...s, label: '汇总' }, ...s.weekly, ...s.categories].map((r) => [
      r.label,
      'runs' in r ? r.runs : '',
      'topics' in r ? r.topics : '',
      r.all_total,
      r.adopted_total,
      r.decided_total,
      pct(r.effective_rate),
      pct(r.all_rate),
      pct(r.false_rate),
      pct(r.coverage),
      'questions' in r ? r.questions : '',
      'question_rate' in r ? pct(r.question_rate as number | null) : '',
      'missed' in r ? r.missed : '',
    ]),
  ]
  const csv = rows
    .map((row) =>
      row
        .map(
          (v) =>
            '"' +
            String(v)
              .replace(/^[=+@-]/, "'$&")
              .replaceAll('"', '""') +
            '"',
        )
        .join(','),
    )
    .join('\r\n')
  const a = document.createElement('a')
  a.href = URL.createObjectURL(new Blob(['\uFEFF', csv], { type: 'text/csv;charset=utf-8' }))
  a.download = '评审统计.csv'
  a.click()
  setTimeout(() => URL.revokeObjectURL(a.href), 1000)
}
</script>

<template>
  <main class="ledger">
    <header class="row header">
      <h1>评审台账</h1>
      <NSelect
        v-model:value="filters.team_id"
        aria-label="团队"
        :options="choices({ '': '全部团队', ...stats?.teams })"
      />
      <NSelect
        v-model:value="filters.review_type"
        aria-label="评审类型"
        :options="choices({ '': '全部类型', CODE: '代码评审', DESIGN: '设计与需求' })"
      />
      <NSelect v-model:value="filters.days" aria-label="时间范围" :options="dates" />
      <NButton :loading="loading" title="刷新评审数据" @click="manualRefresh">
        <template #icon><IconRefresh :size="15" /></template>
        刷新
      </NButton>
      <NButton :disabled="!stats || loading || !!error" @click="stats && exportStats(stats)">导出</NButton>
    </header>

    <div v-if="error" class="alert" role="alert">{{ error }} <NButton size="small" @click="refresh">重试</NButton></div>

    <template v-else-if="stats">
      <div class="summary-bar">
        <div class="metric">
          <span class="metric-label">评审次数</span>
          <strong class="metric-val">{{ stats.runs }} 次</strong>
          <small>{{ stats.topics }} 个主题</small>
        </div>
        <div class="metric">
          <span class="metric-label">问题数</span>
          <strong class="metric-val">{{ stats.all_total }} 条</strong>
          <small :class="{ warn: stats.pending > 0 }">待处理 {{ stats.pending }}</small>
        </div>
        <div
          class="metric"
          :title="`有效采纳率（含自动追踪已修）；全量采纳率 ${pct(stats.all_rate)}`"
        >
          <span class="metric-label">采纳率</span>
          <strong class="metric-val accent">{{ pct(stats.effective_rate) }}</strong>
          <small>已采纳 {{ stats.adopted_total }} / {{ stats.decided_total }}</small>
        </div>
        <div class="metric" :title="`复核覆盖率 ${pct(stats.coverage)}`">
          <span class="metric-label">误报率</span>
          <strong class="metric-val">{{ pct(stats.false_rate) }}</strong>
          <small>复核覆盖 {{ pct(stats.coverage) }}</small>
        </div>
      </div>

      <section class="panel">
        <div class="row toolbar">
          <div class="tabs">
            <NButton :type="tab === 'runs' ? 'primary' : 'default'" @click="switchTab('runs')">评审记录</NButton>
            <NButton :type="tab === 'issues' ? 'primary' : 'default'" @click="switchTab('issues')">
              待处理问题
              <span v-if="stats.pending" class="badge">{{ stats.pending }}</span>
            </NButton>
            <NButton :type="tab === 'analytics' ? 'primary' : 'default'" @click="switchTab('analytics')">
              统计分析
            </NButton>
          </div>
          <div v-if="tab !== 'analytics'" class="row subfilters">
            <div v-if="tab === 'runs'" class="view-toggle" role="group" aria-label="记录视图">
              <NButton
                size="small"
                :type="runsView === 'grouped' ? 'primary' : 'default'"
                @click="runsView = 'grouped'"
                >按分支聚合</NButton
              >
              <NButton
                size="small"
                :type="runsView === 'flat' ? 'primary' : 'default'"
                @click="runsView = 'flat'"
                >全部轮次</NButton
              >
            </div>
            <NInput
              v-model:value="searchInput"
              size="small"
              clearable
              class="search-input"
              placeholder="搜故事号 / 开发人"
            />
            <template v-if="tab === 'issues'">
              <NSelect v-model:value="query.status" size="small" :options="choices({ '': '全部状态', ...statuses })" />
              <NSelect v-model:value="query.item_kind" size="small" :options="choices(kinds)" />
              <NSelect v-model:value="query.category" size="small" :options="categoryOptions" />
              <NButton v-if="query.topic_id" size="small" @click="clearTopic">{{ topicName || '当前分支' }} ×</NButton>
              <NButton v-if="query.branch" size="small" @click="clearBranch">分支：{{ query.branch }} ×</NButton>
            </template>
          </div>
        </div>

        <template v-if="tab === 'runs'">
          <div class="scroll">
            <table v-if="runsView === 'grouped'">
              <thead>
                <tr>
                  <th>最新评审</th>
                  <th>团队 / 类型</th>
                  <th>评审主题</th>
                  <th>责任开发</th>
                  <th>累计轮次</th>
                  <th>当前状态（全主题去重）</th>
                  <th>操作</th>
                </tr>
              </thead>
              <tbody>
                <template v-for="t in topics" :key="t.topic_id">
                  <tr>
                    <td>{{ t.latest_created_at.slice(0, 16).replace('T', ' ') }}</td>
                    <td>{{ stats.teams[t.team_id] }} · {{ t.review_type === 'CODE' ? '代码' : '设计' }}</td>
                    <td>
                      <span class="topic-cell">
                        <NButton text @click="showTopic(t)">{{ t.title }}</NButton>
                        <span v-if="showBranchTag(t.title, t.branch)" class="pill">{{ t.branch }}</span>
                      </span>
                    </td>
                    <td :title="t.authors?.join('、') || ''">{{ formatAuthors(t.authors) }}</td>
                    <td>
                      <NButton
                        v-if="t.rounds.length > 1"
                        text
                        type="primary"
                        @click="toggleTopicRounds(t.topic_id)"
                      >
                        共 {{ t.round_count }} 轮 {{ expandedTopics[t.topic_id] ? '▴' : '▾' }}
                      </NButton>
                      <span v-else>#{{ t.latest_round_no }}</span>
                    </td>
                    <td>
                      <span class="pills">
                        <span v-if="t.pending" class="pill pill-warn">{{ t.pending }} 待处理</span>
                        <span v-else-if="t.all_total > 0" class="pill pill-ok">已全部闭环 ✓</span>
                        <span v-else class="muted">无问题</span>
                        <span v-if="t.adopted_total" class="pill pill-ok">{{ t.adopted_total }} 已采纳/已修</span>
                        <span v-if="t.false_positive_total" class="pill pill-danger">{{ t.false_positive_total }} 误报</span>
                      </span>
                    </td>
                    <td><NButton text type="primary" @click="open(t.latest_run_id)">查看最新</NButton></td>
                  </tr>
                  <tr v-for="r in expandedTopics[t.topic_id] ? t.rounds : []" :key="r.id" class="round-subrow">
                    <td class="subrow-indent">{{ r.created_at.slice(0, 16).replace('T', ' ') }}</td>
                    <td class="muted">第 {{ r.round_no }} 轮</td>
                    <td>
                      <span v-if="r.branch" class="pill">{{ r.branch }}</span>
                      <span class="muted subrow-summary">{{ r.summary }}</span>
                    </td>
                    <td class="muted">{{ formatAuthors(r.authors) }}</td>
                    <td class="muted">#{{ r.round_no }}</td>
                    <td class="muted">{{ runIssueSummary(r) }}</td>
                    <td><NButton text @click="open(r.id)">查看该轮</NButton></td>
                  </tr>
                </template>
              </tbody>
            </table>
            <table v-else>
              <thead>
                <tr>
                  <th>时间</th>
                  <th>团队 / 类型</th>
                  <th>评审主题</th>
                  <th>责任开发</th>
                  <th>轮次</th>
                  <th>本轮问题</th>
                  <th>处理进度</th>
                  <th>操作</th>
                </tr>
              </thead>
              <tbody>
                <tr v-for="r in runs" :key="r.id">
                  <td>{{ r.created_at.slice(0, 16).replace('T', ' ') }}</td>
                  <td>{{ stats.teams[r.team_id] }} · {{ r.review_type === 'CODE' ? '代码' : '设计' }}</td>
                  <td>
                    <span class="topic-cell">
                      <NButton text @click="showTopic(r)">{{ r.title }}</NButton>
                      <span v-if="showBranchTag(r.title, r.branch)" class="pill">{{ r.branch }}</span>
                    </span>
                  </td>
                  <td :title="r.authors?.join('、') || ''">{{ formatAuthors(r.authors) }}</td>
                  <td>#{{ r.round_no }}</td>
                  <td
                    :title="`新增 ${r.new_issue_count} · 延续 ${r.persisted_issue_count} · 自动闭环 ${r.resolved_issue_count}`"
                  >
                    {{ runIssueSummary(r) }}
                  </td>
                  <td>
                    <span class="pills">
                      <span v-if="r.adopted_total" class="pill pill-ok">{{ r.adopted_total }} 已采纳</span>
                      <span v-if="r.false_positive_total" class="pill pill-danger">{{ r.false_positive_total }} 误报</span>
                      <span v-if="r.pending" class="pill pill-warn">{{ r.pending }} 待处理</span>
                      <span v-if="!r.adopted_total && !r.false_positive_total && !r.pending" class="muted">—</span>
                    </span>
                  </td>
                  <td><NButton text type="primary" @click="open(r.id)">查看</NButton></td>
                </tr>
              </tbody>
            </table>
          </div>
          <p v-if="!total" class="empty">{{ loading ? '加载中…' : '当前范围暂无评审记录' }}</p>
          <div v-else class="pager-bar">
            <span class="pager-summary">共 {{ total }} 条，当前第 {{ rangeStart }}–{{ rangeEnd }} 条</span>
            <NPagination
              v-model:page="page"
              v-model:page-size="pageSize"
              :item-count="total"
              :page-sizes="pageSizeOptions"
              show-size-picker
              :show-quick-jumper="total > pageSize * 3"
              size="small"
            />
          </div>
        </template>

        <template v-else-if="tab === 'issues'">
          <div class="scroll">
            <table>
              <thead>
                <tr>
                  <th>团队 / 主题</th>
                  <th>责任开发</th>
                  <th>问题</th>
                  <th>类别</th>
                  <th>出现轮数</th>
                  <th>状态</th>
                  <th>操作</th>
                </tr>
              </thead>
              <tbody>
                <tr v-for="i in issues" :key="i.id">
                  <td>{{ stats.teams[i.team_id] }} · {{ i.topic_title }}</td>
                  <td :title="i.author_email || ''">{{ i.author_name || '—' }}</td>
                  <td class="issue-title">
                    <div class="issue-table-title">
                      <span class="sev-badge" :class="`sev-${i.severity.toLowerCase()}`">{{ i.severity }}</span>
                      <span>{{ i.title }}</span>
                    </div>
                    <small v-if="i.location" class="issue-table-loc" :title="i.location">{{
                      shortLocation(i.location, false)
                    }}</small>
                  </td>
                  <td>{{ i.category }}</td>
                  <td>{{ i.seen_rounds }}</td>
                  <td>
                    <span
                      class="pill"
                      :class="{
                        'pill-ok': i.status === 'ADOPTED' || i.status === 'AUTO_FIXED',
                        'pill-danger': i.status === 'FALSE_POSITIVE',
                        'pill-warn': i.status === 'PENDING',
                      }"
                      >{{ statuses[i.status] }}</span
                    >
                  </td>
                  <td>
                    <NButton text type="primary" @click="open(i.last_seen_run_id, i.item_kind, i.id)">
                      {{ i.status === 'PENDING' ? '去处理' : '查看' }}
                    </NButton>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p v-if="!total" class="empty">{{ loading ? '加载中…' : '当前筛选条件下暂无问题' }}</p>
          <div v-else class="pager-bar">
            <span class="pager-summary">共 {{ total }} 条，当前第 {{ rangeStart }}–{{ rangeEnd }} 条</span>
            <NPagination
              v-model:page="page"
              v-model:page-size="pageSize"
              :item-count="total"
              :page-sizes="pageSizeOptions"
              show-size-picker
              :show-quick-jumper="total > pageSize * 3"
              size="small"
            />
          </div>
        </template>

        <template v-else>
          <div class="analytics-meta">
            <span>全量采纳率：<b>{{ pct(stats.all_rate) }}</b></span>
            <span>复核覆盖率：<b>{{ pct(stats.coverage) }}</b></span>
            <span>待确认闭环：<b>{{ stats.closed }} / {{ stats.questions }}</b>（{{ pct(stats.question_rate) }}）</span>
            <span>人工补充漏检：<b>{{ stats.missed }} 条</b></span>
            <small>说明：采纳含代码自动追踪已修，所有汇总按主题去重后统计。</small>
          </div>
          <div class="charts">
            <div class="subcard">
              <div class="subcard-head">
                <b>每周趋势</b>
                <span class="legend"><span class="accent">● 采纳率</span>　<span class="danger">● 误报率</span></span>
              </div>
              <div v-if="points.some((p) => p.decided_total)" class="plot">
                <svg viewBox="0 0 400 120" role="img" aria-label="每周采纳率和误报率">
                  <path d="M36 10H400 M36 60H400 M36 110H400" stroke="var(--color-border-subtle)" />
                  <text
                    v-for="v in [0, 50, 100]"
                    :key="v"
                    x="0"
                    :y="114 - v"
                    fill="var(--color-text-secondary)"
                    font-size="11"
                  >
                    {{ v }}%
                  </text>
                  <g v-for="k in series" :key="k" :class="k === 'effective_rate' ? 'accent' : 'danger'">
                    <template v-for="(p, i) in points" :key="p.label">
                      <g v-if="p[k] != null">
                        <line
                          v-if="i && points[i - 1][k] != null"
                          :x1="points[i - 1].x"
                          :y1="110 - 100 * (points[i - 1][k] ?? 0)"
                          :x2="p.x"
                          :y2="110 - 100 * (p[k] ?? 0)"
                          stroke="currentColor"
                          stroke-width="2"
                        />
                        <circle :cx="p.x" :cy="110 - 100 * (p[k] ?? 0)" r="4" fill="currentColor">
                          <title>{{ p.label }} · {{ pct(p[k]) }}</title>
                        </circle>
                      </g>
                    </template>
                  </g>
                </svg>
                <small>{{ points[0].label }} 至 {{ points[points.length - 1].label }} · 按周去重，使用当前裁决</small>
              </div>
              <p v-else class="empty">暂无已裁决缺陷</p>
            </div>
            <div class="subcard scroll">
              <div class="subcard-head"><b>按类别拆解</b></div>
              <table>
                <thead>
                  <tr>
                    <th>类别</th>
                    <th>问题</th>
                    <th>待处理</th>
                    <th>采纳率</th>
                    <th>误报率</th>
                  </tr>
                </thead>
                <tbody>
                  <tr v-for="c in stats.categories" :key="c.label">
                    <td>{{ c.label }}</td>
                    <td>{{ c.all_total }}</td>
                    <td>{{ c.pending }}</td>
                    <td>{{ pct(c.effective_rate) }}</td>
                    <td>{{ pct(c.false_rate) }}</td>
                  </tr>
                </tbody>
              </table>
              <p v-if="!stats.categories.length" class="empty">暂无问题</p>
            </div>
          </div>

          <div v-if="conventions" class="subcard conventions-card">
            <div class="conventions-head">
              <div>
                <b>不采纳归因与待沉淀规范</b>
                <small class="conventions-desc">
                  收集「项目背景 / 框架已兜底 / 内部规范」类不采纳裁决，审核后写入知识库避免 AI 重复误报
                </small>
              </div>
              <div v-if="conventions.candidates.length" class="row">
                <NButton size="small" @click="copyConventionsDraft">复制 Markdown 约定草稿</NButton>
                <NSelect
                  v-if="!filters.team_id && Object.keys(stats.teams).length > 1"
                  v-model:value="publishTeamId"
                  size="small"
                  class="conv-team-select"
                  placeholder="选择团队"
                  :options="choices(stats.teams)"
                />
                <NButton
                  size="small"
                  type="primary"
                  :loading="publishingConventions"
                  :disabled="!(filters.team_id || publishTeamId)"
                  @click="publishConventionsToTeam"
                  >保存到团队知识库</NButton
                >
              </div>
            </div>
            <div v-if="conventions.total_rejected" class="row conventions-counts">
              <span class="muted">共 {{ conventions.total_rejected }} 条不采纳/误报：</span>
              <span v-for="opt in reasonOptions" :key="opt.value" class="pill">
                {{ opt.short }} {{ conventions.reason_counts[opt.value] ?? 0 }}
              </span>
              <span v-if="conventions.reason_counts.UNSPECIFIED" class="pill">
                未归因 {{ conventions.reason_counts.UNSPECIFIED }}
              </span>
            </div>
            <div v-if="conventions.candidates.length" class="scroll">
              <table>
                <thead>
                  <tr>
                    <th>归因</th>
                    <th>团队 / 主题</th>
                    <th>问题与位置</th>
                    <th>说明 / 约定依据</th>
                    <th>操作</th>
                  </tr>
                </thead>
                <tbody>
                  <tr v-for="c in conventions.candidates" :key="c.id">
                    <td>
                      <span class="pill">{{ c.decision_reason ? reasonShortMap[c.decision_reason] : '含备注' }}</span>
                    </td>
                    <td>{{ c.team_name }} · {{ c.topic_title }}</td>
                    <td class="issue-title">
                      <div>{{ c.title }}</div>
                      <small v-if="c.location" class="issue-table-loc" :title="c.location">{{
                        shortLocation(c.location, false)
                      }}</small>
                    </td>
                    <td class="issue-title">{{ c.decision_note || '—' }}</td>
                    <td><NButton text type="primary" @click="open(c.last_seen_run_id, 'FINDING', c.id)">查看</NButton></td>
                  </tr>
                </tbody>
              </table>
            </div>
            <p v-else class="empty">
              暂无可沉淀的背景或规范记录（在评审详情点击「不采纳 / 误报」时选择归因或填写备注后会自动汇集到这里）
            </p>
          </div>
        </template>
      </section>
    </template>

    <p v-else class="empty">正在加载评审…</p>

    <NModal
      :show="!!runId"
      preset="card"
      title="评审详情"
      :bordered="false"
      :style="{ width: 'min(900px, 94vw)' }"
      @update:show="(v) => !v && open('')"
    >
      <div class="modal-body">
        <template v-if="detail">
          <header class="detail-hero">
            <div class="detail-hero-top">
              <div class="detail-hero-title">
                <span class="detail-team-tag">{{ stats?.teams[detail.team_id] }}</span>
                <h2>{{ detail.title }}</h2>
                <span v-if="showBranchTag(detail.title, detail.branch)" class="pill">{{ detail.branch }}</span>
              </div>
              <div class="detail-hero-controls">
                <NSelect
                  size="small"
                  :value="detail.id"
                  :options="
                    detail.history.map((r) => ({
                      value: r.id,
                      label: r.branch ? `第 ${r.round_no} 轮 · ${r.branch}` : `第 ${r.round_no} 轮`,
                    }))
                  "
                  @update:value="(id) => open(id, kind)"
                />
                <RouterLink
                  v-if="detail.team_note_id"
                  class="detail-report-link"
                  :to="{
                    path: '/notes',
                    query: { view: 'knowledge', knowledge: detail.team_note_id, teamId: detail.team_id },
                  }"
                  >完整报告 ↗</RouterLink
                >
              </div>
            </div>
            <div v-if="detail.authors?.length" class="detail-hero-meta">
              <span>责任开发：{{ detail.authors.join('、') }}</span>
            </div>
            <p v-if="detail.summary" class="summary-text">{{ detail.summary }}</p>
          </header>

          <div class="detail-tabs">
            <NButton
              v-for="(label, key) in kinds"
              :key="key"
              :type="key === kind ? 'primary' : 'default'"
              size="small"
              @click="kind = key"
              >{{ label }} ({{ detail.items.filter((i) => i.item_kind === key).length }})</NButton
            >
          </div>

          <article v-if="kind === 'HUMAN_MISSED'" class="issue-card missed-form">
            <b class="missed-form-title">补充漏检</b>
            <NInput v-model:value="draft.title" placeholder="问题标题" :maxlength="200" />
            <div class="row">
              <NInput v-model:value="draft.location" placeholder="文件位置或条款号" :maxlength="255" />
              <NSelect v-model:value="draft.severity" :options="choices({ P0: 'P0', P1: 'P1', P2: 'P2' })" />
            </div>
            <NInput v-model:value="draft.mechanism_text" placeholder="问题依据" />
            <NInput v-model:value="draft.suggestion_text" placeholder="修复建议" />
            <div class="missed-form-actions">
              <NButton type="primary" :disabled="busy || !draft.title.trim() || !draft.location.trim()" @click="save()"
                >提交漏检</NButton
              >
            </div>
          </article>

          <p v-if="!filteredItems.length && !carriedPending.length" class="empty">本轮暂无{{ kinds[kind] }}</p>

          <div class="issue-list">
            <template v-for="(i, idx) in displayedItems" :key="i.id">
              <article
                class="issue-card"
                :class="[`sev-${i.severity.toLowerCase()}`, { 'is-focused': i.id === focusedItem?.id }]"
              >
                <div class="issue-card-head">
                  <div class="issue-card-title">
                    <span class="sev-badge" :class="`sev-${i.severity.toLowerCase()}`">{{ i.severity }}</span>
                    <h3>{{ i.title }}</h3>
                    <span v-if="i.id === focusedItem?.id" class="focus-badge">当前查看</span>
                  </div>
                  <span class="pills">
                    <span v-if="i.decision_reason" class="pill">{{ reasonShortMap[i.decision_reason] }}</span>
                    <span
                      class="pill"
                      :class="{
                        'pill-ok': i.status === 'ADOPTED' || i.status === 'AUTO_FIXED',
                        'pill-danger': i.status === 'FALSE_POSITIVE',
                        'pill-warn': i.status === 'PENDING',
                      }"
                      >{{ statuses[i.status] }}</span
                    >
                  </span>
                </div>

                <div class="issue-meta">
                  <button
                    v-if="i.location"
                    type="button"
                    class="issue-location"
                    :title="isCodeLocation(i.location) ? `${i.location}（点击展开代码片段）` : `${i.location}（点击复制）`"
                    @click="toggleCode(i)"
                  >
                    {{ shortLocation(i.location) }}
                    <span v-if="isCodeLocation(i.location)" class="loc-action">{{
                      codeOpen[i.id] ? '收起代码 ▴' : '看代码 ▾'
                    }}</span>
                  </button>
                  <button
                    v-if="i.location && isCodeLocation(i.location)"
                    type="button"
                    class="loc-copy-btn"
                    title="复制完整代码位置"
                    @click="copyLocation(i.location)"
                  >
                    复制
                  </button>
                  <span class="issue-meta-chip">{{ i.category }}</span>
                  <span v-if="i.author_name" class="issue-meta-chip">{{ i.author_name }}</span>
                  <span class="issue-meta-text">{{ occurrences[i.status_in_run] }} · 第 {{ i.seen_rounds }} 轮</span>
                </div>

                <div v-if="codeOpen[i.id]" class="code-box">
                  <div v-if="codeLoading[i.id]" class="code-state">正在读取对应分支源码…</div>
                  <div v-else-if="codeErrors[i.id]" class="code-state code-error">
                    <span>{{ codeErrors[i.id] }}</span>
                    <button type="button" class="loc-copy-btn" @click="fetchIssueCode(i, codeContext[i.id] ?? 15)">
                      重试
                    </button>
                  </div>
                  <template v-else-if="codeSnippets[i.id]">
                    <div class="code-box-head">
                      <span class="code-box-path" :title="`${codeSnippets[i.id].repo}/${codeSnippets[i.id].path}`">
                        {{ codeSnippets[i.id].repo === '.' ? '' : `${codeSnippets[i.id].repo}/`
                        }}{{ codeSnippets[i.id].path }}
                      </span>
                      <span class="code-box-ref">
                        {{ codeSnippets[i.id].ref }} · {{ codeSnippets[i.id].commit }}
                      </span>
                      <button
                        v-if="(codeContext[i.id] ?? 15) < 60 && codeSnippets[i.id].total_lines > codeSnippets[i.id].lines.length"
                        type="button"
                        class="loc-copy-btn"
                        @click="expandMoreCode(i)"
                      >
                        展开更多行
                      </button>
                    </div>
                    <div class="code-lines">
                      <div
                        v-for="line in codeSnippets[i.id].lines"
                        :key="line.num"
                        class="code-line"
                        :class="{
                          'is-hit':
                            line.num >= codeSnippets[i.id].highlight_start &&
                            line.num <= codeSnippets[i.id].highlight_end,
                        }"
                      >
                        <span class="code-ln">{{ line.num }}</span>
                        <span class="code-txt">{{ line.text || ' ' }}</span>
                      </div>
                    </div>
                  </template>
                </div>

                <dl class="issue-fields">
                  <div v-if="i.mechanism_text" class="issue-field-row">
                    <dt>原因</dt>
                    <dd>{{ i.mechanism_text }}</dd>
                  </div>
                  <div v-if="i.impact_text" class="issue-field-row">
                    <dt>影响</dt>
                    <dd>{{ i.impact_text }}</dd>
                  </div>
                  <div v-if="i.trigger_text && !shouldCollapseTrigger(i)" class="issue-field-row">
                    <dt>触发</dt>
                    <dd>{{ i.trigger_text }}</dd>
                  </div>
                  <div v-if="i.suggestion_text" class="issue-field-row is-suggestion">
                    <dt>怎么改</dt>
                    <dd>{{ i.suggestion_text }}</dd>
                  </div>
                </dl>

                <div v-if="i.trigger_text && shouldCollapseTrigger(i)" class="issue-analysis">
                  <button type="button" class="analysis-toggle" @click="toggleTrigger(i.id)">
                    {{ isTriggerOpen(i) ? '收起触发条件 ▴' : '查看触发条件 ▾' }}
                  </button>
                  <dl v-if="isTriggerOpen(i)" class="issue-fields analysis-fields">
                    <div class="issue-field-row">
                      <dt>触发</dt>
                      <dd>{{ i.trigger_text }}</dd>
                    </div>
                  </dl>
                </div>

                <div class="issue-decision">
                  <div class="issue-decision-bar">
                    <div class="issue-decision-btns">
                      <NButton
                        v-for="s in ['ADOPTED', 'REJECTED', 'FALSE_POSITIVE']"
                        :key="s"
                        size="small"
                        :disabled="busy"
                        :type="
                          pendingDecision[i.id]?.status === s || (!pendingDecision[i.id] && s === i.status)
                            ? 'primary'
                            : 'default'
                        "
                        @click="startDecision(i, s)"
                        >{{ actionLabels[s] }}</NButton
                      >
                    </div>
                    <button
                      v-if="!pendingDecision[i.id]"
                      type="button"
                      class="note-toggle"
                      @click="toggleNote(i.id)"
                    >
                      {{ isNoteOpen(i) ? '收起备注' : '+ 备注' }}
                    </button>
                  </div>
                  <div v-if="pendingDecision[i.id]" class="reason-picker">
                    <div class="reason-picker-label">选择归因（选填，便于后续沉淀为团队规范）：</div>
                    <div class="reason-chips">
                      <button
                        v-for="opt in reasonOptions"
                        :key="opt.value"
                        type="button"
                        class="reason-chip"
                        :class="{ active: pendingDecision[i.id].reason === opt.value }"
                        @click="selectPendingReason(i.id, opt.value)"
                      >
                        {{ opt.short }}
                      </button>
                    </div>
                    <div class="row">
                      <NInput
                        v-model:value="notes[i.id]"
                        size="small"
                        :maxlength="300"
                        placeholder="补充项目背景或规范说明（选填）"
                        @keydown.enter="confirmPendingDecision(i)"
                      />
                      <NButton size="small" type="primary" :disabled="busy" @click="confirmPendingDecision(i)">
                        确认{{ actionLabels[pendingDecision[i.id].status] }}
                      </NButton>
                      <NButton size="small" :disabled="busy" @click="cancelPendingDecision(i.id)">取消</NButton>
                    </div>
                  </div>
                  <NInput
                    v-else-if="isNoteOpen(i)"
                    v-model:value="notes[i.id]"
                    size="small"
                    :maxlength="300"
                    placeholder="填写裁决备注（选填，点击左侧按钮后保存）"
                  />
                </div>
              </article>

              <div v-if="idx === 0 && focusedItem && otherItems.length" class="other-issues-toggle">
                <NButton size="small" secondary @click="showOtherIssues = !showOtherIssues">
                  {{
                    showOtherIssues
                      ? `收起同轮其他 ${otherItems.length} 条${kinds[kind]} ▴`
                      : `展开查看同轮其他 ${otherItems.length} 条${kinds[kind]} ▾`
                  }}
                </NButton>
              </div>
            </template>
          </div>

          <section v-if="carriedPending.length" class="carried-section">
            <div class="carried-head">
              <b>同分支前序轮次遗留待处理（{{ carriedPending.length }} 条）</b>
              <small>本轮未触及以下文件，可直接在此一并处理，无需翻找历史轮次</small>
            </div>
            <div class="issue-list">
              <article
                v-for="i in carriedPending"
                :key="i.id"
                class="issue-card"
                :class="`sev-${i.severity.toLowerCase()}`"
              >
                <div class="issue-card-head">
                  <div class="issue-card-title">
                    <span class="sev-badge" :class="`sev-${i.severity.toLowerCase()}`">{{ i.severity }}</span>
                    <h3>{{ i.title }}</h3>
                  </div>
                  <span class="pill pill-warn">前序待处理</span>
                </div>
                <div class="issue-meta">
                  <button
                    v-if="i.location"
                    type="button"
                    class="issue-location"
                    :title="isCodeLocation(i.location) ? `${i.location}（点击展开代码片段）` : `${i.location}（点击复制）`"
                    @click="toggleCode(i)"
                  >
                    {{ shortLocation(i.location) }}
                    <span v-if="isCodeLocation(i.location)" class="loc-action">{{
                      codeOpen[i.id] ? '收起代码 ▴' : '看代码 ▾'
                    }}</span>
                  </button>
                  <span class="issue-meta-chip">{{ i.category }}</span>
                  <span v-if="i.author_name" class="issue-meta-chip">{{ i.author_name }}</span>
                  <span class="issue-meta-text">已出现 {{ i.seen_rounds }} 轮</span>
                </div>
                <div v-if="codeOpen[i.id]" class="code-box">
                  <div v-if="codeLoading[i.id]" class="code-state">正在读取对应分支源码…</div>
                  <div v-else-if="codeErrors[i.id]" class="code-state code-error">{{ codeErrors[i.id] }}</div>
                  <template v-else-if="codeSnippets[i.id]">
                    <div class="code-box-head">
                      <span class="code-box-path">
                        {{ codeSnippets[i.id].repo === '.' ? '' : `${codeSnippets[i.id].repo}/`
                        }}{{ codeSnippets[i.id].path }}
                      </span>
                      <span class="code-box-ref">
                        {{ codeSnippets[i.id].ref }} · {{ codeSnippets[i.id].commit }}
                      </span>
                    </div>
                    <div class="code-lines">
                      <div
                        v-for="line in codeSnippets[i.id].lines"
                        :key="line.num"
                        class="code-line"
                        :class="{
                          'is-hit':
                            line.num >= codeSnippets[i.id].highlight_start &&
                            line.num <= codeSnippets[i.id].highlight_end,
                        }"
                      >
                        <span class="code-ln">{{ line.num }}</span>
                        <span class="code-txt">{{ line.text || ' ' }}</span>
                      </div>
                    </div>
                  </template>
                </div>
                <dl class="issue-fields">
                  <div v-if="i.mechanism_text" class="issue-field-row">
                    <dt>原因</dt>
                    <dd>{{ i.mechanism_text }}</dd>
                  </div>
                  <div v-if="i.impact_text" class="issue-field-row">
                    <dt>影响</dt>
                    <dd>{{ i.impact_text }}</dd>
                  </div>
                  <div v-if="i.suggestion_text" class="issue-field-row is-suggestion">
                    <dt>怎么改</dt>
                    <dd>{{ i.suggestion_text }}</dd>
                  </div>
                </dl>
                <div class="issue-decision">
                  <div class="issue-decision-bar">
                    <div class="issue-decision-btns">
                      <NButton
                        v-for="s in ['ADOPTED', 'REJECTED', 'FALSE_POSITIVE']"
                        :key="s"
                        size="small"
                        :disabled="busy"
                        :type="pendingDecision[i.id]?.status === s ? 'primary' : 'default'"
                        @click="startDecision(i, s)"
                        >{{ actionLabels[s] }}</NButton
                      >
                    </div>
                  </div>
                  <div v-if="pendingDecision[i.id]" class="reason-picker">
                    <div class="reason-chips">
                      <button
                        v-for="opt in reasonOptions"
                        :key="opt.value"
                        type="button"
                        class="reason-chip"
                        :class="{ active: pendingDecision[i.id].reason === opt.value }"
                        @click="selectPendingReason(i.id, opt.value)"
                      >
                        {{ opt.short }}
                      </button>
                    </div>
                    <div class="row">
                      <NInput
                        v-model:value="notes[i.id]"
                        size="small"
                        :maxlength="300"
                        placeholder="补充项目背景或规范说明（选填）"
                        @keydown.enter="confirmPendingDecision(i)"
                      />
                      <NButton size="small" type="primary" :disabled="busy" @click="confirmPendingDecision(i)">
                        确认{{ actionLabels[pendingDecision[i.id].status] }}
                      </NButton>
                      <NButton size="small" :disabled="busy" @click="cancelPendingDecision(i.id)">取消</NButton>
                    </div>
                  </div>
                </div>
              </article>
            </div>
          </section>
        </template>
        <p v-else class="empty">加载中…</p>
      </div>
    </NModal>
  </main>
</template>

<style scoped>
.ledger {
  flex: 1;
  height: 100%;
  min-width: 0;
  overflow: auto;
  background: var(--color-bg-canvas);
  padding: var(--space-5);
  font-size: var(--font-size-body-sm);
  color: var(--color-text-primary);
}
.row {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  flex-wrap: wrap;
}
.header {
  margin-bottom: var(--space-4);
}
.header .n-select {
  width: 132px;
}
.subfilters {
  margin-left: auto;
}
.subfilters .n-select {
  width: 118px;
}
.search-input {
  width: 176px;
}
.topic-cell {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
}
.drawer-authors {
  display: block;
  margin-top: var(--space-1);
}
h1 {
  font-size: var(--font-size-heading);
  margin: 0 auto 0 0;
}
.alert {
  padding: var(--space-3) var(--space-4);
  border-radius: var(--radius-md);
  border: 1px solid var(--status-danger-600);
  background: var(--status-danger-soft);
  color: var(--status-danger-700);
  display: flex;
  align-items: center;
  gap: var(--space-3);
}
.summary-bar {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-lg);
  background: var(--color-bg-surface);
  margin-bottom: var(--space-4);
}
.metric {
  padding: var(--space-3) var(--space-4);
  display: flex;
  flex-direction: column;
  gap: var(--space-1);
  border-right: 1px solid var(--color-border-subtle);
}
.metric:last-child {
  border-right: none;
}
.metric-label {
  font-size: var(--font-size-label);
  color: var(--color-text-secondary);
}
.metric-val {
  color: var(--color-text-primary);
  font-size: var(--font-size-heading-sm);
  line-height: var(--line-height-tight);
  font-variant-numeric: tabular-nums;
}
.panel {
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-lg);
  padding: var(--space-4);
  background: var(--color-bg-surface);
}
.toolbar {
  margin-bottom: var(--space-3);
}
.tabs {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.badge {
  margin-left: var(--space-1);
  padding: 0 var(--space-1);
  border-radius: var(--radius-full);
  background: var(--status-warning-soft);
  color: var(--status-warning-600);
  font-size: var(--font-size-caption);
}
.pills {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
}
.pill {
  display: inline-block;
  padding: var(--space-0) var(--space-2);
  border-radius: var(--radius-full);
  font-size: var(--font-size-label);
  background: var(--neutral-100);
  color: var(--color-text-secondary);
}
.pill-ok {
  background: var(--status-success-soft);
  color: var(--status-success-600);
}
.pill-warn {
  background: var(--status-warning-soft);
  color: var(--status-warning-600);
}
.pill-danger {
  background: var(--status-danger-soft);
  color: var(--status-danger-600);
}
.analytics-meta {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-4);
  padding: var(--space-3) var(--space-4);
  border-radius: var(--radius-md);
  background: var(--neutral-50);
  color: var(--color-text-secondary);
  margin-bottom: var(--space-4);
}
.analytics-meta b {
  color: var(--color-text-primary);
}
.charts {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: var(--space-4);
}
.subcard {
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  padding: var(--space-4);
  background: var(--color-bg-surface);
}
.subcard-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  margin-bottom: var(--space-3);
}
.legend {
  font-size: var(--font-size-label);
}
article {
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  padding: var(--space-3);
  background: var(--color-bg-surface);
  display: grid;
  gap: var(--space-2);
  margin-top: var(--space-3);
  overflow-wrap: anywhere;
}
article .row .n-input {
  flex: 1;
}
.modal-body {
  max-height: 76vh;
  overflow: auto;
  padding-right: var(--space-2);
  color: var(--color-text-primary);
  font-size: var(--font-size-body);
  line-height: var(--line-height-body);
}
.detail-hero {
  padding: var(--space-4);
  border-radius: var(--radius-lg);
  background: var(--color-bg-subtle);
  border: 1px solid var(--color-border-subtle);
  margin-bottom: var(--space-4);
  display: grid;
  gap: var(--space-2);
}
.detail-hero-top {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
  flex-wrap: wrap;
}
.detail-hero-title {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  flex-wrap: wrap;
  min-width: 0;
}
.detail-hero-title h2 {
  margin: 0;
  font-size: var(--font-size-title-sm);
  font-weight: var(--font-weight-bold);
  color: var(--color-text-primary);
  line-height: var(--line-height-snug);
}
.detail-team-tag {
  display: inline-flex;
  align-items: center;
  padding: 2px var(--space-2);
  border-radius: var(--radius-sm);
  background: var(--color-accent-soft);
  color: var(--color-accent);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-semibold);
}
.detail-hero-controls {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  flex-shrink: 0;
}
.detail-hero-controls .n-select {
  width: 164px;
}
.detail-report-link {
  color: var(--color-accent);
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-medium);
  text-decoration: none;
  white-space: nowrap;
}
.detail-report-link:hover {
  text-decoration: underline;
}
.detail-hero-meta {
  font-size: var(--font-size-label);
  color: var(--color-text-secondary);
}
.summary-text {
  margin: var(--space-1) 0 0;
  padding-top: var(--space-2);
  border-top: 1px solid var(--color-border-subtle);
  color: var(--color-text-primary);
  font-size: var(--font-size-body);
  line-height: var(--line-height-relaxed);
}
.detail-tabs {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  padding-bottom: var(--space-3);
  margin-bottom: var(--space-3);
  border-bottom: 1px solid var(--color-border-subtle);
}
.issue-list {
  display: grid;
  gap: var(--space-3);
}
.issue-card {
  margin-top: 0;
  padding: var(--space-4);
  border: 1px solid var(--color-border-subtle);
  border-left: 3px solid var(--color-border);
  border-radius: var(--radius-lg);
  background: var(--color-bg-surface);
  display: grid;
  gap: var(--space-3);
  color: var(--color-text-primary);
}
.issue-card.sev-p0 {
  border-left-color: var(--status-danger-600);
}
.issue-card.sev-p1 {
  border-left-color: var(--status-warning-600);
}
.issue-card.sev-p2 {
  border-left-color: var(--color-accent);
}
.issue-card.is-focused {
  box-shadow: 0 0 0 1px var(--color-accent);
}
.focus-badge {
  flex-shrink: 0;
  padding: 1px var(--space-2);
  border-radius: var(--radius-full);
  background: var(--color-accent-soft);
  color: var(--color-accent);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-semibold);
}
.issue-card-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: var(--space-3);
}
.issue-card-title {
  display: flex;
  align-items: flex-start;
  gap: var(--space-2);
  min-width: 0;
}
.issue-card-title h3 {
  margin: 0;
  font-size: var(--font-size-body);
  font-weight: var(--font-weight-semibold);
  color: var(--color-text-primary);
  line-height: var(--line-height-normal);
}
.sev-badge {
  flex-shrink: 0;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  height: 20px;
  padding: 0 var(--space-2);
  border-radius: var(--radius-xs);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-bold);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
}
.sev-badge.sev-p0 {
  background: var(--status-danger-soft);
  color: var(--status-danger-700);
}
.sev-badge.sev-p1 {
  background: var(--status-warning-soft);
  color: var(--status-warning-600);
}
.sev-badge.sev-p2 {
  background: var(--color-accent-soft);
  color: var(--color-accent);
}
.issue-meta {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
}
.issue-meta-chip {
  padding: 1px var(--space-2);
  border-radius: var(--radius-sm);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
}
.issue-location {
  border: 1px solid var(--color-border-subtle);
  padding: 1px var(--space-2);
  border-radius: var(--radius-sm);
  background: var(--color-bg-subtle);
  color: var(--color-text-primary);
  font-family: var(--type-family-code);
  font-size: var(--font-size-caption);
  cursor: pointer;
  max-width: 100%;
  word-break: break-all;
}
.issue-location:hover {
  border-color: var(--color-accent);
  color: var(--color-accent);
}
.issue-meta-text {
  color: var(--color-text-secondary);
}
.issue-fields {
  margin: 0;
  display: grid;
  gap: var(--space-2);
}
.issue-field-row {
  display: grid;
  grid-template-columns: 48px minmax(0, 1fr);
  gap: var(--space-3);
  align-items: baseline;
  font-size: var(--font-size-body-sm);
  line-height: var(--line-height-relaxed);
}
.issue-field-row dt {
  margin: 0;
  color: var(--color-text-secondary);
  font-weight: var(--font-weight-semibold);
}
.issue-field-row dd {
  margin: 0;
  color: var(--color-text-primary);
  white-space: pre-wrap;
  word-break: break-word;
}
.issue-field-row.is-suggestion {
  padding: var(--space-2) var(--space-3);
  border-radius: var(--radius-md);
  background: color-mix(in srgb, var(--color-accent-soft) 55%, transparent);
}
.issue-field-row.is-suggestion dt {
  color: var(--color-accent);
}
.issue-analysis {
  display: grid;
  gap: var(--space-2);
}
.analysis-toggle {
  justify-self: start;
  border: none;
  background: transparent;
  padding: 0;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  cursor: pointer;
}
.analysis-toggle:hover {
  color: var(--color-accent);
}
.analysis-fields {
  padding: var(--space-2) var(--space-3);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
}
.issue-decision {
  display: grid;
  gap: var(--space-2);
  padding-top: var(--space-3);
  border-top: 1px solid var(--color-border-subtle);
}
.issue-decision-bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  flex-wrap: wrap;
}
.issue-decision-btns {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  flex-wrap: wrap;
}
.note-toggle {
  border: none;
  background: transparent;
  padding: var(--space-1) var(--space-2);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  cursor: pointer;
}
.note-toggle:hover {
  color: var(--color-accent);
}
.other-issues-toggle {
  display: flex;
  justify-content: center;
  padding: var(--space-1) 0;
}
.issue-table-title {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.issue-table-loc {
  display: block;
  margin-top: var(--space-0);
  font-family: var(--type-family-code);
  font-size: var(--font-size-caption);
}
.missed-form {
  margin-bottom: var(--space-3);
}
.missed-form-title {
  font-size: var(--font-size-body);
  color: var(--color-text-primary);
}
.missed-form-actions {
  display: flex;
  justify-content: flex-end;
}
.issue-title {
  white-space: normal;
  min-width: 220px;
}
small,
.empty,
.muted,
th {
  color: var(--color-text-secondary);
}
.empty {
  padding: var(--space-5) 0;
  text-align: center;
  margin: 0;
}
.pager-bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
  flex-wrap: wrap;
  margin-top: var(--space-3);
  padding-top: var(--space-3);
  border-top: 1px solid var(--color-border-subtle);
}
.pager-summary {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-variant-numeric: tabular-nums;
}
.accent {
  color: var(--color-accent);
}
.warn {
  color: var(--status-warning-600);
}
.danger {
  color: var(--color-danger);
}
.plot svg {
  display: block;
  width: 100%;
  height: 135px;
}
.scroll {
  overflow: auto;
}
table {
  border-collapse: collapse;
  width: 100%;
  text-align: left;
  font-variant-numeric: tabular-nums;
  white-space: nowrap;
}
th,
td {
  padding: var(--space-3);
  border-bottom: 1px solid var(--color-border-subtle);
}
@media (max-width: 850px) {
  .summary-bar {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }
  .metric:nth-child(2n) {
    border-right: none;
  }
  .metric:nth-child(-n + 2) {
    border-bottom: 1px solid var(--color-border-subtle);
  }
  .charts {
    grid-template-columns: 1fr;
  }
  .subfilters {
    margin-left: 0;
  }
  .ledger {
    padding: var(--space-3);
  }
}
.view-toggle {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
}
.round-subrow {
  background: var(--color-bg-subtle);
}
.subrow-indent {
  padding-left: var(--space-5);
}
.subrow-summary {
  margin-left: var(--space-2);
  font-size: var(--font-size-caption);
}
.loc-action {
  margin-left: var(--space-2);
  color: var(--color-accent);
  font-family: var(--type-family-ui);
}
.loc-copy-btn {
  border: none;
  background: transparent;
  padding: 0 var(--space-1);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  cursor: pointer;
}
.loc-copy-btn:hover {
  color: var(--color-accent);
}
.code-box {
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
  overflow: hidden;
}
.code-box-head {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  flex-wrap: wrap;
  padding: var(--space-2) var(--space-3);
  border-bottom: 1px solid var(--color-border-subtle);
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
}
.code-box-path {
  font-family: var(--type-family-code);
  color: var(--color-text-primary);
  margin-right: auto;
  word-break: break-all;
}
.code-box-ref {
  font-family: var(--type-family-code);
}
.code-state {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  padding: var(--space-3);
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
}
.code-error {
  color: var(--status-danger-600);
}
.code-lines {
  max-height: 320px;
  overflow: auto;
  padding: var(--space-2) 0;
  font-family: var(--type-family-code);
  font-size: var(--font-size-caption);
  line-height: var(--line-height-relaxed);
}
.code-line {
  display: grid;
  grid-template-columns: 44px minmax(0, 1fr);
  padding: 0 var(--space-3);
}
.code-line.is-hit {
  background: var(--status-warning-soft);
  box-shadow: inset 3px 0 0 var(--status-warning-600);
}
.code-ln {
  user-select: none;
  color: var(--color-text-secondary);
  text-align: right;
  padding-right: var(--space-3);
}
.code-txt {
  white-space: pre;
  color: var(--color-text-primary);
}
.reason-picker {
  display: grid;
  gap: var(--space-2);
  padding: var(--space-3);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
}
.reason-picker-label {
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
}
.reason-chips {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.reason-chip {
  border: 1px solid var(--color-border-subtle);
  background: var(--color-bg-surface);
  color: var(--color-text-secondary);
  border-radius: var(--radius-full);
  padding: var(--space-1) var(--space-3);
  font-size: var(--font-size-caption);
  cursor: pointer;
}
.reason-chip:hover {
  border-color: var(--color-accent);
  color: var(--color-accent);
}
.reason-chip.active {
  border-color: var(--color-accent);
  background: var(--color-accent-soft);
  color: var(--color-accent);
  font-weight: var(--font-weight-semibold);
}
.carried-section {
  margin-top: var(--space-4);
  padding-top: var(--space-4);
  border-top: 1px dashed var(--color-border-subtle);
  display: grid;
  gap: var(--space-3);
}
.carried-head {
  display: flex;
  align-items: baseline;
  justify-content: space-between;
  gap: var(--space-2);
  flex-wrap: wrap;
}
.conventions-card {
  margin-top: var(--space-4);
  display: grid;
  gap: var(--space-3);
}
.conventions-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: var(--space-3);
  flex-wrap: wrap;
}
.conventions-desc {
  display: block;
  margin-top: var(--space-1);
}
.conventions-counts {
  font-size: var(--font-size-caption);
}
.conv-team-select {
  width: 140px;
}
</style>
