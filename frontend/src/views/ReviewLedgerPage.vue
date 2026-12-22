<script setup lang="ts">
import { computed, reactive, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { NButton, NDrawer, NDrawerContent, NInput, NPagination, NSelect, useMessage } from 'naive-ui'
import { ledger, type Stats, type Issue, type Run, type Detail } from '@/api/reviews'

const router = useRouter()
const route = useRoute()
const message = useMessage()
const filters = reactive({ team_id: '', review_type: '', env_code: '', days: 30 })
const query = reactive({ status: '', category: '', topic_id: '', item_kind: 'FINDING' })
const topicName = ref('')
const page = ref(1)
const total = ref(0)
const tab = ref('runs')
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
  PENDING: '待裁决',
  AUTO_FIXED: '自动追踪已修',
  ADOPTED: '采纳',
  REJECTED: '不采纳',
  FALSE_POSITIVE: '误报',
}
const kinds: Record<string, string> = { FINDING: '确认缺陷', OPEN_QUESTION: '待确认项', HUMAN_MISSED: '人工漏检' }
const occurrences: Record<string, string> = { NEW: '新增', PERSISTED: '延续', AUTO_RESOLVED: '自动闭环' }
const choices = (values: Record<string, string>) =>
  Object.entries(values).map(([value, label]) => ({ value, label }))
const pct = (n: number | null) => (n == null ? '—' : +(n * 100).toFixed(1) + '%')
const dates = [7, 30, 90, 0].map((value) => ({ value, label: value ? '近' + value + '天' : '全部时间' }))
const draft = reactive({ title: '', location: '', severity: 'P1', mechanism_text: '', suggestion_text: '' })
const series = ['effective_rate', 'false_rate'] as const
const points = computed(() => {
  const rows = stats.value?.weekly ?? []
  return rows.map((r, i) => ({ ...r, x: rows.length === 1 ? 200 : 40 + (348 * i) / (rows.length - 1) }))
})
let version = 0
async function refresh() {
  const n = ++version
  loading.value = true
  error.value = ''
  try {
    const params = { ...filters, page: page.value }
    const [data, list] = await Promise.all([
      ledger.stats({ ...filters }),
      tab.value === 'runs' ? ledger.runs(params) : ledger.issues({ ...params, ...query }),
    ])
    if (n !== version) return
    stats.value = data
    total.value = list.total
    if (tab.value === 'runs') runs.value = list.items as Run[]
    else issues.value = list.items as Issue[]
  } catch {
    if (n === version) error.value = '无法加载评审，请检查团队权限或重试。'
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
  tab.value = 'issues'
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
    <header class="row">
      <h1>评审台账与采纳率</h1>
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
      <NInput v-model:value="filters.env_code" clearable placeholder="环境编号" />
      <NSelect v-model:value="filters.days" aria-label="时间范围" :options="dates" />
      <NButton :disabled="!stats || loading || !!error" @click="stats && exportStats(stats)">导出统计</NButton>
    </header>
    <div v-if="error" role="alert">{{ error }} <NButton @click="refresh">重试</NButton></div>
    <template v-else-if="stats">
      <div class="cards">
        <section>
          累计评审<strong>{{ stats.runs }} 次</strong>{{ stats.topics }} 个主题
        </section>
        <section>
          独立缺陷<strong>{{ stats.all_total }} 条</strong>待裁决 {{ stats.pending }}
        </section>
        <section>
          有效采纳率<strong class="accent">{{ pct(stats.effective_rate) }}</strong
          >全量采纳率 {{ pct(stats.all_rate) }}
        </section>
        <section>
          误报率<strong>{{ pct(stats.false_rate) }}</strong
          >复核覆盖率 {{ pct(stats.coverage) }}
        </section>
      </div>
      <p>
        采纳含自动追踪已修 · 待确认项已闭环 {{ stats.closed }} / {{ stats.questions }}（{{
          pct(stats.question_rate)
        }}） · 人工漏检 {{ stats.missed }} 条
      </p>
      <div class="charts">
        <section>
          <b>每周趋势</b>　<span class="accent">● 采纳率</span>　<span class="danger">● 误报率</span>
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
          <p v-if="!points.some((p) => p.decided_total)">暂无已裁决缺陷</p>
        </section>
        <section class="scroll">
          <b>按类别拆解</b>
          <table>
            <thead>
              <tr>
                <th>类别</th>
                <th>缺陷</th>
                <th>待裁决</th>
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
          <p v-if="!stats.categories.length">暂无缺陷</p>
        </section>
      </div>
      <section>
        <div class="row">
          <NButton :type="tab === 'runs' ? 'primary' : 'default'" @click="tab = 'runs'">每次评审记录</NButton>
          <NButton :type="tab === 'issues' ? 'primary' : 'default'" @click="tab = 'issues'">去重问题台账</NButton>
          <template v-if="tab === 'issues'">
            <NSelect v-model:value="query.item_kind" :options="choices(kinds)" />
            <NSelect v-model:value="query.status" :options="choices({ '': '全部状态', ...statuses })" />
            <NInput v-model:value="query.category" clearable placeholder="类别全名" />
            <NButton v-if="query.topic_id" @click="query.topic_id = ''">{{ topicName }} ×</NButton>
          </template>
        </div>
        <div class="scroll">
          <table v-if="tab === 'runs'">
            <thead>
              <tr>
                <th>时间</th>
                <th>团队 / 类型</th>
                <th>主题</th>
                <th>轮次</th>
                <th>新增 / 延续 / 自动闭环</th>
                <th>采纳 / 误报 / 待定</th>
                <th>操作</th>
              </tr>
            </thead>
            <tbody>
              <tr v-for="r in runs" :key="r.id">
                <td>{{ r.created_at.slice(0, 16).replace('T', ' ') }}</td>
                <td>{{ stats.teams[r.team_id] }} · {{ r.review_type === 'CODE' ? '代码' : '设计' }}</td>
                <td>
                  <NButton
                    text
                    @click="showTopic(r)"
                    >{{ r.title }}</NButton
                  >
                </td>
                <td>#{{ r.round_no }}</td>
                <td>{{ r.new_issue_count }} / {{ r.persisted_issue_count }} / {{ r.resolved_issue_count }}</td>
                <td>{{ r.adopted_total }} / {{ r.false_positive_total }} / {{ r.pending }}</td>
                <td><NButton text type="primary" @click="open(r.id)">详情</NButton></td>
              </tr>
            </tbody>
          </table>
          <table v-else>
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
                <td>{{ i.severity }} · {{ i.title }}</td>
                <td>{{ i.category }}</td>
                <td>{{ i.seen_rounds }}</td>
                <td>{{ statuses[i.status] }}</td>
                <td>
                  <NButton text type="primary" @click="open(i.last_seen_run_id, i.item_kind)">查看与裁决</NButton>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <p v-if="!total">{{ loading ? '加载中…' : '当前范围暂无记录' }}</p>
        <NPagination v-if="total > 20" v-model:page="page" :item-count="total" :page-size="20" />
      </section>
    </template>
    <p v-else>正在加载评审…</p>
    <NDrawer :show="!!runId" width="min(680px,100vw)" @update:show="(v) => !v && open('')">
      <NDrawerContent title="评审详情" closable>
        <template v-if="detail">
          <div class="row">
            <b>{{ stats?.teams[detail.team_id] }} · {{ detail.title }}</b>
            <NSelect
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
          <p>{{ detail.summary }}</p>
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
              <NInput v-model:value="draft.location" placeholder="文件位置或条款号" :maxlength="255" /><NSelect
                v-model:value="draft.severity"
                :options="choices({ P0: 'P0', P1: 'P1', P2: 'P2' })"
              />
            </div>
            <NInput v-model:value="draft.mechanism_text" placeholder="问题依据" />
            <NInput v-model:value="draft.suggestion_text" placeholder="修复建议" />
            <NButton :disabled="busy || !draft.title.trim() || !draft.location.trim()" @click="save()"
              >提交漏检</NButton
            >
          </article>
          <p v-if="!detail.items.some((i) => i.item_kind === kind)">本轮暂无{{ kinds[kind] }}</p>
          <article v-for="i in detail.items.filter((i) => i.item_kind === kind)" :key="i.id">
            <div class="row">
              <b>{{ i.severity }} · {{ i.title }}</b
              ><span :class="{ accent: i.status === 'AUTO_FIXED' }">{{ statuses[i.status] }}</span>
            </div>
            <small
              >{{ i.category }} · {{ i.location }} · {{ occurrences[i.status_in_run] }} · 共
              {{ i.seen_rounds }} 轮</small
            >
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
                ><b>{{ label }}</b
                >　{{ text }}</template
              >
            </div>
            <NInput v-model:value="notes[i.id]" :maxlength="300" placeholder="裁决备注（选填）" />
            <div class="row">
              <NButton
                v-for="s in ['ADOPTED', 'REJECTED', 'FALSE_POSITIVE']"
                :key="s"
                :disabled="busy"
                :type="s === i.status ? 'primary' : 'default'"
                @click="save(i, s)"
                >{{ statuses[s] }}</NButton
              >
            </div>
          </article>
        </template>
        <p v-else>加载中…</p>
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
.row .n-select,
.row .n-input {
  width: 132px;
}
h1 {
  font-size: var(--font-size-heading);
  margin: 0 auto 0 0;
}
.cards,
.charts {
  display: grid;
  grid-template-columns: repeat(4, minmax(0, 1fr));
  gap: var(--space-3);
  margin: var(--space-4) 0;
}
.charts {
  grid-template-columns: repeat(2, minmax(0, 1fr));
}
section,
article {
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-lg);
  padding: var(--space-4);
  background: var(--color-bg-surface);
}
article {
  display: grid;
  gap: var(--space-2);
  margin-top: var(--space-3);
  overflow-wrap: anywhere;
}
article .row .n-input {
  flex: 1;
}
.cards section,
small,
p,
th {
  color: var(--color-text-secondary);
}
strong {
  display: block;
  color: var(--color-text-primary);
  font-size: var(--font-size-display-sm);
  margin: var(--space-1) 0;
  font-variant-numeric: tabular-nums;
}
.accent {
  color: var(--color-accent);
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
.charts section {
  max-height: 230px;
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
  .cards {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }
  .charts {
    grid-template-columns: 1fr;
  }
  .ledger {
    padding: var(--space-3);
  }
}
</style>
