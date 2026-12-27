import type { Editor as CoreEditor } from '@tiptap/core'
import { computed, nextTick, ref } from 'vue'

import { filterSlashCommands, type WorkFollowSlashCommandItem } from './slashCommands'

/**
 * 斜杠命令菜单状态机：支持 `/` 与中文 `／` 触发，输入后续关键词实时模糊筛选，
 * 按 Esc 记忆当前位置不再重复弹出。
 */
export function useSlashMenu(options: {
  commands: () => WorkFollowSlashCommandItem[]
  idPrefix: string
  enabled?: () => boolean
}) {
  const open = ref(false)
  const activeIndex = ref(0)
  const query = ref('')
  const position = ref({ left: 8, top: 8 })
  const range = ref<{ from: number; to: number } | null>(null)
  let dismissedKey: string | null = null
  let currentKey: string | null = null

  const filteredCommands = computed(() => filterSlashCommands(options.commands(), query.value))

  function close(remember = false) {
    if (remember && currentKey) dismissedKey = currentKey
    open.value = false
    range.value = null
    query.value = ''
    currentKey = null
  }

  function placeAtCaret(currentEditor: CoreEditor) {
    try {
      const coords = currentEditor.view.coordsAtPos(currentEditor.state.selection.from)
      const menuWidth = 264
      const menuHeight = Math.min(390, Math.max(120, filteredCommands.value.length * 34 + 32))
      const spaceBelow = window.innerHeight - coords.bottom - 10
      const top = spaceBelow >= menuHeight || spaceBelow >= coords.top - 10
        ? Math.min(coords.bottom + 6, window.innerHeight - menuHeight - 8)
        : Math.max(8, coords.top - menuHeight - 6)
      position.value = {
        left: Math.max(8, Math.min(coords.left, window.innerWidth - menuWidth - 8)),
        top: Math.max(8, top),
      }
    } catch {
      close()
    }
  }

  function detect(currentEditor: CoreEditor) {
    if (options.enabled && !options.enabled()) {
      close()
      return
    }
    if (!currentEditor.isEditable || !currentEditor.view?.hasFocus?.()) {
      close()
      return
    }
    const { selection } = currentEditor.state
    if (!selection.empty || !selection.$from.parent.isTextblock || selection.$from.parent.type.spec.code) {
      close()
      return
    }
    const parent = selection.$from.parent
    const textBeforeCursor = parent.textBetween(0, selection.$from.parentOffset, '\n', '\ufffc')
    // Match "/" or fullwidth "／" at start of paragraph or right after whitespace, followed by 0-36 query chars.
    const match = textBeforeCursor.match(/(?:^|\s)([/／][^\s/／]{0,36})$/u)
    if (!match) {
      dismissedKey = null
      close()
      return
    }
    const token = match[1]
    const nextQuery = token.slice(1)
    const key = `${selection.from}|${token}`
    if (dismissedKey === key) {
      open.value = false
      return
    }
    currentKey = key
    query.value = nextQuery
    range.value = { from: Math.max(0, selection.from - token.length), to: selection.from }

    const matches = filterSlashCommands(options.commands(), nextQuery)
    if (!matches.length) {
      open.value = false
      return
    }
    activeIndex.value = Math.min(activeIndex.value, matches.length - 1)
    if (activeIndex.value < 0) activeIndex.value = 0
    placeAtCaret(currentEditor)
    open.value = true
  }

  function moveSelection(delta: number) {
    const commands = filteredCommands.value
    if (!commands.length) return
    activeIndex.value = (activeIndex.value + delta + commands.length) % commands.length
    void nextTick(() => {
      document.getElementById(`${options.idPrefix}-${commands[activeIndex.value]?.type}`)?.scrollIntoView({ block: 'nearest' })
    })
  }

  function activeCommand(): WorkFollowSlashCommandItem | null {
    return filteredCommands.value[activeIndex.value] ?? null
  }

  function deleteRange(chain: { deleteRange: (r: { from: number; to: number }) => unknown }, selectionFrom: number) {
    if (range.value) chain.deleteRange({ from: range.value.from, to: selectionFrom })
  }

  return {
    open,
    activeIndex,
    query,
    filteredCommands,
    position,
    range,
    detect,
    close,
    moveSelection,
    activeCommand,
    deleteRange,
  }
}
