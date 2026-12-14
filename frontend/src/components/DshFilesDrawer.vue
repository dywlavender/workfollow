<script setup lang="ts">
import { IconDownload, IconFileText, IconRefresh } from '@tabler/icons-vue'
import { NButton, NDrawer, NDrawerContent, NEmpty, NInput, NPopconfirm, useMessage } from 'naive-ui'
import { computed, ref, watch } from 'vue'
import { RouterLink } from 'vue-router'

import { api, importMarkdownNote } from '@/services/api'

interface PersonalFile {
  path: string
  size: number
  modified: number
  shareable: boolean
}

interface Listing {
  files: PersonalFile[]
  usedBytes: number
  quotaBytes: number
  ttlDays: number
}

defineProps<{ canManage: boolean }>()
const open = defineModel<boolean>('open', { required: true })
const message = useMessage()
const listing = ref<Listing>()
const busy = ref(false)
const error = ref('')
const search = ref('')
const editing = ref('')
const name = ref('')
const shared = ref<{ path: string; link: string }>()
const saved = ref<{ path: string; id: string }>()
const files = computed(() => listing.value?.files.filter(file =>
  file.path.toLowerCase().includes(search.value.trim().toLowerCase()),
) ?? [])

function sizeLabel(bytes: number) {
  const units = ['B', 'KB', 'MB', 'GB']
  let index = 0
  while (bytes >= 1024 && index < units.length - 1) { bytes /= 1024; index++ }
  return Number(bytes.toFixed(1)) + ' ' + units[index]
}

async function load() {
  const { data } = await api.post<Listing>('/dsh/files', { action: 'list' })
  listing.value = data
}

async function run(action: () => Promise<void>) {
  if (busy.value) return
  busy.value = true
  error.value = ''
  try {
    await action()
  } catch (cause: any) {
    const detail = cause.response?.data?.detail
    error.value = typeof detail === 'string' ? detail : '操作失败，请刷新文件列表后重试。'
  } finally {
    busy.value = false
  }
}

watch(open, (visible) => {
  if (!visible) return
  search.value = editing.value = ''
  shared.value = saved.value = undefined
  void run(load)
})

function changeFile(file: PersonalFile, action: 'rename' | 'delete' | 'share') {
  void run(async () => {
    const { data } = await api.post('/dsh/files', { action, path: file.path, name: action === 'rename' ? name.value.trim() : null })
    if (action === 'share') {
      shared.value = { path: file.path, link: new URL(data.url, location.origin).href }
      return
    }
    editing.value = ''
    if (shared.value?.path === file.path) shared.value = undefined
    if (saved.value?.path === file.path) saved.value = undefined
    await load()
    message.success(action === 'rename' ? '文件已重命名' : '文件已删除')
  })
}

function getFile(file: PersonalFile, toNote = false) {
  void run(async () => {
    const { data } = await api.post<Blob>('/dsh/files', { action: 'download', path: file.path }, { responseType: 'blob' })
    const filename = file.path.split('/').at(-1)!
    if (toNote) {
      const note = await importMarkdownNote(new File([data], filename, { type: 'text/markdown' }))
      saved.value = { path: file.path, id: note.id }
      return
    }
    const anchor = document.createElement('a')
    anchor.href = URL.createObjectURL(data)
    anchor.download = filename
    anchor.click()
    window.setTimeout(() => URL.revokeObjectURL(anchor.href), 30000)
  })
}

async function copyLink(link: string) {
  try {
    await navigator.clipboard.writeText(link)
    message.success('分享链接已复制')
  } catch {
    message.info('请选中并复制下方链接')
  }
}
</script>

<template>
  <NDrawer v-model:show="open" placement="right" width="min(520px, 100vw)">
    <NDrawerContent title="我的文件" closable>
      <div class="tools">
        <NInput v-model:value="search" clearable placeholder="搜索文件名或路径" :input-props="{ 'aria-label': '搜索文件' }" />
        <NButton secondary :loading="busy" aria-label="刷新文件列表" @click="run(load)">
          <template #icon><IconRefresh :size="16" /></template>
        </NButton>
      </div>
      <p v-if="listing" class="meta">
        已用 {{ sizeLabel(listing.usedBytes) }} / {{ sizeLabel(listing.quotaBytes) }} · 原文长期保留
      </p>
      <p v-if="error" class="error" role="alert">{{ error }}</p>
      <NEmpty
        v-if="listing && !files.length && !busy"
        :description="search ? '没有匹配的文件' : '请在对话中让助手保存文档，文件会出现在这里。'"
      />
      <article v-for="file in files" :key="file.path" class="file">
        <form v-if="canManage && editing === file.path" class="tools" @submit.prevent="changeFile(file, 'rename')">
          <NInput v-model:value="name" autofocus :input-props="{ 'aria-label': '新文件名' }" @keydown.esc.stop="editing = ''" />
          <NButton attr-type="submit" size="small" type="primary" :disabled="!name.trim() || busy">保存</NButton>
          <NButton size="small" @click="editing = ''">取消</NButton>
        </form>
        <template v-else>
          <div class="filename">
            <IconFileText :size="19" />
            <strong>{{ file.path }}</strong>
            <NButton size="small" secondary :disabled="busy" @click="getFile(file)">
              <template #icon><IconDownload :size="14" /></template>
              下载
            </NButton>
          </div>
          <p class="meta">{{ sizeLabel(file.size) }} · {{ new Date(file.modified).toLocaleString('zh-CN') }}</p>
          <div class="actions">
            <NButton v-if="canManage" text :disabled="busy" @click="editing = file.path; name = file.path.split('/').at(-1)!">重命名</NButton>
            <NPopconfirm
              v-if="canManage && file.shareable" positive-text="生成链接" negative-text="取消"
              @positive-click="changeFile(file, 'share')"
            >
              <template #trigger><NButton text :disabled="busy">分享</NButton></template>
              持链接的 WorkFollow 登录用户均可下载。链接在 {{ listing?.ttlDays }} 天后过期，修改、改名或删除原文会提前失效。
            </NPopconfirm>
            <RouterLink
              v-if="saved?.path === file.path"
              :to="{ path: '/notes', query: { view: 'all', note: saved.id } }"
              @click="open = false"
            >查看笔记</RouterLink>
            <NButton v-else-if="canManage && /\.(md|markdown)$/i.test(file.path)" text type="primary" :disabled="busy" @click="getFile(file, true)">
              保存到笔记
            </NButton>
            <NPopconfirm positive-text="确认删除" negative-text="取消" @positive-click="changeFile(file, 'delete')">
              <template #trigger><NButton text type="error" :disabled="busy">删除</NButton></template>
              确认删除原文？关联的新分享链接会立即失效。
            </NPopconfirm>
          </div>
          <div v-if="canManage && shared?.path === file.path" class="tools share">
            <NInput :value="shared.link" readonly :input-props="{ 'aria-label': '分享链接' }" />
            <NButton size="small" @click="copyLink(shared.link)">复制链接</NButton>
          </div>
        </template>
      </article>
    </NDrawerContent>
  </NDrawer>
</template>

<style scoped>
.tools, .filename, .actions {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.file {
  padding-block: var(--space-4);
  border-top: 1px solid var(--color-border-subtle);
}
.filename strong {
  flex: 1;
  min-width: 0;
  overflow-wrap: anywhere;
  font-size: var(--font-size-body);
  font-weight: var(--font-weight-semibold);
}
.meta, .error {
  color: var(--color-text-secondary);
  margin: var(--space-2) 0 var(--space-3);
  font-size: var(--font-size-caption);
}
.error { color: var(--color-danger); }
.actions { flex-wrap: wrap; gap: var(--space-4); }
.actions a { color: var(--color-accent); }
.share { margin-top: var(--space-3); }
</style>
