<script setup lang="ts">
import {
  IconArrowsSort, IconBook, IconChevronRight, IconEdit, IconFilePlus, IconFileText,
  IconFolder, IconFolderPlus, IconInbox, IconLayoutGrid, IconPlus, IconSearch, IconSend, IconShare, IconShieldCheck,
  IconTrash, IconUpload, IconX,
} from '@tabler/icons-vue'
import dayjs from 'dayjs'
import { computed, ref, watch } from 'vue'

import { useClickOutside } from '@/composables/useClickOutside'
import { useDialogEscape } from '@/composables/useDialogEscape'
import type {
  Folder, KnowledgeCategory, NoteListItem, SharedByMeNote, SharedNote,
  TeamNoteListItem, TeamNoteSubmission,
} from '@/services/api'

export type NoteView = 'recent' | 'all' | 'inbox' | 'favorites' | 'shared' | 'sharedByMe' | 'knowledge' | 'submissions' | 'review'
export type TeamSection = 'knowledge' | 'shared' | 'sharedByMe' | 'submissions' | 'review'

const props = withDefaults(defineProps<{
  view: NoteView
  folders: Folder[]
  selectedFolderId: string | null
  hasTeam: boolean
  canReview: boolean
  categories: KnowledgeCategory[]
  selectedCategoryId: string | null
  allCount?: number
  unfiledCount?: number
  favoriteCount?: number
  folderCounts?: Record<string, number>
  sharedCount?: number
  sharedByMeCount?: number
  knowledgeCount?: number
  submissionsCount?: number
  submissionsPendingCount?: number
  reviewPendingCount?: number
  personal?: boolean
  notes?: NoteListItem[]
  selectedNoteId?: string | null
  sharedNotes?: SharedNote[]
  selectedSharedId?: string | null
  sharedByMeNotes?: SharedByMeNote[]
  knowledgeItems?: TeamNoteListItem[]
  selectedKnowledgeId?: string | null
  knowledgeStatusFilter?: 'published' | 'archived'
  submissions?: TeamNoteSubmission[]
  mySubmissions?: TeamNoteSubmission[]
  reviewSubmissions?: TeamNoteSubmission[]
  selectedSubmissionId?: string | null
  search?: string
  loading?: boolean
  sectionLoading?: Partial<Record<TeamSection, boolean>>
}>(), {
  personal: false,
  notes: () => [],
  selectedNoteId: null,
  sharedNotes: () => [],
  selectedSharedId: null,
  sharedByMeNotes: () => [],
  knowledgeItems: () => [],
  selectedKnowledgeId: null,
  knowledgeStatusFilter: 'published',
  submissions: () => [],
  mySubmissions: undefined,
  reviewSubmissions: undefined,
  selectedSubmissionId: null,
  search: '',
  loading: false,
  sectionLoading: () => ({}),
})
const emit = defineEmits<{
  view: [view: NoteView]
  expandTeam: [section: TeamSection]
  folder: [id: string | null]
  category: [id: string | null]
  createCategory: []
  renameCategory: [category: KnowledgeCategory]
  removeCategory: [category: KnowledgeCategory]
  createFolder: [parentId: string | null]
  renameFolder: [folder: Folder]
  removeFolder: [folder: Folder]
  openSearch: []
  selectNote: [note: NoteListItem]
  selectShared: [note: SharedNote]
  selectSharedByMe: [note: SharedByMeNote]
  selectKnowledge: [note: TeamNoteListItem]
  createKnowledge: []
  knowledgeStatusFilter: [value: 'published' | 'archived']
  selectSubmission: [submission: TeamNoteSubmission, mode: 'submissions' | 'review']
  createNote: []
  openTemplates: []
  openImport: []
  updateSearch: [value: string]
  removeNote: [note: NoteListItem]
}>()

const createMenuOpen = ref(false)
const createMenuHost = ref<HTMLElement | null>(null)
useClickOutside(createMenuHost, createMenuOpen, () => { createMenuOpen.value = false })
useDialogEscape(() => createMenuOpen.value, () => { createMenuOpen.value = false })

const sortMode = ref<'updated' | 'title'>('updated')
const sortMenuOpen = ref(false)
const sortMenuHost = ref<HTMLElement | null>(null)
useClickOutside(sortMenuHost, sortMenuOpen, () => { sortMenuOpen.value = false })
useDialogEscape(() => sortMenuOpen.value, () => { sortMenuOpen.value = false })

function chooseCreate(action: 'blank' | 'template' | 'import' | 'folder' | 'knowledge' | 'category') {
  createMenuOpen.value = false
  if (action === 'blank') emit('createNote')
  else if (action === 'template') emit('openTemplates')
  else if (action === 'import') emit('openImport')
  else if (action === 'folder') emit('createFolder', null)
  else if (action === 'knowledge') emit('createKnowledge')
  else emit('createCategory')
}

const searchQuery = computed(() => props.search.trim())
const normalizedSearch = computed(() => searchQuery.value.toLocaleLowerCase())
const isPersonalFlatView = computed(() => (
  props.personal && (props.view === 'favorites' || props.view === 'recent' || props.view === 'inbox' || Boolean(searchQuery.value))
))

const searchPlaceholder = computed(() => {
  if (props.view === 'shared') return '搜索分享给我'
  if (props.view === 'sharedByMe') return '筛选我分享的'
  if (props.view === 'knowledge') return '搜索团队知识'
  if (props.view === 'submissions') return '筛选我的投稿'
  if (props.view === 'review') return '筛选待审核投稿'
  return '搜索笔记'
})

function sortByMode<T extends { updatedAt: string }>(list: T[], getTitle: (item: T) => string): T[] {
  const copy = [...list]
  if (sortMode.value === 'title') {
    copy.sort((a, b) => (getTitle(a) || '未命名笔记').localeCompare(getTitle(b) || '未命名笔记', 'zh-CN'))
  } else {
    copy.sort((a, b) => Date.parse(b.updatedAt) - Date.parse(a.updatedAt))
  }
  return copy
}

// ---------- Independent Section Collapse State (Personal & Team decoupled from active document) ----------
const personalSectionOpen = ref(true)
const expandedTeam = ref<Record<TeamSection, boolean>>({
  knowledge: false,
  shared: false,
  sharedByMe: false,
  submissions: false,
  review: false,
})

function isTeamSection(view: NoteView): view is TeamSection {
  return view === 'knowledge' || view === 'shared' || view === 'sharedByMe' || view === 'submissions' || view === 'review'
}

watch(() => props.view, (view) => {
  if (isTeamSection(view)) {
    expandedTeam.value[view] = true
  } else {
    personalSectionOpen.value = true
  }
}, { immediate: true })

function toggleTeamSection(target: TeamSection) {
  const next = !expandedTeam.value[target]
  expandedTeam.value[target] = next
  if (next) {
    if (target === 'knowledge' && props.selectedCategoryId) emit('category', null)
    emit('expandTeam', target)
  }
}

// ---------- Personal Notes Tree & Flat Lists ----------
const sortedFlatNotes = computed(() => sortByMode(props.notes, (item) => item.title))

const notesByFolder = computed(() => {
  const map = new Map<string | null, NoteListItem[]>()
  props.notes.forEach((note) => {
    const list = map.get(note.folderId) ?? []
    list.push(note)
    map.set(note.folderId, list)
  })
  map.forEach((list, key) => map.set(key, sortByMode(list, (item) => item.title)))
  return map
})
const inboxNotes = computed(() => notesByFolder.value.get(null) ?? [])

const expandedFolders = ref<Record<string, boolean>>({})

function toggleFolder(folder: Folder) {
  expandedFolders.value[folder.id] = !expandedFolders.value[folder.id]
}

function toggleInbox() {
  expandedFolders.value.__inbox = !expandedFolders.value.__inbox
}

function selectPersonalFolder(folder: Folder) {
  expandedFolders.value[folder.id] = !expandedFolders.value[folder.id]
  if (props.personal) emit('folder', folder.id)
}

function selectPersonalNote(note: NoteListItem) {
  emit('selectNote', note)
}

type TreeRow =
  | { kind: 'inbox' }
  | { kind: 'folder'; folder: Folder; depth: number; toneIndex: number }
  | { kind: 'note'; note: NoteListItem; depth: number }
  | { kind: 'empty'; depth: number }

const treeRows = computed<TreeRow[]>(() => {
  const rows: TreeRow[] = []
  rows.push({ kind: 'inbox' })
  if (expandedFolders.value.__inbox && props.notes.length > 0) {
    inboxNotes.value.forEach((note) => rows.push({ kind: 'note', note, depth: 0 }))
  }
  let colorCounter = 0
  const visit = (parentId: string | null, depth: number) => {
    props.folders.filter((folder) => folder.parentId === parentId).forEach((folder) => {
      const toneIndex = colorCounter % 6
      colorCounter += 1
      rows.push({ kind: 'folder', folder, depth, toneIndex })
      if (!expandedFolders.value[folder.id]) return
      const folderNotes = notesByFolder.value.get(folder.id) ?? []
      folderNotes.forEach((note) => rows.push({ kind: 'note', note, depth: depth + 1 }))
      const hasChildren = props.folders.some((child) => child.parentId === folder.id)
      if (props.personal && !folderNotes.length && !hasChildren) rows.push({ kind: 'empty', depth: depth + 1 })
      visit(folder.id, depth + 1)
    })
  }
  visit(null, 0)
  return rows
})

watch(() => props.selectedNoteId, (id) => {
  if (!id || !props.personal) return
  const note = props.notes.find((item) => item.id === id)
  if (!note) return
  if (!note.folderId) {
    expandedFolders.value.__inbox = true
    return
  }
  let currentId: string | null = note.folderId
  const visited = new Set<string>()
  while (currentId && !visited.has(currentId)) {
    visited.add(currentId)
    expandedFolders.value[currentId] = true
    currentId = props.folders.find((item) => item.id === currentId)?.parentId ?? null
  }
}, { immediate: true })

// ---------- Team Knowledge Tree & Collaboration Accordion Lists ----------
const submissionStatusLabels: Record<string, string> = {
  PENDING: '待审核',
  NEEDS_REVISION: '需要修改',
  APPROVED: '已发布',
  REJECTED: '已拒绝',
  WITHDRAWN: '已撤回',
}

const filteredSharedNotes = computed(() => sortByMode(props.sharedNotes, (item) => item.title))

const filteredSharedByMeNotes = computed(() => {
  const query = normalizedSearch.value
  const list = query
    ? props.sharedByMeNotes.filter((item) => {
      const recipients = item.sharedWith.map((user) => user.nickname).join(' ')
      return `${item.title} ${recipients}`.toLocaleLowerCase().includes(query)
    })
    : props.sharedByMeNotes
  return sortByMode(list, (item) => item.title)
})

const filteredKnowledgeItems = computed(() => sortByMode(props.knowledgeItems, (item) => item.title))

const knowledgeTreeMode = computed(() => (
  !searchQuery.value
  && !props.selectedCategoryId
))

const knowledgeByCategory = computed(() => {
  const map = new Map<string | null, TeamNoteListItem[]>()
  filteredKnowledgeItems.value.forEach((item) => {
    const key = item.categoryId ?? null
    const list = map.get(key) ?? []
    list.push(item)
    map.set(key, list)
  })
  return map
})
const uncategorizedKnowledge = computed(() => knowledgeByCategory.value.get(null) ?? [])

const expandedCategories = ref<Record<string, boolean>>({})

watch(() => props.selectedKnowledgeId, (id) => {
  if (!id || props.view !== 'knowledge') return
  const item = props.knowledgeItems.find((entry) => entry.id === id)
  if (!item) return
  if (!item.categoryId) expandedCategories.value.__uncategorized = true
  else expandedCategories.value[item.categoryId] = true
}, { immediate: true })

function toggleKnowledgeCategory(key: string) {
  expandedCategories.value[key] = !expandedCategories.value[key]
}

function filterSubmissionsList(source: TeamNoteSubmission[]): TeamNoteSubmission[] {
  const query = normalizedSearch.value
  const list = query
    ? source.filter((item) => (
      `${item.snapshotTitle} ${item.applicant.nickname} ${submissionStatusLabels[item.status] ?? ''}`
        .toLocaleLowerCase()
        .includes(query)
    ))
    : source
  return sortByMode(list, (item) => item.snapshotTitle)
}

const filteredMySubmissions = computed(() => filterSubmissionsList(
  props.mySubmissions ?? (props.view === 'submissions' ? props.submissions : []),
))

const filteredReviewSubmissions = computed(() => filterSubmissionsList(
  props.reviewSubmissions ?? (props.view === 'review' ? props.submissions : []),
))

function formatCount(value?: number): string {
  if (!value) return ''
  return value > 99 ? '99+' : String(value)
}

function formatSharedRecipients(note: SharedByMeNote): string {
  if (!note.sharedWith.length) return '已分享'
  const first = note.sharedWith[0].nickname
  return note.sharedWith.length > 1 ? `${first} 等 ${note.sharedWith.length} 人` : first
}
</script>

<template>
  <aside class="notes-column folder-column note-navigation is-native-tree">
    <div class="note-native-top">
      <div class="note-native-search-row">
        <label class="note-native-search-box">
          <IconSearch :size="14" aria-hidden="true" />
          <input
            :value="search"
            type="text"
            :placeholder="searchPlaceholder"
            :aria-label="searchPlaceholder"
            @input="emit('updateSearch', ($event.target as HTMLInputElement).value)"
          />
          <button
            v-if="search"
            type="button"
            class="note-native-search-clear"
            aria-label="清空搜索"
            @click="emit('updateSearch', '')"
          >
            <IconX :size="12" />
          </button>
        </label>
        <div ref="sortMenuHost" class="note-native-sort-host" @click.stop>
          <button
            type="button"
            class="note-native-icon-btn"
            :class="{ active: sortMode !== 'updated' || sortMenuOpen }"
            aria-label="排序与全局搜索"
            title="排序与全局搜索"
            aria-haspopup="menu"
            :aria-expanded="sortMenuOpen"
            @click="sortMenuOpen = !sortMenuOpen"
          >
            <IconArrowsSort :size="15" />
          </button>
          <div v-if="sortMenuOpen" class="note-native-popover-menu align-right" role="menu" aria-label="排序与全局搜索">
            <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: sortMode === 'updated' }" @click="sortMode = 'updated'; sortMenuOpen = false">按最近更新排序</button>
            <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: sortMode === 'title' }" @click="sortMode = 'title'; sortMenuOpen = false">按标题排序</button>
            <span class="note-native-popover-sep" aria-hidden="true" />
            <button type="button" role="menuitem" class="note-native-popover-item" @click="sortMenuOpen = false; emit('openSearch')"><IconSearch :size="14" />全局搜索（含团队）</button>
          </div>
        </div>
      </div>

    </div>

    <div class="note-navigation-scroll">
      <!-- Flat mode when user picks 星标 / 最近 / 未归档 / 搜索 personal notes -->
      <div v-if="isPersonalFlatView" class="note-list-items notes-sidebar-flat" :aria-busy="loading">
        <div v-if="loading && !notes.length" class="notes-list-skeleton" aria-label="正在读取笔记" aria-busy="true">
          <span v-for="index in 5" :key="index"><i /><b /><em /></span>
        </div>
        <template v-else>
          <section v-if="!sortedFlatNotes.length && !searchQuery" class="notes-empty-guide" aria-label="列表为空">
            <span class="notes-empty-guide-icon"><IconFileText :size="22" /></span>
            <strong>暂无笔记</strong>
            <p>把想法、会议记录和临时信息先保存下来，之后再慢慢整理。</p>
            <div class="notes-empty-guide-actions">
              <button class="primary-button" type="button" @click="chooseCreate('blank')"><IconFilePlus :size="15" />新建空白笔记</button>
              <button class="secondary-button" type="button" @click="chooseCreate('template')"><IconLayoutGrid :size="15" />从模板创建</button>
              <button class="secondary-button" type="button" @click="chooseCreate('import')"><IconUpload :size="15" />导入 Markdown</button>
            </div>
          </section>
          <p v-else-if="!sortedFlatNotes.length" class="note-native-collab-empty">没有匹配的笔记</p>
          <div
            v-for="note in sortedFlatNotes"
            :key="note.id"
            class="note-native-tree-note"
            :class="{ active: selectedNoteId === note.id }"
            :style="{ '--depth': 0 }"
          >
            <button type="button" class="note-native-tree-note-btn" @click="selectPersonalNote(note)">
              <IconFileText :size="14" />
              <span class="note-native-tree-note-title">{{ note.title || '未命名笔记' }}</span>
              <em class="note-native-count">{{ dayjs(note.updatedAt).format('M/D') }}</em>
            </button>
            <button type="button" class="note-native-tree-note-delete" aria-label="删除笔记" @click.stop="emit('removeNote', note)">
              <IconTrash :size="13" />
            </button>
          </div>
        </template>
      </div>

      <!-- Unified Tree: Personal + Team Knowledge + Collaboration all directly visible -->
      <template v-else>
        <!-- 1. Personal Notes Section -->
        <section class="note-unified-group" aria-label="个人笔记">
          <header class="note-unified-group-head">
            <button
              type="button"
              class="note-unified-group-toggle"
              :aria-expanded="personalSectionOpen"
              @click="personalSectionOpen = !personalSectionOpen"
            >
              <IconChevronRight :size="12" :class="{ open: personalSectionOpen }" />
              <span>个人</span>
              <em v-if="allCount">{{ formatCount(allCount) }}</em>
            </button>
            <div class="note-unified-group-actions">
              <button
                type="button"
                class="note-unified-group-action"
                aria-label="新建个人笔记"
                title="新建个人笔记"
                @click="emit('createNote')"
              >
                <IconPlus :size="13" />
              </button>
            </div>
          </header>

          <div v-if="personalSectionOpen" class="folder-tree folder-tree-notes">
            <template v-for="(row, index) in treeRows" :key="row.kind === 'folder' ? row.folder.id : row.kind === 'note' ? row.note.id : `${row.kind}-${index}`">
              <div v-if="row.kind === 'inbox'" class="note-native-folder-row" :class="{ active: personal && selectedFolderId === null && view === 'inbox' }">
                <button
                  type="button"
                  class="note-native-folder-chevron"
                  :class="{ open: expandedFolders.__inbox && notes.length > 0 }"
                  :aria-label="expandedFolders.__inbox ? '收起未归档' : '展开未归档'"
                  :aria-expanded="!!(expandedFolders.__inbox && notes.length > 0)"
                  @click="toggleInbox"
                >
                  <IconChevronRight :size="12" />
                </button>
                <button type="button" class="note-native-folder-main is-unfiled" @click="toggleInbox">
                  <span class="note-native-folder-icon"><IconInbox :size="15" /></span>
                  <span class="note-native-folder-name">未归档</span>
                  <em class="note-native-count">{{ formatCount(unfiledCount ?? inboxNotes.length) || '0' }}</em>
                </button>
              </div>
              <div
                v-else-if="row.kind === 'folder'"
                class="note-native-folder-row"
                :class="[`note-native-folder-tone-${row.toneIndex}`, { active: personal && selectedFolderId === row.folder.id && !selectedNoteId }]"
                :style="{ '--depth': row.depth }"
              >
                <button
                  type="button"
                  class="note-native-folder-chevron"
                  :class="{ open: expandedFolders[row.folder.id] }"
                  :aria-label="`${expandedFolders[row.folder.id] ? '收起' : '展开'}文件夹 ${row.folder.name}`"
                  :aria-expanded="!!expandedFolders[row.folder.id]"
                  @click="toggleFolder(row.folder)"
                >
                  <IconChevronRight :size="12" />
                </button>
                <button type="button" class="note-native-folder-main" @click="selectPersonalFolder(row.folder)">
                  <span class="note-native-folder-icon"><IconFolder :size="15" /></span>
                  <span class="note-native-folder-name">{{ row.folder.name }}</span>
                  <em v-if="folderCounts?.[row.folder.id]" class="note-native-count">{{ formatCount(folderCounts[row.folder.id]) }}</em>
                </button>
                <div class="note-native-folder-actions">
                  <button type="button" title="新建子文件夹" aria-label="新建子文件夹" @click.stop="emit('createFolder', row.folder.id)"><IconPlus :size="12" /></button>
                  <button type="button" title="重命名" aria-label="重命名文件夹" @click.stop="emit('renameFolder', row.folder)"><IconEdit :size="12" /></button>
                  <button type="button" title="删除" aria-label="删除文件夹" @click.stop="emit('removeFolder', row.folder)"><IconTrash :size="12" /></button>
                </div>
              </div>
              <div
                v-else-if="row.kind === 'note'"
                class="note-native-tree-note"
                :class="{ active: personal && selectedNoteId === row.note.id }"
                :style="{ '--depth': row.depth }"
              >
                <button type="button" class="note-native-tree-note-btn" @click="selectPersonalNote(row.note)">
                  <IconFileText :size="14" />
                  <span class="note-native-tree-note-title">{{ row.note.title || '未命名笔记' }}</span>
                </button>
                <button type="button" class="note-native-tree-note-delete" aria-label="删除笔记" @click.stop="emit('removeNote', row.note)">
                  <IconTrash :size="13" />
                </button>
              </div>
              <p v-else class="note-native-empty-folder" :style="{ '--depth': row.depth }">空文件夹</p>
            </template>
          </div>
        </section>

        <!-- 2. Team & Collaboration Section (always directly visible below Personal) -->
        <section v-if="hasTeam" class="note-unified-group is-team-group" aria-label="团队与协作">
          <header class="note-unified-group-head">
            <span class="note-unified-group-label">团队与协作</span>
          </header>

          <div class="note-unified-accordion">
            <!-- 2a. Team Knowledge Base (expandable category tree directly inline) -->
            <div class="note-unified-entry" :class="{ active: view === 'knowledge' }">
              <div class="note-unified-row">
                <button
                  type="button"
                  class="note-native-folder-chevron"
                  :class="{ open: expandedTeam.knowledge }"
                  aria-label="展开或收起团队知识库"
                  :aria-expanded="expandedTeam.knowledge"
                  @click="toggleTeamSection('knowledge')"
                >
                  <IconChevronRight :size="12" />
                </button>
                <button type="button" class="note-unified-row-main" @click="toggleTeamSection('knowledge')">
                  <IconBook :size="15" />
                  <span>团队知识库</span>
                  <em v-if="knowledgeCount" class="note-native-count">{{ formatCount(knowledgeCount) }}</em>
                </button>
                <div v-if="canReview" class="note-native-folder-actions">
                  <button type="button" title="新建团队知识" aria-label="新建团队知识" @click.stop="emit('createKnowledge')"><IconFilePlus :size="12" /></button>
                  <button type="button" title="新建知识分类" aria-label="新建知识分类" @click.stop="emit('createCategory')"><IconFolderPlus :size="12" /></button>
                </div>
              </div>

              <div v-if="expandedTeam.knowledge" class="note-unified-children">
                <div v-if="(sectionLoading.knowledge || (loading && view === 'knowledge')) && !filteredKnowledgeItems.length" class="notes-list-skeleton" aria-label="正在读取团队知识" aria-busy="true">
                  <span v-for="index in 3" :key="index"><i /><b /><em /></span>
                </div>

                <div v-else-if="knowledgeTreeMode" class="folder-tree folder-tree-notes">
                  <template v-if="uncategorizedKnowledge.length || !categories.length">
                    <div class="note-native-folder-row" :style="{ '--depth': 0 }">
                      <button
                        type="button"
                        class="note-native-folder-chevron"
                        :class="{ open: expandedCategories.__uncategorized }"
                        :aria-expanded="!!expandedCategories.__uncategorized"
                        @click="toggleKnowledgeCategory('__uncategorized')"
                      >
                        <IconChevronRight :size="12" />
                      </button>
                      <button type="button" class="note-native-folder-main is-unfiled" @click="toggleKnowledgeCategory('__uncategorized')">
                        <span class="note-native-folder-icon"><IconInbox :size="14" /></span>
                        <span class="note-native-folder-name">未分类</span>
                        <em class="note-native-count">{{ uncategorizedKnowledge.length }}</em>
                      </button>
                    </div>
                    <template v-if="expandedCategories.__uncategorized">
                      <div
                        v-for="item in uncategorizedKnowledge"
                        :key="item.id"
                        class="note-native-tree-note"
                        :class="{ active: view === 'knowledge' && selectedKnowledgeId === item.id }"
                        :style="{ '--depth': 1 }"
                      >
                        <button type="button" class="note-native-tree-note-btn" @click="emit('selectKnowledge', item)">
                          <IconFileText :size="14" />
                          <span class="note-native-tree-note-title">{{ item.title || '未命名知识' }}</span>
                          <em class="note-native-count">{{ dayjs(item.updatedAt).format('M/D') }}</em>
                        </button>
                      </div>
                      <p v-if="!uncategorizedKnowledge.length && !categories.length" class="note-native-empty-folder" :style="{ '--depth': 1 }">暂无团队知识</p>
                    </template>
                  </template>

                  <template v-for="(category, index) in categories" :key="category.id">
                    <div
                      class="note-native-folder-row"
                      :class="`note-native-folder-tone-${index % 6}`"
                      :style="{ '--depth': 0 }"
                    >
                      <button
                        type="button"
                        class="note-native-folder-chevron"
                        :class="{ open: expandedCategories[category.id] }"
                        :aria-expanded="!!expandedCategories[category.id]"
                        @click="toggleKnowledgeCategory(category.id)"
                      >
                        <IconChevronRight :size="12" />
                      </button>
                      <button type="button" class="note-native-folder-main" @click="toggleKnowledgeCategory(category.id)">
                        <span class="note-native-folder-icon"><IconFolder :size="14" /></span>
                        <span class="note-native-folder-name">{{ category.name }}</span>
                        <em class="note-native-count">{{ knowledgeByCategory.get(category.id)?.length ?? 0 }}</em>
                      </button>
                      <div v-if="canReview" class="note-native-folder-actions">
                        <button type="button" title="重命名分类" aria-label="重命名分类" @click.stop="emit('renameCategory', category)"><IconEdit :size="12" /></button>
                        <button type="button" title="删除分类" aria-label="删除分类" @click.stop="emit('removeCategory', category)"><IconTrash :size="12" /></button>
                      </div>
                    </div>
                    <template v-if="expandedCategories[category.id]">
                      <div
                        v-for="item in (knowledgeByCategory.get(category.id) ?? [])"
                        :key="item.id"
                        class="note-native-tree-note"
                        :class="{ active: view === 'knowledge' && selectedKnowledgeId === item.id }"
                        :style="{ '--depth': 1 }"
                      >
                        <button type="button" class="note-native-tree-note-btn" @click="emit('selectKnowledge', item)">
                          <IconFileText :size="14" />
                          <span class="note-native-tree-note-title">{{ item.title || '未命名知识' }}</span>
                          <em class="note-native-count">{{ dayjs(item.updatedAt).format('M/D') }}</em>
                        </button>
                      </div>
                      <p v-if="!(knowledgeByCategory.get(category.id)?.length)" class="note-native-empty-folder" :style="{ '--depth': 1 }">空分类</p>
                    </template>
                  </template>
                </div>

                <div v-else class="note-native-collab-list">
                  <div v-if="selectedCategoryId" class="note-native-filter-reset">
                    <span>仅看当前分类</span>
                    <button type="button" @click="emit('category', null)">查看全部</button>
                  </div>
                  <div
                    v-for="item in filteredKnowledgeItems"
                    :key="item.id"
                    class="note-native-collab-item"
                    :class="{ active: view === 'knowledge' && selectedKnowledgeId === item.id }"
                  >
                    <button type="button" class="note-native-collab-item-btn" @click="emit('selectKnowledge', item)">
                      <span class="note-native-collab-item-title">{{ item.title || '未命名知识' }}</span>
                      <span class="note-native-collab-item-meta">
                        <span>{{ item.category?.name ?? '未分类' }}</span>
                        <em>{{ dayjs(item.updatedAt).format('M/D') }}</em>
                      </span>
                    </button>
                  </div>
                  <p v-if="!filteredKnowledgeItems.length" class="note-native-empty-folder" :style="{ '--depth': 0 }">
                    {{ searchQuery ? '没有匹配的团队知识' : '暂无团队知识' }}
                  </p>
                </div>
              </div>
            </div>

            <!-- 2b. Shared With Me -->
            <div class="note-unified-entry" :class="{ active: view === 'shared' }">
              <div class="note-unified-row">
                <button
                  type="button"
                  class="note-native-folder-chevron"
                  :class="{ open: expandedTeam.shared }"
                  aria-label="展开或收起分享给我的"
                  :aria-expanded="expandedTeam.shared"
                  @click="toggleTeamSection('shared')"
                >
                  <IconChevronRight :size="12" />
                </button>
                <button type="button" class="note-unified-row-main" @click="toggleTeamSection('shared')">
                  <IconInbox :size="15" />
                  <span>分享给我的</span>
                  <em v-if="sharedCount" class="note-native-count">{{ formatCount(sharedCount) }}</em>
                </button>
              </div>
              <div v-if="expandedTeam.shared" class="note-unified-children">
                <div v-if="(sectionLoading.shared || (loading && view === 'shared')) && !filteredSharedNotes.length" class="notes-list-skeleton" aria-busy="true"><span v-for="i in 2" :key="i"><i /><b /><em /></span></div>
                <div v-else class="note-native-collab-list">
                  <div
                    v-for="item in filteredSharedNotes"
                    :key="item.id"
                    class="note-native-collab-item"
                    :class="{ active: view === 'shared' && selectedSharedId === item.id }"
                  >
                    <button type="button" class="note-native-collab-item-btn" @click="emit('selectShared', item)">
                      <span class="note-native-collab-item-title">{{ item.title || '未命名笔记' }}</span>
                      <span class="note-native-collab-item-meta">
                        <span>{{ item.sharedBy.nickname }}</span>
                        <span class="note-native-collab-pill" :class="{ editable: item.permission === 'EDITABLE' }">{{ item.permission === 'EDITABLE' ? '可编辑' : '只读' }}</span>
                        <em>{{ dayjs(item.updatedAt).format('M/D') }}</em>
                      </span>
                    </button>
                  </div>
                  <p v-if="!filteredSharedNotes.length" class="note-native-empty-folder" :style="{ '--depth': 0 }">{{ searchQuery ? '没有匹配的分享' : '暂无分享给你的笔记' }}</p>
                </div>
              </div>
            </div>

            <!-- 2c. Shared By Me -->
            <div class="note-unified-entry" :class="{ active: view === 'sharedByMe' }">
              <div class="note-unified-row">
                <button
                  type="button"
                  class="note-native-folder-chevron"
                  :class="{ open: expandedTeam.sharedByMe }"
                  aria-label="展开或收起我分享的"
                  :aria-expanded="expandedTeam.sharedByMe"
                  @click="toggleTeamSection('sharedByMe')"
                >
                  <IconChevronRight :size="12" />
                </button>
                <button type="button" class="note-unified-row-main" @click="toggleTeamSection('sharedByMe')">
                  <IconShare :size="15" />
                  <span>我分享的</span>
                  <em v-if="sharedByMeCount" class="note-native-count">{{ formatCount(sharedByMeCount) }}</em>
                </button>
              </div>
              <div v-if="expandedTeam.sharedByMe" class="note-unified-children">
                <div v-if="(sectionLoading.sharedByMe || (loading && view === 'sharedByMe')) && !filteredSharedByMeNotes.length" class="notes-list-skeleton" aria-busy="true"><span v-for="i in 2" :key="i"><i /><b /><em /></span></div>
                <div v-else class="note-native-collab-list">
                  <div
                    v-for="item in filteredSharedByMeNotes"
                    :key="item.id"
                    class="note-native-collab-item has-delete"
                    :class="{ active: view === 'sharedByMe' && selectedNoteId === item.id }"
                  >
                    <button type="button" class="note-native-collab-item-btn" @click="emit('selectSharedByMe', item)">
                      <span class="note-native-collab-item-title">{{ item.title || '未命名笔记' }}</span>
                      <span class="note-native-collab-item-meta">
                        <span>{{ formatSharedRecipients(item) }}</span>
                        <em>{{ dayjs(item.updatedAt).format('M/D') }}</em>
                      </span>
                    </button>
                    <button type="button" class="note-native-collab-item-delete" aria-label="删除笔记" @click.stop="emit('removeNote', item)">
                      <IconTrash :size="13" />
                    </button>
                  </div>
                  <p v-if="!filteredSharedByMeNotes.length" class="note-native-empty-folder" :style="{ '--depth': 0 }">{{ searchQuery ? '没有匹配的记录' : '还没有分享出去的笔记' }}</p>
                </div>
              </div>
            </div>

            <!-- 2d. My Submissions -->
            <div class="note-unified-entry" :class="{ active: view === 'submissions' }">
              <div class="note-unified-row">
                <button
                  type="button"
                  class="note-native-folder-chevron"
                  :class="{ open: expandedTeam.submissions }"
                  aria-label="展开或收起我的投稿"
                  :aria-expanded="expandedTeam.submissions"
                  @click="toggleTeamSection('submissions')"
                >
                  <IconChevronRight :size="12" />
                </button>
                <button type="button" class="note-unified-row-main" @click="toggleTeamSection('submissions')">
                  <IconSend :size="15" />
                  <span>我的投稿</span>
                  <em v-if="submissionsCount" class="note-native-count">{{ formatCount(submissionsCount) }}</em>
                </button>
              </div>
              <div v-if="expandedTeam.submissions" class="note-unified-children">
                <div v-if="(sectionLoading.submissions || (loading && view === 'submissions')) && !filteredMySubmissions.length" class="notes-list-skeleton" aria-busy="true"><span v-for="i in 2" :key="i"><i /><b /><em /></span></div>
                <div v-else class="note-native-collab-list">
                  <div
                    v-for="item in filteredMySubmissions"
                    :key="item.id"
                    class="note-native-collab-item"
                    :class="{ active: view === 'submissions' && selectedSubmissionId === item.id }"
                  >
                    <button type="button" class="note-native-collab-item-btn" @click="emit('selectSubmission', item, 'submissions')">
                      <span class="note-native-collab-item-title">{{ item.snapshotTitle || '未命名投稿' }}</span>
                      <span class="note-native-collab-item-meta">
                        <span class="submission-status" :class="item.status.toLowerCase()">{{ submissionStatusLabels[item.status] }}</span>
                        <span>第 {{ item.revisionNo }} 版</span>
                        <em>{{ dayjs(item.updatedAt).format('M/D') }}</em>
                      </span>
                    </button>
                  </div>
                  <p v-if="!filteredMySubmissions.length" class="note-native-empty-folder" :style="{ '--depth': 0 }">{{ searchQuery ? '没有匹配的投稿' : '暂无投稿记录' }}</p>
                </div>
              </div>
            </div>

            <!-- 2e. Knowledge Review -->
            <div v-if="canReview" class="note-unified-entry" :class="{ active: view === 'review' }">
              <div class="note-unified-row">
                <button
                  type="button"
                  class="note-native-folder-chevron"
                  :class="{ open: expandedTeam.review }"
                  aria-label="展开或收起知识审核"
                  :aria-expanded="expandedTeam.review"
                  @click="toggleTeamSection('review')"
                >
                  <IconChevronRight :size="12" />
                </button>
                <button type="button" class="note-unified-row-main" @click="toggleTeamSection('review')">
                  <IconShieldCheck :size="15" />
                  <span>知识审核</span>
                  <em v-if="reviewPendingCount" class="note-native-count is-accent">{{ formatCount(reviewPendingCount) }}</em>
                </button>
              </div>
              <div v-if="expandedTeam.review" class="note-unified-children">
                <div v-if="(sectionLoading.review || (loading && view === 'review')) && !filteredReviewSubmissions.length" class="notes-list-skeleton" aria-busy="true"><span v-for="i in 2" :key="i"><i /><b /><em /></span></div>
                <div v-else class="note-native-collab-list">
                  <div
                    v-for="item in filteredReviewSubmissions"
                    :key="item.id"
                    class="note-native-collab-item"
                    :class="{ active: view === 'review' && selectedSubmissionId === item.id }"
                  >
                    <button type="button" class="note-native-collab-item-btn" @click="emit('selectSubmission', item, 'review')">
                      <span class="note-native-collab-item-title">{{ item.snapshotTitle || '未命名投稿' }}</span>
                      <span class="note-native-collab-item-meta">
                        <span class="submission-status" :class="item.status.toLowerCase()">{{ submissionStatusLabels[item.status] }}</span>
                        <span>第 {{ item.revisionNo }} 版</span>
                        <em>{{ dayjs(item.updatedAt).format('M/D') }}</em>
                      </span>
                    </button>
                  </div>
                  <p v-if="!filteredReviewSubmissions.length" class="note-native-empty-folder" :style="{ '--depth': 0 }">{{ searchQuery ? '没有匹配的投稿' : '暂无待审核投稿' }}</p>
                </div>
              </div>
            </div>
          </div>
        </section>
      </template>
    </div>

    <footer class="note-native-footer">
      <button type="button" class="note-native-footer-btn" @click="emit('createFolder', null)">
        <IconFolderPlus :size="14" />
        <span>新建文件夹</span>
      </button>
      <div ref="createMenuHost" class="notes-create-menu-host" @click.stop>
        <button
          type="button"
          class="note-native-icon-btn"
          aria-label="新建"
          title="新建笔记、文件夹或团队知识"
          aria-haspopup="menu"
          :aria-expanded="createMenuOpen"
          @click="createMenuOpen = !createMenuOpen"
        >
          <IconPlus :size="15" />
        </button>
        <div v-if="createMenuOpen" class="notes-create-menu" role="menu" aria-label="新建选项">
          <button type="button" role="menuitem" @click="chooseCreate('blank')"><IconFilePlus :size="15" /><span>新建空白笔记</span></button>
          <button type="button" role="menuitem" @click="chooseCreate('template')"><IconLayoutGrid :size="15" /><span>从模板创建</span></button>
          <button type="button" role="menuitem" @click="chooseCreate('import')"><IconUpload :size="15" /><span>导入 Markdown</span></button>
          <button type="button" role="menuitem" @click="chooseCreate('folder')"><IconFolderPlus :size="15" /><span>新建文件夹</span></button>
          <template v-if="hasTeam && canReview">
            <span class="note-native-popover-sep" aria-hidden="true" />
            <button type="button" role="menuitem" @click="chooseCreate('knowledge')"><IconBook :size="15" /><span>新建团队知识</span></button>
            <button type="button" role="menuitem" @click="chooseCreate('category')"><IconFolderPlus :size="15" /><span>新建知识分类</span></button>
          </template>
        </div>
      </div>
    </footer>
  </aside>
</template>
