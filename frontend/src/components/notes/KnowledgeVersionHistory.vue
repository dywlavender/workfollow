<script setup lang="ts">
import { IconArrowLeft, IconGitCompare, IconX } from '@tabler/icons-vue'
import dayjs from 'dayjs'
import { computed, nextTick, ref, watch } from 'vue'

import KnowledgeSnapshotComparison from '@/components/notes/KnowledgeSnapshotComparison.vue'
import KnowledgeSnapshotDocument from '@/components/notes/KnowledgeSnapshotDocument.vue'
import { useDialogEscape } from '@/composables/useDialogEscape'
import { fetchKnowledgeVersions, type TeamNoteVersion } from '@/services/api'

const props = defineProps<{ note: { id: string; title: string } | null; teamId?: string }>()
const emit = defineEmits<{ close: [] }>()

const dialogRef = ref<HTMLElement | null>(null)
const closeButtonRef = ref<HTMLButtonElement | null>(null)
const compareButtonRef = ref<HTMLButtonElement | null>(null)
const backButtonRef = ref<HTMLButtonElement | null>(null)
const olderSelectRef = ref<HTMLSelectElement | null>(null)

const versions = ref<TeamNoteVersion[]>([])
const loading = ref(false)
const error = ref(false)
const retry = ref(0)
const mode = ref<'preview' | 'compare'>('preview')
const compareView = ref<'diff' | 'full'>('diff')
const selected = ref<number>()
const older = ref<number>()
const newer = ref<number>()

let previousFocus: HTMLElement | null = null

const selectedVersion = computed(() => versions.value.find((version) => version.versionNo === selected.value))
const olderVersion = computed(() => versions.value.find((version) => version.versionNo === older.value))
const newerVersion = computed(() => versions.value.find((version) => version.versionNo === newer.value))
const canCompare = computed(() => versions.value.length >= 2)
const showHistoricalTitle = computed(() => Boolean(
  selectedVersion.value?.title && selectedVersion.value.title !== props.note?.title,
))

function closeHistory() {
  emit('close')
}

useDialogEscape(() => Boolean(props.note), closeHistory)

function getFocusableElements(): HTMLElement[] {
  const root = dialogRef.value
  if (!root) return []
  const selector = [
    'button:not([disabled])',
    'select:not([disabled])',
    'input:not([disabled])',
    'textarea:not([disabled])',
    'a[href]',
    '[tabindex]:not([tabindex="-1"])',
  ].join(', ')
  return Array.from(root.querySelectorAll<HTMLElement>(selector)).filter((element) => {
    if (element.hasAttribute('hidden')) return false
    if (typeof window !== 'undefined') {
      const style = window.getComputedStyle(element)
      if (style.display === 'none' || style.visibility === 'hidden') return false
    }
    return element.getClientRects().length > 0
  })
}

function focusInitialControl() {
  const root = dialogRef.value
  if (!root) return
  const activeVersion = root.querySelector<HTMLButtonElement>('.history-version-item[aria-current="true"]:not([disabled])')
  if (activeVersion) {
    activeVersion.focus()
    return
  }
  const focusable = getFocusableElements()
  ;(focusable[0] ?? closeButtonRef.value ?? root).focus()
}

function onDialogKeydown(event: KeyboardEvent) {
  if (event.key !== 'Tab') return
  const focusable = getFocusableElements()
  if (!focusable.length) {
    event.preventDefault()
    dialogRef.value?.focus()
    return
  }
  const active = document.activeElement instanceof HTMLElement ? document.activeElement : null
  const index = active ? focusable.indexOf(active) : -1
  if (event.shiftKey) {
    if (index <= 0) {
      event.preventDefault()
      focusable[focusable.length - 1].focus()
    }
  } else if (index === -1 || index >= focusable.length - 1) {
    event.preventDefault()
    focusable[0].focus()
  }
}

watch(() => Boolean(props.note), async (open, wasOpen) => {
  if (typeof document === 'undefined') return
  if (open && !wasOpen) {
    previousFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null
    await nextTick()
    focusInitialControl()
  } else if (!open && wasOpen) {
    const target = previousFocus
    previousFocus = null
    await nextTick()
    if (target?.isConnected) target.focus()
  }
})

watch(() => [props.note?.id, props.teamId, retry.value] as const, async ([id, teamId], _, onCleanup) => {
  let cancelled = false
  onCleanup(() => { cancelled = true })
  versions.value = []
  selected.value = older.value = newer.value = undefined
  mode.value = 'preview'
  compareView.value = 'diff'
  error.value = false
  loading.value = Boolean(id && teamId)
  if (!id || !teamId) return
  try {
    const snapshots = await fetchKnowledgeVersions(id, teamId)
    if (cancelled) return
    versions.value = [...snapshots].sort((first, second) => second.versionNo - first.versionNo)
    selected.value = newer.value = versions.value[0]?.versionNo
    older.value = versions.value[1]?.versionNo
  } catch {
    if (!cancelled) error.value = true
  } finally {
    if (!cancelled) {
      loading.value = false
      await nextTick()
      if (props.note && typeof document !== 'undefined') {
        const active = document.activeElement
        if (!active || active === document.body || active === dialogRef.value || active === closeButtonRef.value) {
          focusInitialControl()
        }
      }
    }
  }
}, { immediate: true })

async function enterCompare() {
  if (!canCompare.value) return
  const latestNo = versions.value[0].versionNo
  const currentNo = selected.value ?? latestNo
  if (currentNo === latestNo) {
    older.value = versions.value[1].versionNo
    newer.value = latestNo
  } else {
    older.value = Math.min(currentNo, latestNo)
    newer.value = Math.max(currentNo, latestNo)
  }
  compareView.value = 'diff'
  mode.value = 'compare'
  await nextTick()
  ;(olderSelectRef.value ?? backButtonRef.value)?.focus()
}

async function exitCompare() {
  mode.value = 'preview'
  await nextTick()
  ;(compareButtonRef.value ?? closeButtonRef.value)?.focus()
}

function selectVersion(versionNo: number) {
  selected.value = versionNo
  mode.value = 'preview'
}

// The two selectors accept either version. Always compare old → new.
function chooseVersion(side: 'older' | 'newer', event: Event) {
  const number = Number((event.target as HTMLSelectElement).value)
  const other = side === 'older' ? newer.value : older.value
  if (other === undefined || number === other) return
  older.value = Math.min(number, other)
  newer.value = Math.max(number, other)
}
</script>

<template>
  <Teleport to="body">
    <div v-if="note" class="dialog-backdrop" @mousedown.self="closeHistory">
      <section
        ref="dialogRef"
        class="note-collab-dialog knowledge-history"
        role="dialog"
        aria-modal="true"
        aria-labelledby="knowledge-history-heading"
        tabindex="-1"
        @keydown="onDialogKeydown"
      >
        <header class="history-dialog-header">
          <div class="history-dialog-title">
            <h2 id="knowledge-history-heading">知识版本</h2>
            <p v-if="note.title" :title="note.title">{{ note.title }}</p>
          </div>
          <button ref="closeButtonRef" type="button" class="history-close-btn" aria-label="关闭知识版本" @click="closeHistory">
            <IconX :size="18" />
          </button>
        </header>

        <p v-if="loading" class="history-message" role="status">正在加载历史版本…</p>
        <div v-else-if="error" class="history-message">
          <p role="alert">历史版本加载失败。</p>
          <button type="button" class="secondary-button" @click="retry++">重新加载</button>
        </div>
        <p v-else-if="!versions.length" class="history-message" role="status">暂无已发布的历史版本。</p>

        <div v-else class="history-body">
          <nav class="history-versions" aria-label="已发布版本">
            <button
              v-for="(version, index) in versions"
              :key="version.id"
              type="button"
              class="history-version-item"
              :class="{ 'is-compared': mode === 'compare' && (version.versionNo === older || version.versionNo === newer) }"
              :aria-current="mode === 'preview' && selected === version.versionNo ? 'true' : undefined"
              @click="selectVersion(version.versionNo)"
            >
              <strong>
                <span>V{{ version.versionNo }}</span>
                <em v-if="index === 0" class="history-latest-tag">最新</em>
              </strong>
              <span>{{ dayjs(version.createdAt).format('YYYY/M/D HH:mm') }}</span>
            </button>
          </nav>

          <div class="history-content">
            <template v-if="mode === 'preview' && selectedVersion">
              <div class="history-pane-bar">
                <div class="history-pane-meta">
                  <div class="history-pane-version-line">
                    <h3>V{{ selectedVersion.versionNo }}</h3>
                    <span>{{ dayjs(selectedVersion.createdAt).format('YYYY/M/D HH:mm') }}</span>
                  </div>
                  <p v-if="showHistoricalTitle" class="history-version-title" :title="selectedVersion.title">
                    当时标题：{{ selectedVersion.title }}
                  </p>
                </div>
                <button
                  ref="compareButtonRef"
                  type="button"
                  class="secondary-button history-compare-btn"
                  :disabled="!canCompare"
                  :title="canCompare ? '对比任意两个历史版本' : '只有一个已发布版本，暂不能对比'"
                  @click="enterCompare"
                >
                  <IconGitCompare :size="15" />
                  <span>对比</span>
                </button>
              </div>
              <article class="history-preview" aria-label="历史正文预览">
                <KnowledgeSnapshotDocument
                  :content="selectedVersion.contentJson"
                  :attachment-count="selectedVersion.attachmentIds.length"
                />
              </article>
            </template>

            <template v-else-if="mode === 'compare' && olderVersion && newerVersion">
              <div class="history-pane-bar is-compare">
                <button ref="backButtonRef" type="button" class="secondary-button history-back-btn" @click="exitCompare">
                  <IconArrowLeft :size="15" />
                  <span>返回 V{{ selected }}</span>
                </button>
                <div class="history-pair" role="group" aria-label="选择对比版本">
                  <select ref="olderSelectRef" :value="older" aria-label="较旧版本" @change="chooseVersion('older', $event)">
                    <option v-for="version in versions" :key="version.id" :value="version.versionNo" :disabled="version.versionNo === newer">V{{ version.versionNo }}</option>
                  </select>
                  <span class="history-pair-arrow" aria-hidden="true">→</span>
                  <select :value="newer" aria-label="较新版本" @change="chooseVersion('newer', $event)">
                    <option v-for="version in versions" :key="version.id" :value="version.versionNo" :disabled="version.versionNo === older">V{{ version.versionNo }}</option>
                  </select>
                </div>
                <button
                  type="button"
                  class="secondary-button history-full-toggle"
                  :aria-pressed="compareView === 'full'"
                  @click="compareView = compareView === 'full' ? 'diff' : 'full'"
                >
                  {{ compareView === 'full' ? '只看差异' : '查看全文' }}
                </button>
              </div>
              <div class="history-compare-body">
                <KnowledgeSnapshotComparison
                  :before="olderVersion"
                  :after="newerVersion"
                  :before-label="`V${olderVersion.versionNo}`"
                  :after-label="`V${newerVersion.versionNo}`"
                  :view-mode="compareView"
                  hide-header
                  @update:view-mode="compareView = $event"
                />
              </div>
            </template>
          </div>
        </div>
      </section>
    </div>
  </Teleport>
</template>

<style scoped>
.knowledge-history {
  width: min(960px, calc(100vw - 32px));
  height: min(84dvh, 780px);
  display: flex;
  flex-direction: column;
  overflow: hidden;
  outline: none;
}

.history-dialog-header {
  flex: 0 0 auto;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
  padding: var(--space-3) var(--space-4);
  border-bottom: 1px solid var(--color-border-subtle);
}

.history-dialog-title {
  min-width: 0;
  display: flex;
  align-items: baseline;
  gap: var(--space-2);
}

.history-dialog-title h2 {
  margin: 0;
  flex: 0 0 auto;
  font-size: var(--font-size-title-sm);
}

.history-dialog-title p {
  margin: 0;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
}

.history-close-btn {
  flex: 0 0 auto;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 30px;
  height: 30px;
  border: 0;
  border-radius: var(--radius-sm);
  background: transparent;
  color: var(--color-text-secondary);
  cursor: pointer;
}
.history-close-btn:hover { background: var(--color-bg-hover); color: var(--color-text-primary); }

.history-message {
  padding: var(--space-5);
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
}

.history-body {
  flex: 1 1 auto;
  min-height: 0;
  display: grid;
  grid-template-columns: 184px minmax(0, 1fr);
}

.history-versions {
  min-height: 0;
  overflow-y: auto;
  padding: var(--space-3) var(--space-2);
  border-inline-end: 1px solid var(--color-border-subtle);
  display: flex;
  flex-direction: column;
  gap: 2px;
}

.history-version-item {
  display: grid;
  gap: 2px;
  width: 100%;
  padding: var(--space-2);
  border: 0;
  border-radius: var(--radius-sm);
  background: transparent;
  text-align: start;
  color: var(--color-text-primary);
  cursor: pointer;
}
.history-version-item:hover { background: var(--color-bg-hover); }
.history-version-item[aria-current="true"] {
  background: var(--color-accent-soft);
  color: var(--color-accent);
}
.history-version-item.is-compared {
  background: var(--color-bg-subtle);
}
.history-version-item strong {
  display: flex;
  align-items: center;
  gap: var(--space-1);
  font-size: var(--font-size-body-sm);
  font-weight: var(--font-weight-semibold);
}
.history-latest-tag {
  padding: 0 5px;
  border-radius: var(--radius-full);
  background: var(--color-accent-soft);
  color: var(--color-accent);
  font-size: var(--font-size-micro);
  font-style: normal;
  font-weight: var(--font-weight-medium);
}
.history-version-item > span {
  color: var(--color-text-tertiary);
  font-size: var(--font-size-micro);
  font-variant-numeric: tabular-nums;
}

.history-content {
  min-width: 0;
  min-height: 0;
  display: flex;
  flex-direction: column;
  overflow: hidden;
}

.history-pane-bar {
  flex: 0 0 auto;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-3);
  padding: var(--space-3) var(--space-4);
  border-bottom: 1px solid var(--color-border-subtle);
}

.history-pane-meta {
  min-width: 0;
  display: flex;
  flex-direction: column;
  gap: 2px;
}
.history-pane-version-line {
  display: flex;
  align-items: baseline;
  gap: var(--space-2);
}
.history-pane-version-line h3 {
  margin: 0;
  font-size: var(--font-size-title-sm);
  font-weight: var(--font-weight-semibold);
}
.history-pane-version-line span {
  color: var(--color-text-tertiary);
  font-size: var(--font-size-caption);
  font-variant-numeric: tabular-nums;
}
.history-version-title {
  margin: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}

.history-pane-bar.is-compare {
  flex-wrap: wrap;
  gap: var(--space-2);
}

.history-pair {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
}
.history-pair select {
  min-height: 30px;
  padding: 0 var(--space-2);
  border: 1px solid var(--color-border);
  border-radius: var(--radius-sm);
  background: var(--color-bg-surface);
  color: var(--color-text-primary);
  font-size: var(--font-size-label);
}
.history-pair-arrow {
  color: var(--color-text-tertiary);
  font-size: var(--font-size-label);
}

.history-full-toggle[aria-pressed="true"] {
  background: var(--color-accent-soft);
  color: var(--color-accent);
  border-color: color-mix(in srgb, var(--color-accent) 40%, transparent);
}

.history-preview,
.history-compare-body {
  flex: 1 1 auto;
  min-height: 0;
  overflow-y: auto;
  padding: var(--space-4);
}

@media (max-width: 1120px) {
  .history-body { grid-template-columns: 156px minmax(0, 1fr); }
}

@media (max-width: 640px) {
  .history-body { grid-template-columns: minmax(0, 1fr); }
  .history-versions {
    flex-direction: row;
    overflow-x: auto;
    border-inline-end: 0;
    border-bottom: 1px solid var(--color-border-subtle);
  }
  .history-version-item { min-width: 128px; flex: 0 0 auto; }
}
</style>
