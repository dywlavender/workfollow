<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, reactive, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { isAxiosError } from 'axios'
import { IconChevronRight, IconRefresh, IconSearch, IconTrash } from '@tabler/icons-vue'
import { NAlert, NButton, NFormItem, NInput, NModal, NPagination, NSelect, NSwitch, useDialog, useMessage } from 'naive-ui'
import {
  sqlValidation,
  type ResultStatus,
  type ScanPlan,
  type ScanProject,
  type ScanRepository,
  type ScanResult,
  type ScanRun,
  type ScanStatus,
  type ScanWorkspace,
  type SqlType,
} from '@/api/sqlValidation'
import { useWorkspaceStore } from '@/stores/workspace'

const workspace = useWorkspaceStore()
const route = useRoute()
const router = useRouter()
const message = useMessage()
const confirmDialog = useDialog()

const teamOptions = computed(() => workspace.teams.filter((team) => team.status === 'ACTIVE')
  .map((team) => ({ label: team.name, value: team.id })))
const teamId = computed(() => {
  const requested = typeof route.query.teamId === 'string' ? route.query.teamId : workspace.currentTeamId
  return requested && teamOptions.value.some(({ value }) => value === requested)
    ? requested
    : typeof route.query.teamId === 'string' ? '' : teamOptions.value[0]?.value ?? ''
})
const routeRun = computed(() => typeof route.query.run === 'string' ? route.query.run : '')

const config = ref<ScanWorkspace>()
const tab = ref<'runs' | 'results' | 'plans'>('runs')
const tabs = [{ key: 'runs', label: '扫描任务' }, { key: 'results', label: '校验结果' }, { key: 'plans', label: '定时计划' }] as const
const runs = ref<ScanRun[]>([])
const plans = ref<ScanPlan[]>([])
const runPage = ref(1)
const runTotal = ref(0)
const selectedRun = ref<ScanRun>()
const resultItems = ref<ScanResult[]>([])
const resultPage = ref(1)
const resultTotal = ref(0)
const resultStatus = ref<ResultStatus | null>(null)
const resultSqlType = ref<SqlType | null>(null)
const resultKeywordInput = ref('')
const resultKeyword = ref('')
const expandedResult = ref<number>()
const showRawXmlFor = ref<Record<number, boolean>>({})
const loading = ref(false)
const loadingRun = ref(false)
const loadingResults = ref(false)
const cancellingRunId = ref<string | null>(null)
const error = ref('')
const resultError = ref('')
const pageSize = 20
const resultSize = 30

const statusLabels: Record<ScanStatus, string> = {
  QUEUED: '排队中', STARTING: '正在启动', PENDING: '等待扫描', RUNNING: '扫描中',
  DONE: '已完成', FAILED: '扫描失败', CANCELLED: '已取消',
}
const resultLabels: Record<ResultStatus, string> = { PASS: '通过', FAIL: '失败', SKIP: '跳过', ERROR: '异常' }
const sqlTypeOptions: { value: SqlType; label: string }[] = [
  { value: 'SELECT', label: 'SELECT' },
  { value: 'INSERT', label: 'INSERT' },
  { value: 'UPDATE', label: 'UPDATE' },
  { value: 'DELETE', label: 'DELETE' },
  { value: 'UNKNOWN', label: 'UNKNOWN' },
]
const countItems: { key: 'total' | 'pass' | 'fail' | 'skip' | 'error'; label: string; filter: ResultStatus | null }[] = [
  { key: 'total', label: '全部', filter: null },
  { key: 'fail', label: '失败', filter: 'FAIL' },
  { key: 'error', label: '异常', filter: 'ERROR' },
  { key: 'pass', label: '通过', filter: 'PASS' },
  { key: 'skip', label: '跳过', filter: 'SKIP' },
]

const isActive = (run: ScanRun) => ['QUEUED', 'STARTING', 'PENDING', 'RUNNING'].includes(run.status)
const dateLabel = (time: string | null) => time ? new Intl.DateTimeFormat('zh-CN', {
  month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit', timeZone: config.value?.timezone,
}).format(new Date(time)) : '—'
const errorText = (cause: unknown) => {
  const detail: unknown = isAxiosError(cause) ? cause.response?.data?.detail : null
  return typeof detail === 'string' ? detail : '请求失败，请稍后重试'
}

const runPickerOptions = computed(() => {
  const list = [...runs.value]
  if (selectedRun.value && !list.some((item) => item.id === selectedRun.value?.id)) {
    list.unshift(selectedRun.value)
  }
  return list.map((run) => ({
    value: run.id,
    label: `${run.projectName} · ${run.branch}（${statusLabels[run.status]}，${dateLabel(run.createdAt)}）`,
  }))
})

let teamRequest = 0
let runRequest = 0
let resultRequest = 0
let keywordTimer: ReturnType<typeof setTimeout> | undefined

watch(resultKeywordInput, (value) => {
  clearTimeout(keywordTimer)
  const trimmed = value.trim()
  if (trimmed === resultKeyword.value) return
  keywordTimer = setTimeout(() => {
    resultKeyword.value = trimmed
    resultPage.value = 1
    void loadResults()
  }, 240)
})

async function loadTeam() {
  const team = teamId.value
  const request = ++teamRequest
  if (!team) return
  loading.value = true
  error.value = ''
  try {
    const [settings, runList, planList] = await Promise.all([
      sqlValidation.workspace(team), sqlValidation.runs(team, runPage.value, pageSize), sqlValidation.plans(team),
    ])
    if (request !== teamRequest) return
    config.value = settings
    runs.value = runList.items
    runTotal.value = runList.total
    plans.value = planList
    if (tab.value === 'results' && !selectedRun.value && !routeRun.value && runList.items[0]) {
      await openRun(runList.items[0])
    }
  } catch (cause) {
    if (request === teamRequest) error.value = errorText(cause)
  } finally {
    if (request === teamRequest) loading.value = false
  }
}

async function loadRuns(page = runPage.value) {
  const team = teamId.value
  if (!team) return
  const data = await sqlValidation.runs(team, page, pageSize)
  if (team !== teamId.value || page !== runPage.value) return
  runs.value = data.items
  runTotal.value = data.total
}

async function changeRunPage(page: number) {
  runPage.value = page
  try {
    await loadRuns(page)
  } catch (cause) {
    message.error(errorText(cause))
  }
}

async function loadResults() {
  const run = selectedRun.value
  const request = ++resultRequest
  if (!run?.hasResults) return
  loadingResults.value = true
  resultError.value = ''
  expandedResult.value = undefined
  try {
    const data = await sqlValidation.results(run.id, {
      page: resultPage.value,
      size: resultSize,
      status: resultStatus.value,
      keyword: resultKeyword.value || null,
      sqlType: resultSqlType.value,
    })
    if (request !== resultRequest) return
    resultItems.value = data.items
    resultTotal.value = data.total
  } catch (cause) {
    if (request === resultRequest) resultError.value = errorText(cause)
  } finally {
    if (request === resultRequest) loadingResults.value = false
  }
}

async function loadSelected() {
  const request = ++runRequest
  ++resultRequest
  selectedRun.value = undefined
  resultItems.value = []
  resultTotal.value = 0
  resultStatus.value = null
  resultSqlType.value = null
  resultKeywordInput.value = ''
  resultKeyword.value = ''
  resultPage.value = 1
  resultError.value = ''
  expandedResult.value = undefined
  showRawXmlFor.value = {}
  loadingResults.value = false
  loadingRun.value = false
  if (!routeRun.value || !teamId.value) return
  tab.value = 'results'
  loadingRun.value = true
  try {
    const data = await sqlValidation.run(routeRun.value)
    if (request !== runRequest) return
    if (data.teamId !== teamId.value) {
      resultError.value = '这条扫描记录不属于当前团队'
      return
    }
    selectedRun.value = data
    if (data.status === 'DONE') {
      if (data.counts.fail > 0) resultStatus.value = 'FAIL'
      else if (data.counts.error > 0) resultStatus.value = 'ERROR'
    }
    await loadResults()
  } catch (cause) {
    if (request === runRequest) resultError.value = errorText(cause)
  } finally {
    if (request === runRequest) loadingRun.value = false
  }
}

watch(teamId, () => {
  config.value = undefined
  runs.value = []
  plans.value = []
  runPage.value = 1
  runTotal.value = 0
  loading.value = false
  error.value = ''
  tab.value = routeRun.value ? 'results' : 'runs'
  void loadTeam()
}, { immediate: true })
watch([teamId, routeRun], loadSelected, { immediate: true })

function switchTeam(id: string) {
  void router.replace({ path: '/sql-validation', query: { teamId: id } })
}

function selectTab(next: 'runs' | 'results' | 'plans') {
  tab.value = next
  if (next === 'results' && !selectedRun.value && runs.value[0]) {
    void openRun(runs.value[0])
  }
}

async function openRun(run: ScanRun) {
  tab.value = 'results'
  if (routeRun.value === run.id) await loadSelected()
  else await router.replace({ path: '/sql-validation', query: { teamId: run.teamId, run: run.id } })
}

async function selectRunById(runId: string) {
  const existing = runs.value.find((item) => item.id === runId)
  if (existing) {
    await openRun(existing)
    return
  }
  if (teamId.value) {
    await router.replace({ path: '/sql-validation', query: { teamId: teamId.value, run: runId } })
  }
}

function filterByStatus(status: ResultStatus | null) {
  if (!selectedRun.value?.hasResults) return
  resultStatus.value = status
  resultPage.value = 1
  void loadResults()
}

async function cancelActiveRun(run: ScanRun) {
  if (cancellingRunId.value) return
  cancellingRunId.value = run.id
  try {
    const updated = await sqlValidation.cancelRun(run.id)
    message.success('已取消扫描任务')
    if (selectedRun.value?.id === run.id) {
      selectedRun.value = updated
    }
    await loadRuns()
  } catch (cause) {
    message.error(errorText(cause))
  } finally {
    cancellingRunId.value = null
  }
}

let timer: ReturnType<typeof setInterval> | undefined
let polling = false
onMounted(() => {
  timer = setInterval(async () => {
    const current = selectedRun.value
    if (polling || loading.value || (!runs.value.some(isActive) && !(current && isActive(current)))) return
    polling = true
    try {
      await loadRuns()
      if (current && isActive(current)) {
        const fresh = await sqlValidation.run(current.id)
        if (selectedRun.value?.id === current.id && fresh.teamId === teamId.value) {
          const prevTotal = current.counts.total
          selectedRun.value = fresh
          if (fresh.hasResults && (!current.hasResults || !isActive(fresh) || fresh.counts.total !== prevTotal)) {
            await loadResults()
          }
        }
      }
    } catch {
      // Keep the last successful result available while reconnecting.
    } finally {
      polling = false
    }
  }, 3500)
})
onBeforeUnmount(() => {
  clearInterval(timer)
  clearTimeout(keywordTimer)
})

const dialog = ref<'repository' | 'scan' | 'plan' | null>(null)
const saving = ref(false)
const repositories = ref<ScanRepository[]>([])
const repositoryId = ref<number | null>(null)
const editingPlan = ref<string>()
const form = reactive({ projectId: '', branch: '', dailyTime: '08:30', recipientIds: [] as string[], enabled: true })
const projectOptions = computed(() => config.value?.projects.map(({ id, name }) => ({ label: name, value: id })) ?? [])
const recipientOptions = computed(() => config.value?.members.map(({ id, name }) => ({ label: name, value: id })) ?? [])
const repositoryOptions = computed(() => repositories.value.map(({ id, name }) => ({ label: name, value: id })))
const available = computed(() => Boolean(config.value?.configured && projectOptions.value.length))

function chooseProject(id: string) {
  form.projectId = id
  form.branch = config.value?.projects.find((project) => project.id === id)?.defaultBranch ?? ''
}

async function bindRepository() {
  const team = teamId.value
  saving.value = true
  try {
    const sources = await sqlValidation.repositories()
    if (team !== teamId.value) return
    repositories.value = sources.filter((source) => !config.value?.projects.some((project) => project.gitConfigId === source.id))
    repositoryId.value = repositories.value[0]?.id ?? null
    dialog.value = 'repository'
  } catch (cause) {
    message.error(errorText(cause))
  } finally {
    saving.value = false
  }
}

function confirmUnbindProject(project: ScanProject) {
  const team = teamId.value
  if (!team || saving.value) return
  confirmDialog.warning({
    title: '解除仓库绑定',
    content: `确定将「${project.name}」从当前团队解绑吗？该仓库的定时计划和扫描记录会一并移除（已归档的日报笔记不受影响）。`,
    positiveText: '解除绑定',
    negativeText: '取消',
    onPositiveClick: async () => {
      saving.value = true
      try {
        await sqlValidation.unbind(team, project.id)
        message.success('仓库已解绑')
        if (selectedRun.value?.projectId === project.id) {
          selectedRun.value = undefined
          resultItems.value = []
          await router.replace({ path: '/sql-validation', query: { teamId: team } })
        }
        await loadTeam()
        if (dialog.value === 'repository') {
          const sources = await sqlValidation.repositories()
          if (team === teamId.value) {
            repositories.value = sources.filter((source) => !config.value?.projects.some((item) => item.gitConfigId === source.id))
            repositoryId.value = repositories.value[0]?.id ?? null
          }
        }
      } catch (cause) {
        message.error(errorText(cause))
      } finally {
        saving.value = false
      }
    },
  })
}

function openForm(kind: 'scan' | 'plan', plan?: ScanPlan) {
  editingPlan.value = plan?.id
  chooseProject(plan?.projectId ?? config.value?.projects[0]?.id ?? '')
  Object.assign(form, {
    branch: plan?.branch ?? form.branch, dailyTime: plan?.dailyTime ?? '08:30',
    recipientIds: [...(plan?.recipientIds ?? [])], enabled: plan?.enabled ?? true,
  })
  dialog.value = kind
}

async function submit() {
  const kind = dialog.value
  const team = teamId.value
  if (saving.value || !team) return
  saving.value = true
  try {
    let run: ScanRun | undefined
    if (kind === 'repository' && repositoryId.value !== null) {
      await sqlValidation.bind(team, repositoryId.value)
      message.success('仓库已绑定')
    } else if (kind === 'scan') {
      run = await sqlValidation.start(team, form.projectId, form.branch)
      message.success('扫描已加入队列')
    } else if (kind === 'plan') {
      if (editingPlan.value) await sqlValidation.updatePlan(editingPlan.value, { ...form })
      else await sqlValidation.addPlan(team, { ...form })
      message.success('定时计划已保存')
    }
    dialog.value = null
    if (team !== teamId.value) return
    if (run) await openRun(run)
    await loadTeam()
  } catch (cause) {
    message.error(errorText(cause))
  } finally {
    saving.value = false
  }
}

async function planAction(plan: ScanPlan, runNow: boolean) {
  if (saving.value) return
  saving.value = true
  try {
    if (runNow) {
      const run = await sqlValidation.runPlan(plan.id)
      await openRun(run)
      message.success('计划扫描已加入队列')
    } else {
      await sqlValidation.setPlanEnabled(plan.id, !plan.enabled)
    }
    await loadTeam()
  } catch (cause) {
    message.error(errorText(cause))
  } finally {
    saving.value = false
  }
}

function confirmDeletePlan(plan: ScanPlan) {
  if (saving.value) return
  confirmDialog.warning({
    title: '删除定时计划',
    content: `确定删除「${plan.projectName} · ${plan.branch}（每日 ${plan.dailyTime}）」定时计划吗？已生成的历史扫描记录和日报不会删除。`,
    positiveText: '删除计划',
    negativeText: '取消',
    onPositiveClick: async () => {
      saving.value = true
      try {
        await sqlValidation.deletePlan(plan.id)
        message.success('定时计划已删除')
        await loadTeam()
      } catch (cause) {
        message.error(errorText(cause))
      } finally {
        saving.value = false
      }
    },
  })
}

function recipients(plan: ScanPlan): string {
  if (plan.recipientNames?.length) return plan.recipientNames.join('、')
  const names = plan.recipientIds.map((id) => config.value?.members.find((member) => member.id === id)?.name)
  return names.every(Boolean) ? names.join('、') : `${plan.recipientIds.length} 位成员`
}

function formatSqlBlock(item: ScanResult): string {
  return item.filledSql || item.renderedSql || '暂无渲染后的 SQL'
}

function hasDistinctRenderedSql(item: ScanResult): boolean {
  return Boolean(item.renderedSql && item.filledSql && item.renderedSql.trim() !== item.filledSql.trim())
}
</script>

<template>
  <main class="sql-workspace">
    <header class="page-heading">
      <h1>SQL 校验</h1>
      <div class="row">
        <NSelect class="team-picker" :value="teamId || null" :options="teamOptions" placeholder="选择团队" aria-label="团队" @update:value="switchTeam" />
        <NButton quaternary :loading="loading" :disabled="!teamId" aria-label="刷新 SQL 校验" @click="loadTeam">
          <template #icon><IconRefresh :size="17" /></template>
        </NButton>
        <NButton v-if="config?.canBind" :disabled="saving || !config.configured" @click="bindRepository">
          {{ config.projects.length ? '管理仓库' : '绑定仓库' }}
        </NButton>
        <NButton type="primary" :disabled="!available || saving" @click="openForm('scan')">立即扫描</NButton>
      </div>
    </header>

    <nav class="scan-tabs" aria-label="SQL 校验视图">
      <button v-for="item in tabs" :key="item.key" type="button" :aria-pressed="tab === item.key" @click="selectTab(item.key)">
        {{ item.label }}
      </button>
    </nav>

    <NAlert v-if="error" type="error" class="message">{{ error }}</NAlert>
    <NAlert v-else-if="config && !config.configured" type="info" class="message">配置 SQL 校验服务地址（WORKFOLLOW_SQL_VALIDATOR_URL）后即可发起扫描。</NAlert>
    <p v-if="!teamId" class="empty">请选择有访问权限的团队</p>

    <section v-else-if="tab === 'runs'" :aria-busy="loading">
      <div v-if="runs.length" class="table-scroll">
        <table>
          <thead><tr><th>仓库 / 分支</th><th>状态</th><th>通过 / 总数</th><th>失败 / 异常</th><th>发起时间</th><th>操作</th></tr></thead>
          <tbody>
            <tr v-for="run in runs" :key="run.id">
              <td>
                <button type="button" class="text-button record-title" @click="openRun(run)">{{ run.projectName }}</button>
                <small>{{ run.branch }}<template v-if="run.scheduled"> · 定时</template></small>
              </td>
              <td>
                <span class="status" :data-status="run.status">{{ statusLabels[run.status] }}</span>
                <small v-if="run.errorMessage">{{ run.errorMessage }}</small>
                <small v-else-if="isActive(run)">自动刷新进度中…</small>
              </td>
              <td>{{ run.counts.pass }} / {{ run.counts.total }}</td>
              <td :class="{ danger: run.counts.fail + run.counts.error > 0 }">
                {{ run.counts.fail }}<template v-if="run.counts.error"> / {{ run.counts.error }} 异常</template>
              </td>
              <td>{{ dateLabel(run.createdAt) }}</td>
              <td>
                <div class="row">
                  <button type="button" class="text-button" @click="openRun(run)">查看 <IconChevronRight :size="14" /></button>
                  <RouterLink v-if="run.reportPath" class="text-button" :to="run.reportPath">日报</RouterLink>
                  <button
                    v-if="isActive(run)"
                    type="button"
                    class="text-button danger-link"
                    :disabled="cancellingRunId === run.id"
                    @click="cancelActiveRun(run)"
                  >
                    {{ cancellingRunId === run.id ? '取消中…' : '取消' }}
                  </button>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <p v-else class="empty">{{ loading ? '正在读取扫描记录…' : config?.configured && !available ? '当前团队尚未绑定扫描仓库' : '暂无扫描记录' }}</p>
      <NPagination v-if="runTotal > pageSize" class="pagination" :page="runPage" :page-size="pageSize" :item-count="runTotal" @update:page="changeRunPage" />
    </section>

    <section v-else-if="tab === 'results'" :aria-busy="loadingRun || loadingResults">
      <div v-if="runPickerOptions.length" class="section-heading run-switcher-bar">
        <NSelect
          class="run-picker"
          :value="selectedRun?.id ?? null"
          :options="runPickerOptions"
          placeholder="选择一条扫描记录"
          aria-label="选择扫描记录"
          @update:value="selectRunById"
        />
        <div v-if="selectedRun" class="row">
          <RouterLink v-if="selectedRun.reportPath" class="text-button" :to="selectedRun.reportPath">打开知识库日报</RouterLink>
          <NButton
            v-if="isActive(selectedRun)"
            size="small"
            type="error"
            secondary
            :loading="cancellingRunId === selectedRun.id"
            @click="cancelActiveRun(selectedRun)"
          >
            取消扫描
          </NButton>
        </div>
      </div>

      <p v-if="loadingRun && !selectedRun" class="empty">正在读取扫描记录…</p>
      <p v-else-if="!selectedRun && !resultError" class="empty">暂无可查看的扫描记录，请先在「扫描任务」中发起扫描</p>
      <template v-if="selectedRun">
        <div class="section-heading">
          <div class="row">
            <h2>{{ selectedRun.projectName }} <span class="muted">{{ selectedRun.branch }}</span></h2>
            <span class="status" :data-status="selectedRun.status">{{ statusLabels[selectedRun.status] }}</span>
            <span v-if="isActive(selectedRun)" class="muted">进度实时更新中…</span>
          </div>
          <span class="muted">发起于 {{ dateLabel(selectedRun.createdAt) }}</span>
        </div>
        <div v-if="selectedRun.errorMessage" class="run-message" role="status">{{ selectedRun.errorMessage }}</div>
        <div class="metric-strip" role="group" aria-label="按校验结果筛选">
          <button
            v-for="item in countItems"
            :key="item.key"
            type="button"
            class="metric-filter"
            :class="{
              active: resultStatus === item.filter,
              danger: (item.key === 'fail' || item.key === 'error') && selectedRun.counts[item.key] > 0,
            }"
            :disabled="!selectedRun.hasResults"
            :aria-pressed="resultStatus === item.filter"
            @click="filterByStatus(item.filter)"
          >
            <span class="metric-label">{{ item.label }}</span>
            <strong class="metric-value">{{ selectedRun.counts[item.key] }}</strong>
          </button>
        </div>
        <div v-if="selectedRun.scheduled && selectedRun.reportPath" class="muted report-status">
          日报已归档至「团队知识库 → SQL 校验日报」 · 外部通知已入队 {{ selectedRun.externalQueued }} 人
        </div>
        <div v-if="selectedRun.hasResults" class="section-heading results-toolbar">
          <h2>SQL 明细 <span class="muted">（匹配 {{ resultTotal }} 条）</span></h2>
          <div class="row filter-controls">
            <NInput
              v-model:value="resultKeywordInput"
              class="keyword-input"
              clearable
              placeholder="搜索 Mapper 文件、Statement、错误原因"
              aria-label="搜索 SQL 校验结果"
            >
              <template #prefix><IconSearch :size="15" /></template>
            </NInput>
            <NSelect
              class="sql-type-picker"
              placeholder="SQL 类型"
              aria-label="筛选 SQL 类型"
              clearable
              :options="sqlTypeOptions"
              :value="resultSqlType"
              @update:value="(value: SqlType | null) => { resultSqlType = value; resultPage = 1; void loadResults() }"
            />
          </div>
        </div>
        <div v-if="resultItems.length" class="table-scroll">
          <table>
            <thead><tr><th>Mapper / Statement</th><th>类型</th><th>校验结果</th><th>错误原因</th><th></th></tr></thead>
            <tbody>
              <template v-for="item in resultItems" :key="item.id">
                <tr>
                  <td>
                    <strong>{{ item.statementId }}</strong>
                    <small :title="item.mapperPath || ''">{{ item.mapperPath || item.mapperFile || '—' }}</small>
                  </td>
                  <td>{{ item.sqlType || '—' }}</td>
                  <td><span class="status" :data-status="item.status">{{ resultLabels[item.status] || item.status }}</span></td>
                  <td class="result-reason"><span :title="item.errorMsg || ''">{{ item.errorMsg || '—' }}</span></td>
                  <td>
                    <button
                      type="button"
                      class="text-button"
                      :aria-expanded="expandedResult === item.id"
                      @click="expandedResult = expandedResult === item.id ? undefined : item.id"
                    >
                      {{ expandedResult === item.id ? '收起' : 'SQL' }}
                    </button>
                  </td>
                </tr>
                <tr v-if="expandedResult === item.id" class="result-detail">
                  <td colspan="5">
                    <div class="detail-meta">
                      <span v-if="item.namespace">Namespace: {{ item.namespace }}</span>
                      <span v-if="item.datasourceName">数据源: {{ item.datasourceName }}</span>
                      <span v-if="item.schemaName">Schema: {{ item.schemaName }}</span>
                      <span v-if="item.executeMs !== null && item.executeMs !== undefined">耗时: {{ item.executeMs }} ms</span>
                    </div>
                    <p v-if="item.errorMsg" class="detail-error">{{ item.errorMsg }}</p>
                    <p v-if="item.aiDiagnosis" class="detail-diagnosis"><strong>AI 诊断：</strong>{{ item.aiDiagnosis }}</p>
                    <div class="detail-block">
                      <div class="detail-block-head">
                        <span>{{ item.filledSql ? '填充参数 SQL' : '渲染 SQL' }}</span>
                        <button
                          v-if="item.rawXml"
                          type="button"
                          class="text-button"
                          @click="showRawXmlFor[item.id] = !showRawXmlFor[item.id]"
                        >
                          {{ showRawXmlFor[item.id] ? '隐藏原始 XML' : '查看原始 XML' }}
                        </button>
                      </div>
                      <pre>{{ formatSqlBlock(item) }}</pre>
                    </div>
                    <div v-if="hasDistinctRenderedSql(item)" class="detail-block">
                      <div class="detail-block-head"><span>占位符 SQL</span></div>
                      <pre>{{ item.renderedSql }}</pre>
                    </div>
                    <div v-if="item.rawXml && showRawXmlFor[item.id]" class="detail-block">
                      <div class="detail-block-head"><span>原始 Mapper XML</span></div>
                      <pre>{{ item.rawXml }}</pre>
                    </div>
                  </td>
                </tr>
              </template>
            </tbody>
          </table>
        </div>
        <p v-else-if="!resultError" class="empty">{{ isActive(selectedRun) ? '扫描结果将随任务进度更新' : '暂无匹配的 SQL 明细' }}</p>
        <NPagination v-if="resultTotal > resultSize" class="pagination" :page="resultPage" :page-size="resultSize" :item-count="resultTotal"
          @update:page="(page: number) => { resultPage = page; void loadResults() }" />
      </template>
      <NAlert v-if="resultError" type="error" class="message">{{ resultError }}</NAlert>
    </section>

    <section v-else :aria-busy="loading">
      <div class="section-heading">
        <span class="muted">执行时区：{{ config?.timezone }}</span>
        <NButton v-if="config?.canManage" type="primary" :disabled="!available || saving" @click="openForm('plan')">新建计划</NButton>
      </div>
      <NAlert v-if="config?.configured && !config.externalEnabled" type="warning" class="message">外部通知接口尚未配置，扫描完成后会归档日报并发送站内通知。</NAlert>
      <div v-if="plans.length" class="table-scroll">
        <table>
          <thead><tr><th>仓库 / 分支</th><th>每日时间</th><th>收件人</th><th>下次扫描</th><th v-if="config?.canManage">操作</th></tr></thead>
          <tbody>
            <tr v-for="plan in plans" :key="plan.id">
              <td><strong>{{ plan.projectName }}</strong><small>{{ plan.branch }}</small></td>
              <td>{{ plan.dailyTime }}</td>
              <td>{{ recipients(plan) }}</td>
              <td>{{ plan.enabled ? dateLabel(plan.nextRunAt) : '已停用' }}</td>
              <td v-if="config?.canManage">
                <div class="row">
                  <NButton text size="small" :disabled="saving || !config.configured" @click="openForm('plan', plan)">编辑</NButton>
                  <NButton text size="small" :disabled="saving || (!plan.enabled && !config.configured)" @click="planAction(plan, false)">{{ plan.enabled ? '停用' : '启用' }}</NButton>
                  <NButton text size="small" type="primary" :disabled="saving || !config.configured" @click="planAction(plan, true)">立即运行</NButton>
                  <NButton text size="small" type="error" :disabled="saving" @click="confirmDeletePlan(plan)">删除</NButton>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <p v-else class="empty">{{ loading ? '正在读取定时计划…' : '暂无定时计划' }}</p>
    </section>

    <NModal :show="dialog !== null" preset="card" class="scan-dialog" :mask-closable="!saving"
      :title="dialog === 'repository' ? '管理绑定仓库' : dialog === 'scan' ? '立即扫描' : editingPlan ? '编辑定时计划' : '新建定时计划'"
      @update:show="(show) => { if (!show && !saving) dialog = null }">
      <template v-if="dialog === 'repository'">
        <div v-if="config?.projects.length" class="bound-projects">
          <div class="bound-projects-title">当前团队已绑定仓库</div>
          <ul>
            <li v-for="project in config.projects" :key="project.id">
              <span><strong>{{ project.name }}</strong><small>默认分支：{{ project.defaultBranch }}</small></span>
              <NButton text type="error" size="small" :disabled="saving" aria-label="解绑仓库" @click="confirmUnbindProject(project)">
                <template #icon><IconTrash :size="15" /></template>
                解绑
              </NButton>
            </li>
          </ul>
        </div>
        <NFormItem label="新增绑定（来自校验服务的 Git 仓库）">
          <NSelect v-model:value="repositoryId" :options="repositoryOptions" placeholder="选择 Git 仓库" aria-label="Git 仓库" />
        </NFormItem>
        <p v-if="!repositoryOptions.length" class="muted">暂无更多可绑定的仓库，可在 MyBatis SQL Validator 中新增 Git 仓库配置。</p>
      </template>
      <template v-else>
        <NFormItem label="扫描仓库">
          <NSelect :value="form.projectId || null" :options="projectOptions" aria-label="扫描仓库" @update:value="chooseProject" />
        </NFormItem>
        <NFormItem label="分支">
          <NInput v-model:value="form.branch" :maxlength="100" placeholder="Git 分支名" aria-label="分支" />
        </NFormItem>
        <template v-if="dialog === 'plan'">
          <label class="time-label">
            <span>每日时间（{{ config?.timezone }}）</span>
            <input v-model="form.dailyTime" type="time" required aria-label="每日扫描时间" />
          </label>
          <NFormItem label="指定收件人">
            <NSelect v-model:value="form.recipientIds" filterable multiple :options="recipientOptions" placeholder="选择团队成员" aria-label="指定收件人" />
          </NFormItem>
          <div class="row"><NSwitch v-model:value="form.enabled" aria-label="启用定时扫描" />启用定时扫描</div>
        </template>
      </template>
      <template #footer>
        <div class="row dialog-actions">
          <NButton :disabled="saving" @click="dialog = null">{{ dialog === 'repository' ? '关闭' : '取消' }}</NButton>
          <NButton type="primary" :loading="saving" :disabled="dialog === 'repository' ? repositoryId === null
            : !form.projectId || !form.branch.trim() || (dialog === 'plan' && (!form.dailyTime || !form.recipientIds.length))" @click="submit">
            {{ dialog === 'repository' ? '绑定' : dialog === 'scan' ? '开始扫描' : '保存计划' }}
          </NButton>
        </div>
      </template>
    </NModal>
  </main>
</template>

<style scoped>
.sql-workspace {
  flex: 1;
  min-width: 0;
  height: 100%;
  overflow: auto;
  padding: 0 var(--space-6) var(--space-6);
  color: var(--color-text-primary);
  background: var(--color-bg-surface);
  font-size: var(--font-size-body-sm);
}
.page-heading,
.section-heading,
.row {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.page-heading,
.section-heading {
  justify-content: space-between;
  padding: var(--space-4) 0;
}
.run-switcher-bar {
  padding-bottom: var(--space-2);
}
.page-heading h1 {
  margin: 0;
  font-size: var(--font-size-heading);
}
.section-heading h2 {
  margin: 0;
  font-size: var(--font-size-title-sm);
}
.section-heading h2 .muted {
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-regular);
}
.team-picker {
  width: 164px;
}
.run-picker {
  width: min(440px, 100%);
}
.filter-controls {
  display: grid;
  width: min(440px, 100%);
  grid-template-columns: minmax(0, 1fr) 128px;
}
.keyword-input {
  width: 100%;
  min-width: 0;
}
.sql-type-picker {
  width: 128px;
}
.scan-tabs {
  display: flex;
  gap: var(--space-3);
  border-bottom: 1px solid var(--color-border-subtle);
}
.scan-tabs button,
.text-button {
  border: 0;
  background: transparent;
  font: inherit;
  color: var(--color-accent);
  cursor: pointer;
}
.scan-tabs button {
  padding: var(--space-2) var(--space-1);
  color: var(--color-text-secondary);
  border-bottom: 2px solid transparent;
}
.scan-tabs button[aria-pressed='true'] {
  color: var(--color-text-primary);
  font-weight: var(--font-weight-semibold);
  border-bottom-color: var(--color-accent);
}
.scan-tabs button:focus-visible,
.text-button:focus-visible,
.metric-filter:focus-visible {
  outline: none;
  box-shadow: var(--focus-ring);
}
.text-button {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  padding: 0;
  text-decoration: none;
}
.text-button:hover {
  text-decoration: underline;
}
.danger-link {
  color: var(--color-danger);
}
.record-title {
  font-weight: var(--font-weight-semibold);
}
.table-scroll {
  overflow-x: auto;
}
table {
  width: 100%;
  border-collapse: collapse;
  font-variant-numeric: tabular-nums;
  text-align: left;
}
th,
td {
  padding: var(--space-3) var(--space-2);
  border-bottom: 1px solid var(--color-border-subtle);
}
th {
  white-space: nowrap;
}
th,
td small,
.muted,
.empty {
  color: var(--color-text-secondary);
}
th,
td small {
  font-size: var(--font-size-caption);
}
td small {
  display: block;
  overflow-wrap: anywhere;
}
.status {
  font-weight: var(--font-weight-medium);
}
.status[data-status='RUNNING'],
.status[data-status='STARTING'],
.status[data-status='PENDING'],
.status[data-status='QUEUED'] {
  color: var(--color-accent);
}
.status[data-status='PASS'],
.status[data-status='DONE'] {
  color: var(--color-success);
}
.status[data-status='FAIL'],
.status[data-status='ERROR'],
.status[data-status='FAILED'],
.danger {
  color: var(--color-danger);
}
.empty {
  padding: var(--space-4) 0;
}
.message,
.pagination,
.run-message,
.report-status {
  margin-top: var(--space-3);
}
.pagination {
  justify-content: flex-end;
}
.metric-strip {
  display: grid;
  grid-template-columns: repeat(5, minmax(0, 1fr));
  border-block: 1px solid var(--color-border-subtle);
}
.metric-filter {
  display: flex;
  flex-direction: column;
  align-items: flex-start;
  gap: var(--space-1);
  padding: var(--space-2) var(--space-3);
  border: 0;
  border-bottom: 2px solid transparent;
  background: transparent;
  text-align: left;
  font: inherit;
  color: inherit;
  cursor: pointer;
}
.metric-filter + .metric-filter {
  border-left: 1px solid var(--color-border-subtle);
}
.metric-filter:hover:not(:disabled) {
  background: var(--color-bg-subtle);
}
.metric-filter.active {
  background: var(--color-accent-soft);
  border-bottom-color: var(--color-accent);
}
.metric-filter:disabled {
  cursor: default;
}
.metric-label {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.metric-value {
  font-size: var(--font-size-title);
  font-weight: var(--font-weight-semibold);
  font-variant-numeric: tabular-nums;
}
.result-reason span {
  display: block;
  max-width: 400px;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.result-detail {
  background: var(--color-bg-subtle);
}
.detail-meta {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-3);
  margin-bottom: var(--space-2);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.detail-error {
  margin: 0 0 var(--space-2);
  color: var(--color-danger);
}
.detail-diagnosis {
  margin: 0 0 var(--space-2);
  padding: var(--space-2);
  border-radius: var(--radius-sm);
  background: var(--color-bg-surface);
  white-space: pre-wrap;
}
.detail-block + .detail-block {
  margin-top: var(--space-2);
}
.detail-block-head {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-bottom: var(--space-1);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.result-detail pre {
  margin: 0;
  padding: var(--space-2);
  border-radius: var(--radius-sm);
  background: var(--color-bg-surface);
  font-family: var(--type-family-code);
  font-size: var(--font-size-caption);
  white-space: pre-wrap;
  overflow-wrap: anywhere;
}
.bound-projects {
  margin-bottom: var(--space-4);
}
.bound-projects-title {
  margin-bottom: var(--space-2);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.bound-projects ul {
  list-style: none;
  margin: 0;
  padding: 0;
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-sm);
}
.bound-projects li {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  padding: var(--space-2) var(--space-3);
}
.bound-projects li + li {
  border-top: 1px solid var(--color-border-subtle);
}
.bound-projects li small {
  display: block;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.scan-dialog {
  width: min(480px, 92vw);
}
.dialog-actions {
  justify-content: flex-end;
}
.time-label {
  display: grid;
  gap: var(--space-1);
  margin-bottom: var(--space-3);
}
.time-label input {
  width: 100%;
  padding: var(--space-2);
  border: 1px solid var(--color-border);
  border-radius: var(--radius-sm);
  background: var(--color-bg-surface);
  color: var(--color-text-primary);
  font: inherit;
}
@media (max-width: 700px) {
  .sql-workspace {
    padding-inline: var(--space-3);
  }
  .metric-strip {
    grid-template-columns: repeat(3, minmax(0, 1fr));
  }
  th {
    white-space: nowrap;
  }
}
</style>
