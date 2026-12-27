<script setup lang="ts">
import { onMounted, ref } from 'vue'
import { IconArrowLeft, IconShield, IconUsers } from '@tabler/icons-vue'

import {
  fetchAdminUsers,
  putAdminUserGitIdentities,
  putAdminUserPermissions,
  putAdminUserSystemRole,
  type User,
} from '@/services/api'
import { useAuthStore } from '@/stores/auth'
import { useFeedbackStore } from '@/stores/feedback'

const auth = useAuthStore()
const feedback = useFeedbackStore()
const users = ref<User[]>([])
const loading = ref(false)
const loadError = ref('')
const saving = ref<string | null>(null)
const employeeDrafts = ref<Record<string, string>>({})
const gitDrafts = ref<Record<string, string>>({})

async function load() {
  if (auth.user?.systemRole !== 'ROOT') return
  loading.value = true
  loadError.value = ''
  try {
    users.value = await fetchAdminUsers()
    employeeDrafts.value = Object.fromEntries(users.value.map((u) => [u.id, u.employeeNo ?? '']))
    gitDrafts.value = Object.fromEntries(users.value.map((u) => [u.id, u.gitIdentities ?? '']))
  } catch (cause: any) {
    loadError.value = cause?.response?.data?.detail ?? '无法读取用户权限。'
  } finally {
    loading.value = false
  }
}

async function saveEmployeeNo(user: User) {
  const next = (employeeDrafts.value[user.id] ?? '').trim() || null
  if (next === (user.employeeNo ?? null)) return
  saving.value = user.id
  try {
    const updated = await putAdminUserGitIdentities(user.id, { employeeNo: next })
    Object.assign(user, updated)
    employeeDrafts.value[user.id] = updated.employeeNo ?? ''
    feedback.success(`已更新 ${user.nickname} 的工号。`)
  } catch (cause: any) {
    employeeDrafts.value[user.id] = user.employeeNo ?? ''
    feedback.error(cause?.response?.data?.detail ?? '保存工号失败。')
  } finally {
    saving.value = null
  }
}

async function saveGitIdentities(user: User) {
  const next = (gitDrafts.value[user.id] ?? '').trim() || null
  if (next === (user.gitIdentities ?? null)) return
  saving.value = user.id
  try {
    const updated = await putAdminUserGitIdentities(user.id, { gitIdentities: next })
    Object.assign(user, updated)
    gitDrafts.value[user.id] = updated.gitIdentities ?? ''
    feedback.success(`已更新 ${user.nickname} 的 Git 标识。`)
  } catch (cause: any) {
    gitDrafts.value[user.id] = user.gitIdentities ?? ''
    feedback.error(cause?.response?.data?.detail ?? '保存 Git 标识失败。')
  } finally {
    saving.value = null
  }
}

async function update(user: User, value: boolean) {
  const previous = user.canCreateTeam
  user.canCreateTeam = value
  saving.value = user.id
  try {
    const updated = await putAdminUserPermissions(user.id, { canCreateTeam: value })
    Object.assign(user, updated)
  } catch (cause: any) {
    user.canCreateTeam = previous
    feedback.error(cause?.response?.data?.detail ?? '保存权限失败。')
  } finally {
    saving.value = null
  }
}

async function updateSystemRole(user: User, systemRole: User['systemRole']) {
  const previousRole = user.systemRole
  const previousCanCreateTeam = user.canCreateTeam
  user.systemRole = systemRole
  if (systemRole === 'ROOT') user.canCreateTeam = true
  saving.value = user.id
  try {
    Object.assign(user, await putAdminUserSystemRole(user.id, systemRole))
  } catch (cause: any) {
    user.systemRole = previousRole
    user.canCreateTeam = previousCanCreateTeam
    feedback.error(cause?.response?.data?.detail ?? '保存系统角色失败。')
  } finally {
    saving.value = null
  }
}

function onPermissionChange(user: User, event: Event) {
  const input = event.target as HTMLInputElement | null
  if (input) void update(user, input.checked)
}

function onSystemRoleChange(user: User, event: Event) {
  const select = event.target as HTMLSelectElement | null
  const systemRole = select?.value as User['systemRole'] | undefined
  if (systemRole && systemRole !== user.systemRole) void updateSystemRole(user, systemRole)
}

onMounted(load)
</script>

<template>
  <div class="admin-users-page page-content">
    <header class="workspace-heading">
      <div>
        <span class="eyebrow">SYSTEM ADMINISTRATION</span>
        <h1>用户权限管理</h1>
        <p>授予或撤销普通用户创建团队的单项能力，不改变其系统角色或团队角色。</p>
      </div>
      <RouterLink class="secondary-button" to="/"><IconArrowLeft :size="15" />返回工作台</RouterLink>
    </header>

    <p v-if="loadError" class="state-message error" role="alert">{{ loadError }}</p>
    <p v-else-if="loading" class="state-message">正在加载用户…</p>
    <section v-else class="admin-users-panel admin-users-panel--with-git card">
        <div class="admin-users-table-head"><span>用户</span><span>工号（通知 / Git）</span><span>其他 Git 别名</span><span>系统角色</span><span>创建团队</span></div>
      <article v-for="user in users" :key="user.id" class="admin-user-row">
        <div class="admin-user-copy"><span class="avatar"><IconUsers :size="16" /></span><span><strong>{{ user.nickname }}</strong><small>{{ user.username }}</small></span></div>
        <input
          v-model="employeeDrafts[user.id]"
          class="admin-git-input"
          type="text"
          maxlength="64"
          :disabled="saving === user.id"
          placeholder="如 012345 / E10086"
          :aria-label="`${user.nickname} 的工号`"
          @blur="saveEmployeeNo(user)"
          @keydown.enter="($event.target as HTMLInputElement)?.blur()"
        />
        <input
          v-model="gitDrafts[user.id]"
          class="admin-git-input"
          type="text"
          maxlength="500"
          :disabled="saving === user.id"
          placeholder="邮箱或别名（选填）"
          :aria-label="`${user.nickname} 的 Git 邮箱或别名`"
          @blur="saveGitIdentities(user)"
          @keydown.enter="($event.target as HTMLInputElement)?.blur()"
        />
        <label class="admin-role-control" :class="{ root: user.systemRole === 'ROOT' }">
          <IconShield :size="13" />
          <select :value="user.systemRole" :disabled="saving === user.id || (user.id === auth.user?.id && user.systemRole === 'ROOT')" aria-label="设置系统角色" @change="onSystemRoleChange(user, $event)">
            <option value="NORMAL">普通用户</option>
            <option value="ROOT">系统管理员</option>
          </select>
        </label>
        <label class="admin-permission-toggle"><input type="checkbox" :checked="user.canCreateTeam" :disabled="user.systemRole === 'ROOT' || saving === user.id" @change="onPermissionChange(user, $event)" /><span>{{ user.systemRole === 'ROOT' ? '自动拥有' : user.canCreateTeam ? '已授权' : '未授权' }}</span></label>
      </article>
      <p v-if="!users.length" class="state-message empty">暂无用户。</p>
    </section>
  </div>
</template>

<style scoped>
.admin-users-panel--with-git .admin-users-table-head,
.admin-users-panel--with-git .admin-user-row {
  grid-template-columns: minmax(130px, 1fr) 150px minmax(150px, 1fr) 124px 104px;
}
.admin-git-input {
  width: 100%;
  min-width: 0;
  padding: var(--space-1) var(--space-2);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-sm);
  background: var(--color-bg-subtle);
  color: var(--color-text-primary);
  font: inherit;
  font-size: var(--font-size-caption);
}
.admin-git-input:focus {
  outline: none;
  border-color: var(--color-accent);
  background: var(--color-bg-surface);
}
</style>
