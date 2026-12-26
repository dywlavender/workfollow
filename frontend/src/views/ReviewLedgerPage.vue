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
  const params = { ...filters, page: pageNumber, size: pageSize.value }
  const pagination = { page: params.page, pageSize: params.size }
  if (tab.value === 'issues') {
    return { ...await ledger.issues({ ...params, ...query }), ...pagination, mode: 'issues' as const }
  }
  const runParams = { ...params, pending_only: pendingOnly.value }
  if (runsView.value === 'grouped') return { ...await ledger.topics(runParams), ...pagination, mode: 'topics' as const }
  return { ...await ledger.runs(runParams), ...pagination, mode: 'runs' as const }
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
  const hasAny = Boolean(
    nextTab || teamId || reviewType || daysRaw || qVal || hasStatus || categoryVal || topicId || branchVal || itemKind,
  )
  if (!hasAny) return

  syncingRoute = true
  try {
    if (teamId || topicId) pendingSavedTeamId = null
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
  [filters, tab, runsView, pendingOnly, query, pageSize],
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
    <header class="ledger-header">
      <h1>评审台账</h1>
      <nav class="review-tabs" aria-label="评审视图">
        <button type="button" :aria-pressed="tab === 'runs'" @click="switchTab('runs')">评审记录</button>
        <button type="button" :aria-pressed="tab === 'issues'" @click="switchTab('issues')">
          待处理问题 <span v-if="stats?.pending" class="tab-count">{{ stats.pending }}</span>
        </button>
        <button type="button" :aria-pressed="tab === 'analytics'" @click="switchTab('analytics')">统计分析</button>
      </nav>
      <div class="row header-actions">
        <NButton
          quaternary circle size="small"
          :loading="loading"
          title="刷新评审数据"
          aria-label="刷新评审数据"
          @click="manualRefresh"
        >
          <template #icon><IconRefresh :size="17" /></template>
        </NButton>
        <NButton quaternary size="small" :disabled="!stats || loading || !!error" @click="stats && exportStats(stats)">
          导出
        </NButton>
      </div>
    </header>

    <div v-if="error" class="alert" role="alert">{{ error }} <NButton size="small" @click="refresh()">重试</NButton></div>

    <template v-else-if="stats">
      <div class="filter-strip">
        <div class="row scope-filters">
          <NSelect
            v-model:value="filters.team_id"
            size="small"
            aria-label="团队"
            :options="choices({ '': '全部团队', ...stats.teams })"
          />
          <NSelect
            v-model:value="filters.review_type"
            size="small"
            aria-label="评审类型"
            :options="choices({ '': '全部类型', CODE: '代码评审', DESIGN: '设计与需求' })"
          />
          <NSelect v-model:value="filters.days" size="small" aria-label="时间范围" :options="dates" />
        </div>
        <div v-if="tab !== 'analytics'" class="row list-filters">
          <template v-if="tab === 'runs'">
            <div class="view-toggle" role="group" aria-label="处理状态">
              <button type="button" :aria-pressed="!pendingOnly" @click="showRuns(false)">全部</button>
              <button type="button" :aria-pressed="pendingOnly" @click="showRuns(true)">仅待处理</button>
            </div>
            <div class="view-toggle" role="group" aria-label="记录视图">
              <button type="button" :aria-pressed="runsView === 'grouped'" @click="runsView = 'grouped'">按分支</button>
              <button type="button" :aria-pressed="runsView === 'flat'" @click="runsView = 'flat'">全轮次</button>
            </div>
          </template>
          <template v-else>
            <NSelect v-model:value="query.status" size="small" aria-label="问题状态" :options="choices({ '': '全部状态', ...statuses })" />
            <NSelect v-model:value="query.item_kind" size="small" aria-label="问题类型" :options="choices(kinds)" />
            <NSelect v-model:value="query.category" size="small" aria-label="问题类别" :options="categoryOptions" />
            <NButton v-if="query.topic_id" text size="small" @click="clearTopic">{{ topicName || '当前分支' }} ×</NButton>
            <NButton v-if="query.branch" text size="small" @click="clearBranch">{{ query.branch }} ×</NButton>
          </template>
        </div>
        <NInput
          v-model:value="searchInput"
          size="small"
          clearable
          class="search-input"
          aria-label="搜索评审"
          placeholder="搜主题、开发人或问题"
        >
          <template #prefix><IconSearch :size="15" /></template>
        </NInput>
      </div>

      <section class="ledger-content" :aria-busy="loading">
        <template v-if="tab === 'runs'">
          <div class="scroll">
            <table v-if="runsView === 'grouped'" class="review-table">
              <thead>
                <tr>
                  <th class="time-column">时间</th>
                  <th class="theme-column">主题</th>
                  <th class="author-column">开发</th>
                  <th class="round-column">轮次</th>
                  <th class="status-column">状态</th>
                  <th class="row-cue"></th>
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
                    <td>
                      <div class="topic-cell">
                        <NButton text class="topic-link" :title="t.title" @click.stop="open(t.latest_run_id)">{{ t.title }}</NButton>
                        <span class="topic-context" :title="t.branch || undefined">
                          {{ stats.teams[t.team_id] }} · {{ t.review_type === 'CODE' ? '代码' : '设计' }}
                          <template v-if="showBranchTag(t.title, t.branch)"> · {{ t.branch }}</template>
                        </span>
                      </div>
                    </td>
                    <td class="author-column" :title="t.authors?.join('、') || ''">{{ formatAuthors(t.authors) }}</td>
                    <td class="round-column">
                      <NButton
                        v-if="t.rounds.length > 1"
                        text
                        :aria-expanded="!!expandedTopics[t.topic_id]"
                        :aria-label="`${expandedTopics[t.topic_id] ? '收起' : '展开'} ${t.title} 的轮次`"
                        @click.stop="toggleTopicRounds(t.topic_id)"
                      >
                        {{ t.round_count }} 轮
                        <IconChevronRight :size="13" class="round-chevron" :class="{ 'is-open': expandedTopics[t.topic_id] }" aria-hidden="true" />
                      </NButton>
                      <span v-else>#{{ t.latest_round_no }}</span>
                    </td>
                    <td class="status-column">
                      <div class="review-status">
                        <template v-if="t.pending">
                          <span class="status-pending"><span class="status-dot" aria-hidden="true"></span>{{ t.pending }} 待处理</span>
                          <small v-if="processedSummary(t)" class="progress-detail">{{ processedSummary(t) }}</small>
                        </template>
                        <span v-else-if="t.all_total > 0" class="status-done"><IconCheck :size="14" aria-hidden="true" />已闭环</span>
                        <span v-else class="muted">无问题</span>
                      </div>
                    </td>
                    <td class="row-cue"><IconChevronRight :size="16" aria-hidden="true" /></td>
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
                    <td colspan="2">
                      <div class="round-summary">
                        <span>第 {{ r.round_no }} 轮</span>
                        <span v-if="showBranchTag(t.title, r.branch) && r.branch !== t.branch" class="muted">{{ r.branch }}</span>
                        <span v-if="r.summary" class="subrow-summary" :title="r.summary">{{ r.summary }}</span>
                      </div>
                    </td>
                    <td class="round-column muted" :title="runIssueSummary(r)">{{ runIssueSummary(r, true) }}</td>
                    <td colspan="2" class="round-action">
                      <NButton text type="primary" :aria-label="`查看 ${t.title} 第 ${r.round_no} 轮`" @click.stop="open(r.id)">查看该轮 ›</NButton>
                    </td>
                  </tr>
                </template>
              </tbody>
            </table>
            <table v-else class="review-table review-table--flat">
              <thead>
                <tr>
                  <th class="time-column">时间</th>
                  <th class="theme-column">主题</th>
                  <th class="author-column">开发</th>
                  <th class="round-column">轮次</th>
                  <th class="summary-column">本轮问题</th>
                  <th class="status-column">状态</th>
                  <th class="row-cue"></th>
                </tr>
              </thead>
              <tbody>
                <tr v-for="r in runs" :key="r.id" class="review-row" @click="open(r.id)">
                  <td class="time-column">
                    <time :datetime="r.created_at" :title="reviewTimestamp(r.created_at).full">
                      {{ reviewTimestamp(r.created_at).short }}
                    </time>
                  </td>
                  <td>
                    <div class="topic-cell">
                      <NButton text class="topic-link" :title="r.title" @click.stop="open(r.id)">{{ r.title }}</NButton>
                      <span class="topic-context" :title="r.branch || undefined">
                        {{ stats.teams[r.team_id] }} · {{ r.review_type === 'CODE' ? '代码' : '设计' }}
                        <template v-if="showBranchTag(r.title, r.branch)"> · {{ r.branch }}</template>
                      </span>
                    </div>
                  </td>
                  <td class="author-column" :title="r.authors?.join('、') || ''">{{ formatAuthors(r.authors) }}</td>
                  <td class="round-column">#{{ r.round_no }}</td>
                  <td class="summary-column muted" :title="runIssueSummary(r)">{{ runIssueSummary(r) }}</td>
                  <td class="status-column">
                    <div class="review-status">
                      <template v-if="r.pending">
                        <span class="status-pending"><span class="status-dot" aria-hidden="true"></span>{{ r.pending }} 待处理</span>
                        <small v-if="processedSummary(r)" class="progress-detail">{{ processedSummary(r) }}</small>
                      </template>
                      <span v-else-if="r.all_total > 0" class="status-done"><IconCheck :size="14" aria-hidden="true" />已闭环</span>
                      <span v-else class="muted">无问题</span>
                    </div>
                  </td>
                  <td class="row-cue"><IconChevronRight :size="16" aria-hidden="true" /></td>
                </tr>
              </tbody>
            </table>
          </div>
          <p v-if="!total" class="empty">{{ loading ? '加载中…' : pendingOnly ? '当前范围没有待处理评审' : '当前范围暂无评审记录' }}</p>
          <div v-else class="pager-bar">
            <span class="pager-summary">共 {{ total }} {{ runsView === 'grouped' ? '个主题' : '轮' }}，第 {{ rangeStart }}–{{ rangeEnd }} 条</span>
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
            <table>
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
                      class="issue-status"
                      :class="{
                        'status-done': i.status === 'ADOPTED' || i.status === 'AUTO_FIXED',
                        'status-pending': i.status === 'PENDING',
                      }"
                    >
                      <span v-if="i.status === 'PENDING'" class="status-dot" aria-hidden="true"></span>
                      {{ statuses[i.status] }}
                    </span>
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
                      <NButton text :aria-label="`查看 ${i.title} 的详情`" @click="open(i.last_seen_run_id, i.item_kind, i.id)">详情</NButton>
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
          <div class="section-heading">
            <h2>统计概览</h2>
            <NTooltip>
              <template #trigger>
                <button type="button" class="info-trigger" aria-label="统计口径">
                  <IconHelpCircle :size="16" aria-hidden="true" />
                </button>
              </template>
              采纳含自动修复。问题在统计范围内去重。趋势虚线表示中间周暂无裁决数据。
            </NTooltip>
          </div>
          <dl class="analytics-metrics">
            <div>
              <dt>待处理主题</dt>
              <dd>{{ stats.pending_topics }} <span>个</span></dd>
              <small>{{ stats.pending }} 个待处理问题</small>
            </div>
            <div>
              <dt>评审次数</dt>
              <dd>{{ stats.runs }} <span>次</span></dd>
              <small>{{ stats.topics }} 个主题</small>
            </div>
            <div>
              <dt>有效采纳率</dt>
              <dd>{{ pct(stats.effective_rate) }}</dd>
              <small>已采纳 {{ stats.adopted_total }} / {{ stats.decided_total }}</small>
            </div>
            <div>
              <dt>误报率</dt>
              <dd>{{ pct(stats.false_rate) }}</dd>
              <small>复核覆盖 {{ pct(stats.coverage) }}</small>
            </div>
          </dl>
          <div class="analytics-meta">
            <span>全量采纳率 <b>{{ pct(stats.all_rate) }}</b></span>
            <span>待确认闭环 <b>{{ stats.closed }} / {{ stats.questions }}</b>（{{ pct(stats.question_rate) }}）</span>
            <span>人工补充漏检 <b>{{ stats.missed }}</b> 条</span>
          </div>

          <div class="charts">
            <section class="analysis-section">
              <div class="section-heading">
                <h2>每周趋势</h2>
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

            <section class="analysis-section">
              <div class="section-heading"><h2>按类别拆解</h2></div>
              <div class="scroll">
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
                        <button
                          type="button"
                          class="category-link"
                          :aria-label="`查看 ${c.label} 类别问题`"
                          @click.stop="drilldownCategory(c)"
                        >{{ c.label }}</button>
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
              </div>
              <p v-if="!stats.categories.length" class="empty">暂无问题</p>
            </section>
          </div>

          <section v-if="conventions" class="conventions-section">
            <div class="conventions-head">
              <div class="section-heading">
                <h2>待沉淀规范</h2>
                <NTooltip>
                  <template #trigger>
                    <button type="button" class="info-trigger" aria-label="待沉淀规范说明">
                      <IconHelpCircle :size="16" aria-hidden="true" />
                    </button>
                  </template>
                  将有代表性的项目背景、框架兜底和内部规范写入团队知识库，供后续评审参考。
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
                  :loading="publishingConventions"
                  :disabled="!(filters.team_id || publishTeamId)"
                  @click="publishConventionsToTeam"
                >保存到团队知识库</NButton>
              </div>
            </div>
            <div v-if="conventions.total_rejected" class="row conventions-counts">
              <span>不采纳 / 误报 <b>{{ conventions.total_rejected }}</b></span>
              <span v-for="reason in conventionReasons" :key="reason.label">{{ reason.label }} <b>{{ reason.count }}</b></span>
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
                    <td>{{ c.decision_reason ? reasonShortMap[c.decision_reason] : '含备注' }}</td>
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
            <p v-else class="empty">暂无可沉淀的规范</p>
          </section>
        </template>
      </section>
    </template>

    <p v-else class="empty">正在加载评审…</p>

    <NModal
      :show="!!runId"
      preset="card"
      :bordered="false"
      :segmented="{ content: true, footer: 'soft' }"
      class="review-modal"
      :style="{ width: 'min(880px, 92vw)' }"
      :content-style="{ padding: '0' }"
      aria-label="评审详情"
      @update:show="(v) => !v && open('')"
    >
      <template #header>
        <div v-if="detail" class="detail-hero-top">
          <div class="detail-hero-title">
            <h2>{{ detail.title }}</h2>
            <span>{{ stats?.teams[detail.team_id] }}</span>
            <span v-if="detail.history.length <= 1" class="detail-round-tag">#{{ detail.round_no }}</span>
            <span v-if="showBranchTag(detail.title, detail.branch)" :title="detail.branch || undefined">{{ detail.branch }}</span>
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
            <NButton text type="primary" title="查看主题问题" @click="showTopic(detail)">主题问题</NButton>
            <RouterLink
              v-if="detail.team_note_id"
              class="detail-report-link"
              :to="{
                path: '/notes',
                query: { view: 'knowledge', knowledge: detail.team_note_id, teamId: detail.team_id },
              }"
            >完整报告 ↗</RouterLink>
          </div>
        </div>
        <span v-else>评审详情</span>
      </template>

      <div ref="modalBody" class="review-modal-body">
        <template v-if="detail">
          <div class="detail-intro">
            <div v-if="detail.authors?.length" class="detail-hero-meta">责任开发 {{ detail.authors.join('、') }}</div>
            <p v-if="detail.summary" class="summary-text">{{ detail.summary }}</p>
          </div>
          <div class="detail-tabs">
            <div class="review-tabs" role="group" aria-label="评审问题类型">
              <button
                v-for="(label, key) in kinds"
                :key="key"
                type="button"
                :aria-pressed="key === kind"
                @click="kind = key"
              >{{ label }} <span class="tab-count">{{ detail.items.filter((i) => i.item_kind === key).length }}</span></button>
            </div>
            <div class="drawer-pending-toggle">
              <NSwitch v-model:value="onlyPendingInDrawer" size="small" aria-label="仅看待处理" />
              <span>仅看待处理</span>
            </div>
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

          <NButton
            v-if="focusedItem && otherItems.length"
            text size="small" type="primary" class="other-issues-toggle"
            :aria-expanded="showOtherIssues"
            @click="showOtherIssues = !showOtherIssues"
          >{{ showOtherIssues ? '收起同轮其他问题' : `查看同轮其他 ${otherItems.length} 条问题` }}</NButton>

          <section
            v-for="group in drawerGroups"
            :key="group.key"
            class="drawer-issue-section"
            :class="`drawer-issue-section--${group.key}`"
          >
            <div v-if="group.key === 'carried'" class="section-heading carried-head">
              <h3>前序轮次遗留（{{ group.items.length }}）</h3>
              <NTooltip>
                <template #trigger>
                  <button type="button" class="info-trigger" aria-label="前序遗留说明">
                    <IconHelpCircle :size="15" aria-hidden="true" />
                  </button>
                </template>
                这些问题在前序轮次发现，尚待裁决。可在这里一起处理。
              </NTooltip>
            </div>
            <button
              v-else-if="group.key === 'judged'"
              type="button"
              class="judged-summary"
              :aria-expanded="showJudged"
              aria-controls="review-judged-items"
              @click="showJudged = !showJudged"
            >
              已处理 {{ group.items.length }} 条
              <IconChevronRight :size="15" class="round-chevron" :class="{ 'is-open': showJudged }" aria-hidden="true" />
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
                  </div>
                  <div class="review-status">
                    <span v-if="i.decision_reason" class="progress-detail">{{ reasonShortMap[i.decision_reason] }}</span>
                    <span
                      class="issue-status"
                      :class="{
                        'status-pending': i.status === 'PENDING',
                        'status-done': i.status === 'ADOPTED' || i.status === 'AUTO_FIXED',
                      }"
                    >
                      <span v-if="i.status === 'PENDING'" class="status-dot" aria-hidden="true"></span>
                      {{ statuses[i.status] }}
                    </span>
                  </div>
                </div>

                <div class="issue-meta">
                  <span v-if="i.location" class="meta-part issue-location-group">
                    <span class="issue-location" :title="i.location">{{ shortLocation(i.location, false) }}</span>
                    <button
                      v-if="isCodeLocation(i.location)"
                      type="button"
                      class="loc-action text-action"
                      :aria-expanded="Boolean(codeOpen[i.id])"
                      @click="toggleCode(i)"
                    >{{ codeOpen[i.id] ? '收起代码' : '看代码' }}</button>
                    <button type="button" class="loc-copy-btn text-action" title="复制完整位置" @click="copyLocation(i.location)">复制</button>
                  </span>
                  <span v-if="i.category" class="meta-part">{{ i.category }}</span>
                  <span v-if="i.author_name" class="meta-part">{{ i.author_name }}</span>
                  <span class="meta-part" :title="`出现 ${i.seen_rounds} 轮`">{{ occurrences[i.status_in_run] }}</span>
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
                      <button
                        v-for="s in ['ADOPTED', 'REJECTED', 'FALSE_POSITIVE']"
                        :key="s"
                        type="button"
                        class="decision-button"
                        :data-action="s"
                        :disabled="busy"
                        :aria-pressed="pendingDecision[i.id]?.status === s || (!pendingDecision[i.id] && s === i.status)"
                        @click="startDecision(i, s)"
                      >{{ actionLabels[s] }}</button>
                    </div>
                    <div v-if="!pendingDecision[i.id]" class="issue-decision-meta">
                      <button
                        v-if="i.status === 'ADOPTED' || i.status === 'REJECTED' || i.status === 'FALSE_POSITIVE'"
                        type="button"
                        class="text-action note-toggle"
                        :disabled="busy"
                        @click="undoDecision(i.id, notes[i.id] ?? i.decision_note ?? '', i.status)"
                      >恢复待处理</button>
                      <button
                        type="button"
                        class="text-action note-toggle"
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
                        placeholder="背景或规范说明"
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
                    placeholder="裁决备注"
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
              title="上一条评审（快捷键 ←）"
              :disabled="busy || navigating || loading || !detail || previousOffset < 0"
              @click="stepReview(-1)"
            >← 上一条</NButton>
            <NButton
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
  padding: 0 var(--space-6) var(--space-6);
  background: var(--color-bg-surface);
  color: var(--color-text-primary);
  font-size: var(--font-size-body-sm);
}
.row {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.ledger-header {
  display: flex;
  align-items: stretch;
  gap: var(--space-5);
  min-height: 62px;
  border-bottom: 1px solid var(--color-border-subtle);
}
.ledger-header h1 {
  margin: 0;
  align-self: center;
  font-size: var(--font-size-heading);
  white-space: nowrap;
}
.header-actions {
  margin-left: auto;
}
.review-tabs {
  display: flex;
  align-items: stretch;
  gap: var(--space-3);
}
.review-tabs > button,
.view-toggle > button,
.info-trigger,
.text-action,
.analysis-toggle,
.judged-summary {
  padding: 0;
  border: 0;
  background: transparent;
  color: var(--color-text-secondary);
  font: inherit;
  cursor: pointer;
}
.review-tabs > button {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  padding: var(--space-2) var(--space-1);
  border-bottom: 2px solid transparent;
  font-weight: var(--font-weight-medium);
  white-space: nowrap;
}
.review-tabs > button[aria-pressed='true'] {
  border-color: var(--color-accent);
  color: var(--color-text-primary);
  font-weight: var(--font-weight-semibold);
}
.tab-count {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-variant-numeric: tabular-nums;
}
.filter-strip {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2) var(--space-3);
  padding: var(--space-2) 0;
  border-bottom: 1px solid var(--color-border-subtle);
}
.scope-filters > .n-select {
  width: 110px;
}
.scope-filters > .n-select:last-child {
  width: 96px;
}
.list-filters > .n-select {
  width: 110px;
}
.filter-strip :deep(.n-base-selection__border) {
  border-color: transparent;
}
.filter-strip :deep(.n-base-selection:hover .n-base-selection__border) {
  border-color: var(--color-border-subtle);
}
.search-input {
  width: clamp(158px, 16vw, 216px);
  margin-left: auto;
}
.view-toggle {
  display: inline-flex;
  gap: var(--space-2);
  padding-left: var(--space-3);
  border-left: 1px solid var(--color-border-subtle);
  white-space: nowrap;
}
.view-toggle > button {
  padding: var(--space-1);
}
.view-toggle > button[aria-pressed='true'],
.text-action,
.analysis-toggle {
  color: var(--color-accent);
}
.view-toggle > button[aria-pressed='true'] {
  font-weight: var(--font-weight-semibold);
}
.review-tabs > button:hover,
.view-toggle > button:hover,
.info-trigger:hover,
.judged-summary:hover {
  color: var(--color-text-primary);
}
.review-tabs > button:focus-visible,
.view-toggle > button:focus-visible,
.topic-link:focus-visible,
.info-trigger:focus-visible,
.judged-summary:focus-visible,
.decision-button:focus-visible,
.reason-chip:focus-visible,
.text-action:focus-visible {
  outline: none;
  box-shadow: var(--focus-ring);
}
.alert {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  padding: var(--space-3) 0;
  color: var(--color-danger);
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
  padding: var(--space-2) var(--space-3);
  border-bottom: 1px solid var(--color-border-subtle);
}
th {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
}
th:first-child,
td:first-child {
  padding-left: 0;
}
th:last-child,
td:last-child {
  padding-right: 0;
}
.review-table {
  table-layout: fixed;
}
.review-table .theme-column {
  width: auto;
  min-width: 180px;
}
.time-column {
  width: 104px;
  color: var(--color-text-secondary);
}
.author-column {
  width: 108px;
  max-width: 124px;
  overflow: hidden;
  text-overflow: ellipsis;
}
.round-column {
  width: 68px;
}
.summary-column {
  width: 148px;
  overflow: hidden;
  text-overflow: ellipsis;
}
.status-column {
  width: 176px;
}
.category-link {
  padding: 0;
  border: 0;
  background: transparent;
  color: inherit;
  font: inherit;
  cursor: pointer;
}
.category-link:focus-visible {
  outline: none;
  box-shadow: var(--focus-ring);
}
.review-row:hover .category-link {
  color: var(--color-accent);
}
.review-row {
  cursor: pointer;
}
.review-row:hover,
.review-row:focus-within {
  background: var(--color-bg-hover);
}
.row-cue {
  width: 18px;
  text-align: right;
  color: var(--color-text-tertiary);
}
.row-cue svg {
  vertical-align: middle;
}
.review-row:hover .row-cue,
.review-row:focus-within .row-cue {
  color: var(--color-accent);
}
.topic-cell {
  display: grid;
  justify-items: start;
  gap: 2px;
  min-width: 0;
  max-width: 100%;
}
.topic-link,
.topic-context {
  overflow: hidden;
  text-overflow: ellipsis;
  max-width: 100%;
}
.topic-link {
  font-weight: var(--font-weight-semibold);
}
.topic-link :deep(.n-button__content) {
  display: block;
  overflow: hidden;
  text-overflow: ellipsis;
}
.topic-context,
.progress-detail,
.subrow-summary,
.issue-table-loc {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.review-status,
.status-pending,
.status-done {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
}
.status-pending,
.status-done {
  gap: 5px;
  font-weight: var(--font-weight-medium);
}
.status-done,
.drawer-done {
  color: var(--color-success);
}
.status-dot {
  width: 6px;
  height: 6px;
  flex: none;
  border-radius: var(--radius-full);
  background: var(--color-warning);
}
.round-chevron {
  flex: none;
  margin-left: 2px;
}
.round-chevron.is-open {
  transform: rotate(90deg);
}
.round-subrow {
  background: var(--color-bg-subtle);
}
.round-subrow .subrow-indent {
  position: relative;
  padding-left: var(--space-4);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.subrow-indent::before {
  position: absolute;
  inset: 0 auto 0 var(--space-1);
  width: 1px;
  background: var(--color-border);
  content: '';
}
.round-summary {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  min-width: 0;
  max-width: 100%;
}
.subrow-summary {
  overflow: hidden;
  text-overflow: ellipsis;
}
.round-action {
  text-align: right;
}
.issue-row-actions,
.issue-table-title {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.issue-table-loc {
  display: block;
  font-family: var(--type-family-code);
}
.issue-title {
  min-width: 144px;
  max-width: 400px;
  white-space: normal;
  overflow-wrap: anywhere;
}
.issue-status {
  color: var(--color-text-secondary);
}
.issue-status.status-pending {
  color: var(--color-text-primary);
}
.issue-status.status-done {
  color: var(--color-success);
}
.pager-bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-2);
  padding-top: var(--space-3);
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
  padding: var(--space-6) 0;
}

.section-heading {
  display: flex;
  align-items: center;
  justify-content: flex-start;
  gap: var(--space-2);
}
.ledger-content > .section-heading {
  padding: var(--space-4) 0 var(--space-2);
}
.section-heading h2,
.section-heading h3 {
  margin: 0;
  color: var(--color-text-primary);
  font-size: var(--font-size-title-sm);
  font-weight: var(--font-weight-semibold);
}
.info-trigger {
  display: grid;
  place-items: center;
  width: 24px;
  height: 24px;
}
.analytics-metrics {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  margin: 0;
  border-block: 1px solid var(--color-border-subtle);
}
.analytics-metrics > div {
  padding: var(--space-3) var(--space-4);
}
.analytics-metrics > div + div {
  border-left: 1px solid var(--color-border-subtle);
}
.analytics-metrics > div:first-child {
  padding-left: 0;
}
.analytics-metrics dt,
.analytics-metrics small,
.analytics-meta {
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
}
.analytics-metrics dd {
  margin: var(--space-1) 0;
  color: var(--color-text-primary);
  font-size: var(--font-size-heading-lg);
  font-weight: var(--font-weight-semibold);
  font-variant-numeric: tabular-nums;
  line-height: var(--line-height-tight);
}
.analytics-metrics dd span {
  color: var(--color-text-secondary);
  font-size: var(--font-size-body-sm);
  font-weight: var(--font-weight-regular);
}
.analytics-meta {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2) var(--space-5);
  padding: var(--space-3) 0;
}
.analytics-meta b {
  color: var(--color-text-primary);
}
.charts {
  display: grid;
  grid-template-columns: minmax(0, 1.15fr) minmax(0, 1fr);
  border-block: 1px solid var(--color-border-subtle);
}
.analysis-section {
  min-width: 0;
  padding: var(--space-3) 0;
}
.analysis-section + .analysis-section {
  border-left: 1px solid var(--color-border-subtle);
  padding-left: var(--space-4);
}
.analysis-section:first-child {
  padding-right: var(--space-4);
}
.analysis-section .section-heading {
  justify-content: space-between;
  flex-wrap: wrap;
  padding-bottom: var(--space-2);
}
.analysis-table th,
.analysis-table td {
  padding-block: var(--space-2);
}
.legend,
.conventions-counts {
  display: flex;
  flex-wrap: wrap;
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
  color: var(--color-warning);
}
.plot {
  width: 100%;
  padding-top: var(--space-2);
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
.rate-cell {
  display: grid;
  grid-template-columns: minmax(34px, 1fr) 46px;
  align-items: center;
  gap: var(--space-2);
}
.rate-track {
  display: block;
  height: 5px;
  overflow: hidden;
  border-radius: var(--radius-sm);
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
.conventions-section {
  padding-top: var(--space-4);
}
.conventions-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-2);
  margin-bottom: var(--space-2);
}
.conventions-counts {
  padding-bottom: var(--space-2);
  color: var(--color-text-secondary);
}
.conv-team-select {
  width: 130px;
}

.review-modal :deep(.n-card-header__main) {
  min-width: 0;
  padding-right: var(--space-3);
}
.review-modal-body {
  max-height: min(68vh, 660px);
  overflow-y: auto;
  padding: var(--space-4) var(--space-6) var(--space-5);
  color: var(--color-text-primary);
  font-size: var(--font-size-body);
  line-height: var(--line-height-body);
}
.detail-hero-top {
  padding-right: var(--space-2);
}
.detail-hero-top,
.detail-hero-title,
.detail-hero-controls,
.detail-tabs {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.detail-hero-top,
.detail-tabs {
  justify-content: space-between;
}
.detail-hero-title {
  min-width: 0;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-regular);
}
.detail-hero-title h2 {
  margin: 0;
  color: var(--color-text-primary);
  font-size: var(--font-size-title);
  font-weight: var(--font-weight-semibold);
  line-height: var(--line-height-snug);
  overflow-wrap: anywhere;
}
.detail-round-tag {
  font-family: var(--type-family-code);
  color: var(--color-text-secondary);
}
.detail-hero-controls .round-select {
  width: 98px;
}
.detail-hero-controls .round-select.has-branch {
  width: 148px;
}
.detail-hero-controls .n-button,
.detail-report-link {
  font-size: var(--font-size-label);
}
.detail-report-link {
  color: var(--color-accent);
  font-weight: var(--font-weight-medium);
  text-decoration: none;
  white-space: nowrap;
}
.detail-report-link:hover,
.text-action:hover,
.analysis-toggle:hover {
  text-decoration: underline;
}
.detail-hero-meta {
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
}
.summary-text {
  margin: var(--space-1) 0 0;
  overflow-wrap: anywhere;
}
.detail-tabs {
  margin-top: var(--space-2);
  border-bottom: 1px solid var(--color-border-subtle);
}
.detail-tabs .review-tabs {
  flex-wrap: wrap;
}
.drawer-pending-toggle {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
  white-space: nowrap;
}
.drawer-progress,
.drawer-footer {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.drawer-footer {
  width: 100%;
  justify-content: space-between;
}
.drawer-progress {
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

.issue-card {
  display: grid;
  gap: var(--space-2);
  min-width: 0;
  padding: var(--space-4) 0;
  border-bottom: 1px solid var(--color-border-subtle);
  overflow-wrap: anywhere;
}
.issue-card-head,
.issue-card-title {
  display: flex;
  align-items: baseline;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.issue-card-head {
  justify-content: space-between;
}
.issue-card-title h3 {
  margin: 0;
  font-size: var(--font-size-title-sm);
  font-weight: var(--font-weight-semibold);
}
.is-focused .issue-card-title h3 {
  color: var(--color-accent);
}
.sev-badge {
  display: inline-block;
  color: var(--color-text-secondary);
  font-family: var(--type-family-code);
  font-size: var(--font-size-micro);
  font-weight: var(--font-weight-bold);
  white-space: nowrap;
}
.sev-p0 {
  color: var(--status-danger-700);
}
.sev-p1 {
  color: var(--color-warning);
}
.issue-meta,
.meta-part,
.issue-location-group {
  display: inline-flex;
  align-items: baseline;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.issue-meta {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.meta-part + .meta-part::before {
  content: '·';
  color: var(--color-text-tertiary);
}
.issue-location {
  color: var(--color-text-primary);
  font-family: var(--type-family-code);
}
.loc-copy-btn,
.note-toggle {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.issue-fields {
  display: grid;
  gap: var(--space-1);
  margin: 0;
}
.issue-field-row {
  display: grid;
  grid-template-columns: 52px minmax(0, 1fr);
  align-items: baseline;
  gap: var(--space-2);
}
.issue-field-row dt {
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
}
.issue-field-row dd {
  margin: 0;
  white-space: pre-wrap;
}
.issue-field-row.is-suggestion {
  margin-left: calc(-1 * var(--space-2) - 2px);
  border-left: 2px solid var(--color-accent-soft-hover);
  padding-left: var(--space-2);
  margin-top: var(--space-1);
}
.issue-field-row.is-suggestion dt {
  color: var(--color-text-primary);
  font-weight: var(--font-weight-medium);
}
.analysis-toggle {
  font-size: var(--font-size-label);
}
.analysis-fields {
  margin-top: var(--space-1);
}
.issue-decision {
  display: grid;
  gap: var(--space-2);
}
.issue-decision-bar,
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
.issue-decision-bar {
  justify-content: space-between;
  margin-top: var(--space-1);
}
.decision-button,
.reason-chip {
  padding: var(--space-1) var(--space-2);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-sm);
  background: transparent;
  color: var(--color-text-primary);
  font: inherit;
  font-size: var(--font-size-label);
  cursor: pointer;
}
.decision-button:disabled {
  color: var(--color-text-tertiary);
  cursor: default;
}
.decision-button[data-action='ADOPTED']:not(:disabled):hover,
.decision-button[data-action='ADOPTED'][aria-pressed='true'] {
  color: var(--color-success);
  background: var(--color-success-soft);
}
.decision-button[data-action='REJECTED']:not(:disabled):hover,
.decision-button[data-action='REJECTED'][aria-pressed='true'] {
  color: var(--color-warning);
  background: var(--color-warning-soft);
}
.decision-button[data-action='FALSE_POSITIVE']:not(:disabled):hover,
.decision-button[data-action='FALSE_POSITIVE'][aria-pressed='true'] {
  color: var(--color-danger);
  background: var(--color-danger-soft);
}
.reason-picker {
  display: grid;
  gap: var(--space-2);
  padding-left: var(--space-2);
  border-left: 2px solid var(--color-border-subtle);
}
.reason-picker-label,
.reason-chip {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.reason-chips {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-1);
}
.reason-chip:hover,
.reason-chip[aria-pressed='true'] {
  border-color: var(--color-accent);
  color: var(--color-accent);
}
.reason-picker .n-input,
.missed-form .n-input {
  flex: 1;
  min-width: 120px;
}
.missed-form .n-select {
  width: 72px;
}
.missed-form-actions {
  text-align: right;
}
.other-issues-toggle {
  margin-top: var(--space-2);
}
.carried-head {
  margin-top: var(--space-3);
}
.carried-head h3 {
  font-size: var(--font-size-label);
}
.judged-summary {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
  padding-block: var(--space-2);
  font-size: var(--font-size-label);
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

@media (max-width: 950px) {
  .ledger {
    padding-inline: var(--space-4);
  }
  th,
  td {
    padding: var(--space-2);
  }
  .time-column {
    width: 88px;
  }
  .author-column {
    width: 76px;
  }
  .round-column {
    width: 56px;
  }
  .summary-column {
    width: 108px;
  }
  .status-column {
    width: 136px;
  }
  .progress-detail {
    display: none;
  }
  .charts {
    grid-template-columns: minmax(0, 1fr);
  }
  .analysis-section + .analysis-section {
    padding-left: 0;
    border-left: 0;
    border-top: 1px solid var(--color-border-subtle);
  }
  .analysis-section:first-child {
    padding-right: 0;
  }
}
@media (max-width: 650px) {
  .ledger {
    padding-inline: var(--space-3);
  }
  .ledger-header {
    flex-wrap: wrap;
    align-items: center;
    column-gap: var(--space-2);
    row-gap: 0;
    padding-top: var(--space-2);
  }
  .ledger-header .review-tabs {
    order: 1;
    width: 100%;
  }
  .filter-strip {
    gap: var(--space-2);
  }
  .view-toggle:first-child {
    padding-left: 0;
    border-left: 0;
  }
  .search-input {
    flex: 1;
    min-width: 144px;
    margin-left: 0;
  }
  .analytics-metrics {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }
  .analytics-metrics > div:nth-child(odd) {
    padding-left: 0;
    border-left: 0;
  }
  .analytics-metrics > div:nth-child(n+3) {
    border-top: 1px solid var(--color-border-subtle);
  }
  .review-modal-body {
    padding-inline: var(--space-3);
  }
  .review-modal :deep(.n-card-header),
  .review-modal :deep(.n-card__footer) {
    padding-inline: var(--space-3);
  }
  .round-summary {
    max-width: 210px;
  }
}
</style>
