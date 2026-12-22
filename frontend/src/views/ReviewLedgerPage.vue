<script setup lang="ts">
import { computed, reactive, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { NButton, NDrawer, NDrawerContent, NInput, NPagination, NSelect, useMessage } from 'naive-ui'
import { ledger, type Stats, type Issue, type Run, type Detail } from '@/api/reviews'

const router = useRouter()
const route = useRoute()
const message = useMessage()
const filters = reactive({ team_id: '', review_type: '', days: 30 })
const query = reactive({ status: 'PENDING', category: '', topic_id: '', item_kind: 'FINDING' })
const topicName = ref('')
const page = ref(1)
const total = ref(0)
const tab = ref<'runs' | 'issues' | 'analytics'>('runs')
const stats = ref<Stats>()
const runs = ref<Run[]>([])
const issues = ref<Issue[]>([])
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
const kinds: Record<string, string> = { FINDING: '确认缺陷', OPEN_QUESTION: '待确认项', HUMAN_MISSED: '人工漏检' }
const occurrences: Record<string, string> = { NEW: '新增', PERSISTED: '延续', AUTO_RESOLVED: '自动闭环' }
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

function runIssueSummary(r: Run): string {
  const active = r.new_issue_count + r.persisted_issue_count
  if (!active && r.resolved_issue_count) return `已自动闭环 ${r.resolved_issue_count} 条`
  if (!active) return '无问题'
  const parts: string[] = []
  if (r.new_issue_count) parts.push(`新 ${r.new_issue_count}`)
  if (r.persisted_issue_count) parts.push(`延续 ${r.persisted_issue_count}`)
  if (r.resolved_issue_count) parts.push(`闭环 ${r.resolved_issue_count}`)
  return `共 ${active} 条（${parts.join('，')}）`
}

let version = 0
async function refresh() {
  const n = ++version
  loading.value = true
  error.value = ''
  try {
    const params = { ...filters, page: page.value }
    if (tab.value === 'analytics') {
      const data = await ledger.stats({ ...filters })
      if (n !== version) return
      stats.value = data
    } else {
      const [data, list] = await Promise.all([
        ledger.stats({ ...filters }),
        tab.value === 'runs' ? ledger.runs(params) : ledger.issues({ ...params, ...query }),
      ])
      if (n !== version) return
      stats.value = data
      total.value = list.total
      if (tab.value === 'runs') runs.value = list.items as Run[]
      else issues.value = list.items as Issue[]
    }
  } catch {
    if (n === version) error.value = '无法加载评审数据，请检查团队权限或重试。'
  } finally {
    if (n === version) loading.value = false
  }
}

watch(filters, () => {
  query.topic_id = ''
  topicName.value = ''
})
watch(
  [filters, tab, query],
  () => {
    page.value = 1
    void refresh()
  },
  { immediate: true },
)
watch(page, refresh)

function switchTab(next: 'runs' | 'issues' | 'analytics') {
  if (next === 'issues' && tab.value !== 'issues' && !query.topic_id) {
    query.item_kind = 'FINDING'
    query.status = stats.value?.pending ? 'PENDING' : ''
  }
  tab.value = next
}

const runId = computed(() => (typeof route.query.run === 'string' ? route.query.run : ''))
function open(id: string, section = 'FINDING') {
  kind.value = section
  void router.replace({ path: '/reviews', query: id ? { run: id } : {} })
}
let request = 0
async function loadDetail() {
  const n = ++request
  if (!runId.value) return
  try {
    const data = await ledger.detail(runId.value)
    if (n !== request) return
    detail.value = data
    notes.value = Object.fromEntries(data.items.map((i) => [i.id, i.decision_note ?? '']))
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
    Object.assign(draft, { title: '', location: '', severity: 'P1', mechanism_text: '', suggestion_text: '' })
    void loadDetail()
  },
  { immediate: true },
)

async function save(item?: Issue, status = '') {
  if (!detail.value || busy.value) return
  busy.value = true
  try {
    if (item) await ledger.decide(item.id, status, notes.value[item.id])
    else {
      await ledger.missed(detail.value.id, { ...draft })
      Object.assign(draft, { title: '', location: '', mechanism_text: '', suggestion_text: '' })
    }
    message.success(item ? '裁决已记录' : '已补充漏检')
    await Promise.all([loadDetail(), refresh()])
  } catch {
    message.error('保存失败，请检查输入和团队权限')
  } finally {
    busy.value = false
  }
}

function showTopic(run: Run) {
  topicName.value = run.title
  query.topic_id = run.topic_id
  query.item_kind = 'FINDING'
  query.status = ''
  tab.value = 'issues'
}

function clearTopic() {
  query.topic_id = ''
  topicName.value = ''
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
          <div v-if="tab === 'issues'" class="row subfilters">
            <NSelect v-model:value="query.status" size="small" :options="choices({ '': '全部状态', ...statuses })" />
            <NSelect v-model:value="query.item_kind" size="small" :options="choices(kinds)" />
            <NSelect v-model:value="query.category" size="small" :options="categoryOptions" />
            <NButton v-if="query.topic_id" size="small" @click="clearTopic">{{ topicName }} ×</NButton>
          </div>
        </div>

        <template v-if="tab === 'runs'">
          <div class="scroll">
            <table>
              <thead>
                <tr>
                  <th>时间</th>
                  <th>团队 / 类型</th>
                  <th>评审主题</th>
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
                    <NButton text @click="showTopic(r)">{{ r.title }}</NButton>
                  </td>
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
          <NPagination v-if="total > 20" v-model:page="page" :item-count="total" :page-size="20" class="pager" />
        </template>

        <template v-else-if="tab === 'issues'">
          <div class="scroll">
            <table>
              <thead>
                <tr>
                  <th>团队 / 主题</th>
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
                  <td class="issue-title">{{ i.severity }} · {{ i.title }}</td>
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
                    <NButton text type="primary" @click="open(i.last_seen_run_id, i.item_kind)">
                      {{ i.status === 'PENDING' ? '去处理' : '查看' }}
                    </NButton>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p v-if="!total" class="empty">{{ loading ? '加载中…' : '当前筛选条件下暂无问题' }}</p>
          <NPagination v-if="total > 20" v-model:page="page" :item-count="total" :page-size="20" class="pager" />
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
        </template>
      </section>
    </template>

    <p v-else class="empty">正在加载评审…</p>

    <NDrawer :show="!!runId" width="min(680px,100vw)" @update:show="(v) => !v && open('')">
      <NDrawerContent title="评审详情" closable>
        <template v-if="detail">
          <div class="row drawer-head">
            <b>{{ stats?.teams[detail.team_id] }} · {{ detail.title }}</b>
            <NSelect
              size="small"
              :value="detail.id"
              :options="detail.history.map((r) => ({ value: r.id, label: '第 ' + r.round_no + ' 轮' }))"
              @update:value="(id) => open(id, kind)"
            />
            <RouterLink
              v-if="detail.team_note_id"
              :to="{
                path: '/notes',
                query: { view: 'knowledge', knowledge: detail.team_note_id, teamId: detail.team_id },
              }"
              >完整报告 ↗</RouterLink
            >
          </div>
          <p class="summary-text">{{ detail.summary }}</p>
          <div class="row">
            <NButton
              v-for="(label, key) in kinds"
              :key="key"
              :type="key === kind ? 'primary' : 'default'"
              size="small"
              @click="kind = key"
              >{{ label }} {{ detail.items.filter((i) => i.item_kind === key).length }}</NButton
            >
          </div>
          <article v-if="kind === 'HUMAN_MISSED'">
            <b>补充漏检</b>
            <NInput v-model:value="draft.title" placeholder="问题标题" :maxlength="200" />
            <div class="row">
              <NInput v-model:value="draft.location" placeholder="文件位置或条款号" :maxlength="255" />
              <NSelect v-model:value="draft.severity" :options="choices({ P0: 'P0', P1: 'P1', P2: 'P2' })" />
            </div>
            <NInput v-model:value="draft.mechanism_text" placeholder="问题依据" />
            <NInput v-model:value="draft.suggestion_text" placeholder="修复建议" />
            <NButton type="primary" :disabled="busy || !draft.title.trim() || !draft.location.trim()" @click="save()"
              >提交漏检</NButton
            >
          </article>
          <p v-if="!detail.items.some((i) => i.item_kind === kind)" class="empty">本轮暂无{{ kinds[kind] }}</p>
          <article v-for="i in detail.items.filter((i) => i.item_kind === kind)" :key="i.id">
            <div class="row item-head">
              <b>{{ i.severity }} · {{ i.title }}</b>
              <span
                class="pill"
                :class="{
                  'pill-ok': i.status === 'ADOPTED' || i.status === 'AUTO_FIXED',
                  'pill-danger': i.status === 'FALSE_POSITIVE',
                  'pill-warn': i.status === 'PENDING',
                }"
                >{{ statuses[i.status] }}</span
              >
            </div>
            <small>{{ i.category }} · {{ i.location }} · {{ occurrences[i.status_in_run] }} · 共 {{ i.seen_rounds }} 轮</small>
            <div
              v-for="(text, label) in {
                触发: i.trigger_text,
                依据: i.mechanism_text,
                后果: i.impact_text,
                建议: i.suggestion_text,
              }"
              :key="label"
            >
              <template v-if="text"
                ><b>{{ label }}</b>　{{ text }}</template
              >
            </div>
            <NInput v-model:value="notes[i.id]" size="small" :maxlength="300" placeholder="裁决备注（选填）" />
            <div class="row">
              <NButton
                v-for="s in ['ADOPTED', 'REJECTED', 'FALSE_POSITIVE']"
                :key="s"
                size="small"
                :disabled="busy"
                :type="s === i.status ? 'primary' : 'default'"
                @click="save(i, s)"
                >{{ actionLabels[s] }}</NButton
              >
            </div>
          </article>
        </template>
        <p v-else class="empty">加载中…</p>
      </NDrawerContent>
    </NDrawer>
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
.drawer-head .n-select {
  width: 112px;
}
.item-head {
  justify-content: space-between;
}
.summary-text {
  margin: var(--space-2) 0 var(--space-3);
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
.pager {
  margin-top: var(--space-3);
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
</style>
