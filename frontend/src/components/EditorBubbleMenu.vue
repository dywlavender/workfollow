<script setup lang="ts">
import { BubbleMenu } from '@tiptap/vue-3'
import type { Editor } from '@tiptap/core'
import {
  IconCode,
  IconHighlight,
  IconLink,
  IconPaperclip,
  IconStrikethrough,
} from '@tabler/icons-vue'
import { ref } from 'vue'

import EditorColorPalette from '@/components/editor/EditorColorPalette.vue'
import EditorFontSizeSelect from '@/components/editor/EditorFontSizeSelect.vue'
import { EDITOR_TONES, isEditorTone, normalizeHex, type ColorChoice, type EditorToneId } from '@/modules/editor/colors'

const props = withDefaults(
  defineProps<{
    editor: Editor
    attachment?: boolean
  }>(),
  { attachment: false },
)

defineEmits<{
  link: [anchor?: DOMRect]
  attachment: []
}>()

const colorMenu = ref<'ink' | 'highlight' | null>(null)

function currentTone(mark: 'textStyle' | 'highlight'): EditorToneId | null {
  const tone = props.editor.getAttributes(mark)?.tone
  return isEditorTone(tone) ? tone : null
}

function currentHex(mark: 'textStyle' | 'highlight'): string | null {
  if (currentTone(mark)) return null
  return normalizeHex(props.editor.getAttributes(mark)?.color)
}

function applyInk(choice: ColorChoice | null) {
  colorMenu.value = null
  if (!choice) props.editor.chain().focus().setMark('textStyle', { color: null, tone: null }).removeEmptyTextStyle().run()
  else if (choice.tone) props.editor.chain().focus().setMark('textStyle', { color: EDITOR_TONES[choice.tone].ink, tone: choice.tone }).run()
  else if (choice.hex) props.editor.chain().focus().setMark('textStyle', { color: choice.hex, tone: null }).run()
}

function applyHighlight(choice: ColorChoice | null) {
  colorMenu.value = null
  if (!choice) props.editor.chain().focus().unsetHighlight().run()
  else if (choice.tone) props.editor.chain().focus().setHighlight({ color: EDITOR_TONES[choice.tone].fill, tone: choice.tone } as any).run()
  else if (choice.hex) props.editor.chain().focus().setHighlight({ color: choice.hex, tone: null } as any).run()
}
</script>

<template>
  <BubbleMenu
    :editor="editor"
    :tippy-options="{ duration: 100, placement: 'top', maxWidth: 'none', theme: 'transparent', onHide: () => { colorMenu = null } }"
  >
    <div class="editor-bubble-menu" role="toolbar" aria-label="格式工具">
      <EditorFontSizeSelect :editor="editor" compact />
      <span class="editor-bubble-divider" aria-hidden="true" />
      <button type="button" :class="{ active: editor.isActive('bold') }" title="粗体" aria-label="粗体" @mousedown.prevent @click="editor.chain().focus().toggleBold().run()"><strong>B</strong></button>
      <button type="button" :class="{ active: editor.isActive('italic') }" title="斜体" aria-label="斜体" @mousedown.prevent @click="editor.chain().focus().toggleItalic().run()"><em>I</em></button>
      <button type="button" :class="{ active: editor.isActive('underline') }" title="下划线" aria-label="下划线" @mousedown.prevent @click="editor.chain().focus().toggleUnderline().run()"><u>U</u></button>
      <button type="button" :class="{ active: editor.isActive('strike') }" title="删除线" aria-label="删除线" @mousedown.prevent @click="editor.chain().focus().toggleStrike().run()"><IconStrikethrough :size="15" /></button>
      <button type="button" :class="{ active: editor.isActive('code') }" title="行内代码" aria-label="行内代码" @mousedown.prevent @click="editor.chain().focus().toggleCode().run()"><IconCode :size="15" /></button>
      <span class="editor-bubble-divider" aria-hidden="true" />
      <div class="wf-bubble-color-host">
        <button type="button" :class="{ active: Boolean(currentTone('textStyle') || currentHex('textStyle')) }" title="文字颜色" aria-label="文字颜色" @mousedown.prevent @click="colorMenu = colorMenu === 'ink' ? null : 'ink'"><strong>A</strong></button>
        <div v-if="colorMenu === 'ink'" class="wf-bubble-palette-pop">
          <EditorColorPalette axis="ink" label="文字颜色" allow-hex recent-actions :current-tone="currentTone('textStyle')" :current-hex="currentHex('textStyle')" @select="applyInk" />
        </div>
      </div>
      <div class="wf-bubble-color-host">
        <button type="button" :class="{ active: editor.isActive('highlight') }" title="背景高亮" aria-label="背景高亮" @mousedown.prevent @click="colorMenu = colorMenu === 'highlight' ? null : 'highlight'"><IconHighlight :size="15" /></button>
        <div v-if="colorMenu === 'highlight'" class="wf-bubble-palette-pop">
          <EditorColorPalette axis="highlight" label="背景高亮" allow-hex recent-actions :current-tone="currentTone('highlight')" :current-hex="currentHex('highlight')" @select="applyHighlight" />
        </div>
      </div>
      <span class="editor-bubble-divider" aria-hidden="true" />
      <button type="button" :class="{ active: editor.isActive('link') }" title="链接" aria-label="链接" @mousedown.prevent @click="$emit('link', ($event.currentTarget as HTMLElement).getBoundingClientRect())"><IconLink :size="15" /></button>
      <button v-if="attachment" type="button" title="图片或附件" aria-label="图片或附件" @mousedown.prevent @click="$emit('attachment')"><IconPaperclip :size="15" /></button>
    </div>
  </BubbleMenu>
</template>

<style scoped>
.editor-bubble-menu {
  display: flex;
  align-items: center;
  gap: 2px;
  padding: 5px;
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-lg);
  background: var(--color-bg-surface);
  box-shadow: var(--dialog-shadow);
}

.editor-bubble-menu button:not(:where(.wf-swatch)) {
  min-width: 28px;
  height: 28px;
  display: inline-grid;
  place-items: center;
  padding: 0 5px;
  border: 0;
  border-radius: var(--radius-sm);
  background: transparent;
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  font-family: var(--type-family-ui);
}

.editor-bubble-menu button:not(:where(.wf-swatch)):is(:hover, :focus-visible, .active) {
  background: var(--color-accent-soft);
  color: var(--color-accent);
  outline: none;
}

.editor-bubble-divider {
  width: 1px;
  height: 16px;
  margin: 0 3px;
  background: var(--color-border-subtle);
}

.wf-bubble-color-host {
  position: relative;
}

.wf-bubble-palette-pop {
  position: absolute;
  top: calc(100% + 6px);
  left: 50%;
  transform: translateX(-50%);
  z-index: var(--layer-popover);
}
</style>

<style>
.tippy-box[data-theme~='transparent'] {
  background: transparent;
  border: 0;
  border-radius: var(--radius-none);
  box-shadow: none;
  padding: 0;
}
</style>
