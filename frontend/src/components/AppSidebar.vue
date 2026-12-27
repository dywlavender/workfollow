<script setup lang="ts">
import { computed, onMounted, onUnmounted, watch } from 'vue'
import {
  IconBell,
  IconCalendar,
  IconChecklist,
  IconClipboardCheck,
  IconDatabase,
  IconFileText,
  IconHome,
  IconLink,
  IconMessageChatbot,
  IconSettings,
  IconUser,
} from '@tabler/icons-vue'
import { useRoute } from 'vue-router'

import { preloadRoute } from '@/router'
import { prefetchCalendarTodos, prefetchNotesList } from '@/services/prefetch'
import { useWorkspaceStore } from '@/stores/workspace'
import { useAuthStore } from '@/stores/auth'
import { useDshAssistantStore } from '@/stores/dshAssistant'
import { useRealtimeStore } from '@/stores/realtime'

const route = useRoute()
const auth = useAuthStore()
const workspace = useWorkspaceStore()
const dsh = useDshAssistantStore()
const realtime = useRealtimeStore()
const unreadCount = computed(() => realtime.unreadCount)
const pendingReviewTopicsCount = computed(() => realtime.pendingReviewTopicsCount)
const showReviewsNav = computed(() => (
  auth.user?.systemRole === 'ROOT' || workspace.teams.some(t => t.status === 'ACTIVE')
))
const aiAvailability = computed(() => dsh.availability)
const aiPeople = computed(() => {
  const seen = new Set<string>()
  return (aiAvailability.value?.activeUsers ?? []).filter((user) => {
    const key = user.kind === 'schedule' ? `${user.user_id}:${user.env_code ?? ''}` : user.user_id
    if (seen.has(key)) return false
    seen.add(key)
    return true
  })
})

const aiSlots = computed(() => {
  const info = aiAvailability.value
  if (!info || info.state === 'offline' || info.maxConcurrent <= 0 || info.maxConcurrent > 8) {
    return []
  }
  return Array.from({ length: info.maxConcurrent }, (_, idx) => idx < info.running)
})

let reviewPollTimer: number | undefined

function refreshReviewBadge() {
  if (showReviewsNav.value) void realtime.refreshPendingReviewTopicsCount()
  else realtime.pendingReviewTopicsCount = 0
}

watch(showReviewsNav, () => {
  refreshReviewBadge()
})

onMounted(() => {
  void realtime.refreshUnreadCount()
  refreshReviewBadge()
  reviewPollTimer = window.setInterval(refreshReviewBadge, 30_000)
  dsh.startPolling(5000)
})

onUnmounted(() => {
  if (reviewPollTimer !== undefined) window.clearInterval(reviewPollTimer)
  dsh.stopPolling()
})

interface RailItem {
  label: string
  shortLabel: string
  icon: unknown
  to: string | { path: string; query?: Record<string, string | undefined> }
  badge?: 'unread' | 'reviews' | 'ai'
}

const railNavigation = computed((): RailItem[] => {
  const items: RailItem[] = [
    { label: '首页', shortLabel: '首页', icon: IconHome, to: '/' },
    { label: '代办', shortLabel: '代办', icon: IconChecklist, to: '/todos' },
    { label: '日历', shortLabel: '日历', icon: IconCalendar, to: '/calendar' },
    { label: '全部笔记', shortLabel: '笔记', icon: IconFileText, to: '/notes' },
    ...(showReviewsNav.value ? [{ label: 'SQL 校验', shortLabel: 'SQL 校验', icon: IconDatabase, to: '/sql-validation' }] : []),
    { label: '常用', shortLabel: '常用', icon: IconLink, to: '/common' },
    { label: '通知', shortLabel: '通知', icon: IconBell, to: '/notifications', badge: 'unread' },
  ]
  if (showReviewsNav.value) {
    items.push({ label: '评审', shortLabel: '评审', icon: IconClipboardCheck, to: '/reviews', badge: 'reviews' })
  }
  if (dsh.status?.enabled) {
    items.push({ label: '代码助手', shortLabel: '助手', icon: IconMessageChatbot, to: '/assistant', badge: 'ai' })
  }
  return items
})

function isActive(target: string | { path: string; query?: Record<string, string | undefined> }): boolean {
  if (typeof target === 'string') {
    const [path, hash] = target.split('#')
    if (route.path !== path) return false
    // A task view is represented by the query string; the rail entry should
    // stay active for today/week/inbox/month/completed alike.
    if (path === '/todos' || path === '/reviews' || path === '/sql-validation') return true
    if (hash) return route.hash === `#${hash}`
    return Object.keys(route.query).length === 0 && !route.hash
  }
  if (route.path !== target.path) return false
  const entries = Object.entries(target.query ?? {})
  if (!entries.length) return Object.keys(route.query).length === 0
  return entries.every(([key, value]) => route.query[key] === value)
}

function preloadTarget(target: string | { path: string; query?: Record<string, string | undefined> }) {
  const path = typeof target === 'string' ? target : target.path
  if (path === route.path) return
  const routeName = path === '/' ? 'home'
    : path === '/todos' ? 'todos'
    : path === '/calendar' ? 'calendar'
    : path === '/notes' ? 'notes'
    : path === '/sql-validation' ? 'sqlValidation'
    : path === '/reviews' ? 'reviews'
    : path === '/common' ? 'common'
    : path === '/notifications' ? 'notifications'
    : null
  if (routeName) preloadRoute(routeName)
  if (routeName === 'calendar') prefetchCalendarTodos()
  if (routeName === 'notes') prefetchNotesList()
}

function itemAriaLabel(item: RailItem): string {
  if (item.badge === 'unread' && unreadCount.value) {
    return `${item.label}，${unreadCount.value} 条未读`
  }
  if (item.badge === 'reviews' && pendingReviewTopicsCount.value) {
    return `${item.label}，${pendingReviewTopicsCount.value} 个待处理主题`
  }
  if (item.badge === 'ai' && aiAvailability.value) {
    return `${item.label}，${aiAvailability.value.tooltip}`
  }
  return item.label
}
</script>

<template>
  <aside class="sidebar is-task-shell">
    <RouterLink class="brand" to="/" aria-label="备忘录 首页">
      <span class="brand-mark" aria-hidden="true">
        <svg viewBox="0 0 24 24" width="16" height="16"><path d="M5.5 4.2h7.8l3.4 3.4v10.4a1.9 1.9 0 0 1-1.9 1.9H5.5a1.9 1.9 0 0 1-1.9-1.9V6.1a1.9 1.9 0 0 1 1.9-1.9z" fill="currentColor" opacity=".14"/><path d="M13.3 4.2l3.4 3.4h-2.7a.7.7 0 0 1-.7-.7z" fill="currentColor" opacity=".4"/><path d="M6.6 8.3h3.4M6.6 11.2h2.6" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" opacity=".45"/><path d="M5.9 14.5 L9.2 17.7 L17.4 8.5" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/></svg>
      </span>
      <span class="brand-name">备忘录</span>
    </RouterLink>
    <nav class="navigation rail-navigation" aria-label="全局导航">
      <RouterLink
        v-for="item in railNavigation"
        :key="item.label"
        class="rail-item"
        :class="{ active: isActive(item.to) }"
        :to="item.to"
        :title="item.badge === 'ai' && aiAvailability ? aiAvailability.tooltip : undefined"
        :aria-label="itemAriaLabel(item)"
        @pointerenter="preloadTarget(item.to)"
        @focus="preloadTarget(item.to)"
      >
        <component :is="item.icon" :size="19" :stroke-width="1.8" aria-hidden="true" />
        <span class="rail-label" aria-hidden="true">{{ item.shortLabel }}</span>
        <span v-if="item.badge === 'unread' && unreadCount" class="rail-badge" aria-hidden="true">{{ unreadCount > 99 ? '99+' : unreadCount }}</span>
        <span v-else-if="item.badge === 'reviews' && pendingReviewTopicsCount" class="rail-badge" aria-hidden="true">{{ pendingReviewTopicsCount }}</span>
        <span
          v-else-if="item.badge === 'ai' && aiAvailability"
          class="rail-ai-pill"
          :class="`is-${aiAvailability.state}`"
          aria-hidden="true"
        >
          <span class="rail-ai-dot" />
          {{ aiAvailability.badgeText }}
        </span>
      </RouterLink>
    </nav>

    <div class="sidebar-bottom">
      <RouterLink
        v-if="aiAvailability"
        class="sidebar-ai-card"
        :class="[`is-${aiAvailability.state}`, { active: route.path === '/assistant' }]"
        to="/assistant"
        :title="aiAvailability.tooltip"
        :aria-label="aiAvailability.tooltip"
      >
        <div class="sidebar-ai-head">
          <span class="sidebar-ai-dot" aria-hidden="true" />
          <strong class="sidebar-ai-title">{{ aiAvailability.headline }}</strong>
        </div>

        <div
          v-if="aiSlots.length > 0"
          class="sidebar-ai-slots"
          aria-hidden="true"
        >
          <span
            v-for="(occupied, idx) in aiSlots"
            :key="idx"
            class="sidebar-ai-slot"
            :class="{ occupied }"
          />
        </div>
        <div
          v-else-if="aiAvailability.state !== 'offline'"
          class="sidebar-ai-meter"
          aria-hidden="true"
        >
          <span
            class="sidebar-ai-meter-fill"
            :style="{ width: `${Math.round(aiAvailability.occupancyRatio * 100)}%` }"
          />
        </div>

        <span class="sidebar-ai-detail">{{ aiAvailability.detail }}</span>
        <div v-if="aiPeople.length" class="sidebar-ai-people" aria-hidden="true">
          <span
            v-for="user in aiPeople.slice(0, 3)"
            :key="`${user.user_id}:${user.env_code ?? ''}`"
            class="sidebar-ai-person"
            :class="{ 'is-me': user.is_me, 'is-schedule': user.kind === 'schedule' }"
          >{{ user.kind === 'schedule' ? '定时巡检' : user.display_name }}</span>
          <span v-if="aiPeople.length > 3" class="sidebar-ai-person">
            +{{ aiPeople.length - 3 }}
          </span>
        </div>
        <span v-if="aiAvailability.queuedUsers.length" class="sidebar-ai-detail" aria-hidden="true">
          排队：{{ aiAvailability.queuedUsers.map((user) => user.display_name).join('、') }}
        </span>
      </RouterLink>

      <RouterLink class="sidebar-settings-link" to="/settings" :class="{ active: route.path === '/settings' }" aria-label="设置" @pointerenter="preloadRoute('settings')" @focus="preloadRoute('settings')">
        <IconSettings :size="19" :stroke-width="1.8" aria-hidden="true" />
        <span>设置</span>
      </RouterLink>
      <div class="user-card">
        <span class="avatar"><IconUser :size="17" :stroke-width="1.8" aria-hidden="true" /></span>
        <span class="user-meta"><strong>{{ auth.user?.nickname ?? '个人空间' }}</strong><small>{{ auth.user?.username ?? '本地数据' }}</small></span>
      </div>
    </div>
  </aside>
</template>

<style scoped>
.rail-ai-pill {
  position: absolute;
  right: var(--space-2);
  top: 50%;
  transform: translateY(-50%);
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  padding: 2px 6px;
  border-radius: var(--radius-full);
  font-size: var(--font-size-micro);
  font-weight: var(--font-weight-semibold);
  font-variant-numeric: tabular-nums;
  line-height: var(--line-height-compact);
  pointer-events: none;
}

.rail-ai-dot {
  width: 6px;
  height: 6px;
  border-radius: var(--radius-circle);
  background: currentColor;
  flex: 0 0 auto;
}

.rail-ai-pill.is-idle,
.rail-ai-pill.is-available {
  background: var(--color-success-soft);
  color: var(--color-success);
}

.rail-ai-pill.is-busy {
  background: var(--color-warning-soft);
  color: var(--color-warning);
}

.rail-ai-pill.is-full,
.rail-ai-pill.is-offline {
  background: var(--color-danger-soft);
  color: var(--color-danger);
}

.sidebar-ai-card {
  display: flex;
  flex-direction: column;
  gap: 6px;
  margin: 0 0 var(--space-2);
  padding: var(--space-2) 10px;
  border: 1px solid var(--color-border-subtle);
  border-radius: var(--radius-md);
  text-decoration: none;
  font-variant-numeric: tabular-nums;
  transition:
    background-color var(--motion-duration-fast) var(--motion-ease-standard),
    border-color var(--motion-duration-fast) var(--motion-ease-standard),
    box-shadow var(--motion-duration-fast) var(--motion-ease-standard);
}

.sidebar-ai-card.is-idle,
.sidebar-ai-card.is-available {
  background: var(--color-success-soft);
  border-color: color-mix(in srgb, var(--color-success) 32%, transparent);
  color: var(--color-success);
}

.sidebar-ai-card.is-busy {
  background: var(--color-warning-soft);
  border-color: color-mix(in srgb, var(--color-warning) 36%, transparent);
  color: var(--color-warning);
}

.sidebar-ai-card.is-full,
.sidebar-ai-card.is-offline {
  background: var(--color-danger-soft);
  border-color: color-mix(in srgb, var(--color-danger) 34%, transparent);
  color: var(--color-danger);
}

.sidebar-ai-card:hover,
.sidebar-ai-card:focus-visible {
  box-shadow: var(--shadow-xs);
  border-color: currentColor;
  outline: none;
}

.sidebar-ai-head {
  display: flex;
  align-items: center;
  gap: 6px;
  min-width: 0;
}

.sidebar-ai-dot {
  position: relative;
  width: 8px;
  height: 8px;
  border-radius: var(--radius-circle);
  background: currentColor;
  flex: 0 0 auto;
}

.sidebar-ai-card.is-idle .sidebar-ai-dot::after,
.sidebar-ai-card.is-available .sidebar-ai-dot::after {
  content: '';
  position: absolute;
  inset: -3px;
  border-radius: var(--radius-circle);
  background: currentColor;
  opacity: 0.35;
  animation: sidebar-ai-pulse 2s var(--motion-ease-standard) infinite;
}

.sidebar-ai-title {
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  font-size: var(--font-size-label);
  font-weight: var(--font-weight-bold);
  line-height: var(--line-height-compact);
  color: currentColor;
}

.sidebar-ai-slots {
  display: flex;
  gap: 3px;
  width: 100%;
}

.sidebar-ai-slot {
  flex: 1 1 0;
  height: 5px;
  border-radius: var(--radius-full);
  background: color-mix(in srgb, currentColor 24%, transparent);
}

.sidebar-ai-slot.occupied {
  background: currentColor;
}

.sidebar-ai-card.is-idle .sidebar-ai-slot {
  background: color-mix(in srgb, var(--color-success) 55%, transparent);
}

.sidebar-ai-meter {
  width: 100%;
  height: 5px;
  border-radius: var(--radius-full);
  background: color-mix(in srgb, currentColor 22%, transparent);
  overflow: hidden;
}

.sidebar-ai-meter-fill {
  display: block;
  height: 100%;
  border-radius: var(--radius-full);
  background: currentColor;
}

.sidebar-ai-detail {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  font-size: var(--font-size-micro);
  font-weight: var(--font-weight-medium);
  line-height: var(--line-height-compact);
  color: color-mix(in srgb, currentColor 82%, var(--color-text-primary));
}

.sidebar-ai-people {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-1);
}

.sidebar-ai-person {
  min-inline-size: 0;
  max-inline-size: 100%;
  overflow: hidden;
  white-space: nowrap;
  text-overflow: ellipsis;
  padding-inline: var(--space-1);
  border-radius: var(--radius-full);
  background: var(--color-bg-subtle);
  color: var(--color-text-secondary);
  font-size: var(--font-size-micro);
  line-height: var(--line-height-compact);
}

.sidebar-ai-person.is-me {
  background: var(--color-accent-soft);
  color: var(--color-accent);
}

.sidebar-ai-person.is-schedule {
  background: var(--color-warning-soft);
  color: var(--color-warning);
}

@keyframes sidebar-ai-pulse {
  0%, 100% {
    transform: scale(0.95);
    opacity: 0.38;
  }
  50% {
    transform: scale(1.55);
    opacity: 0;
  }
}

@media (prefers-reduced-motion: reduce) {
  .sidebar-ai-card.is-idle .sidebar-ai-dot::after,
  .sidebar-ai-card.is-available .sidebar-ai-dot::after {
    animation: none;
    opacity: 0.25;
  }
}
</style>
