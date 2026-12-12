<script setup lang="ts">
import { IconFolder, IconRefresh, IconShieldLock } from '@tabler/icons-vue'
import {
  NButton,
  NCheckbox,
  NDivider,
  NDrawer,
  NDrawerContent,
  NEmpty,
  NInputNumber,
  NTag,
  useMessage,
} from 'naive-ui'
import { computed, reactive, ref, watch } from 'vue'

import DshFilesDrawer from '@/components/DshFilesDrawer.vue'
import { dshPoolLoad, type DshTeamGrant, useDshAssistantStore, type DshGrantsResponse } from '@/stores/dshAssistant'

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
  queue_wait_timeout_seconds: 120,
})

const isEnabled = computed(() => Boolean(dsh.status?.enabled))
const isOnline = computed(() => Boolean(dsh.status?.online))
const isAdmin = computed(() => Boolean(dsh.status?.is_admin))
const allowedEnvs = computed(() => dsh.status?.allowed_envs ?? [])
// A failed load probe says nothing about an already connected Harness tab.
const showFrame = computed<boolean>((alreadyOpen) => isEnabled.value && (isOnline.value || alreadyOpen === true))
const accessKey = computed(() => isAdmin.value ? 'root' : JSON.stringify(
  [allowedEnvs.value, dsh.status?.log_envs, dsh.status?.database_envs].map(items => [...(items ?? [])].sort()),
))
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

const permissions = [
  { key: 'environments', label: '代码' },
  { key: 'log_envs', label: '日志' },
  { key: 'database_envs', label: '数据库' },
] as const

async function updateGrant(team: DshTeamGrant, env: string, key: typeof permissions[number]['key'], checked: boolean) {
  const teamId = team.team_id
  const next = { ...team, [key]: checked ? [...team[key], env] : team[key].filter(code => code !== env) }
  if (key === 'environments' && !checked) {
    next.log_envs = team.log_envs.filter(code => code !== env)
    next.database_envs = team.database_envs.filter(code => code !== env)
  }
  savingTeamId.value = teamId
  try {
    const updated = await dsh.saveTeamGrants(next)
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
        <span v-if="!isAdmin" class="dsh-hint" title="可读写个人文件，代码环境仅可查看">个人工作区</span>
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

    <div v-else class="dsh-empty-wrap">
      <NEmpty description="DeepSeek Harness 服务暂不可用，请确认目标机 dsh web 已启动">
        <template #extra>
          <NButton size="small" type="primary" :loading="dsh.loading" @click="dsh.refresh()">重新检测</NButton>
        </template>
      </NEmpty>
    </div>

    <DshFilesDrawer v-model:open="filesOpen" />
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
                <NInputNumber v-model:value="limitsForm.queue_wait_timeout_seconds" :min="5" :max="600" size="small" />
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

          <section class="dsh-section">
            <h3 class="dsh-section-title">团队环境访问权限</h3>
            <p class="dsh-drawer-note">
              先勾选代码，再按需开放日志和数据库。取消代码权限会同时撤销该团队在此环境的两项查询权限。多团队成员的权限取并集。
            </p>

            <div v-if="!grantsData || grantsData.teams.length === 0" class="dsh-drawer-empty">
              暂无活跃团队，请先在「设置 → 团队」中创建团队。
            </div>
            <div v-else class="dsh-team-list">
              <div v-for="team in grantsData.teams" :key="team.team_id" class="dsh-team-card">
                <div class="dsh-team-name">{{ team.team_name }}</div>
                <table class="grant-grid">
                  <thead>
                    <tr>
                      <th scope="col">环境</th>
                      <th v-for="item in permissions" :key="item.key" scope="col">{{ item.label }}</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr v-for="env in grantsData.environments" :key="env">
                      <th scope="row">{{ env }}</th>
                      <td v-for="item in permissions" :key="item.key">
                        <NCheckbox
                          :aria-label="[team.team_name, env, item.label].join(' ')"
                          :checked="team[item.key]?.includes(env) ?? false"
                          :disabled="!!savingTeamId || (item.key !== 'environments' && !team.environments.includes(env))"
                          @update:checked="checked => updateGrant(team, env, item.key, checked)"
                        />
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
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
}

.dsh-team-name {
  margin-bottom: var(--space-2);
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-medium);
  color: var(--color-text-primary);
}
.grant-grid {
  width: 100%;
  table-layout: fixed;
  border-collapse: collapse;
  font-size: var(--font-size-caption);
  color: var(--color-text-secondary);
}
.grant-grid th, .grant-grid td {
  padding-block: var(--space-2);
  font-weight: var(--font-weight-medium);
  text-align: center;
}
.grant-grid th:first-child { text-align: left; overflow-wrap: anywhere; }
.grant-grid tbody tr { border-top: 1px solid var(--color-border-subtle); }
</style>
