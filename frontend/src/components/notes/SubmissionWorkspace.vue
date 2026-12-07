<script setup lang="ts">
import {
  IconCheck, IconChevronDown, IconChevronRight, IconEdit, IconEye,
  IconExternalLink, IconMessageCircle, IconQuote, IconRotate, IconSettings, IconX,
} from '@tabler/icons-vue'
import dayjs from 'dayjs'
import { computed, nextTick, ref, watch } from 'vue'

import KnowledgeSnapshotComparison from '@/components/notes/KnowledgeSnapshotComparison.vue'
import KnowledgeSnapshotDocument from '@/components/notes/KnowledgeSnapshotDocument.vue'
import ReadonlyAttachmentPanel from '@/components/notes/ReadonlyAttachmentPanel.vue'
import { filterStandaloneAttachments } from '@/modules/editor/attachmentReferences'
import { snapshotNodes } from '@/modules/notes/knowledgeDiff'
import {
  fetchKnowledgeNote, fetchKnowledgeVersions,
  type KnowledgeCategory, type SubmissionReviewPayload, type TeamNote, type TeamNoteSubmission, type TeamNoteVersion,
} from '@/services/api'

const props = withDefaults(defineProps<{
  mode: 'mine' | 'review'
  submissions: TeamNoteSubmission[]
  selected: TeamNoteSubmission | null
  related?: TeamNote[]
  knowledge?: TeamNote[]
  categories?: KnowledgeCategory[]
  busy?: boolean
  hideIndex?: boolean
  reviewRefresh?: number
  reviewError?: string
}>(), {
  hideIndex: false,
})
const emit = defineEmits<{
  select: [submission: TeamNoteSubmission]
  withdraw: [submission: TeamNoteSubmission]
  resubmit: [submission: TeamNoteSubmission]
  openSource: [noteId: string]
  openKnowledge: [note: TeamNote]
  approve: [submission: TeamNoteSubmission, payload: SubmissionReviewPayload]
  revision: [submission: TeamNoteSubmission, reason: string]
  reject: [submission: TeamNoteSubmission, reason: string]
}>()

const comment = ref('')
const approvedTitle = ref('')
const approvedCategoryId = ref('')
const approvedTags = ref('')
const fullTextOpen = ref(false)
const publishSettingsOpen = ref(false)
const decisionOpen = ref(false)
const decisionAction = ref<'revision' | 'reject'>('revision')
const decisionTextarea = ref<HTMLTextAreaElement | null>(null)
const decisionTrigger = ref<HTMLButtonElement | null>(null)

const latestTarget = ref<TeamNote | null>(null)
const baseline = ref<TeamNoteVersion | null>(null)
const comparisonLoading = ref(false)
const comparisonError = ref(false)
const compareRetry = ref(0)

const updateReview = computed(() => props.mode === 'review' && props.selected?.submissionType === 'UPDATE')
const selectedTarget = computed(() => updateReview.value
  ? latestTarget.value
  : props.selected?.targetTeamNoteId
    ? props.knowledge?.find((item) => item.id === props.selected?.targetTeamNoteId) ?? null
    : null)
const snapshot = computed(() => props.selected && ({
  title: props.selected.snapshotTitle,
  contentJson: props.selected.snapshotContentJson,
  attachmentIds: props.selected.snapshotAttachmentIds,
}))
const reviewKey = computed(() => `${props.selected?.id ?? ''}:${props.selected?.revisionNo ?? ''}`)
const selectedVersion = computed(() => props.selected?.baseTeamNoteVersionNo)
const stale = computed(() => updateReview.value && latestTarget.value && selectedVersion.value != null
  && latestTarget.value.versionNo > selectedVersion.value)
const approvalBlocked = computed(() => updateReview.value && (
  comparisonLoading.value || !baseline.value || !latestTarget.value || latestTarget.value.versionNo !== selectedVersion.value
  || latestTarget.value.status !== 'PUBLISHED'
))
const unavailable = computed(() => {
  if (comparisonLoading.value) return '正在加载投稿基准版本…'
  if (comparisonError.value) return '读取投稿基准版本失败，请重新加载。'
  return selectedVersion.value == null ? '这份投稿缺少基准版本。' : `找不到投稿所依据的 V${selectedVersion.value} 快照。`
})

watch(() => [updateReview.value, reviewKey.value, props.reviewRefresh, compareRetry.value] as const, async (_, __, onCleanup) => {
  let cancelled = false
  onCleanup(() => { cancelled = true })
  latestTarget.value = null
  baseline.value = null
  comparisonError.value = false
  comparisonLoading.value = false
  const item = props.selected
  if (!updateReview.value || !item?.targetTeamNoteId) return
  comparisonLoading.value = true
  const [target, history] = await Promise.allSettled([
    fetchKnowledgeNote(item.targetTeamNoteId, item.teamId),
    fetchKnowledgeVersions(item.targetTeamNoteId, item.teamId),
  ])
  if (cancelled) return
  if (target.status === 'fulfilled') latestTarget.value = target.value
  if (history.status === 'fulfilled') baseline.value = history.value.find((version) =>
    version.teamNoteId === item.targetTeamNoteId && version.versionNo === item.baseTeamNoteVersionNo,
  ) ?? null
  comparisonError.value = target.status === 'rejected' || history.status === 'rejected'
  comparisonLoading.value = false
}, { immediate: true })

const visibleAttachments = computed(() => filterStandaloneAttachments(
  props.selected?.snapshotAttachments ?? [],
  props.selected?.snapshotContentJson,
))
const pendingCount = computed(() => props.submissions.filter((item) => (
  item.status === 'PENDING' || item.status === 'NEEDS_REVISION'
)).length)
const createBlockCount = computed(() => props.selected ? snapshotNodes(props.selected.snapshotContentJson.content).length : 0)
const createExcerpt = computed(() => {
  const plain = props.selected?.snapshotPlainText?.trim() ?? ''
  if (!plain) return ''
  return plain.length > 160 ? `${plain.slice(0, 160)}…` : plain
})
const publishSettingsSummary = computed(() => {
  const parts: string[] = []
  if (props.selected && approvedTitle.value.trim() && approvedTitle.value.trim() !== props.selected.snapshotTitle) {
    parts.push('已修改标题')
  }
  const categoryName = props.categories?.find((item) => item.id === approvedCategoryId.value)?.name ?? '未分类'
  parts.push(categoryName)
  const tagList = approvedTags.value.split(/[,，\s]+/).map((tag) => tag.trim()).filter(Boolean)
  parts.push(tagList.length ? `${tagList.length} 个标签` : '无标签')
  return parts.join(' · ')
})

watch(reviewKey, () => {
  comment.value = ''
  approvedTitle.value = props.selected?.snapshotTitle ?? ''
  approvedCategoryId.value = props.selected?.proposedCategoryId ?? ''
  approvedTags.value = props.selected?.proposedTagsJson.join(' ') ?? ''
  fullTextOpen.value = false
  publishSettingsOpen.value = false
  decisionOpen.value = false
  decisionAction.value = 'revision'
}, { immediate: true })

async function openDecision(action: 'revision' | 'reject' = 'revision') {
  decisionAction.value = action
  decisionOpen.value = true
  await nextTick()
  decisionTextarea.value?.focus()
}

async function cancelDecision() {
  decisionOpen.value = false
  comment.value = ''
  await nextTick()
  decisionTrigger.value?.focus()
}

function submitDecision() {
  if (!props.selected || props.busy || !comment.value.trim()) return
  const reason = comment.value.trim()
  if (decisionAction.value === 'revision') emit('revision', props.selected, reason)
  else emit('reject', props.selected, reason)
}

function approveSelected() {
  if (!props.selected || props.busy || approvalBlocked.value || !approvedTitle.value.trim()) return
  emit('approve', props.selected, {
    title: approvedTitle.value.trim() || props.selected.snapshotTitle,
    categoryId: approvedCategoryId.value || null,
    tags: approvedTags.value.split(/[,，\s]+/).map((tag) => tag.trim()).filter(Boolean),
    reason: null,
  })
}

const labels: Record<string, string> = {
  PENDING: '待审核', NEEDS_REVISION: '需要修改', APPROVED: '已发布', REJECTED: '已拒绝', WITHDRAWN: '已撤回',
}
</script>

<template>
  <section class="submission-workspace" :class="{ 'is-single-pane': hideIndex }">
    <aside v-if="!hideIndex" class="notes-column note-list-column submission-index">
      <header class="notes-column-header">
        <div>
          <h2>{{ mode === 'review' ? '知识审核' : '我的投稿' }}</h2>
          <small v-if="mode === 'mine' && pendingCount" class="submission-pending-summary">待处理 {{ pendingCount }} 条</small>
        </div>
        <span>{{ submissions.length }}</span>
      </header>
      <div class="note-list-items">
        <article v-for="item in submissions" :key="item.id" :class="{ active: selected?.id === item.id }">
          <button type="button" @click="emit('select', item)">
            <strong>{{ item.snapshotTitle }}</strong>
            <p><span class="submission-status" :class="item.status.toLowerCase()">{{ labels[item.status] }}</span> · 第 {{ item.revisionNo }} 版</p>
            <small>{{ dayjs(item.updatedAt).format('M月D日 HH:mm') }}</small>
          </button>
        </article>
        <p v-if="!submissions.length" class="notes-empty">暂无投稿</p>
      </div>
    </aside>

    <section class="notes-column editor-column submission-detail is-native-collab-detail">
      <div v-if="!selected" class="editor-empty">
        <span><IconEye :size="24" /></span>
        <strong>{{ mode === 'review' ? '选择一条待审核投稿' : '选择一条投稿记录' }}</strong>
        <p>{{ mode === 'review' ? '从左侧选择投稿查看变更差异并进行审核。' : '从左侧查看你提交给团队知识库的投稿进度与审核意见。' }}</p>
      </div>

      <template v-else>
        <header class="note-native-topbar collab-native-topbar">
          <div class="note-native-topbar-left">
            <span class="collab-native-crumb">
              {{ selected.submissionType === 'UPDATE' ? '更新投稿' : '新知识投稿' }}<span class="crumb-sep">/</span>第 {{ selected.revisionNo }} 版
            </span>
            <span class="submission-status status-pill" :class="selected.status.toLowerCase()">{{ labels[selected.status] }}</span>
          </div>
          <div class="note-native-topbar-right">
            <span class="collab-native-saved">{{ dayjs(selected.updatedAt).format('M月D日 HH:mm') }}</span>
          </div>
        </header>

        <div class="collab-native-scroll">
          <div class="collab-native-canvas" :class="{ 'is-wide-canvas': updateReview && fullTextOpen }">
            <h1 class="note-native-doc-title">{{ selected.snapshotTitle }}</h1>

            <div class="note-native-meta-strip review-meta-strip">
              <span class="meta-author">{{ selected.applicant.nickname }}</span>
              <template v-if="selected.submissionType === 'UPDATE'">
                <span>{{ selectedVersion == null ? '投稿基准缺失' : `基于 V${selectedVersion} → 本次投稿` }}</span>
                <button v-if="selectedTarget" type="button" class="review-inline-link" @click="emit('openKnowledge', selectedTarget)">
                  <IconExternalLink :size="13" />
                  <span>原知识：{{ selectedTarget.title }}（当前 V{{ selectedTarget.versionNo }}）</span>
                </button>
              </template>
              <template v-else>
                <span>共 {{ createBlockCount }} 段</span>
                <span v-if="selected.snapshotAttachmentIds.length">{{ selected.snapshotAttachmentIds.length }} 个附件</span>
              </template>
              <button
                v-if="mode === 'review'"
                type="button"
                class="review-disclosure-btn"
                :aria-expanded="fullTextOpen"
                @click="fullTextOpen = !fullTextOpen"
              >
                <IconEye :size="14" />
                <span>{{ fullTextOpen ? '收起全文' : '查看全文' }}</span>
              </button>
            </div>

            <section v-if="updateReview && snapshot" aria-label="团队知识更新对比">
              <KnowledgeSnapshotComparison
                :key="reviewKey"
                :before="baseline"
                :after="snapshot"
                :before-label="selectedVersion == null ? '投稿基准' : `投稿基准 V${selectedVersion}`"
                after-label="本次投稿快照"
                :unavailable="unavailable"
                :view-mode="fullTextOpen ? 'full' : 'diff'"
                hide-header
                @update:view-mode="fullTextOpen = $event === 'full'"
              />
            </section>
            <template v-else-if="mode === 'review'">
              <div v-if="!fullTextOpen" class="review-create-summary">
                <p :class="{ 'is-empty': !createExcerpt }">{{ createExcerpt || '正文为空。' }}</p>
                <button type="button" class="review-expand-link" @click="fullTextOpen = true">
                  <span>展开完整正文</span>
                  <IconChevronDown :size="14" />
                </button>
              </div>
              <KnowledgeSnapshotDocument
                v-else
                :content="selected.snapshotContentJson"
                :attachment-count="selected.snapshotAttachmentIds.length"
              />
            </template>
            <KnowledgeSnapshotDocument
              v-else
              :content="selected.snapshotContentJson"
              :attachment-count="selected.snapshotAttachmentIds.length"
            />

            <ReadonlyAttachmentPanel label="本次提交文件" :attachments="visibleAttachments" />

            <section v-if="mode === 'review' && related?.length" class="collab-native-related">
              <strong>可能相关知识</strong>
              <div class="collab-native-related-list">
                <button v-for="item in related" :key="item.id" type="button" @click="emit('openKnowledge', item)">{{ item.title }} · {{ item.category?.name ?? '未分类' }}</button>
              </div>
            </section>
          </div>
        </div>

        <section
          class="submission-review-dock"
          :class="{ 'is-decision-open': decisionOpen }"
          aria-label="审核状态与操作"
          @keydown.esc="decisionOpen && cancelDecision()"
        >
          <p v-if="mode === 'review' && reviewError" class="review-notice is-danger" role="alert">{{ reviewError }}</p>

          <div v-if="stale" class="review-notice is-conflict" role="alert">
            <div class="review-notice-copy">
              <strong>版本冲突 · 已禁用发布</strong>
              <p>当前已发布 V{{ latestTarget?.versionNo }}，本次投稿基于 V{{ selectedVersion }}。请退回修改，让投稿人撤回旧投稿，再从最新版创建更新草稿。</p>
            </div>
            <button
              v-if="selected.status === 'PENDING' && !decisionOpen"
              type="button"
              class="secondary-button review-conflict-action"
              @click="openDecision('revision')"
            >
              <IconEdit :size="14" />
              <span>退回修改</span>
            </button>
          </div>

          <div v-else-if="updateReview && !comparisonLoading && approvalBlocked" class="review-notice" role="status">
            <div class="review-notice-copy">
              <span>暂无法确认发布所需的基准版本，仍可查看投稿快照或退回修改。</span>
            </div>
            <button v-if="comparisonError" type="button" class="secondary-button" @click="compareRetry++">重新加载版本</button>
          </div>

          <div v-if="selected.submissionMessage" class="review-dock-note">
            <IconQuote :size="13" aria-hidden="true" />
            <strong>投稿说明</strong>
            <span>{{ selected.submissionMessage }}</span>
          </div>

          <div v-if="selected.reviewComment || selected.status !== 'PENDING'" class="review-dock-note is-review-result">
            <IconMessageCircle :size="13" aria-hidden="true" />
            <strong>审核结果</strong>
            <span class="submission-status status-pill" :class="selected.status.toLowerCase()">{{ labels[selected.status] }}</span>
            <span v-if="selected.reviewComment" class="review-dock-comment">{{ selected.reviewComment }}</span>
          </div>

          <div v-if="mode === 'review' && selected.status === 'PENDING'" class="review-settings-section" aria-label="发布设置">
            <button
              type="button"
              class="review-settings-trigger"
              :aria-expanded="publishSettingsOpen"
              @click="publishSettingsOpen = !publishSettingsOpen"
            >
              <span class="review-settings-label">
                <IconSettings :size="14" />
                <strong>发布设置</strong>
                <em>{{ publishSettingsSummary }}</em>
              </span>
              <span class="review-settings-caret">
                <span>{{ publishSettingsOpen ? '收起' : '编辑' }}</span>
                <IconChevronDown v-if="publishSettingsOpen" :size="14" />
                <IconChevronRight v-else :size="14" />
              </span>
            </button>
            <div v-if="publishSettingsOpen" class="review-settings-fields">
              <p class="review-meta-description">仅用于本次发布，投稿快照保留原样。</p>
              <label>
                <span>发布标题</span>
                <input v-model="approvedTitle" />
              </label>
              <label>
                <span>发布分类</span>
                <select v-model="approvedCategoryId">
                  <option value="">未分类</option>
                  <option v-for="category in categories" :key="category.id" :value="category.id">{{ category.name }}</option>
                </select>
              </label>
              <label>
                <span>发布标签</span>
                <input v-model="approvedTags" placeholder="空格或逗号分隔" />
              </label>
            </div>
          </div>

          <footer
            v-if="(mode === 'mine' && (selected.status === 'PENDING' || selected.status === 'NEEDS_REVISION')) || (mode === 'review' && selected.status === 'PENDING')"
            class="review-dock-actions"
          >
            <template v-if="mode === 'mine'">
              <button v-if="selected.status === 'PENDING' || (selected.status === 'NEEDS_REVISION' && selected.submissionType === 'UPDATE')" class="secondary-button" :disabled="busy" @click="emit('withdraw', selected)"><IconX :size="14" />撤回投稿</button>
              <button v-if="selected.status === 'NEEDS_REVISION'" class="secondary-button" @click="emit('openSource', selected.sourceNoteId)"><IconExternalLink :size="14" />打开原笔记</button>
              <button v-if="selected.status === 'NEEDS_REVISION'" class="primary-button" :disabled="busy" @click="emit('resubmit', selected)"><IconRotate :size="14" />重新提交快照</button>
            </template>

            <template v-else-if="selected.status === 'PENDING'">
              <template v-if="!decisionOpen">
                <button
                  ref="decisionTrigger"
                  type="button"
                  class="secondary-button"
                  :disabled="busy"
                  :aria-expanded="decisionOpen"
                  @click="openDecision('revision')"
                >
                  <IconEdit :size="14" />
                  <span>退回或拒绝</span>
                </button>
                <button
                  type="button"
                  class="primary-button"
                  :disabled="busy || approvalBlocked || !approvedTitle.trim()"
                  @click="approveSelected"
                >
                  <IconCheck :size="14" />
                  <span>通过并发布</span>
                </button>
              </template>

              <div v-else class="review-decision-panel" role="region" aria-label="退回或拒绝意见">
                <div class="review-decision-head">
                  <div class="review-decision-switch" role="group" aria-label="处理方式">
                    <button
                      type="button"
                      class="review-decision-tab"
                      :aria-pressed="decisionAction === 'revision'"
                      @click="decisionAction = 'revision'"
                    >退回修改</button>
                    <button
                      type="button"
                      class="review-decision-tab is-danger"
                      :aria-pressed="decisionAction === 'reject'"
                      @click="decisionAction = 'reject'"
                    >拒绝投稿</button>
                  </div>
                </div>
                <div class="review-decision-input-row">
                  <textarea
                    ref="decisionTextarea"
                    v-model="comment"
                    rows="2"
                    :placeholder="decisionAction === 'revision' ? '输入退回修改意见（必填）' : '输入拒绝原因（必填）'"
                    aria-label="审核意见"
                  />
                  <div class="review-decision-actions">
                    <button type="button" class="secondary-button" @click="cancelDecision">取消</button>
                    <button
                      type="button"
                      :class="decisionAction === 'reject' ? 'danger-button' : 'primary-button'"
                      :disabled="busy || !comment.trim()"
                      @click="submitDecision"
                    >
                      {{ decisionAction === 'revision' ? '确认退回修改' : '确认拒绝' }}
                    </button>
                  </div>
                </div>
              </div>
            </template>
          </footer>
        </section>
      </template>
    </section>
  </section>
</template>

<style scoped>
.review-notice {
  display: flex;
  align-items: center;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: var(--space-3);
  margin: 0 0 var(--space-3);
  padding: var(--space-3);
  border: 1px solid color-mix(in srgb, var(--color-warning) 35%, var(--color-border-subtle));
  border-inline-start: 3px solid var(--color-warning);
  border-radius: var(--radius-md);
  background: color-mix(in srgb, var(--color-warning) 8%, var(--color-bg-surface));
  font-size: var(--font-size-label);
}
.review-notice.is-danger {
  border-color: color-mix(in srgb, var(--color-danger) 35%, var(--color-border-subtle));
  border-inline-start-color: var(--color-danger);
  background: var(--color-danger-soft);
  color: var(--color-danger);
}
.review-notice-copy {
  flex: 1 1 260px;
  min-width: 0;
}
.review-notice-copy strong {
  display: block;
  color: var(--color-text-primary);
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-semibold);
}
.review-notice-copy p {
  margin: var(--space-1) 0 0;
  color: var(--color-text-secondary);
  line-height: var(--line-height-normal);
}
.review-conflict-action { flex: 0 0 auto; }

/* ---------- Topbar ---------- */
.crumb-sep {
  margin: 0 6px;
  color: var(--color-text-tertiary);
  opacity: .6;
  font-weight: var(--font-weight-regular, 400);
}
.status-pill {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  height: 20px;
  padding: 0 8px 0 7px;
  border-radius: var(--radius-full);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
  line-height: 1;
}
.status-pill::before {
  content: '';
  width: 6px;
  height: 6px;
  border-radius: var(--radius-circle);
  background: currentColor;
}

.review-meta-strip .review-disclosure-btn {
  margin-left: auto;
}

/* ---------- Fixed bottom review dock ---------- */
.submission-review-dock {
  flex: 0 0 auto;
  display: grid;
  gap: 8px;
  padding: 10px var(--pane-gutter, 36px);
  border-top: 1px solid var(--pane-hairline, color-mix(in srgb, var(--color-border-subtle) 65%, transparent));
  background: var(--note-native-paper, var(--color-bg-surface));
}
.submission-review-dock:empty { display: none; }
.submission-review-dock .review-notice { margin: 0; }
.submission-review-dock .review-settings-section {
  margin: 0;
  padding: 0;
  border-top: 0;
}
.review-dock-note {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 6px 8px;
  padding: 7px 10px;
  border-radius: var(--radius-md);
  background: color-mix(in srgb, var(--color-text-primary) 3.5%, transparent);
  color: var(--color-text-primary);
  font-size: var(--font-size-label);
  line-height: var(--line-height-normal);
}
.review-dock-note svg { flex: 0 0 auto; color: var(--color-text-tertiary); }
.review-dock-note strong {
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-semibold);
}
.review-dock-note.is-review-result {
  background: var(--review-comment-bg);
}
.review-dock-note.is-review-result svg,
.review-dock-note.is-review-result strong {
  color: var(--review-revision-fg);
}
.review-dock-comment {
  color: var(--color-text-primary);
  white-space: pre-wrap;
  word-break: break-word;
}
.review-dock-actions {
  display: flex;
  align-items: center;
  justify-content: flex-end;
  gap: 8px;
}
.submission-review-dock.is-decision-open .review-dock-actions {
  justify-content: stretch;
}
.review-inline-link {
  display: inline-flex;
  align-items: center;
  gap: 3px;
  border: 0;
  padding: 0;
  background: transparent;
  color: var(--color-accent);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
  cursor: pointer;
}
.review-inline-link:hover { text-decoration: underline; }

.review-disclosure-btn {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  height: 24px;
  padding: 0 10px;
  border: 0;
  border-radius: var(--radius-full);
  background: transparent;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
  cursor: pointer;
  transition: background-color var(--motion-duration-instant) var(--motion-ease),
    color var(--motion-duration-instant) var(--motion-ease);
}
.review-disclosure-btn:hover {
  background: var(--color-bg-hover);
  color: var(--color-text-primary);
}
.review-disclosure-btn[aria-expanded="true"] {
  background: var(--color-accent-soft);
  color: var(--color-accent);
}

/* ---------- Callouts ---------- */
.collab-native-callout {
  display: flex;
  align-items: flex-start;
  gap: 8px;
  margin: 0 0 12px;
  padding: 9px 12px;
  border: 0;
  border-radius: var(--radius-md);
  background: color-mix(in srgb, var(--color-text-primary) 3.5%, transparent);
}
.callout-icon {
  flex: 0 0 auto;
  display: inline-flex;
  align-items: center;
  margin-top: 2px;
  color: var(--color-text-tertiary);
}
.callout-body { min-width: 0; }
.collab-native-callout strong {
  display: block;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-semibold);
}
.collab-native-callout p {
  margin: 2px 0 0;
  color: var(--color-text-primary);
  font-size: var(--font-size-body-sm);
  line-height: var(--line-height-normal);
  white-space: pre-wrap;
  word-break: break-word;
}
.collab-native-callout.is-review-note {
  background: var(--review-comment-bg);
}
.collab-native-callout.is-review-note .callout-icon,
.collab-native-callout.is-review-note strong {
  color: var(--review-revision-fg);
}

/* ---------- Body excerpt ---------- */
.review-create-summary {
  padding: 6px 0 var(--space-2);
  display: grid;
  gap: 12px;
  justify-items: start;
}
.review-create-summary p {
  margin: 0;
  color: var(--color-text-primary);
  font-size: var(--note-native-body-size);
  line-height: var(--note-native-body-line-height);
  white-space: pre-wrap;
  display: -webkit-box;
  -webkit-line-clamp: 5;
  -webkit-box-orient: vertical;
  overflow: hidden;
}
.review-create-summary p.is-empty {
  color: var(--color-text-tertiary);
  font-style: italic;
}
.review-expand-link {
  display: inline-flex;
  align-items: center;
  gap: 3px;
  height: 26px;
  margin-left: -10px;
  padding: 0 10px;
  border: 0;
  border-radius: var(--radius-full);
  background: transparent;
  color: var(--color-accent);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
  cursor: pointer;
  transition: background-color var(--motion-duration-instant) var(--motion-ease);
}
.review-expand-link:hover { background: var(--color-accent-soft); }

.review-settings-section {
  margin-top: var(--space-4);
  padding-top: var(--space-2);
  border-top: 1px solid color-mix(in srgb, var(--color-border-subtle) 85%, transparent);
}
.review-settings-trigger {
  width: 100%;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  padding: var(--space-2) var(--space-1);
  border: 0;
  border-radius: var(--radius-sm);
  background: transparent;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  text-align: start;
  cursor: pointer;
  transition: background-color var(--motion-duration-instant) var(--motion-ease),
    color var(--motion-duration-instant) var(--motion-ease);
}
.review-settings-trigger:hover { background: var(--color-bg-hover); color: var(--color-text-primary); }
.review-settings-label {
  display: inline-flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
  min-width: 0;
}
.review-settings-label strong { color: var(--color-text-primary); font-weight: var(--font-weight-semibold); }
.review-settings-label em { color: var(--color-text-tertiary); font-style: normal; }
.review-settings-caret {
  flex: 0 0 auto;
  display: inline-flex;
  align-items: center;
  gap: 2px;
  color: var(--color-accent);
  font-weight: var(--font-weight-medium);
}

.review-settings-fields {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(160px, 1fr));
  gap: var(--space-2) var(--space-3);
  margin-top: var(--space-2);
  padding: var(--space-3);
  border: 1px solid color-mix(in srgb, var(--color-border-subtle) 85%, transparent);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
}
.review-meta-description {
  grid-column: 1 / -1;
  margin: 0;
  color: var(--color-text-tertiary);
  font-size: var(--font-size-caption);
}
.review-settings-fields label {
  display: grid;
  gap: var(--space-1);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
}
.review-settings-fields input,
.review-settings-fields select {
  min-width: 0;
  min-height: 32px;
  padding: 0 var(--space-2);
  border: 1px solid var(--color-border);
  border-radius: var(--radius-sm);
  background: var(--color-bg-surface);
  color: var(--color-text-primary);
  font-size: var(--font-size-label);
}

.submission-actions-footer.is-decision-open {
  justify-content: stretch;
}
.review-decision-panel {
  width: 100%;
  display: grid;
  gap: var(--space-2);
}
.review-decision-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
}
.review-decision-switch {
  display: inline-flex;
  gap: 2px;
  padding: 2px;
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
}
.review-decision-tab {
  height: 26px;
  padding: 0 var(--space-3);
  border: 0;
  border-radius: var(--radius-sm);
  background: transparent;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-weight: var(--font-weight-medium);
  cursor: pointer;
}
.review-decision-tab[aria-pressed="true"] {
  background: var(--color-bg-surface);
  color: var(--color-accent);
  box-shadow: var(--shadow-xs);
}
.review-decision-tab.is-danger[aria-pressed="true"] {
  color: var(--color-danger);
}


.review-decision-input-row {
  display: flex;
  align-items: flex-end;
  gap: var(--space-2);
}
.review-decision-input-row textarea {
  flex: 1 1 auto;
  min-width: 0;
  padding: var(--space-2);
  border: 1px solid var(--color-border);
  border-radius: var(--radius-sm);
  background: var(--color-bg-surface);
  color: var(--color-text-primary);
  font-size: var(--font-size-label);
}
.review-decision-actions {
  flex: 0 0 auto;
  display: flex;
  gap: var(--space-2);
}

@media (max-width: 780px) {
  .review-decision-input-row { flex-direction: column; align-items: stretch; }
  .review-decision-actions { justify-content: flex-end; }
}
</style>
