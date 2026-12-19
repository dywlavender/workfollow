<script setup lang="ts">
import axios from 'axios'
import { onMounted, onUnmounted, ref } from 'vue'
import { NButton, NInput, NPopconfirm, NSwitch, useMessage } from 'naive-ui'

interface ResultItem {
  state: string
  reason?: string
  branch?: string
  firstFailure?: string
  model?: string
}
interface Task {
  id: string
  title: string
  running: boolean
  managed: boolean
  delivered?: string
  config?: { primary: string; fallback: string; branches: string[] }
  last?: ResultItem & { started: string; ended?: string; items: ResultItem[] }
}
const states: Record<string, string> = {
  running: '执行中', pending: '待补发', waiting: '待执行', failed: '失败', partial: '部分完成',
  success: '完成', answered: '已回复', retry: '重试中',
}
const message = useMessage()
const members = ref(false)
const tasks = ref<Task[]>([])
const drafts = ref<Record<string, { primary: string; fallback: string; branches: string }>>({})
const busy = ref(false)
const loaded = ref(false)
const error = ref('')
let timer: ReturnType<typeof setInterval>
async function update(action = 'list', id?: string, enabled?: boolean) {
  if (busy.value) return
  busy.value = true
  try {
    const form = id && action === 'save' ? drafts.value[id] : undefined
    const config = form ? { ...form, branches: form.branches.split(/[,，\s]+/).filter(Boolean) } : {}
    const { data } = await axios.post<{ members: boolean; tasks: Task[] }>(
      '/api/dsh/task-control', { action, id, enabled, ...config }, { withCredentials: true },
    )
    members.value = data.members
    for (const task of data.tasks) {
      drafts.value[task.id] ??= {
        primary: task.config?.primary ?? '', fallback: task.config?.fallback ?? '',
        branches: task.config?.branches.join(', ') ?? '',
      }
    }
    tasks.value = data.tasks
    loaded.value = true
    error.value = ''
    if (action !== 'list') message.success(action === 'run' ? '已触发任务，请查看执行结果' : '设置已保存')
  } catch (err) {
    const detail = axios.isAxiosError(err) && err.response?.data?.detail
    error.value = typeof detail === 'string' ? detail : '任务管理暂不可用，请检查 DSH 桥接版本'
  } finally { busy.value = false }
}
onMounted(() => {
  void update()
  timer = setInterval(() => { if (tasks.value.some(t => t.running)) void update() }, 5000)
})
onUnmounted(() => clearInterval(timer))
</script>

<template>
  <section class="controls">
    <div class="row">
      <strong>向普通成员开放智能体团队协作</strong>
      <NSwitch :value="members" :disabled="!loaded || busy" aria-label="向普通成员开放智能体团队协作"
        @update:value="update('teams', undefined, $event)" />
    </div>
    <small>管理员默认开启。开放后成员可在自己的会话中开启，关闭总开关会停用成员协作。</small>
    <div class="row">
      <strong>定时任务</strong>
      <NButton size="small" :disabled="busy" @click="update()">刷新</NButton>
    </div>
    <span v-if="error" role="alert">{{ error }}</span>
    <small v-else-if="!loaded">正在加载…</small>
    <small v-else-if="!tasks.length">暂无定时任务</small>
    <article v-for="task in tasks" :key="task.id">
      <div class="row">
        <strong>{{ task.title || task.id }}</strong>
        <span>{{ task.running ? '执行中' : task.last ? states[task.last.state] : task.delivered ? '已投递，结果未知' : '暂无记录' }}</span>
      </div>
      <small v-if="task.last">{{ new Date(task.last.ended || task.last.started).toLocaleString() }} · {{ task.last.reason }}</small>
      <small v-else-if="task.delivered">上次投递 {{ new Date(task.delivered).toLocaleString() }}</small>
      <small v-for="item in task.last?.items" :key="item.branch">
        <template v-if="item.branch">{{ item.branch }} · {{ states[item.state] }} {{ item.reason }}</template> {{ item.model }}
        {{ item.firstFailure ? '（首次' + item.firstFailure + '，已重试）' : '' }}
      </small>
      <template v-if="task.managed">
        <details>
          <summary>执行设置</summary>
          <label>主模型<NInput v-model:value="drafts[task.id].primary" placeholder="provider/model，留空沿用默认" /></label>
          <label>重试模型<NInput v-model:value="drafts[task.id].fallback" placeholder="provider/model，留空沿用主模型" /></label>
          <label>代码评审分支<NInput v-model:value="drafts[task.id].branches" placeholder="逗号分隔，留空按任务提示词执行" /></label>
          <NButton size="small" :disabled="busy || task.running" @click="update('save', task.id)">保存设置</NButton>
        </details>
        <NPopconfirm @positive-click="update('run', task.id)">
          <template #trigger><NButton size="small" :disabled="busy || task.running">立即执行</NButton></template>
          使用已保存的设置执行，可能发布报告并通知团队。继续吗？
        </NPopconfirm>
      </template>
      <small v-else>仅独立新会话任务支持执行设置和重跑</small>
    </article>
  </section>
</template>

<style scoped>
.controls, article, label { display: grid; gap: var(--space-2); overflow-wrap: anywhere; }
.row { display: flex; align-items: center; justify-content: space-between; gap: var(--space-2); }
article { border-top: 1px solid var(--color-border); padding-top: var(--space-3); justify-items: start; }
article .row, details { width: 100%; }
summary { cursor: pointer; }
label { margin: var(--space-2) 0; }
small { color: var(--color-text-secondary); font-size: var(--font-size-caption); }
</style>
