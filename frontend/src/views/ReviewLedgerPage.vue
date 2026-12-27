<script setup lang="ts">
import { computed, h, onBeforeUnmount, onMounted, reactive, ref, shallowRef, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { IconCheck, IconChevronRight, IconHelpCircle, IconRefresh, IconSearch } from '@tabler/icons-vue'
import { NButton, NInput, NModal, NPagination, NSelect, NSwitch, NTooltip, useMessage } from 'naive-ui'
import {
  DEFAULT_REVIEW_DAYS,
  ledger,
  type CodeSnippet,
  type ConventionsData,
  type DecisionReason,
  type Detail,
  type Issue,
  type Metrics,
  type Stats,
} from '@/api/reviews'
import { useRealtimeStore } from '@/stores/realtime'

const router = useRouter()
const route = useRoute()
const message = useMessage()
const realtime = useRealtimeStore()
const PREFS_KEY = 'workfollow.reviews.prefs.v1'
interface ReviewPrefs {
  team_id?: string
  days?: number
  runsView?: 'grouped' | 'flat'
}
function readReviewPrefs(): ReviewPrefs {
  try {
    const raw = localStorage.getItem(PREFS_KEY)
    if (!raw) return {}
    const parsed = JSON.parse(raw)
    return parsed && typeof parsed === 'object' ? parsed : {}
  } catch {
    return {}
  }
}
function writeReviewPrefs(prefs: ReviewPrefs) {
  try {
    localStorage.setItem(PREFS_KEY, JSON.stringify(prefs))
  } catch {
    // Ignore storage quota or private mode errors.
  }
}

const savedPrefs = readReviewPrefs()
const initialDays = typeof savedPrefs.days === 'number' && [0, 7, 30, 90].includes(savedPrefs.days)
  ? savedPrefs.days
  : DEFAULT_REVIEW_DAYS
let pendingSavedTeamId: string | null = typeof savedPrefs.team_id === 'string' && savedPrefs.team_id ? savedPrefs.team_id : null

const filters = reactive({ team_id: '', review_type: '', days: initialDays, q: '' })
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
const pageSize = ref(20)
const pageSizeOptions = [10, 20, 50, 100]
const tab = ref<'runs' | 'issues' | 'analytics'>('runs')
const runsView = ref<'grouped' | 'flat'>(savedPrefs.runsView === 'flat' ? 'flat' : 'grouped')
const pendingOnly = ref(true)
const mineOnly = ref(false)
const nudgingTopicId = ref('')
const expandedTopics = ref<Record<string, boolean>>({})
const stats = ref<Stats>()
const reviewList = shallowRef<ReviewList>()
const page = computed(() => reviewList.value?.page ?? 1)
const total = computed(() => reviewList.value?.total ?? 0)
const rangeStart = computed(() => {
  const list = reviewList.value
  return list?.items.length ? (list.page - 1) * list.pageSize + 1 : 0
})
const rangeEnd = computed(() => rangeStart.value ? rangeStart.value + (reviewList.value?.items.length ?? 0) - 1 : 0)
const topics = computed(() => (reviewList.value?.mode === 'topics' ? reviewList.value.items : []))
const runs = computed(() => (reviewList.value?.mode === 'runs' ? reviewList.value.items : []))
const issues = computed(() => (reviewList.value?.mode === 'issues' ? reviewList.value.items : []))
const conventions = ref<ConventionsData>()
const publishTeamId = ref<string | null>(null)
const publishingConventions = ref(false)
const detail = ref<Detail>()
const kind = ref('FINDING')
const notes = ref<Record<string, string>>({})
const busy = ref(false)
const savingIssueId = ref('')
const loading = ref(false)
const error = ref('')
const runId = computed(() => (typeof route.query.run === 'string' ? route.query.run : ''))
const focusedIssueId = computed(() => (typeof route.query.issue === 'string' ? route.query.issue : ''))
const removedReviewOffset = ref<number>()
const navigating = ref(false)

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
const weekMs = 7 * 24 * 60 * 60 * 1000
const trendPlot = ref<HTMLElement>()
const trendWidth = ref(0)

watch(trendPlot, (element, _, onCleanup) => {
  if (!element) return
  const measure = () => { trendWidth.value = element.clientWidth }
  const observer = new ResizeObserver(measure)
  measure()
  observer.observe(element)
  onCleanup(() => observer.disconnect())
}, { flush: 'post' })

const trend = computed(() => {
  const rows = stats.value?.weekly ?? []
  if (!rows.some((row) => row.decided_total)) return
  const width = Math.max(232, trendWidth.value)
  const first = Date.parse(rows[0].label)
  const weeks = (Date.parse(rows[rows.length - 1].label) - first) / weekMs
  const left = 40
  const right = width - 20
  const xFor = (week: number) => weeks ? left + (right - left) * week / weeks : (left + right) / 2
  const intervals = Math.min(weeks, Math.max(2, Math.floor((right - left) / 72)), 7)
  const ticks = Array.from({ length: intervals + 1 }, (_, index) => {
    const week = intervals ? Math.round(index * weeks / intervals) : 0
    return { x: xFor(week), label: new Date(first + week * weekMs).toISOString().slice(5, 10) }
  })
  const data = series.map((rate) => {
    const points = rows.flatMap((row) => {
      const value = row[rate]
      if (value == null) return []
      const week = (Date.parse(row.label) - first) / weekMs
      return [{ week, x: xFor(week), y: 124 - 112 * value, label: row.label, value }]
    })
    const lines = points.slice(1).map((to, index) => {
      const from = points[index]
      return { from, to, gap: to.week - from.week > 1 }
    })
    return { rate, points, lines }
  })
  return { width, left, right, ticks, data, rows }
})

const conventionReasons = computed(() => [
  ...reasonOptions.map((reason) => ({ label: reason.short, count: conventions.value?.reason_counts[reason.value] ?? 0 })),
  { label: '未归因', count: conventions.value?.reason_counts.UNSPECIFIED ?? 0 },
].filter((reason) => reason.count > 0))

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

function reviewTimestamp(iso: string) {
  const date = new Date(iso)
  if (Number.isNaN(date.getTime())) return { short: iso, full: iso }
  const dateKey = (value: Date) =>
    `${value.getFullYear()}-${String(value.getMonth() + 1).padStart(2, '0')}-${String(value.getDate()).padStart(2, '0')}`
  const day = dateKey(date)
  const time = `${String(date.getHours()).padStart(2, '0')}:${String(date.getMinutes()).padStart(2, '0')}`
  const today = new Date()
  const yesterday = new Date(today)
  yesterday.setDate(yesterday.getDate() - 1)
  const label = day === dateKey(today) ? '今天' : day === dateKey(yesterday) ? '昨天' : day.slice(5)
  return { short: `${label} ${time}`, full: `${day} ${time}` }
}

function processedSummary(row: Metrics) {
  return [
    row.adopted_total ? `采纳 ${row.adopted_total}` : '',
    row.false_positive_total ? `误报 ${row.false_positive_total}` : '',
  ].filter(Boolean).join(' · ')
}

function runIssueSummary(r: {
  new_issue_count: number
  persisted_issue_count: number
  resolved_issue_count: number
}, compact = false): string {
  const active = r.new_issue_count + r.persisted_issue_count
  if (!active && r.resolved_issue_count) return `${compact ? '闭环' : '已自动闭环'} ${r.resolved_issue_count} 条`
  if (!active) return '无问题'
  if (compact) return `${active} 条`
  const parts: string[] = []
  if (r.new_issue_count) parts.push(`新 ${r.new_issue_count}`)
  if (r.persisted_issue_count) parts.push(`延续 ${r.persisted_issue_count}`)
  if (r.resolved_issue_count) parts.push(`闭环 ${r.resolved_issue_count}`)
  return `共 ${active} 条（${parts.join('，')}）`
}

function toggleTopicRounds(topicId: string) {
  expandedTopics.value = { ...expandedTopics.value, [topicId]: !expandedTopics.value[topicId] }
}

async function fetchReviewPage(pageNumber: number) {
  const params = { ...filters, mine_only: mineOnly.value, page: pageNumber, size: pageSize.value }
  const pagination = { page: params.page, pageSize: params.size }
  if (tab.value === 'issues') {
    return { ...await ledger.issues({ ...params, ...query }), ...pagination, mode: 'issues' as const }
  }
  const runParams = { ...params, pending_only: pendingOnly.value }
  if (runsView.value === 'grouped') return { ...await ledger.topics(runParams), ...pagination, mode: 'topics' as const }
  return { ...await ledger.runs(runParams), ...pagination, mode: 'runs' as const }
}

function canNudgeTeam(teamId: string): boolean {
  return Boolean(stats.value?.nudgeable_team_ids?.includes(teamId))
}

async function nudgeTopic(topicId: string, title: string) {
  if (nudgingTopicId.value) return
  nudgingTopicId.value = topicId
  try {
    const res = await ledger.nudgeTopic(topicId)
    const names = res.notified_users.join('、')
    message.success(`已提醒 ${names} 处理「${title}」的 ${res.pending_count} 个待处理问题`)
  } catch (err: any) {
    const detailMsg = err?.response?.data?.detail
    message.warning(typeof detailMsg === 'string' && detailMsg ? detailMsg : '发送催办失败，请稍后重试')
  } finally {
    nudgingTopicId.value = ''
  }
}

type ReviewList = Awaited<ReturnType<typeof fetchReviewPage>>

function applyReviewPage(list: ReviewList) {
  reviewList.value = list
  if (list.mode === 'issues' && query.topic_id && !topicName.value) {
    topicName.value = list.topic_title || list.items[0]?.topic_title || '当前分支'
  }
}

let version = 0
async function refresh(requestedPage = page.value) {
  const n = ++version
  loading.value = true
  error.value = ''
  try {
    if (tab.value === 'analytics') {
      const [data, conv] = await Promise.all([ledger.stats({ ...filters }), ledger.conventions({ ...filters })])
      if (n !== version) return
      if (pendingSavedTeamId !== null) {
        const savedTeam = pendingSavedTeamId
        pendingSavedTeamId = null
        if (savedTeam && savedTeam in data.teams && !filters.team_id) {
          filters.team_id = savedTeam
          return
        }
      }
      stats.value = data
      conventions.value = conv
      const teamIds = Object.keys(data.teams)
      if (!publishTeamId.value || !(publishTeamId.value in data.teams)) {
        publishTeamId.value = filters.team_id || (teamIds.length === 1 ? teamIds[0] : null)
      }
    } else {
      const [data, list] = await Promise.all([ledger.stats({ ...filters }), fetchReviewPage(requestedPage)])
      if (n !== version) return
      if (pendingSavedTeamId !== null) {
        const savedTeam = pendingSavedTeamId
        pendingSavedTeamId = null
        if (savedTeam && savedTeam in data.teams && !filters.team_id) {
          filters.team_id = savedTeam
          return
        }
      }
      const lastPage = Math.max(1, Math.ceil(list.total / pageSize.value))
      const actualPage = Math.min(requestedPage, lastPage)
      const nextList = actualPage === requestedPage ? list : await fetchReviewPage(actualPage)
      if (n !== version) return
      if (currentReviewIndex.value >= 0) {
        removedReviewOffset.value = pageOffset.value + currentReviewIndex.value
      }
      stats.value = data
      applyReviewPage(nextList)
    }
    void realtime.refreshPendingReviewTopicsCount()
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
  const mineVal = singleQuery(route.query.mine)
  const hasAny = Boolean(
    nextTab || teamId || reviewType || daysRaw || qVal || hasStatus || categoryVal || topicId || branchVal || itemKind || mineVal,
  )
  if (!hasAny) return

  syncingRoute = true
  try {
    if (teamId || topicId) pendingSavedTeamId = null
    if (mineVal === '1' || mineVal === 'true') mineOnly.value = true
    else if (mineVal === '0' || mineVal === 'false') mineOnly.value = false
    filters.team_id = teamId
    filters.review_type = reviewType === 'CODE' || reviewType === 'DESIGN' ? reviewType : ''
    if (daysRaw && [0, 7, 30, 90].includes(Number(daysRaw))) {
      filters.days = Number(daysRaw)
    } else if (topicId) {
      filters.days = 0
    } else {
      filters.days = DEFAULT_REVIEW_DAYS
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
    singleQuery(route.query.mine),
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
  [() => filters.team_id, () => filters.days, runsView],
  ([team_id, days, view]) => {
    if (syncingRoute || pendingSavedTeamId !== null) return
    writeReviewPrefs({ team_id, days, runsView: view })
  },
)
watch(
  [filters, tab, runsView, pendingOnly, mineOnly, query, pageSize],
  () => {
    removedReviewOffset.value = undefined
    void refresh(1)
  },
  { immediate: true },
)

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

function showRuns(onlyPending: boolean) {
  if (tab.value === 'runs' && pendingOnly.value === onlyPending && page.value > 1) {
    void refresh(1)
  }
  pendingOnly.value = onlyPending
  tab.value = 'runs'
}

const expandedAnalysis = ref<Record<string, boolean>>({})
const noteEditorOpen = ref<Record<string, boolean>>({})
const showOtherIssues = ref(false)
const onlyPendingInDrawer = ref(true)
const showJudged = ref(false)
const modalBody = ref<HTMLElement>()
const hasDistinctRoundBranches = computed(() =>
  Boolean(detail.value?.history.some((r) => showBranchTag(detail.value?.title || '', r.branch))),
)
const currentPending = computed(() => detail.value?.items.filter((i) => i.status === 'PENDING').length ?? 0)
const earlierPending = computed(() => detail.value?.carried_pending?.length ?? 0)

interface ReviewTarget {
  run: string
  pending: boolean
  topic?: string
  rounds?: string[]
  issue?: string
  kind?: string
}

function targetsFor(list?: ReviewList): ReviewTarget[] {
  if (!list) return []
  if (list.mode === 'issues') {
    return list.items.map((i) => ({
      run: i.last_seen_run_id, issue: i.id, kind: i.item_kind, pending: i.status === 'PENDING',
    }))
  }
  if (list.mode === 'topics') {
    return list.items.map((t) => ({
      run: t.latest_run_id, topic: t.topic_id, rounds: t.rounds.map((r) => r.id), pending: t.pending > 0,
    }))
  }
  return list.items.map((r) => ({ run: r.id, pending: r.pending > 0 }))
}

const reviewTargets = computed<ReviewTarget[]>(() => {
  if (tab.value !== 'analytics') return targetsFor(reviewList.value)
  return (conventions.value?.candidates ?? []).map((i) => ({ run: i.last_seen_run_id, issue: i.id, pending: false }))
})
const currentReviewIndex = computed(() => runId.value ? reviewTargets.value.findIndex((target) => {
  if (target.issue) return target.issue === focusedIssueId.value
  return target.run === runId.value || target.rounds?.includes(runId.value)
    || Boolean(target.topic && target.topic === detail.value?.topic_id)
}) : -1)
const pageOffset = computed(() => {
  const list = reviewList.value
  return list && tab.value !== 'analytics' ? (list.page - 1) * list.pageSize : 0
})
const navigationTotal = computed(() => tab.value === 'analytics' ? reviewTargets.value.length : total.value)
const selectedOffset = computed(() =>
  currentReviewIndex.value < 0 ? undefined : pageOffset.value + currentReviewIndex.value,
)
const previousOffset = computed(() => (selectedOffset.value ?? removedReviewOffset.value ?? 0) - 1)
const nextOffset = computed(() => selectedOffset.value === undefined
  ? removedReviewOffset.value ?? pageOffset.value
  : selectedOffset.value + 1)

async function stepReview(direction: -1 | 1) {
  if (navigating.value || busy.value || loading.value) return
  const offset = direction === 1 ? nextOffset.value : previousOffset.value
  if (offset < 0 || offset >= navigationTotal.value) return

  const activeRun = runId.value
  const activeIssue = focusedIssueId.value
  const currentVersion = version
  const isCurrent = () => activeRun === runId.value && activeIssue === focusedIssueId.value && currentVersion === version
  const forward = direction === 1
  const seekPending = forward && Boolean(stats.value?.pending) && tab.value !== 'analytics'
    && (tab.value !== 'issues' || !query.status || query.status === 'PENDING')
  const currentPage = tab.value === 'analytics' ? 1 : page.value
  const lastPage = Math.ceil(navigationTotal.value / pageSize.value)
  let targetPage = tab.value === 'analytics' ? 1 : Math.floor(offset / pageSize.value) + 1
  let from = tab.value === 'analytics' ? offset : offset % pageSize.value
  let firstMatch: { target: ReviewTarget; list?: ReviewList } | undefined

  navigating.value = true
  try {
    while (targetPage <= lastPage || tab.value === 'analytics') {
      const list = targetPage === currentPage ? undefined : await fetchReviewPage(targetPage)
      if (!isCurrent()) return
      const candidates = list ? targetsFor(list) : reviewTargets.value
      const nearby = candidates[from]
      if (nearby && !firstMatch) firstMatch = { target: nearby, list }
      if (seekPending) {
        const pending = candidates.slice(from).find((target) => target.pending)
        if (pending) {
          firstMatch = { target: pending, list }
          break
        }
      } else {
        break
      }
      targetPage++
      from = 0
    }
    if (!firstMatch || !isCurrent()) return
    if (firstMatch.list) applyReviewPage(firstMatch.list)
    open(firstMatch.target.run, firstMatch.target.kind ?? 'FINDING', firstMatch.target.issue)
  } catch {
    if (isCurrent()) message.error('无法打开相邻评审，请重试')
  } finally {
    navigating.value = false
  }
}

function handleModalKeydown(event: KeyboardEvent) {
  if (!runId.value || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return
  if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return
  const target = event.target as HTMLElement | null
  if (target && (['INPUT', 'TEXTAREA', 'SELECT'].includes(target.tagName) || target.isContentEditable)) return
  if (document.querySelector('.n-base-select-menu')) return
  event.preventDefault()
  void stepReview(event.key === 'ArrowLeft' ? -1 : 1)
}
onMounted(() => window.addEventListener('keydown', handleModalKeydown))
onBeforeUnmount(() => window.removeEventListener('keydown', handleModalKeydown))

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
  return appPrefix ? `${appPrefix}/${base}${symbol}${lineSuffix}` : `${base}${symbol}${lineSuffix}`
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
const drawerGroups = computed(() => [
  {
    key: 'current',
    items: onlyPendingInDrawer.value ? displayedItems.value.filter((i) => i.status === 'PENDING') : displayedItems.value,
  },
  { key: 'carried', items: carriedPending.value },
  {
    key: 'judged',
    items: onlyPendingInDrawer.value ? displayedItems.value.filter((i) => i.status !== 'PENDING') : [],
  },
].filter((group) => group.items.length > 0))

const codeOpen = ref<Record<string, boolean>>({})
const codeSnippets = ref<Record<string, CodeSnippet>>({})
const codeLoading = ref<Record<string, boolean>>({})
const codeErrors = ref<Record<string, string>>({})
const codeContext = ref<Record<string, number>>({})
let codeGeneration = 0
const pendingDecision = ref<Record<string, { status: 'REJECTED' | 'FALSE_POSITIVE'; reason: DecisionReason | null }>>(
  {},
)

function isCodeLocation(location?: string | null): boolean {
  if (!detail.value || detail.value.review_type !== 'CODE') return false
  const raw = (location ?? '').trim()
  return Boolean(raw && (raw.includes('/') || raw.includes('.')))
}

async function fetchIssueCode(issue: Issue, context = 15) {
  const targetRun = runId.value
  const generation = codeGeneration
  codeLoading.value = { ...codeLoading.value, [issue.id]: true }
  codeErrors.value = { ...codeErrors.value, [issue.id]: '' }
  try {
    const snippet = await ledger.issueCode(issue.id, { run_id: targetRun, context })
    if (generation !== codeGeneration) return
    codeSnippets.value = { ...codeSnippets.value, [issue.id]: snippet }
    codeContext.value = { ...codeContext.value, [issue.id]: context }
  } catch (err: any) {
    if (generation !== codeGeneration) return
    const detailMsg = err?.response?.data?.detail
    codeErrors.value = {
      ...codeErrors.value,
      [issue.id]: typeof detailMsg === 'string' && detailMsg ? detailMsg : '暂无法读取对应分支的代码片段',
    }
  } finally {
    if (generation === codeGeneration) {
      codeLoading.value = { ...codeLoading.value, [issue.id]: false }
    }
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
  if (await save(issue, pending.status, pending.reason)) cancelPendingDecision(issue.id)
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

function combineProblemText(i: Issue): string {
  const parts = [i.mechanism_text?.trim(), i.impact_text?.trim()].filter(Boolean) as string[]
  if (!parts.length) return ''
  if (parts.length === 1) return parts[0]
  const first = parts[0]
  const sep = /[。！？；.!?;]$/.test(first) ? '' : '；'
  return `${first}${sep}${parts[1]}`
}
function hasCoreSummary(i: Issue): boolean {
  return Boolean(combineProblemText(i) || i.suggestion_text?.trim())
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
  return noteEditorOpen.value[i.id] ?? Boolean(notes.value[i.id]?.trim())
}
function toggleNote(issue: Issue) {
  noteEditorOpen.value[issue.id] = !isNoteOpen(issue)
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
    const opening = detail.value?.id !== data.id
    detail.value = data
    const allItems = [...data.items, ...(data.carried_pending ?? [])]
    notes.value = Object.fromEntries(allItems.map((i) => [i.id, notes.value[i.id] ?? i.decision_note ?? '']))
    if (focusedIssueId.value) {
      const target = allItems.find((i) => i.id === focusedIssueId.value)
      if (target) {
        kind.value = target.item_kind
        if (opening && target.status !== 'PENDING') showJudged.value = true
      }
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
    codeGeneration++
    detail.value = undefined
    notes.value = {}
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
watch([runId, focusedIssueId], () => {
  removedReviewOffset.value = undefined
  showOtherIssues.value = false
  showJudged.value = Boolean(focusedItem.value && focusedItem.value.status !== 'PENDING')
  modalBody.value?.scrollTo({ top: 0 })
})

async function undoDecision(
  issueId: string,
  prevNote: string,
  expectedStatus?: 'ADOPTED' | 'REJECTED' | 'FALSE_POSITIVE',
) {
  if (busy.value) return
  busy.value = true
  savingIssueId.value = issueId
  try {
    await ledger.decide(issueId, 'PENDING', prevNote, null, expectedStatus)
    message.success('已恢复为待处理')
    await Promise.all([runId.value ? loadDetail() : undefined, refresh()])
  } catch (err: any) {
    if (err?.response?.status === 409) {
      await Promise.all([runId.value ? loadDetail() : undefined, refresh()])
      message.warning('此问题状态已变化')
    } else {
      const detailMsg = err?.response?.data?.detail
      message.error(typeof detailMsg === 'string' && detailMsg ? detailMsg : '恢复待处理失败')
    }
  } finally {
    busy.value = false
    savingIssueId.value = ''
  }
}

async function save(item?: Issue, status = '', reason: DecisionReason | null = null, quick = false) {
  const targetRun = detail.value?.id
  if (busy.value || (!item && !targetRun) || (quick && item?.status !== 'PENDING')) return false
  busy.value = true
  savingIssueId.value = item?.id ?? ''
  const prevNote = item ? notes.value[item.id] ?? item.decision_note ?? '' : ''
  try {
    if (item) {
      await ledger.decide(item.id, status, prevNote, reason, quick ? 'PENDING' : undefined)
    } else if (targetRun) {
      await ledger.missed(targetRun, { ...draft })
      Object.assign(draft, { title: '', location: '', mechanism_text: '', suggestion_text: '' })
    }
    if (quick && item) {
      const toast = message.success(
        () =>
          h('span', { style: { display: 'inline-flex', alignItems: 'center', gap: 'var(--space-2)' } }, [
            '已采纳',
            h(
              NButton,
              {
                text: true,
                type: 'primary',
                size: 'small',
                onClick: () => {
                  toast.destroy()
                  void undoDecision(item.id, prevNote, 'ADOPTED')
                },
              },
              () => '撤销',
            ),
          ]),
        { duration: 5000, closable: true },
      )
    } else {
      message.success(item ? '裁决已记录' : '已补充漏检')
    }
    await Promise.all([runId.value ? loadDetail() : undefined, refresh()])
    return true
  } catch (err: any) {
    if (quick && err?.response?.status === 409) {
      await refresh()
      message.warning('此问题已被处理')
    } else {
      const detailMsg = err?.response?.data?.detail
      message.error(typeof detailMsg === 'string' && detailMsg ? detailMsg : '保存失败，请检查输入和团队权限')
    }
    return false
  } finally {
    busy.value = false
    savingIssueId.value = ''
  }
}

function drilldownCategory(category: { label: string; pending: number }) {
  query.category = category.label
  query.item_kind = 'FINDING'
  query.topic_id = ''
  query.branch = ''
  topicName.value = ''
  query.status = category.pending ? 'PENDING' : ''
  tab.value = 'issues'
}

function showTopic(target: { title: string; topic_id: string }) {
  open('')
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

const exportingEval = ref(false)
async function exportEvalDataset() {
  if (exportingEval.value) return
  exportingEval.value = true
  try {
    const data = await ledger.evalDataset({ ...filters })
    if (!data.positive_count && !data.negative_count) {
      message.warning('当前筛选范围内暂无可导出的已裁决正例或反例')
      return
    }
    const day = new Date().toISOString().slice(0, 10).replaceAll('-', '')
    const a = document.createElement('a')
    a.href = URL.createObjectURL(
      new Blob([JSON.stringify(data, null, 2) + '\n'], { type: 'application/json;charset=utf-8' }),
    )
    a.download = `review-eval-dataset-${day}.json`
    a.click()
    setTimeout(() => URL.revokeObjectURL(a.href), 1000)
    message.success(`已导出回归题集：正例 ${data.positive_count} 题，反例 ${data.negative_count} 题`)
  } catch {
    message.error('导出回归题集失败，请重试')
  } finally {
    exportingEval.value = false
  }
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
      <div class="row header-left">
        <h1>评审台账</h1>
        <div class="row scope-filters">
          <NSelect
            v-model:value="filters.team_id"
            size="small"
            aria-label="团队"
            :options="choices({ '': '全部团队', ...stats?.teams })"
          />
          <NSelect
            v-model:value="filters.review_type"
            size="small"
            aria-label="评审类型"
            :options="choices({ '': '全部类型', CODE: '代码评审', DESIGN: '设计与需求' })"
          />
          <NSelect v-model:value="filters.days" size="small" aria-label="时间范围" :options="dates" />
        </div>
      </div>
      <div class="row header-actions">
        <NButton size="small" :loading="loading" title="刷新评审数据" @click="manualRefresh">
          <template #icon><IconRefresh :size="15" /></template>
          刷新
        </NButton>
        <NButton
          v-if="tab === 'analytics'"
          size="small"
          :loading="exportingEval"
          :disabled="!stats || loading || !!error"
          title="导出已裁决正例（已采纳/漏检）与反例（误报/背景约定）用于离线回归评测"
          @click="exportEvalDataset"
        >
          导出回归题集
        </NButton>
        <NButton size="small" :disabled="!stats || loading || !!error" @click="stats && exportStats(stats)">
          导出
        </NButton>
      </div>
    </header>

    <div v-if="error" class="alert" role="alert">{{ error }} <NButton size="small" @click="refresh()">重试</NButton></div>

    <template v-else-if="stats">
      <div class="summary-bar">
        <button
          type="button"
          class="metric metric--action"
          :class="{ 'is-warn': stats.pending_topics > 0 }"
          title="点击查看待处理评审"
          @click="showRuns(true)"
        >
          <span class="metric-label">
            <span v-if="stats.pending_topics > 0" class="status-dot" aria-hidden="true"></span>
            待处理评审
          </span>
          <strong class="metric-val" :class="{ warn: stats.pending_topics > 0 }">
            {{ stats.pending_topics }} <span>个主题</span>
          </strong>
          <small>
            待处理 {{ stats.pending }} 个问题<template v-if="stats.my_pending">（含我的 {{ stats.my_pending }}）</template>
          </small>
        </button>
        <div class="metric">
          <span class="metric-label">评审次数</span>
          <strong class="metric-val">{{ stats.runs }} <span>次</span></strong>
          <small>{{ stats.topics }} 个主题</small>
        </div>
        <div class="metric" :title="`有效采纳率（含自动追踪已修）；全量采纳率 ${pct(stats.all_rate)}`">
          <span class="metric-label">有效采纳率</span>
          <strong class="metric-val accent">{{ pct(stats.effective_rate) }}</strong>
          <small>已采纳 {{ stats.adopted_total }} / {{ stats.decided_total }}</small>
        </div>
        <div class="metric" :title="`复核覆盖率 ${pct(stats.coverage)}`">
          <span class="metric-label">误报率</span>
          <strong class="metric-val">{{ pct(stats.false_rate) }}</strong>
          <small>复核覆盖 {{ pct(stats.coverage) }}</small>
        </div>
      </div>

      <section class="panel" :aria-busy="loading">
        <div class="row toolbar">
          <div class="tabs" role="tablist" aria-label="评审视图">
            <NButton size="small" :type="tab === 'runs' ? 'primary' : 'default'" @click="switchTab('runs')">
              评审记录
            </NButton>
            <NButton size="small" :type="tab === 'issues' ? 'primary' : 'default'" @click="switchTab('issues')">
              待处理问题
              <span v-if="stats.pending" class="badge">{{ stats.pending }}</span>
            </NButton>
            <NButton size="small" :type="tab === 'analytics' ? 'primary' : 'default'" @click="switchTab('analytics')">
              统计分析
            </NButton>
          </div>
          <div v-if="tab !== 'analytics'" class="row subfilters">
            <button
              type="button"
              class="mine-toggle"
              :aria-pressed="mineOnly"
              title="只显示与我相关的评审和问题"
              @click="mineOnly = !mineOnly"
            >
              只看我的
              <span v-if="stats.my_pending" class="mine-toggle-count">{{ stats.my_pending }}</span>
            </button>
            <template v-if="tab === 'runs'">
              <div class="segmented" role="group" aria-label="处理状态">
                <button type="button" :aria-pressed="!pendingOnly" @click="showRuns(false)">全部</button>
                <button type="button" :aria-pressed="pendingOnly" @click="showRuns(true)">仅待处理</button>
              </div>
              <div class="segmented" role="group" aria-label="记录视图">
                <button type="button" :aria-pressed="runsView === 'grouped'" @click="runsView = 'grouped'">按分支</button>
                <button type="button" :aria-pressed="runsView === 'flat'" @click="runsView = 'flat'">全轮次</button>
              </div>
            </template>
            <template v-else>
              <NSelect v-model:value="query.status" size="small" aria-label="问题状态" :options="choices({ '': '全部状态', ...statuses })" />
              <NSelect v-model:value="query.item_kind" size="small" aria-label="问题类型" :options="choices(kinds)" />
              <NSelect v-model:value="query.category" size="small" aria-label="问题类别" :options="categoryOptions" />
              <NButton v-if="query.topic_id" size="small" @click="clearTopic">{{ topicName || '当前分支' }} ×</NButton>
              <NButton v-if="query.branch" size="small" @click="clearBranch">分支：{{ query.branch }} ×</NButton>
            </template>
            <NInput
              v-model:value="searchInput"
              size="small"
              clearable
              class="search-input"
              aria-label="搜索评审"
              placeholder="搜故事号 / 开发人"
            >
              <template #prefix><IconSearch :size="14" /></template>
            </NInput>
          </div>
        </div>

        <template v-if="tab === 'runs'">
          <div class="scroll">
            <table v-if="runsView === 'grouped'" class="review-table">
              <thead>
                <tr>
                  <th class="time-column">最新评审</th>
                  <th class="team-column">团队 / 类型</th>
                  <th class="theme-column">评审主题</th>
                  <th class="author-column">责任开发</th>
                  <th class="round-column">轮次</th>
                  <th class="status-column">当前状态</th>
                </tr>
              </thead>
              <tbody>
                <template v-for="t in topics" :key="t.topic_id">
                  <tr class="review-row" @click="open(t.latest_run_id)">
                    <td class="time-column">
                      <time :datetime="t.latest_created_at" :title="reviewTimestamp(t.latest_created_at).full">
                        {{ reviewTimestamp(t.latest_created_at).short }}
                      </time>
                    </td>
                    <td class="team-column muted">
                      {{ stats.teams[t.team_id] }} · {{ t.review_type === 'CODE' ? '代码' : '设计' }}
                    </td>
                    <td class="theme-column">
                      <div class="topic-cell">
                        <span v-if="t.is_mine" class="mine-tag" title="涉及你的代码提交">我</span>
                        <NButton text class="topic-link" :title="t.title" @click.stop="open(t.latest_run_id)">{{ t.title }}</NButton>
                        <span v-if="showBranchTag(t.title, t.branch)" class="pill" :title="t.branch || undefined">{{ t.branch }}</span>
                      </div>
                    </td>
                    <td class="author-column" :title="t.authors?.join('、') || ''">{{ formatAuthors(t.authors) }}</td>
                    <td class="round-column">
                      <NButton
                        v-if="t.rounds.length > 1"
                        text
                        type="primary"
                        :aria-expanded="!!expandedTopics[t.topic_id]"
                        :aria-label="`${expandedTopics[t.topic_id] ? '收起' : '展开'} ${t.title} 的轮次`"
                        @click.stop="toggleTopicRounds(t.topic_id)"
                      >
                        {{ t.round_count }} 轮
                        <IconChevronRight :size="13" class="round-chevron" :class="{ 'is-open': expandedTopics[t.topic_id] }" aria-hidden="true" />
                      </NButton>
                      <span v-else class="muted">#{{ t.latest_round_no }}</span>
                    </td>
                    <td class="status-column">
                      <div class="review-status">
                        <template v-if="t.pending">
                          <span class="pill pill-warn">{{ t.pending }} 待处理</span>
                          <small v-if="processedSummary(t)" class="progress-detail">{{ processedSummary(t) }}</small>
                          <NButton
                            v-if="canNudgeTeam(t.team_id)"
                            text
                            size="tiny"
                            class="nudge-btn"
                            :loading="nudgingTopicId === t.topic_id"
                            title="点名给责任开发发送个人提醒"
                            @click.stop="nudgeTopic(t.topic_id, t.title)"
                          >催一下</NButton>
                        </template>
                        <span v-else-if="t.all_total > 0" class="pill pill-ok">
                          <IconCheck :size="13" aria-hidden="true" />
                          已闭环
                        </span>
                        <span v-else class="muted">无问题</span>
                      </div>
                    </td>
                  </tr>
                  <tr
                    v-for="r in expandedTopics[t.topic_id] ? t.rounds : []"
                    :key="r.id"
                    class="review-row round-subrow"
                    @click="open(r.id)"
                  >
                    <td class="subrow-indent">
                      <time :datetime="r.created_at" :title="reviewTimestamp(r.created_at).full">
                        {{ reviewTimestamp(r.created_at).short }}
                      </time>
                    </td>
                    <td class="muted">第 {{ r.round_no }} 轮</td>
                    <td class="theme-column">
                      <div class="round-summary">
                        <span v-if="showBranchTag(t.title, r.branch) && r.branch !== t.branch" class="pill">{{ r.branch }}</span>
                        <span v-if="r.summary" class="subrow-summary" :title="r.summary">{{ r.summary }}</span>
                      </div>
                    </td>
                    <td class="author-column muted" :title="r.authors?.join('、') || ''">{{ formatAuthors(r.authors) }}</td>
                    <td class="round-column muted" :title="runIssueSummary(r)">{{ runIssueSummary(r, true) }}</td>
                    <td class="status-column">
                      <NButton text type="primary" :aria-label="`查看 ${t.title} 第 ${r.round_no} 轮`" @click.stop="open(r.id)">查看该轮</NButton>
                    </td>
                  </tr>
                </template>
              </tbody>
            </table>
            <table v-else class="review-table review-table--flat">
              <thead>
                <tr>
                  <th class="time-column">时间</th>
                  <th class="team-column">团队 / 类型</th>
                  <th class="theme-column">评审主题</th>
                  <th class="author-column">责任开发</th>
                  <th class="round-column">轮次</th>
                  <th class="summary-column">本轮问题</th>
                  <th class="status-column">当前状态</th>
                </tr>
              </thead>
              <tbody>
                <tr v-for="r in runs" :key="r.id" class="review-row" @click="open(r.id)">
                  <td class="time-column">
                    <time :datetime="r.created_at" :title="reviewTimestamp(r.created_at).full">
                      {{ reviewTimestamp(r.created_at).short }}
                    </time>
                  </td>
                  <td class="team-column muted">
                    {{ stats.teams[r.team_id] }} · {{ r.review_type === 'CODE' ? '代码' : '设计' }}
                  </td>
                  <td class="theme-column">
                    <div class="topic-cell">
                      <span v-if="r.is_mine" class="mine-tag" title="涉及你的代码提交">我</span>
                      <NButton text class="topic-link" :title="r.title" @click.stop="open(r.id)">{{ r.title }}</NButton>
                      <span v-if="showBranchTag(r.title, r.branch)" class="pill" :title="r.branch || undefined">{{ r.branch }}</span>
                    </div>
                  </td>
                  <td class="author-column" :title="r.authors?.join('、') || ''">{{ formatAuthors(r.authors) }}</td>
                  <td class="round-column muted">#{{ r.round_no }}</td>
                  <td class="summary-column muted" :title="runIssueSummary(r)">{{ runIssueSummary(r) }}</td>
                  <td class="status-column">
                    <div class="review-status">
                      <template v-if="r.pending">
                        <span class="pill pill-warn">{{ r.pending }} 待处理</span>
                        <small v-if="processedSummary(r)" class="progress-detail">{{ processedSummary(r) }}</small>
                      </template>
                      <span v-else-if="r.all_total > 0" class="pill pill-ok">
                        <IconCheck :size="13" aria-hidden="true" />
                        已闭环
                      </span>
                      <span v-else class="muted">无问题</span>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p v-if="!total" class="empty">{{ loading ? '加载中…' : pendingOnly ? '当前范围没有待处理评审' : '当前范围暂无评审记录' }}</p>
          <div v-else class="pager-bar">
            <span class="pager-summary">共 {{ total }} {{ runsView === 'grouped' ? '个主题' : '轮' }}，当前第 {{ rangeStart }}–{{ rangeEnd }} 条</span>
            <NPagination
              :page="page"
              v-model:page-size="pageSize"
              :item-count="total"
              :page-sizes="pageSizeOptions"
              show-size-picker
              :show-quick-jumper="total > pageSize * 3"
              size="small"
              @update:page="refresh"
            />
          </div>
        </template>

        <template v-else-if="tab === 'issues'">
          <div class="scroll">
            <table class="issues-table">
              <thead>
                <tr>
                  <th>团队 / 主题</th>
                  <th class="author-column">责任开发</th>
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
                  <td class="author-column" :title="i.author_email || i.author_name || ''">{{ i.author_name || '—' }}</td>
                  <td class="issue-title">
                    <div class="issue-table-title">
                      <span v-if="i.is_mine" class="mine-tag" title="责任开发为当前账号">我</span>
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
                    >{{ statuses[i.status] }}</span>
                  </td>
                  <td>
                    <div class="issue-row-actions">
                      <NButton
                        v-if="i.status === 'PENDING'"
                        size="small"
                        :aria-label="`采纳 ${i.title}`"
                        :loading="savingIssueId === i.id"
                        :disabled="busy && savingIssueId !== i.id"
                        @click="save(i, 'ADOPTED', null, true)"
                      >采纳</NButton>
                      <NButton text type="primary" :aria-label="`查看 ${i.title} 的详情`" @click="open(i.last_seen_run_id, i.item_kind, i.id)">详情</NButton>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p v-if="!total" class="empty">{{ loading ? '加载中…' : '当前筛选条件下暂无问题' }}</p>
          <div v-else class="pager-bar">
            <span class="pager-summary">共 {{ total }} 条，当前第 {{ rangeStart }}–{{ rangeEnd }} 条</span>
            <NPagination
              :page="page"
              v-model:page-size="pageSize"
              :item-count="total"
              :page-sizes="pageSizeOptions"
              show-size-picker
              :show-quick-jumper="total > pageSize * 3"
              size="small"
              @update:page="refresh"
            />
          </div>
        </template>

        <template v-else>
          <div class="analytics-meta">
            <span>全量采纳率：<b>{{ pct(stats.all_rate) }}</b></span>
            <span>复核覆盖率：<b>{{ pct(stats.coverage) }}</b></span>
            <span>待确认闭环：<b>{{ stats.closed }} / {{ stats.questions }}</b>（{{ pct(stats.question_rate) }}）</span>
            <span>人工补充漏检：<b>{{ stats.missed }} 条</b></span>
            <NTooltip>
              <template #trigger>
                <button type="button" class="info-trigger" aria-label="统计口径说明">
                  <IconHelpCircle :size="15" aria-hidden="true" />
                </button>
              </template>
              采纳含代码自动追踪已修，所有汇总按主题去重后统计；趋势虚线表示中间周暂无裁决数据。
            </NTooltip>
          </div>

          <div class="charts">
            <section class="subcard">
              <div class="subcard-head">
                <b>每周趋势</b>
                <span class="legend"><span class="accent">● 采纳率</span><span class="danger">● 误报率</span></span>
              </div>
              <div ref="trendPlot" class="plot">
                <svg v-if="trend" :viewBox="`0 0 ${trend.width} 154`" role="img" aria-label="每周采纳率和误报率">
                  <desc>{{ trend.rows.map((p) => `${p.label} 采纳率 ${pct(p.effective_rate)}，误报率 ${pct(p.false_rate)}`).join('。') }}</desc>
                  <g v-for="v in [0, 50, 100]" :key="v">
                    <path :d="`M${trend.left} ${124 - 1.12 * v}H${trend.right}`" class="trend-grid" />
                    <text x="0" :y="128 - 1.12 * v" class="trend-label">{{ v }}%</text>
                  </g>
                  <g v-for="tick in trend.ticks" :key="tick.x">
                    <path :d="`M${tick.x} 124v5`" class="trend-tick" />
                    <text :x="tick.x" y="146" class="trend-label" text-anchor="middle">{{ tick.label }}</text>
                  </g>
                  <g v-for="entry in trend.data" :key="entry.rate" :class="entry.rate === 'effective_rate' ? 'accent' : 'danger'">
                    <line
                      v-for="{ from, to, gap } in entry.lines"
                      :key="to.label"
                      :x1="from.x"
                      :y1="from.y"
                      :x2="to.x"
                      :y2="to.y"
                      class="trend-line"
                      :class="{ 'trend-gap': gap }"
                    />
                    <circle v-for="p in entry.points" :key="p.label" :cx="p.x" :cy="p.y" r="3.5" fill="currentColor">
                      <title>{{ p.label }} · {{ pct(p.value) }}</title>
                    </circle>
                  </g>
                </svg>
                <p v-else class="empty">暂无已裁决缺陷</p>
              </div>
            </section>

            <section class="subcard scroll">
              <div class="subcard-head">
                <b>按类别拆解</b>
                <small class="muted">点击行查看对应问题</small>
              </div>
              <table class="analysis-table">
                <thead>
                  <tr>
                    <th>类别</th>
                    <th>问题</th>
                    <th>待处理</th>
                    <th>采纳率</th>
                    <th>误报率</th>
                    <th class="row-cue"></th>
                  </tr>
                </thead>
                <tbody>
                  <tr
                    v-for="c in stats.categories"
                    :key="c.label"
                    class="review-row"
                    @click="drilldownCategory(c)"
                  >
                    <td>
                      <span class="category-name-cell">
                        <button
                          type="button"
                          class="category-link"
                          :aria-label="`查看 ${c.label} 类别问题`"
                          @click.stop="drilldownCategory(c)"
                        >{{ c.label }}</button>
                        <NTooltip v-if="c.noise_alert">
                          <template #trigger>
                            <span class="noise-alert-pill" @click.stop>误报超线·已降级</span>
                          </template>
                          已裁决 ≥ {{ stats.noise_policy?.min_decided ?? 5 }} 条且误报率 ≥ {{ Math.round((stats.noise_policy?.fp_threshold ?? 0.25) * 100) }}%：自动评审将把该类未 100% 实证问题降级为待确认项。
                        </NTooltip>
                      </span>
                    </td>
                    <td>{{ c.all_total }}</td>
                    <td>{{ c.pending }}</td>
                    <td v-for="rate in series" :key="rate">
                      <span class="rate-cell">
                        <span v-if="c[rate] != null" class="rate-track" aria-hidden="true">
                          <span :class="rate === 'effective_rate' ? 'rate-adopted' : 'rate-false'" :style="{ width: pct(c[rate]) }"></span>
                        </span>
                        <span>{{ pct(c[rate]) }}</span>
                      </span>
                    </td>
                    <td class="row-cue"><IconChevronRight :size="15" aria-hidden="true" /></td>
                  </tr>
                </tbody>
              </table>
              <p v-if="!stats.categories.length" class="empty">暂无问题</p>
            </section>
          </div>

          <section v-if="conventions" class="subcard conventions-card">
            <div class="conventions-head">
              <div class="row">
                <b>不采纳归因与待沉淀规范</b>
                <NTooltip>
                  <template #trigger>
                    <button type="button" class="info-trigger" aria-label="待沉淀规范说明">
                      <IconHelpCircle :size="15" aria-hidden="true" />
                    </button>
                  </template>
                  收集项目背景、框架兜底和内部规范类不采纳裁决，审核后写入团队知识库供后续评审参考。
                </NTooltip>
              </div>
              <div v-if="conventions.candidates.length" class="row">
                <NButton size="small" @click="copyConventionsDraft">复制 Markdown 草稿</NButton>
                <NSelect
                  v-if="!filters.team_id && Object.keys(stats.teams).length > 1"
                  v-model:value="publishTeamId"
                  size="small"
                  class="conv-team-select"
                  placeholder="选择团队"
                  aria-label="发布团队"
                  :options="choices(stats.teams)"
                />
                <NButton
                  size="small"
                  type="primary"
                  :loading="publishingConventions"
                  :disabled="!(filters.team_id || publishTeamId)"
                  @click="publishConventionsToTeam"
                >保存到团队知识库</NButton>
              </div>
            </div>
            <div v-if="conventions.total_rejected" class="row conventions-counts">
              <span class="muted">共 {{ conventions.total_rejected }} 条不采纳/误报：</span>
              <span v-for="reason in conventionReasons" :key="reason.label" class="pill">
                {{ reason.label }} {{ reason.count }}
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
                    <td><span class="pill">{{ c.decision_reason ? reasonShortMap[c.decision_reason] : '含备注' }}</span></td>
                    <td>{{ c.team_name }} · {{ c.topic_title }}</td>
                    <td class="issue-title">
                      <div>{{ c.title }}</div>
                      <small v-if="c.location" class="issue-table-loc" :title="c.location">{{ shortLocation(c.location, false) }}</small>
                    </td>
                    <td class="issue-title">{{ c.decision_note || '—' }}</td>
                    <td><NButton text type="primary" @click="open(c.last_seen_run_id, 'FINDING', c.id)">查看</NButton></td>
                  </tr>
                </tbody>
              </table>
            </div>
            <p v-else class="empty">暂无可沉淀的规范记录</p>
          </section>
        </template>
      </section>
    </template>

    <p v-else class="empty">正在加载评审…</p>

    <NModal
      :show="!!runId"
      preset="card"
      :bordered="false"
      :segmented="{ content: false, footer: 'soft' }"
      class="review-modal"
      :style="{ width: 'min(900px, 94vw)' }"
      :header-style="{ paddingBottom: 'var(--space-2)' }"
      :content-style="{ padding: '0' }"
      aria-label="评审详情"
      @update:show="(v) => !v && open('')"
    >
      <template #header>
        <div v-if="detail" class="detail-hero-top">
          <div class="detail-hero-title">
            <h2>{{ detail.title }}</h2>
            <span class="detail-team-tag">{{ stats?.teams[detail.team_id] }}</span>
            <span v-if="detail.history.length <= 1" class="detail-round-tag">#{{ detail.round_no }}</span>
            <span v-if="showBranchTag(detail.title, detail.branch)" class="pill" :title="detail.branch || undefined">{{ detail.branch }}</span>
          </div>
          <div class="detail-hero-controls">
            <NSelect
              v-if="detail.history.length > 1"
              size="small"
              aria-label="评审轮次"
              class="round-select"
              :class="{ 'has-branch': hasDistinctRoundBranches }"
              :value="detail.id"
              :options="
                detail.history.map((r) => ({
                  value: r.id,
                  label: showBranchTag(detail?.title || '', r.branch) ? `第 ${r.round_no} 轮 · ${r.branch}` : `第 ${r.round_no} 轮`,
                }))
              "
              @update:value="(id) => open(id, kind)"
            />
            <button type="button" class="header-link" title="查看该主题全部问题" @click="showTopic(detail)">主题问题</button>
            <RouterLink
              v-if="detail.team_note_id"
              class="header-link"
              :to="{
                path: '/notes',
                query: { view: 'knowledge', knowledge: detail.team_note_id, teamId: detail.team_id },
              }"
            >完整报告 ↗</RouterLink>
          </div>
        </div>
        <span v-else>评审详情</span>
      </template>

      <div v-if="detail" class="modal-subhead">
        <p v-if="detail.authors?.length || detail.summary" class="detail-summary-line">
          <span v-if="detail.authors?.length" class="detail-authors-chip">开发：{{ detail.authors.join('、') }}</span>
          <span v-if="detail.summary" class="summary-text">{{ detail.summary }}</span>
        </p>

        <div class="detail-tabs">
          <div class="modal-tabs" role="tablist" aria-label="评审问题类型">
            <button
              v-for="(label, key) in kinds"
              :key="key"
              type="button"
              role="tab"
              :aria-selected="key === kind"
              :class="{ active: key === kind }"
              @click="kind = key"
            >{{ label }} <span>{{ detail.items.filter((i) => i.item_kind === key).length }}</span></button>
          </div>
          <label class="drawer-pending-toggle">
            <NSwitch v-model:value="onlyPendingInDrawer" size="small" aria-label="仅看待处理" />
            <span>仅看待处理</span>
          </label>
        </div>
      </div>

      <div ref="modalBody" class="review-modal-body">
        <template v-if="detail">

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
              <NButton type="primary" size="small" :disabled="busy || !draft.title.trim() || !draft.location.trim()" @click="save()"
                >提交漏检</NButton
              >
            </div>
          </article>

          <p v-if="!filteredItems.length && !carriedPending.length" class="empty">本轮暂无{{ kinds[kind] }}</p>

          <div v-if="focusedItem && otherItems.length" class="other-issues-toggle">
            <NButton
              size="small"
              secondary
              :aria-expanded="showOtherIssues"
              @click="showOtherIssues = !showOtherIssues"
            >{{ showOtherIssues ? `收起同轮其他 ${otherItems.length} 条问题 ▴` : `展开查看同轮其他 ${otherItems.length} 条问题 ▾` }}</NButton>
          </div>

          <section
            v-for="group in drawerGroups"
            :key="group.key"
            class="drawer-issue-section"
            :class="`drawer-issue-section--${group.key}`"
          >
            <div v-if="group.key === 'carried'" class="carried-head">
              <div class="row">
                <h3>同分支前序轮次遗留待处理（{{ group.items.length }} 条）</h3>
                <NTooltip>
                  <template #trigger>
                    <button type="button" class="info-trigger" aria-label="前序遗留说明">
                      <IconHelpCircle :size="15" aria-hidden="true" />
                    </button>
                  </template>
                  这些问题在前序轮次发现，尚待裁决，可直接在此一并处理。
                </NTooltip>
              </div>
            </div>
            <button
              v-else-if="group.key === 'judged'"
              type="button"
              class="judged-summary"
              :aria-expanded="showJudged"
              aria-controls="review-judged-items"
              @click="showJudged = !showJudged"
            >
              <IconChevronRight :size="15" class="round-chevron" :class="{ 'is-open': showJudged }" aria-hidden="true" />
              <span>已处理 {{ group.items.length }} 条</span>
            </button>

            <div
              v-show="group.key !== 'judged' || showJudged"
              :id="group.key === 'judged' ? 'review-judged-items' : undefined"
              class="issue-list"
            >
              <article
                v-for="i in group.items"
                :key="i.id"
                class="issue-card"
                :class="{ 'is-focused': i.id === focusedItem?.id }"
              >
                <div class="issue-card-head">
                  <div class="issue-card-title">
                    <span class="sev-badge" :class="`sev-${i.severity.toLowerCase()}`">{{ i.severity }}</span>
                    <h3>{{ i.title }}</h3>
                    <span v-if="i.id === focusedItem?.id" class="focus-badge">当前查看</span>
                  </div>
                  <div class="pills">
                    <span v-if="i.decision_reason" class="pill">{{ reasonShortMap[i.decision_reason] }}</span>
                    <span
                      class="pill"
                      :class="{
                        'pill-warn': i.status === 'PENDING',
                        'pill-ok': i.status === 'ADOPTED' || i.status === 'AUTO_FIXED',
                        'pill-danger': i.status === 'FALSE_POSITIVE',
                      }"
                    >
                      {{ group.key === 'carried' && i.status === 'PENDING' ? '前序待处理' : statuses[i.status] }}
                    </span>
                  </div>
                </div>

                <div class="issue-meta">
                  <button
                    v-if="i.location"
                    type="button"
                    class="issue-location"
                    :title="isCodeLocation(i.location) ? `${i.location}（点击展开代码片段）` : `${i.location}（点击复制）`"
                    :aria-expanded="isCodeLocation(i.location) ? Boolean(codeOpen[i.id]) : undefined"
                    @click="toggleCode(i)"
                  >
                    <span>{{ shortLocation(i.location, false) }}</span>
                    <span v-if="isCodeLocation(i.location)" class="loc-action">
                      {{ codeOpen[i.id] ? '收起代码 ▴' : '看代码 ▾' }}
                    </span>
                  </button>
                  <button
                    v-if="i.location"
                    type="button"
                    class="loc-copy-btn"
                    title="复制完整位置"
                    @click="copyLocation(i.location)"
                  >复制</button>
                  <span v-if="i.category" class="issue-meta-chip">{{ i.category }}</span>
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
                  <div v-if="combineProblemText(i)" class="issue-field-row">
                    <dt>问题</dt>
                    <dd>{{ combineProblemText(i) }}</dd>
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
                        :aria-pressed="pendingDecision[i.id]?.status === s || (!pendingDecision[i.id] && s === i.status)"
                        @click="startDecision(i, s)"
                      >{{ actionLabels[s] }}</NButton>
                    </div>
                    <div v-if="!pendingDecision[i.id]" class="issue-decision-meta">
                      <button
                        v-if="i.status === 'ADOPTED' || i.status === 'REJECTED' || i.status === 'FALSE_POSITIVE'"
                        type="button"
                        class="note-toggle"
                        :disabled="busy"
                        @click="undoDecision(i.id, notes[i.id] ?? i.decision_note ?? '', i.status)"
                      >恢复待处理</button>
                      <button
                        type="button"
                        class="note-toggle"
                        :aria-expanded="isNoteOpen(i)"
                        @click="toggleNote(i)"
                      >
                        {{ isNoteOpen(i) ? '收起备注' : '+ 备注' }}
                      </button>
                    </div>
                  </div>
                  <div v-if="pendingDecision[i.id]" class="reason-picker">
                    <div class="reason-picker-label">归因（选填）</div>
                    <div class="reason-chips">
                      <button
                        v-for="opt in reasonOptions"
                        :key="opt.value"
                        type="button"
                        class="reason-chip"
                        :class="{ active: pendingDecision[i.id].reason === opt.value }"
                        :aria-pressed="pendingDecision[i.id].reason === opt.value"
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
                    placeholder="填写裁决备注（选填）"
                  />
                </div>
              </article>
            </div>
          </section>
        </template>
        <p v-else class="empty">加载中…</p>
      </div>

      <template #footer>
        <div class="drawer-footer">
          <div class="drawer-progress" aria-live="polite">
            <template v-if="detail">
              <span :class="currentPending ? 'warn' : 'drawer-done'">
                {{ currentPending ? `本轮剩余 ${currentPending} 条待处理` : '本轮已全部处理' }}
              </span>
              <small v-if="earlierPending">前序遗留 {{ earlierPending }} 条</small>
            </template>
          </div>
          <div class="row drawer-navigation">
            <NButton
              size="small"
              title="上一条评审（快捷键 ←）"
              :disabled="busy || navigating || loading || !detail || previousOffset < 0"
              @click="stepReview(-1)"
            >← 上一条</NButton>
            <NButton
              size="small"
              type="primary"
              :ghost="currentPending > 0"
              title="下一条评审（快捷键 →）"
              :disabled="busy || navigating || loading || !detail || nextOffset >= navigationTotal"
              @click="stepReview(1)"
            >{{ currentPending === 0 && stats?.pending ? '下一条待处理 →' : '下一条 →' }}</NButton>
          </div>
        </div>
      </template>
    </NModal>
  </main>
</template>

<style scoped>
.ledger {
  flex: 1;
  height: 100%;
  min-width: 0;
  overflow: auto;
  background: var(--color-bg-page);
  padding: var(--space-5);
  color: var(--color-text-primary);
  font-size: var(--font-size-body-sm);
}
.row {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.header {
  justify-content: space-between;
  margin-bottom: var(--space-4);
}
.header-left {
  gap: var(--space-3);
}
.header h1 {
  margin: 0;
  font-size: var(--font-size-heading);
  white-space: nowrap;
}
.scope-filters > .n-select {
  width: 118px;
}
.scope-filters > .n-select:last-child {
  width: 98px;
}
.header-actions {
  margin-left: auto;
}
.alert {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  padding: var(--space-3) var(--space-4);
  margin-bottom: var(--space-4);
  border-radius: var(--radius-md);
  border: 1px solid var(--status-danger-600);
  background: var(--status-danger-soft);
  color: var(--status-danger-700);
}

.summary-bar {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  gap: var(--space-3);
  margin-bottom: var(--space-4);
}
.metric {
  display: flex;
  flex-direction: column;
  align-items: flex-start;
  gap: var(--space-1);
  padding: var(--space-3) var(--space-4);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-lg);
  background: var(--color-bg-surface);
  text-align: left;
  font: inherit;
}
.metric--action {
  cursor: pointer;
  transition: border-color var(--motion-duration-fast) var(--motion-ease-standard);
}
.metric--action:hover {
  border-color: var(--color-border);
}
.metric--action:focus-visible {
  outline: none;
  box-shadow: var(--focus-ring);
}
.metric.is-warn {
  background: color-mix(in srgb, var(--status-warning-soft) 52%, var(--color-bg-surface));
  border-color: color-mix(in srgb, var(--status-warning-600) 26%, var(--color-border-subtle));
}
.metric-label {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
}
.metric-val {
  color: var(--color-text-primary);
  font-size: var(--font-size-heading-sm);
  font-weight: var(--font-weight-bold);
  line-height: var(--line-height-tight);
  font-variant-numeric: tabular-nums;
}
.metric-val span {
  font-size: var(--font-size-body-sm);
  font-weight: var(--font-weight-medium);
  color: inherit;
}
.metric small {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.status-dot {
  width: 6px;
  height: 6px;
  flex: none;
  border-radius: var(--radius-full);
  background: var(--color-warning);
}

.panel {
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-lg);
  padding: var(--space-4);
  background: var(--color-bg-surface);
}
.toolbar {
  justify-content: space-between;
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
  font-variant-numeric: tabular-nums;
}
.subfilters {
  margin-left: auto;
}
.subfilters > .n-select {
  width: 112px;
}
.search-input {
  width: 176px;
}
.segmented {
  display: inline-flex;
  align-items: center;
  padding: 2px;
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-sm);
  background: var(--color-bg-subtle);
}
.segmented > button {
  padding: 2px var(--space-2);
  border: 0;
  border-radius: var(--radius-xs);
  background: transparent;
  color: var(--color-text-secondary);
  font: inherit;
  font-size: var(--font-size-caption);
  cursor: pointer;
  white-space: nowrap;
}
.segmented > button:hover {
  color: var(--color-text-primary);
}
.segmented > button[aria-pressed='true'] {
  background: var(--color-bg-surface);
  color: var(--color-accent);
  font-weight: var(--font-weight-semibold);
  box-shadow: var(--shadow-xs);
}
.mine-toggle {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  padding: 3px var(--space-2);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-sm);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
  font: inherit;
  font-size: var(--font-size-caption);
  cursor: pointer;
  white-space: nowrap;
}
.mine-toggle:hover {
  color: var(--color-text-primary);
  border-color: var(--color-border);
}
.mine-toggle[aria-pressed='true'] {
  border-color: var(--color-accent);
  background: var(--color-accent-soft);
  color: var(--color-accent);
  font-weight: var(--font-weight-semibold);
}
.mine-toggle-count {
  padding: 0 5px;
  border-radius: var(--radius-full);
  background: var(--status-warning-soft);
  color: var(--status-warning-600);
  font-size: var(--font-size-micro);
  font-variant-numeric: tabular-nums;
}
.mine-tag {
  flex: none;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  padding: 0 5px;
  height: 18px;
  border-radius: var(--radius-xs);
  background: var(--color-accent-soft);
  color: var(--color-accent);
  font-size: var(--font-size-micro);
  font-weight: var(--font-weight-semibold);
}
.nudge-btn {
  margin-left: var(--space-1);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.nudge-btn:hover {
  color: var(--color-accent);
}
.segmented > button:focus-visible,
.info-trigger:focus-visible,
.category-link:focus-visible,
.judged-summary:focus-visible,
.reason-chip:focus-visible,
.note-toggle:focus-visible {
  outline: none;
  box-shadow: var(--focus-ring);
}

.scroll {
  overflow: auto;
}
table {
  width: 100%;
  border-collapse: collapse;
  text-align: left;
  font-variant-numeric: tabular-nums;
  white-space: nowrap;
}
th,
td {
  padding: var(--space-3) var(--space-3);
  border-bottom: 1px solid var(--color-border-subtle);
}
th {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
}
.review-table .time-column {
  width: 112px;
  color: var(--color-text-secondary);
}
.review-table .team-column {
  width: 150px;
}
.review-table .theme-column {
  min-width: 190px;
}
.author-column {
  max-width: 132px;
  overflow: hidden;
  text-overflow: ellipsis;
}
.review-table .round-column {
  width: 78px;
}
.review-table .summary-column {
  max-width: 168px;
  overflow: hidden;
  text-overflow: ellipsis;
}
.review-table .status-column {
  width: 196px;
}
.review-row {
  cursor: pointer;
}
.review-row:hover {
  background: var(--color-bg-hover);
}
.topic-cell {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
  max-width: min(32vw, 420px);
}
.topic-link {
  font-weight: var(--font-weight-semibold);
  max-width: 100%;
}
.topic-link :deep(.n-button__content) {
  display: block;
  overflow: hidden;
  text-overflow: ellipsis;
}
.pills {
  display: inline-flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-1);
}
.pill {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  padding: 1px var(--space-2);
  border-radius: var(--radius-full);
  font-size: var(--font-size-caption);
  background: var(--color-bg-subtle);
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
.review-status {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
}
.progress-detail {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.round-chevron {
  flex: none;
  margin-left: 2px;
  transition: transform var(--motion-duration-fast) var(--motion-ease-standard);
}
.round-chevron.is-open {
  transform: rotate(90deg);
}
.round-subrow {
  background: var(--color-bg-subtle);
}
.subrow-indent {
  padding-left: var(--space-5);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.round-summary {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  max-width: min(32vw, 420px);
}
.subrow-summary {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  overflow: hidden;
  text-overflow: ellipsis;
}

.issue-row-actions,
.issue-table-title {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.issue-table-loc {
  display: block;
  margin-top: 2px;
  color: var(--color-text-secondary);
  font-family: var(--type-family-code);
  font-size: var(--font-size-caption);
}
.issue-title {
  white-space: normal;
  min-width: 200px;
  max-width: 420px;
  overflow-wrap: anywhere;
}
.pager-bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-3);
  margin-top: var(--space-3);
  padding-top: var(--space-3);
  border-top: 1px solid var(--color-border-subtle);
}
.pager-summary,
.muted,
.empty {
  color: var(--color-text-secondary);
}
.pager-summary {
  font-size: var(--font-size-caption);
  font-variant-numeric: tabular-nums;
}
.empty {
  margin: 0;
  padding: var(--space-5) 0;
  text-align: center;
}

.analytics-meta {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-2) var(--space-4);
  padding: var(--space-3) var(--space-4);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
  margin-bottom: var(--space-4);
}
.analytics-meta b {
  color: var(--color-text-primary);
}
.info-trigger {
  display: inline-grid;
  place-items: center;
  width: 22px;
  height: 22px;
  padding: 0;
  border: 0;
  background: transparent;
  color: var(--color-text-tertiary);
  cursor: pointer;
}
.info-trigger:hover {
  color: var(--color-text-primary);
}
.charts {
  display: grid;
  grid-template-columns: minmax(0, 1.1fr) minmax(0, 1fr);
  gap: var(--space-4);
}
.subcard {
  min-width: 0;
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  padding: var(--space-4);
  background: var(--color-bg-surface);
}
.subcard-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-2);
  margin-bottom: var(--space-3);
}
.legend {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  font-size: var(--font-size-caption);
}
.accent {
  color: var(--color-accent);
}
.danger {
  color: var(--color-danger);
}
.warn {
  color: var(--status-warning-600);
}
.drawer-done {
  color: var(--color-success);
}
.plot {
  width: 100%;
}
.plot svg {
  display: block;
  width: 100%;
  height: 154px;
}
.trend-grid,
.trend-tick {
  stroke: var(--color-border-subtle);
}
.trend-label {
  fill: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.trend-line {
  stroke: currentColor;
  stroke-width: 2;
}
.trend-gap {
  stroke-opacity: 0.28;
  stroke-dasharray: 4 5;
}
.analysis-table th,
.analysis-table td {
  padding: var(--space-2) var(--space-2);
}
.category-link {
  padding: 0;
  border: 0;
  background: transparent;
  color: inherit;
  font: inherit;
  cursor: pointer;
}
.review-row:hover .category-link {
  color: var(--color-accent);
}
.row-cue {
  width: 20px;
  text-align: right;
  color: var(--color-text-tertiary);
}
.review-row:hover .row-cue {
  color: var(--color-accent);
}
.rate-cell {
  display: grid;
  grid-template-columns: minmax(36px, 1fr) 44px;
  align-items: center;
  gap: var(--space-2);
}
.rate-track {
  display: block;
  height: 6px;
  overflow: hidden;
  border-radius: var(--radius-full);
  background: var(--color-border-subtle);
}
.rate-track > span {
  display: block;
  height: 100%;
  border-radius: inherit;
}
.rate-adopted {
  background: var(--color-accent);
}
.rate-false {
  background: var(--color-danger);
}
.conventions-card {
  margin-top: var(--space-4);
}
.conventions-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-2);
  margin-bottom: var(--space-3);
}
.conventions-counts {
  margin-bottom: var(--space-3);
  font-size: var(--font-size-caption);
}
.conv-team-select {
  width: 132px;
}

.review-modal :deep(.n-card-header__main) {
  min-width: 0;
  padding-right: var(--space-3);
}
.modal-subhead {
  padding: 0 var(--space-6);
  background: var(--color-bg-surface);
  border-bottom: 1px solid var(--color-border-subtle);
}
.review-modal-body {
  height: min(62vh, 580px);
  overflow-y: auto;
  padding: var(--space-4) var(--space-6) var(--space-5);
  background: var(--color-bg-page);
  color: var(--color-text-primary);
  font-size: var(--font-size-body);
  line-height: var(--line-height-body);
}
.detail-hero-top {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-3);
  padding-right: var(--space-2);
}
.detail-hero-title {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
  min-width: 0;
}
.detail-hero-title h2 {
  margin: 0;
  color: var(--color-text-primary);
  font-size: var(--font-size-title);
  font-weight: var(--font-weight-bold);
  line-height: var(--line-height-snug);
  overflow-wrap: anywhere;
}
.detail-team-tag {
  display: inline-flex;
  align-items: center;
  padding: 2px var(--space-2);
  border-radius: var(--radius-sm);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
}
.detail-round-tag {
  font-family: var(--type-family-code);
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
}
.detail-hero-controls {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-3);
  flex-shrink: 0;
  padding-right: var(--space-2);
  border-right: 1px solid var(--color-border-subtle);
}
.detail-hero-controls .round-select {
  width: 96px;
}
.detail-hero-controls .round-select.has-branch {
  width: 148px;
}
.header-link {
  border: 0;
  background: transparent;
  padding: 0;
  color: var(--color-text-secondary);
  font: inherit;
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-medium);
  text-decoration: none;
  white-space: nowrap;
  cursor: pointer;
}
.header-link:hover {
  color: var(--color-accent);
}
.detail-summary-line {
  margin: 0 0 var(--space-2);
  display: flex;
  align-items: baseline;
  flex-wrap: wrap;
  gap: var(--space-2);
  color: var(--color-text-secondary);
  font-size: var(--font-size-body-sm);
  line-height: var(--line-height-normal);
}
.detail-authors-chip {
  color: var(--color-text-primary);
  font-weight: var(--font-weight-medium);
}
.summary-text {
  overflow-wrap: anywhere;
}
.detail-tabs {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.modal-tabs {
  display: flex;
  align-items: center;
  gap: var(--space-4);
}
.modal-tabs > button {
  padding: var(--space-2) 0;
  border: 0;
  border-bottom: 2px solid transparent;
  background: transparent;
  color: var(--color-text-secondary);
  font: inherit;
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-medium);
  cursor: pointer;
  white-space: nowrap;
  transition: color var(--motion-duration-fast) var(--motion-ease-standard);
}
.modal-tabs > button:hover {
  color: var(--color-text-primary);
}
.modal-tabs > button.active {
  border-bottom-color: var(--color-accent);
  color: var(--color-text-primary);
  font-weight: var(--font-weight-semibold);
}
.modal-tabs > button span {
  margin-left: 3px;
  color: var(--color-text-tertiary);
  font-size: var(--font-size-caption);
  font-variant-numeric: tabular-nums;
}
.modal-tabs > button.active span {
  color: var(--color-accent);
}
.drawer-pending-toggle {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
  padding-bottom: var(--space-1);
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
  white-space: nowrap;
  cursor: pointer;
}
.drawer-footer {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-2);
  width: 100%;
}
.drawer-progress {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-medium);
}
.drawer-progress small {
  color: var(--color-text-secondary);
  font-weight: var(--font-weight-regular);
}
.drawer-navigation {
  margin-left: auto;
}

.drawer-issue-section + .drawer-issue-section {
  margin-top: var(--space-4);
}
.issue-list {
  display: grid;
  gap: var(--space-3);
}
.issue-card {
  display: grid;
  gap: var(--space-3);
  min-width: 0;
  padding: var(--space-4);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-lg);
  background: var(--color-bg-surface);
  color: var(--color-text-primary);
  overflow-wrap: anywhere;
}
.issue-card.is-focused {
  border-color: var(--color-accent);
  box-shadow: 0 0 0 1px var(--color-accent);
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
  flex-wrap: wrap;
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
.focus-badge {
  flex-shrink: 0;
  padding: 1px var(--space-2);
  border-radius: var(--radius-full);
  background: var(--color-accent-soft);
  color: var(--color-accent);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-semibold);
}
.sev-badge {
  flex-shrink: 0;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  height: 20px;
  padding: 0 var(--space-2);
  border-radius: var(--radius-xs);
  font-family: var(--type-family-code);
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
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
}
.category-name-cell {
  display: inline-flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-1);
}
.noise-alert-pill {
  display: inline-flex;
  align-items: center;
  padding: 1px var(--space-2);
  border-radius: var(--radius-full);
  background: var(--status-danger-soft);
  color: var(--status-danger-700);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-semibold);
  white-space: nowrap;
}
.issue-meta {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
}
.issue-location {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
  padding: 2px var(--space-2);
  border: 1px solid var(--color-border-subtle);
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
.loc-action {
  color: var(--color-accent);
  font-family: var(--type-family-ui);
}
.loc-copy-btn {
  border: 0;
  background: transparent;
  padding: 0 var(--space-1);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  cursor: pointer;
}
.loc-copy-btn:hover {
  color: var(--color-accent);
}
.issue-meta-chip {
  padding: 1px var(--space-2);
  border-radius: var(--radius-sm);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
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
  align-items: baseline;
  gap: var(--space-3);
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
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
}
.issue-field-row.is-suggestion dt {
  color: var(--color-text-primary);
}
.issue-analysis {
  display: grid;
  gap: var(--space-2);
}
.analysis-toggle {
  justify-self: start;
  border: 0;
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
  flex-wrap: wrap;
  gap: var(--space-2);
}
.issue-decision-btns,
.issue-decision-meta {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.issue-decision-meta {
  gap: var(--space-3);
}
.note-toggle {
  border: 0;
  background: transparent;
  padding: var(--space-1) var(--space-1);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  cursor: pointer;
}
.note-toggle:hover {
  color: var(--color-accent);
}
.reason-picker {
  display: grid;
  gap: var(--space-2);
  padding: var(--space-3);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
}
.reason-picker-label {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.reason-chips {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-1);
}
.reason-chip {
  padding: var(--space-1) var(--space-2);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-sm);
  background: var(--color-bg-surface);
  color: var(--color-text-secondary);
  font: inherit;
  font-size: var(--font-size-caption);
  cursor: pointer;
}
.reason-chip:hover,
.reason-chip[aria-pressed='true'] {
  border-color: var(--color-accent);
  background: var(--color-accent-soft);
  color: var(--color-accent);
}
.reason-picker .n-input,
.missed-form .n-input {
  flex: 1;
  min-width: 120px;
}
.missed-form .n-select {
  width: 78px;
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
.other-issues-toggle {
  display: flex;
  justify-content: center;
  margin-bottom: var(--space-3);
}
.carried-head {
  margin-bottom: var(--space-2);
}
.carried-head h3 {
  margin: 0;
  font-size: var(--font-size-body-sm);
  font-weight: var(--font-weight-semibold);
  color: var(--color-text-primary);
}
.judged-summary {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  width: 100%;
  padding: var(--space-2) var(--space-3);
  margin-bottom: var(--space-2);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  background: var(--color-bg-surface);
  color: var(--color-text-secondary);
  font: inherit;
  font-size: var(--font-size-label);
  cursor: pointer;
}
.judged-summary:hover {
  color: var(--color-text-primary);
  border-color: var(--color-border);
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

@media (max-width: 960px) {
  .ledger {
    padding: var(--space-4);
  }
  .summary-bar {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }
  .charts {
    grid-template-columns: minmax(0, 1fr);
  }
  .subfilters {
    margin-left: 0;
  }
  th,
  td {
    padding: var(--space-2);
  }
}
@media (max-width: 650px) {
  .ledger {
    padding: var(--space-3);
  }
  .modal-subhead {
    padding-inline: var(--space-3);
  }
  .review-modal-body {
    padding: var(--space-3);
  }
  .review-modal :deep(.n-card-header),
  .review-modal :deep(.n-card__footer) {
    padding-inline: var(--space-3);
  }
}
</style>
