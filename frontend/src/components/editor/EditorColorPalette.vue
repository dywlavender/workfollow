<script setup lang="ts">
import { IconCheck, IconSlash } from '@tabler/icons-vue'
import { computed, ref } from 'vue'

import {
  EDITOR_PALETTE_SWATCHES,
  EDITOR_TONE_LIST,
  EDITOR_TONES,
  isLightHex,
  loadRecentColors,
  normalizeHex,
  rememberRecentColor,
  type ColorAxis,
  type ColorChoice,
  type EditorToneId,
} from '@/modules/editor/colors'

const props = withDefaults(defineProps<{
  axis: 'ink' | 'highlight' | 'background'
  label?: string
  allowHex?: boolean
  recentActions?: boolean
  currentTone?: EditorToneId | null
  currentHex?: string | null
}>(), {
  label: '颜色',
  allowHex: false,
  recentActions: false,
  currentTone: null,
  currentHex: null,
})

const emit = defineEmits<{
  select: [choice: ColorChoice | null]
}>()

const recents = ref(loadRecentColors())
const normalizedCurrentHex = computed(() => normalizeHex(props.currentHex))
const isDefault = computed(() => !props.currentTone && !normalizedCurrentHex.value)

const axisRecents = computed(() => {
  if (!props.recentActions || (props.axis !== 'ink' && props.axis !== 'highlight')) return []
  return recents.value.filter((item) => item.axis === props.axis).slice(0, 6)
})

function choose(choice: ColorChoice | null) {
  if (choice && (props.axis === 'ink' || props.axis === 'highlight')) {
    recents.value = rememberRecentColor(props.axis as ColorAxis, choice)
  }
  emit('select', choice)
}

function isToneCurrent(tone: EditorToneId): boolean {
  return props.currentTone === tone
}

function isHexCurrent(hex: string): boolean {
  return !props.currentTone && normalizedCurrentHex.value === hex
}

function swatchTitle(entry: { tone?: EditorToneId; hex?: string }): string {
  if (entry.tone) return `${props.label} · ${EDITOR_TONES[entry.tone].title}`
  const match = EDITOR_PALETTE_SWATCHES.find((s) => s.hex === entry.hex)
  return `${props.label} · ${match?.name || entry.hex || ''}`
}
</script>

<template>
  <section class="wf-color-palette" :class="{ 'is-rich': allowHex }" :aria-label="`选择${label}`" @mousedown.prevent>
    <div v-if="axisRecents.length" class="wf-palette-section">
      <div class="wf-palette-label">最近使用</div>
      <div class="wf-swatch-grid is-recent">
        <button
          v-for="(entry, idx) in axisRecents"
          :key="`recent-${idx}`"
          type="button"
          class="wf-swatch"
          :class="{ 'is-hex': Boolean(entry.hex), 'is-light': entry.hex ? isLightHex(entry.hex) : false }"
          :data-axis="axis"
          :data-tone="entry.tone || undefined"
          :style="entry.hex ? { '--swatch-hex': entry.hex } : undefined"
          :title="swatchTitle(entry)"
          :aria-label="swatchTitle(entry)"
          @click="choose(entry.tone ? { tone: entry.tone } : { hex: entry.hex })"
        >
          <span v-if="axis === 'ink' && entry.tone">A</span>
        </button>
      </div>
    </div>

    <div class="wf-palette-section">
      <div class="wf-palette-label">{{ allowHex ? '主题自适应' : label }}</div>
      <div class="wf-swatch-grid is-tones">
        <button
          type="button"
          class="wf-swatch is-default"
          :data-axis="axis"
          :aria-pressed="isDefault"
          title="默认"
          aria-label="恢复默认颜色"
          @click="choose(null)"
        >
          <IconSlash :size="12" />
        </button>
        <button
          v-for="tone in EDITOR_TONE_LIST"
          :key="tone.id"
          type="button"
          class="wf-swatch"
          :data-axis="axis"
          :data-tone="tone.id"
          :aria-pressed="isToneCurrent(tone.id)"
          :title="tone.title"
          :aria-label="tone.title"
          @click="choose({ tone: tone.id })"
        >
          <span v-if="axis === 'ink'">A</span>
          <IconCheck v-else-if="isToneCurrent(tone.id)" :size="12" />
        </button>
      </div>
    </div>

    <div v-if="allowHex" class="wf-palette-section">
      <div class="wf-palette-label">调色板</div>
      <div class="wf-swatch-grid is-hex-grid">
        <button
          v-for="swatch in EDITOR_PALETTE_SWATCHES"
          :key="swatch.hex"
          type="button"
          class="wf-swatch is-hex"
          :class="{ 'is-light': isLightHex(swatch.hex) }"
          :data-axis="axis"
          :style="{ '--swatch-hex': swatch.hex }"
          :aria-pressed="isHexCurrent(swatch.hex)"
          :title="swatch.name"
          :aria-label="swatch.name"
          @click="choose({ hex: swatch.hex })"
        >
          <IconCheck v-if="isHexCurrent(swatch.hex)" :size="11" />
        </button>
      </div>
    </div>
  </section>
</template>
