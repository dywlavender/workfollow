<script setup lang="ts">
import type { WorkFollowSlashCommand, WorkFollowSlashCommandItem } from '@/modules/editor/slashCommands'

const props = defineProps<{
  open: boolean
  commands: WorkFollowSlashCommandItem[]
  activeIndex: number
  position: { left: number; top: number }
  idPrefix: string
  query?: string
  ariaLabel?: string
}>()

const emit = defineEmits<{
  select: [type: WorkFollowSlashCommand]
  hover: [index: number]
}>()

function showGroupDivider(index: number): boolean {
  if (index === 0) return true
  return props.commands[index]?.group !== props.commands[index - 1]?.group
}
</script>

<template>
  <Teleport to="body">
    <section
      v-if="open && commands.length"
      class="task-slash-menu wf-slash-menu"
      :style="{ left: `${position.left}px`, top: `${position.top}px` }"
      role="listbox"
      :aria-label="ariaLabel ?? '插入格式'"
      @mousedown.prevent.stop
      @click.stop
    >
      <div v-if="query" class="wf-slash-query-bar">
        <span>筛选：/{{ query }}</span>
        <small>{{ commands.length }} 项</small>
      </div>
      <template v-for="(command, index) in commands" :key="command.type">
        <div v-if="showGroupDivider(index)" class="wf-slash-group-label" :class="{ 'is-first': index === 0 }">
          {{ command.group }}
        </div>
        <button
          :id="`${idPrefix}-${command.type}`"
          type="button"
          role="option"
          :class="{ active: activeIndex === index }"
          :aria-selected="activeIndex === index"
          @mousemove="emit('hover', index)"
          @click="emit('select', command.type)"
        >
          <span class="wf-slash-mark">{{ command.mark }}</span>
          <strong class="wf-slash-label">{{ command.label }}</strong>
          <kbd v-if="command.hint" class="wf-slash-hint">{{ command.hint }}</kbd>
        </button>
      </template>
    </section>
  </Teleport>
</template>
