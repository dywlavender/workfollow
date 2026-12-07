<script setup lang="ts">
import { computed, ref } from 'vue'

import KnowledgeSnapshotDocument from '@/components/notes/KnowledgeSnapshotDocument.vue'
import { changedText, compareKnowledgeSnapshots, type KnowledgeSnapshot } from '@/modules/notes/knowledgeDiff'

const props = withDefaults(defineProps<{
  before: KnowledgeSnapshot | null
  after: KnowledgeSnapshot
  beforeLabel: string
  afterLabel: string
  unavailable?: string
  /** 受控对比视图模式；不传时由组件内部维护。 */
  viewMode?: 'diff' | 'full'
  /** 由外层提供统一头部与切换入口时隐藏组件自身顶栏，避免重复标签与按钮。 */
  hideHeader?: boolean
}>(), {
  viewMode: undefined,
  hideHeader: false,
})

const emit = defineEmits<{
  'update:viewMode': [mode: 'diff' | 'full']
}>()

const localMode = ref<'diff' | 'full'>('diff')
const mode = computed<'diff' | 'full'>(() => props.viewMode ?? localMode.value)

function setMode(next: 'diff' | 'full') {
  if (props.viewMode === undefined) localMode.value = next
  emit('update:viewMode', next)
}

const result = computed(() => props.before ? compareKnowledgeSnapshots(props.before, props.after) : null)
const changes = computed(() => result.value?.changes.map((change) => ({
  ...change,
  emphasis: change.kind === 'modified' ? changedText(change.before, change.after) : null,
})) ?? [])
const hasChanges = computed(() => {
  const value = result.value
  return Boolean(value && (value.titleChanged || value.changes.length || value.structureChanged
    || value.attachments.added || value.attachments.removed || value.metadataChanged || value.limited))
})
const labels = { added: '新增', deleted: '删除', modified: '修改' }
</script>

<template>
  <div class="snapshot-comparison">
    <div v-if="!hideHeader" class="snapshot-comparison-bar">
      <p>{{ beforeLabel }} → {{ afterLabel }}</p>
      <div class="snapshot-view-switch" role="group" aria-label="对比视图">
        <button type="button" class="secondary-button" :aria-pressed="mode === 'diff'" @click="setMode('diff')">差异</button>
        <button type="button" class="secondary-button" :aria-pressed="mode === 'full'" @click="setMode('full')">并排全文</button>
      </div>
    </div>

    <div v-if="mode === 'full'" class="snapshot-full-pair">
      <article>
        <header class="snapshot-pane-head">
          <h3>{{ beforeLabel }}</h3>
        </header>
        <template v-if="before">
          <h4>{{ before.title }}</h4>
          <KnowledgeSnapshotDocument :content="before.contentJson" :attachment-count="before.attachmentIds.length" />
        </template>
        <p v-else class="snapshot-status" role="status">{{ unavailable || '无法取得基准快照，暂不能比较。' }}</p>
      </article>
      <article>
        <header class="snapshot-pane-head">
          <h3>{{ afterLabel }}</h3>
        </header>
        <h4>{{ after.title }}</h4>
        <KnowledgeSnapshotDocument :content="after.contentJson" :attachment-count="after.attachmentIds.length" />
      </article>
    </div>

    <p v-else-if="!result" class="snapshot-status" role="status">
      {{ unavailable || '无法取得基准快照，暂不能比较。' }}
    </p>

    <div v-else class="snapshot-diff-list">
      <p v-if="!hasChanges" class="snapshot-status" role="status">两份快照内容一致，没有发现变化。</p>

      <article v-if="result.titleChanged && before" class="snapshot-change is-modified">
        <span class="snapshot-change-badge">标题</span>
        <div class="snapshot-change-body">
          <p class="was"><del>{{ before.title }}</del></p>
          <p class="now"><ins>{{ after.title }}</ins></p>
        </div>
      </article>

      <div v-if="result.limited" class="snapshot-inline-note" role="status">
        <span>正文差异范围过大，未生成段落差异。</span>
        <button type="button" class="snapshot-inline-link" @click="setMode('full')">查看全文</button>
      </div>

      <article v-for="(change, index) in changes" :key="index" class="snapshot-change" :class="`is-${change.kind}`">
        <span class="snapshot-change-badge">{{ labels[change.kind] }}</span>
        <div class="snapshot-change-body">
          <p v-if="change.kind === 'deleted'" class="was"><del>{{ change.before }}</del></p>
          <p v-if="change.kind === 'added'" class="now"><ins>{{ change.after }}</ins></p>
          <template v-if="change.emphasis">
            <p class="was">{{ change.emphasis.prefix }}<del>{{ change.emphasis.before }}</del>{{ change.emphasis.suffix }}</p>
            <p class="now">{{ change.emphasis.prefix }}<ins>{{ change.emphasis.after }}</ins>{{ change.emphasis.suffix }}</p>
          </template>
        </div>
      </article>

      <div v-if="result.structureChanged" class="snapshot-inline-note" role="status">
        <span>正文格式、结构或嵌入内容有变化，段落差异仅展示纯文字。</span>
        <button type="button" class="snapshot-inline-link" @click="setMode('full')">查看全文</button>
      </div>

      <div v-if="result.attachments.added || result.attachments.removed || result.metadataChanged" class="snapshot-meta-notes">
        <span v-if="result.attachments.added || result.attachments.removed">
          附件变化：新增 {{ result.attachments.added }} 个，移除 {{ result.attachments.removed }} 个
        </span>
        <span v-if="result.metadataChanged">分类或标签有变化</span>
      </div>
    </div>
  </div>
</template>

<style scoped>
.snapshot-comparison { min-width: 0; }
.snapshot-comparison-bar {
  display: flex;
  justify-content: space-between;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
  padding-bottom: var(--space-3);
}
.snapshot-comparison-bar p {
  margin: 0;
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-medium);
}
.snapshot-view-switch { display: flex; gap: var(--space-1); }
.snapshot-view-switch button[aria-pressed="true"] { background: var(--color-accent-soft); color: var(--color-accent); }

.snapshot-status {
  margin: 0;
  padding: var(--space-3) var(--space-4);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
  font-size: var(--font-size-label);
}

.snapshot-diff-list {
  display: flex;
  flex-direction: column;
  gap: var(--space-2);
}

.snapshot-change {
  display: grid;
  grid-template-columns: auto minmax(0, 1fr);
  align-items: start;
  gap: var(--space-2);
  min-width: 0;
  padding: var(--space-2) var(--space-3);
  border: 1px solid var(--color-border-subtle);
  border-inline-start-width: 3px;
  border-radius: var(--radius-md);
  background: var(--color-bg-surface);
  overflow-wrap: anywhere;
}
.snapshot-change.is-added { border-inline-start-color: var(--color-success); }
.snapshot-change.is-deleted { border-inline-start-color: var(--color-danger); }
.snapshot-change.is-modified { border-inline-start-color: var(--color-accent); }

.snapshot-change-badge {
  display: inline-flex;
  align-items: center;
  height: 20px;
  margin-top: 2px;
  padding: 0 var(--space-2);
  border-radius: var(--radius-xs);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
  font-size: var(--font-size-micro);
  font-weight: var(--font-weight-medium);
  white-space: nowrap;
}
.snapshot-change.is-added .snapshot-change-badge {
  background: color-mix(in srgb, var(--color-success) 14%, transparent);
  color: var(--color-success);
}
.snapshot-change.is-deleted .snapshot-change-badge {
  background: color-mix(in srgb, var(--color-danger) 12%, transparent);
  color: var(--color-danger);
}
.snapshot-change.is-modified .snapshot-change-badge {
  background: var(--color-accent-soft);
  color: var(--color-accent);
}

.snapshot-change-body {
  min-width: 0;
  font-size: var(--font-size-body-sm);
  line-height: var(--line-height-normal);
}
.snapshot-change-body p { margin: 0; white-space: pre-wrap; }
.snapshot-change-body p + p { margin-top: var(--space-1); }
.snapshot-change-body del,
.snapshot-change-body ins {
  padding: 1px 3px;
  border-radius: var(--radius-xs);
  text-decoration: none;
}
.snapshot-change-body del {
  background: color-mix(in srgb, var(--color-danger) 14%, transparent);
  text-decoration: line-through;
}
.snapshot-change-body ins {
  background: color-mix(in srgb, var(--color-success) 16%, transparent);
}

.snapshot-inline-note {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-2);
  padding: var(--space-2) var(--space-3);
  border-radius: var(--radius-sm);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}
.snapshot-inline-link {
  border: 0;
  padding: 0;
  background: transparent;
  color: var(--color-accent);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
  cursor: pointer;
}
.snapshot-inline-link:hover { text-decoration: underline; }

.snapshot-meta-notes {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
}

.snapshot-full-pair {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: var(--space-3);
}
.snapshot-full-pair article {
  min-width: 0;
  padding: var(--space-3);
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  background: var(--color-bg-surface);
  overflow-wrap: anywhere;
}
.snapshot-pane-head {
  padding-bottom: var(--space-2);
  margin-bottom: var(--space-2);
  border-bottom: 1px solid var(--color-border-subtle);
}
.snapshot-pane-head h3 {
  margin: 0;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-semibold);
}
.snapshot-full-pair h4 {
  margin: 0 0 var(--space-3);
  font-size: var(--font-size-title-sm);
}

@media (max-width: 760px) {
  .snapshot-full-pair { grid-template-columns: minmax(0, 1fr); }
}
</style>
