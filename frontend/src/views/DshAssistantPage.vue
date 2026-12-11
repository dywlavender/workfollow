<script setup lang="ts">
import { IconRefresh, IconShieldLock } from '@tabler/icons-vue'
import {
  NButton,
  NCheckbox,
  NCheckboxGroup,
  NDivider,
  NDrawer,
  NDrawerContent,
  NEmpty,
  NInputNumber,
  NSpace,
  NTag,
  useMessage,
} from 'naive-ui'
import { computed, onMounted, reactive, ref } from 'vue'

import { dshPoolLoad, useDshAssistantStore, type DshGrantsResponse } from '@/stores/dshAssistant'

const dsh = useDshAssistantStore()
const message = useMessage()

const iframeKey = ref(0)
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

async function reloadStatus() {
  await dsh.refresh()
  if (dsh.status?.online) {
    iframeKey.value += 1
  }
}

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

async function onUpdateTeamEnvs(teamId: string, nextEnvs: (string | number)[]) {
  savingTeamId.value = teamId
  try {
    const updated = await dsh.saveTeamGrants(teamId, nextEnvs.map(String))
    if (grantsData.value) {
      grantsData.value = {
        ...grantsData.value,
        has_any_grants: true,
        teams: grantsData.value.teams.map((item) => (item.team_id === teamId ? updated : item)),
      }
    }
    message.success(`已更新「${updated.team_name}」可用环境`)
    await dsh.refresh()
  } catch {
    message.error('保存环境权限失败')
  } finally {
    savingTeamId.value = null
  }
}

onMounted(() => {
  void dsh.refresh()
})
</script>

<template>
  <section class="dsh-page">
    <header v-if="isEnabled" class="dsh-topbar">
      <div class="dsh-topbar-left">
        <span class="dsh-title">代码助手</span>
        <span v-if="allowedEnvs.length" class="dsh-envs">
          <NTag v-for="env in allowedEnvs" :key="env" size="small" :bordered="false">
            {{ env }}
          </NTag>
        </span>
        <span v-else-if="isOnline" class="dsh-hint">当前账号尚未分配可用环境，请联系管理员授权</span>
      </div>
      <div class="dsh-topbar-actions">
        <span v-if="isOnline && loadSummary" class="dsh-load">{{ loadSummary }}</span>
        <NButton v-if="!isOnline" size="small" secondary @click="reloadStatus">
          <template #icon><IconRefresh :size="15" /></template>
          重试连接
        </NButton>
        <NButton v-if="isAdmin" size="small" secondary @click="openAdminDrawer">
          <template #icon><IconShieldLock :size="15" /></template>
          助手管理
        </NButton>
      </div>
    </header>

    <div v-if="!isEnabled" class="dsh-empty-wrap">
      <NEmpty description="代码助手未启用，请在服务端配置 WORKFOLLOW_DSH_WEB_URL" />
    </div>

    <div v-else-if="!isOnline" class="dsh-empty-wrap">
      <NEmpty description="DeepSeek Harness 服务暂不可用，请确认目标机 dsh web 已启动">
        <template #extra>
          <NButton size="small" type="primary" @click="reloadStatus">重新检测</NButton>
        </template>
      </NEmpty>
    </div>

    <iframe
      v-else
      :key="iframeKey"
      class="dsh-frame"
      src="/dsh/"
      title="DeepSeek Harness 代码助手"
    />

    <NDrawer v-model:show="drawerOpen" :width="460" placement="right">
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
              系统管理员默认可访问全部环境。为任意团队配置授权后，普通成员仅可见并操作所属团队已授权的环境工作区与自己的会话。
            </p>

            <div v-if="!grantsData || grantsData.teams.length === 0" class="dsh-drawer-empty">
              暂无活跃团队，请先在「设置 → 团队」中创建团队。
            </div>
            <div v-else class="dsh-team-list">
              <div v-for="team in grantsData.teams" :key="team.team_id" class="dsh-team-card">
                <div class="dsh-team-name">{{ team.team_name }}</div>
                <NCheckboxGroup
                  :value="team.environments"
                  :disabled="savingTeamId === team.team_id"
                  @update:value="(val) => onUpdateTeamEnvs(team.team_id, val)"
                >
                  <NSpace>
                    <NCheckbox v-for="env in grantsData.environments" :key="env" :value="env" :label="env" />
                  </NSpace>
                </NCheckboxGroup>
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
</style>
