<script setup lang="ts">
import {
  IconArrowsSort, IconBook, IconChevronRight, IconDots, IconEdit, IconFilePlus, IconFileText,
  IconFolder, IconFolderPlus, IconInbox, IconLayoutGrid, IconPlus, IconSearch, IconSend, IconShare, IconShieldCheck,
  IconTrash, IconUpload, IconX,
} from '@tabler/icons-vue'
import dayjs from 'dayjs'
import { computed, ref, watch } from 'vue'

import { useClickOutside } from '@/composables/useClickOutside'
import { useDialogEscape } from '@/composables/useDialogEscape'
import type { Folder, KnowledgeCategory, NoteListItem } from '@/services/api'

export type NoteView = 'recent' | 'all' | 'inbox' | 'favorites' | 'shared' | 'sharedByMe' | 'knowledge' | 'submissions' | 'review'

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
  /** 个人笔记视图：文件夹树与笔记列表合并进本栏（方案A）。 */
  personal?: boolean
  notes?: NoteListItem[]
  selectedNoteId?: string | null
  search?: string
  loading?: boolean
}>(), {
  personal: false,
  notes: () => [],
  selectedNoteId: null,
  search: '',
  loading: false,
})
const emit = defineEmits<{
  view: [view: NoteView]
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
  createNote: []
  openTemplates: []
  openImport: []
  updateSearch: [value: string]
  removeNote: [note: NoteListItem]
}>()

const categoryNavOpen = ref(true)
const openCategoryActionsId = ref<string | null>(null)
const categoryNav = ref<HTMLElement | null>(null)
const categoryMenuOpen = computed(() => openCategoryActionsId.value !== null)
useClickOutside(categoryNav, categoryMenuOpen, () => { openCategoryActionsId.value = null })

const createMenuOpen = ref(false)
const createMenuHost = ref<HTMLElement | null>(null)
useClickOutside(createMenuHost, createMenuOpen, () => { createMenuOpen.value = false })
useDialogEscape(() => createMenuOpen.value, () => { createMenuOpen.value = false })

const sortMode = ref<'updated' | 'title'>('updated')
const sortMenuOpen = ref(false)
const sortMenuHost = ref<HTMLElement | null>(null)
useClickOutside(sortMenuHost, sortMenuOpen, () => { sortMenuOpen.value = false })
useDialogEscape(() => sortMenuOpen.value, () => { sortMenuOpen.value = false })

function chooseCreate(action: 'blank' | 'template' | 'import' | 'folder') {
  createMenuOpen.value = false
  if (action === 'blank') emit('createNote')
  else if (action === 'template') emit('openTemplates')
  else if (action === 'import') emit('openImport')
  else emit('createFolder', null)
}

interface FlatFolder { folder: Folder; depth: number; toneIndex: number }
const flatFolders = computed<FlatFolder[]>(() => {
  const result: FlatFolder[] = []
  let colorCounter = 0
  const visit = (parentId: string | null, depth: number) => {
    props.folders.filter((folder) => folder.parentId === parentId).forEach((folder) => {
      const toneIndex = colorCounter % 6
      colorCounter += 1
      result.push({ folder, depth, toneIndex })
      visit(folder.id, depth + 1)
    })
  }
  visit(null, 0)
  return result
})

const searchQuery = computed(() => props.search.trim())
const treeMode = computed(() => props.personal && props.view === 'all' && !searchQuery.value)

function sortNoteList(list: NoteListItem[]): NoteListItem[] {
  const copy = [...list]
  if (sortMode.value === 'title') {
    copy.sort((a, b) => (a.title || '未命名笔记').localeCompare(b.title || '未命名笔记', 'zh-CN'))
  } else {
    copy.sort((a, b) => Date.parse(b.updatedAt) - Date.parse(a.updatedAt))
  }
  return copy
}

const sortedFlatNotes = computed(() => sortNoteList(props.notes))

const notesByFolder = computed(() => {
  const map = new Map<string | null, NoteListItem[]>()
  props.notes.forEach((note) => {
    const list = map.get(note.folderId) ?? []
    list.push(note)
    map.set(note.folderId, list)
  })
  map.forEach((list, key) => map.set(key, sortNoteList(list)))
  return map
})
const inboxNotes = computed(() => notesByFolder.value.get(null) ?? [])

const expandedFolders = ref<Record<string, boolean>>({ __inbox: true })
const autoExpandedOnce = ref(false)

watch(() => props.folders, (list) => {
  if (autoExpandedOnce.value || !list.length) return
  autoExpandedOnce.value = true
  list.filter((folder) => folder.parentId === null).slice(0, 6).forEach((folder) => {
    expandedFolders.value[folder.id] = true
  })
}, { immediate: true })

function toggleFolder(folder: Folder) {
  expandedFolders.value[folder.id] = !expandedFolders.value[folder.id]
}
function toggleInbox() {
  expandedFolders.value.__inbox = !expandedFolders.value.__inbox
}

type TreeRow =
  | { kind: 'inbox' }
  | { kind: 'folder'; folder: Folder; depth: number; toneIndex: number }
  | { kind: 'note'; note: NoteListItem; depth: number }
  | { kind: 'empty'; depth: number }

const treeRows = computed<TreeRow[]>(() => {
  const rows: TreeRow[] = []
  rows.push({ kind: 'inbox' })
  if (expandedFolders.value.__inbox) {
    inboxNotes.value.forEach((note) => rows.push({ kind: 'note', note, depth: 0 }))
    if (!inboxNotes.value.length && !props.folders.length) rows.push({ kind: 'empty', depth: 0 })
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
      if (!folderNotes.length && !hasChildren) rows.push({ kind: 'empty', depth: depth + 1 })
      visit(folder.id, depth + 1)
    })
  }
  visit(null, 0)
  return rows
})
const treeHasContent = computed(() => props.folders.length > 0 || props.notes.length > 0)

const flatHeading = computed(() => {
  if (props.view === 'recent') return '最近编辑'
  if (props.view === 'inbox') return '未归档'
  if (props.view === 'favorites') return '星标笔记'
  return searchQuery.value ? '搜索结果' : '全部笔记'
})

// 打开笔记时自动展开所在文件夹及祖先文件夹，保证笔记在树里可见。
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

function selectCategory(id: string | null) {
  openCategoryActionsId.value = null
  emit('category', id)
}

function toggleKnowledgeNav() {
  if (props.view === 'knowledge') {
    categoryNavOpen.value = !categoryNavOpen.value
    if (!categoryNavOpen.value) openCategoryActionsId.value = null
    return
  }
  categoryNavOpen.value = true
  emit('view', 'knowledge')
  emit('category', null)
}

function toggleCategoryActions(id: string) {
  openCategoryActionsId.value = openCategoryActionsId.value === id ? null : id
}

function renameCategory(category: KnowledgeCategory) {
  openCategoryActionsId.value = null
  emit('renameCategory', category)
}

function removeCategory(category: KnowledgeCategory) {
  openCategoryActionsId.value = null
  emit('removeCategory', category)
}

watch(() => props.view, (view) => {
  if (view === 'knowledge') categoryNavOpen.value = true
  else {
    categoryNavOpen.value = false
    openCategoryActionsId.value = null
  }
})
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
            placeholder="搜索笔记"
            aria-label="搜索笔记"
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
            aria-label="排序与视图"
            title="排序与视图"
            aria-haspopup="menu"
            :aria-expanded="sortMenuOpen"
            @click="sortMenuOpen = !sortMenuOpen"
          >
            <IconArrowsSort :size="15" />
          </button>
          <div v-if="sortMenuOpen" class="note-native-popover-menu align-right" role="menu" aria-label="排序方式">
            <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: sortMode === 'updated' }" @click="sortMode = 'updated'; sortMenuOpen = false">按最近更新排序</button>
            <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: sortMode === 'title' }" @click="sortMode = 'title'; sortMenuOpen = false">按标题排序</button>
            <span class="note-native-popover-sep" aria-hidden="true" />
            <button type="button" role="menuitem" class="note-native-popover-item" @click="sortMenuOpen = false; emit('openSearch')"><IconSearch :size="14" />全局搜索（含团队）</button>
          </div>
        </div>
      </div>

      <div class="note-native-tabs" role="tablist" aria-label="笔记筛选">
        <div class="note-native-tab-group">
          <button
            type="button"
            role="tab"
            class="note-native-tab"
            :class="{ active: view === 'all' }"
            :aria-selected="view === 'all'"
            @click="emit('view', 'all'); emit('folder', null)"
          >全部</button>
          <button
            type="button"
            role="tab"
            class="note-native-tab"
            :class="{ active: view === 'favorites' }"
            :aria-selected="view === 'favorites'"
            @click="emit('view', 'favorites')"
          >星标</button>
          <button
            type="button"
            role="tab"
            class="note-native-tab"
            :class="{ active: view === 'recent' }"
            :aria-selected="view === 'recent'"
            @click="emit('view', 'recent')"
          >最近</button>
        </div>
        <div class="note-native-tab-tools">
          <button type="button" class="note-native-icon-btn" aria-label="全局搜索" title="全局搜索" @click="emit('openSearch')"><IconSearch :size="14" /></button>
          <button type="button" class="note-native-icon-btn" aria-label="新建文件夹" title="新建文件夹" @click="emit('createFolder', null)"><IconFolderPlus :size="14" /></button>
        </div>
      </div>
    </div>

    <div class="note-navigation-scroll">
      <template v-if="personal">
        <div v-if="treeMode && treeHasContent" class="folder-tree folder-tree-notes">
          <template v-for="(row, index) in treeRows" :key="row.kind === 'folder' ? row.folder.id : row.kind === 'note' ? row.note.id : `${row.kind}-${index}`">
            <div v-if="row.kind === 'inbox'" class="note-native-folder-row" :class="{ active: selectedFolderId === null && view === 'inbox' }">
              <button
                type="button"
                class="note-native-folder-chevron"
                :class="{ open: expandedFolders.__inbox }"
                :aria-label="expandedFolders.__inbox ? '收起未归档' : '展开未归档'"
                :aria-expanded="!!expandedFolders.__inbox"
                @click="toggleInbox"
              >
                <IconChevronRight :size="12" />
              </button>
              <button type="button" class="note-native-folder-main is-unfiled" @click="toggleInbox">
                <span class="note-native-folder-icon"><IconInbox :size="15" /></span>
                <span class="note-native-folder-name">未归档</span>
                <em class="note-native-count">{{ inboxNotes.length > 99 ? '99+' : inboxNotes.length }}</em>
              </button>
            </div>
            <div
              v-else-if="row.kind === 'folder'"
              class="note-native-folder-row"
              :class="[`note-native-folder-tone-${row.toneIndex}`, { active: selectedFolderId === row.folder.id && !selectedNoteId }]"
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
              <button type="button" class="note-native-folder-main" @click="emit('folder', row.folder.id); expandedFolders[row.folder.id] = true">
                <span class="note-native-folder-icon"><IconFolder :size="15" /></span>
                <span class="note-native-folder-name">{{ row.folder.name }}</span>
                <em v-if="folderCounts?.[row.folder.id]" class="note-native-count">{{ folderCounts[row.folder.id] > 99 ? '99+' : folderCounts[row.folder.id] }}</em>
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
              :class="{ active: selectedNoteId === row.note.id }"
              :style="{ '--depth': row.depth }"
            >
              <button type="button" class="note-native-tree-note-btn" @click="emit('selectNote', row.note)">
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

        <div v-else class="note-nav-section notes-sidebar-flat-section">
          <header><span>{{ flatHeading }}</span></header>
          <div class="note-list-items notes-sidebar-flat" :aria-busy="loading">
            <div v-if="loading && !notes.length" class="notes-list-skeleton" aria-label="正在读取笔记" aria-busy="true">
              <span v-for="index in 5" :key="index"><i /><b /><em /></span>
            </div>
            <template v-else>
              <section v-if="!sortedFlatNotes.length && !searchQuery" class="notes-empty-guide" aria-label="列表为空">
                <span class="notes-empty-guide-icon"><IconFileText :size="22" /></span>
                <strong>从一条笔记开始</strong>
                <p>把想法、会议记录和临时信息先保存下来，之后再慢慢整理。</p>
                <div class="notes-empty-guide-actions">
                  <button class="primary-button" type="button" @click="chooseCreate('blank')"><IconFilePlus :size="15" />新建空白笔记</button>
                  <button class="secondary-button" type="button" @click="chooseCreate('template')"><IconLayoutGrid :size="15" />从模板创建</button>
                  <button class="secondary-button" type="button" @click="chooseCreate('import')"><IconUpload :size="15" />导入 Markdown</button>
                </div>
              </section>
              <p v-else-if="!sortedFlatNotes.length" class="notes-empty">没有匹配的笔记</p>
              <div
                v-for="note in sortedFlatNotes"
                :key="note.id"
                class="note-native-tree-note"
                :class="{ active: selectedNoteId === note.id }"
                :style="{ '--depth': 0 }"
              >
                <button type="button" class="note-native-tree-note-btn" @click="emit('selectNote', note)">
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
        </div>
      </template>

      <div v-else class="note-nav-section">
        <header><span>我的文件夹</span><button type="button" aria-label="新建文件夹" @click="emit('createFolder', null)"><IconPlus :size="13" /></button></header>
        <div class="folder-tree">
          <div
            v-for="item in flatFolders"
            :key="item.folder.id"
            class="note-native-folder-row"
            :class="[`note-native-folder-tone-${item.toneIndex}`, { active: view === 'all' && selectedFolderId === item.folder.id }]"
            :style="{ '--depth': item.depth }"
          >
            <button type="button" class="note-native-folder-main" @click="emit('view', 'all'); emit('folder', item.folder.id)">
              <span class="note-native-folder-icon"><IconFolder :size="15" /></span>
              <span class="note-native-folder-name">{{ item.folder.name }}</span>
              <em v-if="folderCounts?.[item.folder.id]" class="note-native-count">{{ folderCounts[item.folder.id] > 99 ? '99+' : folderCounts[item.folder.id] }}</em>
            </button>
            <div class="note-native-folder-actions">
              <button type="button" title="新建子文件夹" @click.stop="emit('createFolder', item.folder.id)"><IconPlus :size="12" /></button>
              <button type="button" title="重命名" @click.stop="emit('renameFolder', item.folder)"><IconEdit :size="12" /></button>
              <button type="button" title="删除" @click.stop="emit('removeFolder', item.folder)"><IconTrash :size="12" /></button>
            </div>
          </div>
        </div>
      </div>

      <div v-if="hasTeam" class="note-native-collab-section">
        <span class="note-native-collab-label">团队与协作</span>
        <nav class="note-collab-nav" aria-label="笔记协作">
          <button :class="{ active: view === 'shared' }" @click="emit('view', 'shared')"><IconInbox :size="15" />分享给我的<em v-if="sharedCount">{{ sharedCount > 99 ? '99+' : sharedCount }}</em></button>
          <button :class="{ active: view === 'sharedByMe' }" @click="emit('view', 'sharedByMe')"><IconShare :size="15" />我分享的<em v-if="sharedByMeCount">{{ sharedByMeCount > 99 ? '99+' : sharedByMeCount }}</em></button>
          <button :class="{ active: view === 'submissions' }" @click="emit('view', 'submissions')"><IconSend :size="15" />我的投稿<em v-if="submissionsCount !== undefined" :title="submissionsPendingCount ? `${submissionsPendingCount} 条待处理` : '暂无待处理投稿'">{{ submissionsCount > 99 ? '99+' : submissionsCount }}</em></button>
          <button v-if="canReview" :class="{ active: view === 'review' }" @click="emit('view', 'review')"><IconShieldCheck :size="15" />知识审核<em v-if="reviewPendingCount">{{ reviewPendingCount > 99 ? '99+' : reviewPendingCount }}</em></button>
          <div class="knowledge-nav-entry" :class="{ active: view === 'knowledge' }">
            <button class="knowledge-nav-main" :class="{ active: view === 'knowledge' }" type="button" aria-controls="knowledge-category-list" :aria-expanded="view === 'knowledge' && categoryNavOpen" @click="toggleKnowledgeNav"><IconBook :size="15" />团队知识库<em v-if="knowledgeCount">{{ knowledgeCount > 99 ? '99+' : knowledgeCount }}</em></button>
            <button v-if="canReview" class="knowledge-category-add" type="button" aria-label="新建知识分类" title="新建分类" @click.stop="openCategoryActionsId = null; emit('createCategory')"><IconPlus :size="14" /></button>
          </div>
        </nav>
        <div v-if="view === 'knowledge'" ref="categoryNav" class="knowledge-category-nav" @click="openCategoryActionsId = null" @keydown.esc="openCategoryActionsId = null">
          <div v-show="categoryNavOpen" id="knowledge-category-list" class="knowledge-category-list">
            <button class="knowledge-category-item knowledge-category-all" :class="{ active: selectedCategoryId === null }" @click="selectCategory(null)"><IconBook :size="15" /><span>全部知识</span><em v-if="knowledgeCount !== undefined">{{ knowledgeCount > 99 ? '99+' : knowledgeCount }}</em></button>
            <p v-if="categories.length === 0" class="knowledge-category-empty">暂无自定义分类</p>
            <div v-for="category in categories" :key="category.id" class="knowledge-category-row" :class="{ 'is-menu-open': openCategoryActionsId === category.id, 'is-selected': selectedCategoryId === category.id }">
              <button class="knowledge-category-item" :class="{ active: selectedCategoryId === category.id }" :title="category.name" @click="selectCategory(category.id)"><IconFolder :size="15" /><span>{{ category.name }}</span><em v-if="category.noteCount !== undefined">{{ category.noteCount > 99 ? '99+' : category.noteCount }}</em></button>
              <div v-if="canReview" class="knowledge-category-actions">
                <button class="knowledge-category-more" type="button" :aria-label="`${category.name}设置`" aria-haspopup="menu" :aria-expanded="openCategoryActionsId === category.id" @click.stop="toggleCategoryActions(category.id)"><IconDots :size="16" /></button>
              </div>
              <div v-if="canReview && openCategoryActionsId === category.id" class="knowledge-category-menu" role="menu" @click.stop>
                <button type="button" role="menuitem" @click="renameCategory(category)"><IconEdit :size="14" />重命名</button>
                <button class="knowledge-category-menu-danger" type="button" role="menuitem" @click="removeCategory(category)"><IconTrash :size="14" />删除</button>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>

    <footer class="note-native-footer">
      <button type="button" class="note-native-footer-btn" :class="{ active: view === 'inbox' }" @click="emit('view', 'inbox')">
        <IconInbox :size="14" />
        <span>未归档</span>
        <span class="note-native-footer-badge">{{ unfiledCount ?? inboxNotes.length }}</span>
      </button>
      <div ref="createMenuHost" class="notes-create-menu-host" @click.stop>
        <button
          type="button"
          class="note-native-icon-btn"
          aria-label="新建笔记或文件夹"
          title="新建笔记或文件夹"
          aria-haspopup="menu"
          :aria-expanded="createMenuOpen"
          @click="createMenuOpen = !createMenuOpen"
        >
          <IconPlus :size="15" />
        </button>
        <div v-if="createMenuOpen" class="notes-create-menu" role="menu" aria-label="新建笔记方式">
          <button type="button" role="menuitem" @click="chooseCreate('blank')"><IconFilePlus :size="15" /><span>新建空白笔记</span></button>
          <button type="button" role="menuitem" @click="chooseCreate('template')"><IconLayoutGrid :size="15" /><span>从模板创建</span></button>
          <button type="button" role="menuitem" @click="chooseCreate('import')"><IconUpload :size="15" /><span>导入 Markdown</span></button>
          <button type="button" role="menuitem" @click="chooseCreate('folder')"><IconFolderPlus :size="15" /><span>新建文件夹</span></button>
        </div>
      </div>
    </footer>
  </aside>
</template>
