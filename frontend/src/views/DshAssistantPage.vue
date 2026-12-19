<script setup lang="ts">
import { IconFolder, IconRefresh, IconShieldLock } from '@tabler/icons-vue'
import {
  NButton,
  NCheckbox,
  NDivider,
  NDrawer,
  NDrawerContent,
  NEmpty,
  NInput,
  NInputNumber,
  NTag,
  useMessage,
} from 'naive-ui'
import { computed, reactive, ref, watch } from 'vue'

import DshTaskControl from '@/components/DshTaskControl.vue'
import DshFilesDrawer from '@/components/DshFilesDrawer.vue'
import { dshPoolLoad, type DshTeamGrant, type DshAccessResult, useDshAssistantStore, type DshGrantsResponse } from '@/stores/dshAssistant'

const props = withDefaults(defineProps<{ visible?: boolean }>(), { visible: true })
const dsh = useDshAssistantStore()
const message = useMessage()

const filesOpen = ref(false)
const drawerOpen = ref(false)
const drawerLoading = ref(false)
const savingLimits = ref(false)
const savingTeamId = ref<string | null>(null)
const grantsData = ref<DshGrantsResponse | null>(null)
const limitsForm = reactive({
  max_concurrent: 3,
  admin_reserved_concurrent: 1,
  max_per_user: 1,
  max_queue_size: 10,
  queue_wait_timeout_seconds: 600,
})

const isEnabled = computed(() => Boolean(dsh.status?.enabled))
const isOnline = computed(() => Boolean(dsh.status?.online))
const isAdmin = computed(() => Boolean(dsh.status?.is_admin))
const allowedEnvs = computed(() => dsh.status?.allowed_envs ?? [])
const hasAllowedEnvs = computed(() => isAdmin.value || allowedEnvs.value.length > 0)
// A failed load probe says nothing about an already connected Harness tab.
// Never mount the DSH iframe for an ordinary user with zero authorized workspaces,
// otherwise DSH shows an unclickable "选择工作区" button.
const showFrame = computed<boolean>(
  (alreadyOpen) => isEnabled.value && hasAllowedEnvs.value && (isOnline.value || alreadyOpen === true),
)
const accessKey = computed(() => isAdmin.value ? 'root' : JSON.stringify([...allowedEnvs.value].sort()))
const loadSummary = computed(() => {
  const limits = dsh.status?.limits
  const load = dsh.status?.load
  if (!limits || !load) return ''
  const { standardRunning, standardQueued, adminRunning, adminQueued, adminCapacity } = dshPoolLoad(limits, load)
  if (!isAdmin.value) return `并发 ${standardRunning}/${limits.max_concurrent} · 排队 ${standardQueued}`
  const reserved = adminCapacity ? `管理专属 ${adminRunning}/${adminCapacity}` : '管理专属已关闭'
  const draining = !adminCapacity && adminRunning ? `（${adminRunning} 轮运行中）` : ''
  return `普通池 ${standardRunning}/${limits.max_concurrent} · ${reserved}${draining} · 排队 ${standardQueued + adminQueued}`
})

async function openAdminDrawer() {
  drawerOpen.value = true
  drawerLoading.value = true
  try {
    const [grants, limitsResp] = await Promise.all([
      dsh.fetchGrants(),
      dsh.fetchLimits().catch(() => null),
    ])
    grantsData.value = grants
    if (limitsResp?.limits) {
      limitsForm.max_concurrent = limitsResp.limits.max_concurrent
      limitsForm.admin_reserved_concurrent = limitsResp.limits.admin_reserved_concurrent ?? 0
      limitsForm.max_per_user = limitsResp.limits.max_per_user
      limitsForm.max_queue_size = limitsResp.limits.max_queue_size
      limitsForm.queue_wait_timeout_seconds = limitsResp.limits.queue_wait_timeout_seconds
    }
  } catch {
    message.error('加载管理配置失败')
  } finally {
    drawerLoading.value = false
  }
}

async function onSaveLimits() {
  savingLimits.value = true
  try {
    await dsh.saveLimits({
      max_concurrent: limitsForm.max_concurrent,
      admin_reserved_concurrent: limitsForm.admin_reserved_concurrent,
      max_per_user: limitsForm.max_per_user,
      max_queue_size: limitsForm.max_queue_size,
      queue_wait_timeout_seconds: limitsForm.queue_wait_timeout_seconds,
    })
    message.success('全局并发控制已保存并实时生效')
  } catch {
    message.error('保存并发控制失败，请检查 DSH 服务状态')
  } finally {
    savingLimits.value = false
  }
}

const query = ref('')
const checking = ref(false)
const checkError = ref('')
const members = ref<DshAccessResult[]>()
let checkId = 0

function clearCheck() {
  checkId++
  members.value = undefined
  checkError.value = ''
  checking.value = false
}
watch(query, clearCheck)
watch(drawerOpen, (open) => {
  if (!open) {
    query.value = ''
    clearCheck()
  }
})

async function diagnose() {
  if (!query.value.trim() || checking.value || !isAdmin.value) return
  clearCheck()
  const id = checkId
  checking.value = true
  try {
    const result = await dsh.checkAccess(query.value)
    if (checkId === id) members.value = result
  } catch {
    if (checkId === id) checkError.value = '诊断失败，请稍后重试'
  } finally {
    if (checkId === id) checking.value = false
  }
}

async function updateGrant(team: DshTeamGrant, env: string, checked: boolean) {
  const teamId = team.team_id
  const next = { ...team, environments: checked ? [...team.environments, env] : team.environments.filter(code => code !== env) }
  savingTeamId.value = teamId
  try {
    const updated = await dsh.saveTeamGrants(next)
    clearCheck()
    if (grantsData.value) {
      grantsData.value = {
        ...grantsData.value,
        has_any_grants: grantsData.value.teams.some(item => (item.team_id === teamId ? updated : item).environments.length > 0),
        teams: grantsData.value.teams.map((item) => (item.team_id === teamId ? updated : item)),
      }
    }
    message.success(`已更新「${updated.team_name}」权限`)
    await dsh.refresh()
  } catch {
    message.error('保存环境权限失败')
  } finally {
    savingTeamId.value = null
  }
}

watch(() => props.visible, (visible) => {
  if (visible) void dsh.refresh()
  else { drawerOpen.value = false; filesOpen.value = false }
}, { immediate: true })
watch(isAdmin, (admin) => {
  if (!admin) drawerOpen.value = false
})
</script>

<template>
  <section v-show="visible" class="dsh-page">
    <header v-if="isEnabled" class="dsh-topbar">
      <div class="dsh-topbar-left">
        <span class="dsh-title">代码助手</span>
        <span v-if="!isAdmin && hasAllowedEnvs" class="dsh-hint" title="可读写个人文件，代码环境仅可查看">个人工作区</span>
        <span v-if="allowedEnvs.length" class="dsh-envs">
          <NTag v-for="env in allowedEnvs" :key="env" size="small" :bordered="false">
            {{ env }}
          </NTag>
        </span>
        <span v-else-if="isOnline" class="dsh-hint">当前账号尚未分配可用环境，请联系管理员授权</span>
      </div>
      <div class="dsh-topbar-actions">
        <span v-if="isOnline && loadSummary" class="dsh-load">{{ loadSummary }}</span>
        <NButton v-if="!isOnline" size="small" secondary :loading="dsh.loading" @click="dsh.refresh()">
          <template #icon><IconRefresh :size="15" /></template>
          重试连接
        </NButton>
        <NButton v-if="isOnline" size="small" secondary @click="filesOpen = true">
          <template #icon><IconFolder :size="16" /></template>
          我的文件
        </NButton>
        <NButton v-if="isAdmin" size="small" secondary @click="openAdminDrawer">
          <template #icon><IconShieldLock :size="15" /></template>
          助手管理
        </NButton>
      </div>
    </header>

    <iframe
      v-if="showFrame"
      :key="accessKey"
      class="dsh-frame"
      src="/dsh/"
      title="DeepSeek Harness 代码助手"
    />
    <div v-else-if="!dsh.status && dsh.loading" class="dsh-empty-wrap">
      <span class="dsh-hint">正在连接代码助手…</span>
    </div>
    <div v-else-if="dsh.status?.enabled === false" class="dsh-empty-wrap">
      <NEmpty description="代码助手未启用，请在服务端配置 WORKFOLLOW_DSH_WEB_URL" />
    </div>
    <div v-else-if="isOnline && !hasAllowedEnvs" class="dsh-empty-wrap">
      <NEmpty description="当前账号尚未分配可用工作区，请联系系统管理员将你加入已授权团队，或在「助手管理」中为所在团队开放对应环境。">
        <template #extra>
          <NButton size="small" type="primary" :loading="dsh.loading" @click="dsh.refresh()">刷新权限</NButton>
        </template>
      </NEmpty>
    </div>

    <div v-else class="dsh-empty-wrap">
      <NEmpty description="DeepSeek Harness 服务暂不可用，请确认目标机 dsh web 已启动">
        <template #extra>
          <NButton size="small" type="primary" :loading="dsh.loading" @click="dsh.refresh()">重新检测</NButton>
        </template>
      </NEmpty>
    </div>

    <DshFilesDrawer v-model:open="filesOpen" :can-manage="hasAllowedEnvs" />
    <NDrawer v-model:show="drawerOpen" width="min(480px, 100vw)" placement="right">
      <NDrawerContent title="代码助手管理" closable>
        <div v-if="drawerLoading" class="dsh-drawer-empty">加载中…</div>
        <template v-else>
          <section class="dsh-section">
            <h3 class="dsh-section-title">全局并发控制</h3>
            <p class="dsh-drawer-note">
              修改后立即热生效，无需重启 DSH。模型与 API Key 等全局参数请直接在左侧 DSH 原生「设置」中统一配置，所有普通用户自动复用且不显示设置入口。
            </p>
            <div class="dsh-limits-grid">
              <label class="dsh-field">
                <span>普通池并发席位</span>
                <NInputNumber v-model:value="limitsForm.max_concurrent" :min="1" :max="50" size="small" />
              </label>
              <label class="dsh-field">
                <span>管理员专属并发席位</span>
                <NInputNumber v-model:value="limitsForm.admin_reserved_concurrent" :min="0" :max="10" size="small" />
                <small class="dsh-hint">普通池满时仅系统管理员可用，填 0 关闭</small>
              </label>
              <label class="dsh-field">
                <span>单用户最大并发</span>
                <NInputNumber v-model:value="limitsForm.max_per_user" :min="1" :max="10" size="small" />
              </label>
              <label class="dsh-field">
                <span>每个队列的排队上限</span>
                <NInputNumber v-model:value="limitsForm.max_queue_size" :min="0" :max="200" size="small" />
              </label>
              <label class="dsh-field">
                <span>排队等待超时（秒）</span>
                <NInputNumber v-model:value="limitsForm.queue_wait_timeout_seconds" :min="5" :max="3600" size="small" />
              </label>
            </div>
            <div class="dsh-section-footer">
              <span v-if="loadSummary" class="dsh-load">{{ loadSummary }}</span>
              <NButton type="primary" size="small" :loading="savingLimits" @click="onSaveLimits">
                保存并发配置
              </NButton>
            </div>
          </section>

          <NDivider />

          <DshTaskControl v-if="isAdmin && drawerOpen" />
          <NDivider />

          <section class="dsh-section">
            <h3 class="dsh-section-title">团队环境访问权限</h3>
            <p class="dsh-drawer-note">
              授权后，该团队成员即可使用代码只读问答、分支查询、只读日志检索、只读查库与个人文件。多团队成员的权限取并集。
            </p>

            <div v-if="!grantsData || grantsData.teams.length === 0" class="dsh-drawer-empty">
              暂无活跃团队，请先在「设置 → 团队」中创建团队。
            </div>
            <div v-else class="dsh-team-list">
              <div v-for="team in grantsData.teams" :key="team.team_id" class="grant-row">
                <span>{{ team.team_name }}</span>
                <NCheckbox
                  v-for="env in grantsData.environments" :key="env"
                  :aria-label="[team.team_name, env].join(' ')"
                  :checked="team.environments.includes(env)"
                  :disabled="!!savingTeamId"
                  @update:checked="checked => updateGrant(team, env, checked)"
                >{{ env }}</NCheckbox>
              </div>
            </div>
          </section>

          <NDivider />

          <section class="dsh-section">
            <h3 class="dsh-section-title">成员权限诊断</h3>
            <form class="check-form" @submit.prevent="diagnose">
              <NInput v-model:value="query" clearable :maxlength="100" placeholder="输入用户名或姓名" :input-props="{ 'aria-label': '用户名或姓名' }" />
              <NButton attr-type="submit" :disabled="!query.trim()" :loading="checking">诊断</NButton>
            </form>
            <div aria-live="polite" class="dsh-team-list">
              <p v-if="checkError" role="alert">{{ checkError }}</p>
              <p v-if="members?.length === 0">没有匹配的成员</p>
              <article v-for="member in members" :key="member.user_id" class="dsh-team-card">
                <strong>{{ member.nickname || member.username }}</strong>
                <span v-if="member.nickname && member.nickname !== member.username">（{{ member.username }}）</span>
                · {{ member.role === 'ROOT' ? '系统管理员' : '普通成员' }} · {{ member.status === 'ACTIVE' ? '正常' : '已停用' }}
                <div v-if="!member.teams.length">未加入活跃团队</div>
                <div v-for="team in member.teams" :key="team.team_id">
                  {{ team.team_name }} · {{ team.environments.join('、') || '未授权' }}
                </div>
                <div>授权环境 · {{ member.allowed_envs.join('、') || '无' }}</div>
                <template v-if="member.bridge">
                  <div v-for="ws in member.bridge.workspaces" :key="ws.env_code">
                    {{ ws.env_code }} · {{ ws.workspace_id || '未注册' }} · {{ ws.path_exists ? '目录存在' : '目录不可用' }}
                  </div>
                  <strong>{{ member.bridge.can_create_session ? '可创建会话' : '无法创建会话' }}</strong>
                  · {{ member.bridge.tool_source === 'session' ? '当前会话工具' : '策略允许工具' }} {{ member.bridge.tool_count }} 个
                  <div v-for="reason in member.bridge.reasons" :key="reason">{{ reason }}</div>
                </template>
                <div v-else>桥接未响应或版本过旧，无法确认会话和工具状态。</div>
              </article>
            </div>
          </section>
        </template>
      </NDrawerContent>
    </NDrawer>
  </section>
</template>

<style scoped>
.dsh-page {
  display: flex;
  flex-direction: column;
  width: 100%;
  height: 100dvh;
  min-width: 0;
  min-height: 0;
  background: var(--color-bg-canvas);
}

.dsh-topbar {
  flex: 0 0 auto;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
  padding: var(--space-2) var(--space-4);
  border-bottom: 1px solid var(--color-border-subtle);
  background: var(--color-bg-surface);
}

.dsh-topbar-left {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-2);
  min-width: 0;
}

.dsh-title {
  font-size: var(--font-size-body);
  font-weight: var(--font-weight-semibold);
  color: var(--color-text-primary);
}

.dsh-envs {
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
}

.dsh-hint,
.dsh-load {
  font-size: var(--font-size-caption);
  color: var(--color-text-tertiary);
}

.dsh-topbar-actions {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-2);
}

.dsh-empty-wrap {
  flex: 1 1 auto;
  display: grid;
  place-items: center;
  padding: var(--space-6);
}

.dsh-frame {
  flex: 1 1 auto;
  width: 100%;
  min-height: 0;
  border: 0;
  background: var(--color-bg-surface);
}

.dsh-section-title {
  margin: 0 0 var(--space-2);
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-semibold);
  color: var(--color-text-primary);
}

.dsh-drawer-note {
  margin: 0 0 var(--space-3);
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
  line-height: var(--line-height-normal);
}

.dsh-limits-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: var(--space-3);
  margin-bottom: var(--space-3);
}

.dsh-field {
  display: flex;
  flex-direction: column;
  gap: var(--space-1);
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
}

.dsh-section-footer {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
}

.dsh-drawer-empty {
  padding: var(--space-4) 0;
  font-size: var(--font-size-label);
  color: var(--color-text-tertiary);
}

.dsh-team-list {
  display: grid;
  gap: var(--space-3);
}

.dsh-team-card {
  padding: var(--space-3);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
  overflow-wrap: anywhere;
  line-height: 1.8;
}

.grant-row, .check-form {
  display: flex;
  align-items: center;
  gap: var(--space-3);
}
.grant-row {
  flex-wrap: wrap;
  padding-block: var(--space-2);
  border-bottom: 1px solid var(--color-border-subtle);
}
.grant-row span { flex: 1; overflow-wrap: anywhere; }
.check-form { margin-bottom: var(--space-3); }
</style>
