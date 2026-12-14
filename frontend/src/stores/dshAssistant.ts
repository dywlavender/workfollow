import axios from 'axios'
import { defineStore } from 'pinia'
import { computed, ref } from 'vue'

export interface DshConcurrencyLimits {
  max_concurrent: number
  admin_reserved_concurrent?: number
  max_per_user: number
  max_queue_size: number
  queue_wait_timeout_seconds: number
}

export interface DshActiveUser {
  user_id: string
  display_name: string
  env_code?: string | null
  kind: 'user' | 'schedule'
  pool?: 'standard' | 'admin'
  count: number
  is_me: boolean
}

export interface DshLoad {
  running: number
  queued: number
  standard_running?: number
  standard_queued?: number
  admin_running?: number
  admin_queued?: number
  active_users?: DshActiveUser[]
  queued_users?: DshActiveUser[]
}

export interface DshStatus {
  enabled: boolean
  online: boolean
  is_admin: boolean
  environments: string[]
  allowed_envs: string[]
  log_envs?: string[]
  database_envs?: string[]
  limits: DshConcurrencyLimits | null
  load: DshLoad | null
}

export type DshAvailabilityState = 'idle' | 'available' | 'busy' | 'full' | 'offline'

export interface DshAvailabilitySummary {
  state: DshAvailabilityState
  badgeText: string
  headline: string
  detail: string
  tooltip: string
  free: number
  running: number
  maxConcurrent: number
  queued: number
  maxQueueSize: number
  occupancyRatio: number
  activeUsers: DshActiveUser[]
  queuedUsers: DshActiveUser[]
}

export function dshPoolLoad(limits: DshConcurrencyLimits, load: DshLoad) {
  return {
    standardRunning: Math.max(0, load.standard_running ?? load.running),
    standardQueued: Math.max(0, load.standard_queued ?? load.queued),
    adminRunning: Math.max(0, load.admin_running ?? 0),
    adminQueued: Math.max(0, load.admin_queued ?? 0),
    adminCapacity: Math.max(0, limits.admin_reserved_concurrent ?? 0),
  }
}

function loadUserDetails(users: DshActiveUser[], adminLabel: string) {
  return users.map(({ display_name, env_code, count, pool }) => {
    const context = [env_code, pool === 'admin' ? adminLabel : null, count > 1 ? `${count} 轮` : null]
      .filter(Boolean).join(' · ')
    return context ? `${display_name}（${context}）` : display_name
  }).join('、')
}

export interface DshTeamGrant {
  team_id: string
  team_name: string
  log_envs: string[]
  database_envs: string[]
  environments: string[]
}

export interface DshAccessResult {
  user_id: string
  username: string
  nickname: string
  role: string
  status: string
  teams: Pick<DshTeamGrant, 'team_id' | 'team_name' | 'environments'>[]
  allowed_envs: string[]
  bridge: {
    workspaces: { env_code: string; workspace_id: string | null; path_exists: boolean }[]
    can_create_session: boolean
    tool_count: number
    tool_source: 'policy' | 'session'
    reasons: string[]
  } | null
}

export interface DshGrantsResponse {
  environments: string[]
  has_any_grants: boolean
  default_open_all_envs: boolean
  teams: DshTeamGrant[]
}

export interface DshLimitsResponse {
  limits: DshConcurrencyLimits
  load: DshLoad
}

export const useDshAssistantStore = defineStore('dshAssistant', () => {
  const status = ref<DshStatus | null>(null)
  const loading = ref(false)

  let inFlight: AbortController | null = null
  let pollConsumers = 0
  let pollIntervalMs = 5000
  let pollTimer: number | null = null
  let visibilityBound = false

  const availability = computed<DshAvailabilitySummary | null>(() => {
    const current = status.value
    if (!current?.enabled) return null

    if (!current.online || !current.limits || !current.load) {
      return {
        state: 'offline',
        badgeText: '离线',
        headline: 'AI 离线',
        detail: '服务暂不可用',
        tooltip: '代码助手服务当前离线，请点击进入查看或重试连接',
        free: 0,
        running: 0,
        maxConcurrent: current.limits?.max_concurrent ?? 0,
        queued: 0,
        maxQueueSize: current.limits?.max_queue_size ?? 0,
        occupancyRatio: 0,
        activeUsers: [],
        queuedUsers: [],
      }
    }

    const maxConcurrent = Math.max(1, current.limits.max_concurrent)
    const maxQueueSize = Math.max(0, current.limits.max_queue_size)
    const maxPerUser = current.limits.max_per_user
    const { standardRunning: running, standardQueued, adminRunning, adminQueued, adminCapacity } =
      dshPoolLoad(current.limits, current.load)
    const queued = current.is_admin && current.limits.admin_reserved_concurrent !== undefined ? adminQueued : standardQueued
    const free = Math.max(0, maxConcurrent - running)
    const adminFree = current.is_admin ? Math.max(0, adminCapacity - adminRunning) : 0
    const activeUsers = current.load.active_users ?? []
    const allQueuedUsers = current.load.queued_users ?? []
    const queuedUsers = current.is_admin ? allQueuedUsers : allQueuedUsers.filter((user) => user.pool !== 'admin')
    const activeMine = [...activeUsers, ...allQueuedUsers].reduce((count, user) => count + (user.is_me ? user.count : 0), 0)
    const participants = (tooltip: string) => ({
      tooltip: [
        tooltip,
        current.is_admin && (adminCapacity || adminRunning) ? `管理专属 ${adminRunning}/${adminCapacity}` : '',
        activeMine >= maxPerUser ? '本人已达单人并发上限' : '',
        activeUsers.length ? `当前对话中：${loadUserDetails(activeUsers, '专属席位')}` : '',
        queuedUsers.length ? `排队中：${loadUserDetails(queuedUsers, '管理员队列')}` : '',
      ].filter(Boolean).join('\n'),
    })
    const stats = {
      free: queued ? 0 : free || adminFree,
      running,
      maxConcurrent,
      queued,
      maxQueueSize,
      occupancyRatio: Math.min(1, running / maxConcurrent),
      activeUsers,
      queuedUsers,
    }

    if (!running && !queued && (!current.is_admin || !adminRunning)) {
      return {
        ...stats,
        state: 'idle',
        badgeText: '空闲',
        headline: 'AI 空闲',
        detail: `余 ${free}/${maxConcurrent} · 普通池`,
        ...participants(`普通池有 ${free}/${maxConcurrent} 个空位`),
      }
    }

    if (!queued && free > 0) {
      return {
        ...stats,
        state: 'available',
        badgeText: `余${free}`,
        headline: 'AI 有空位',
        detail: `余 ${free}/${maxConcurrent} · 普通池`,
        ...participants(`普通池运行 ${running}/${maxConcurrent}，剩余 ${free} 个席位`),
      }
    }

    if (!queued && adminFree > 0) {
      return {
        ...stats,
        state: 'available',
        badgeText: `余${adminFree}`,
        headline: '管理可用',
        detail: `普通满 · 专属余 ${adminFree}/${adminCapacity}`,
        ...participants(`普通池已满，管理员专属池剩余 ${adminFree} 个席位`),
      }
    }

    if (queued >= maxQueueSize) {
      return {
        ...stats,
        state: 'full',
        badgeText: '已满',
        headline: maxQueueSize ? 'AI 队列已满' : 'AI 繁忙',
        detail: maxQueueSize ? `运行 ${running}/${maxConcurrent} · 排满 ${queued}` : '队列未启用',
        ...participants(maxQueueSize ? `当前队列已满，等待 ${queued}/${maxQueueSize} 轮` : '席位已满，队列未启用'),
      }
    }

    return {
      ...stats,
      state: 'busy',
      badgeText: queued ? `排${queued}` : '繁忙',
      headline: queued ? 'AI 排队中' : 'AI 繁忙',
      detail: queued ? `排队 ${queued} 轮 · 普通 ${running}/${maxConcurrent}` : `席位已满 · ${running}/${maxConcurrent}`,
      ...participants(queued ? `排队等待 ${queued} 轮` : '可用席位已满，新提问将进入队列'),
    }
  })

  async function refresh(options?: { silent?: boolean }) {
    if (inFlight) return status.value
    const controller = new AbortController()
    inFlight = controller
    const silent = Boolean(options?.silent)
    if (!silent) loading.value = true
    try {
      const { data } = await axios.get<DshStatus>('/api/dsh/status', {
        withCredentials: true,
        signal: controller.signal,
        timeout: 10000,
      })
      if (controller.signal.aborted) return null
      status.value = data
      if (!data.enabled) {
        clearPollTimer()
      }
      return data
    } catch (error) {
      if (controller.signal.aborted) return null
      const code = axios.isAxiosError(error) ? error.response?.status : undefined
      if (status.value?.enabled && code !== 401 && code !== 403) {
        status.value = { ...status.value, online: false, load: null }
      } else {
        status.value = null
      }
      return status.value
    } finally {
      if (inFlight === controller) {
        inFlight = null
        loading.value = false
      }
    }
  }

  function clearPollTimer() {
    if (pollTimer !== null) {
      window.clearInterval(pollTimer)
      pollTimer = null
    }
  }

  function handleVisibilityChange() {
    if (document.visibilityState === 'visible' && pollConsumers > 0 && status.value?.enabled) {
      void refresh({ silent: true })
    }
  }

  function ensurePollTimer() {
    if (pollTimer !== null || pollConsumers <= 0) return
    pollTimer = window.setInterval(() => {
      if (document.visibilityState !== 'visible') return
      if (status.value && !status.value.enabled) {
        clearPollTimer()
        return
      }
      void refresh({ silent: true })
    }, pollIntervalMs)
  }

  function startPolling(intervalMs = 5000) {
    pollConsumers += 1
    pollIntervalMs = Math.max(2000, intervalMs)
    if (!visibilityBound && typeof document !== 'undefined') {
      document.addEventListener('visibilitychange', handleVisibilityChange)
      visibilityBound = true
    }
    ensurePollTimer()
    void refresh({ silent: status.value !== null })
  }

  function stopPolling() {
    pollConsumers = Math.max(0, pollConsumers - 1)
    if (pollConsumers === 0) {
      clearPollTimer()
      if (visibilityBound && typeof document !== 'undefined') {
        document.removeEventListener('visibilitychange', handleVisibilityChange)
        visibilityBound = false
      }
    }
  }

  async function fetchGrants(): Promise<DshGrantsResponse> {
    const { data } = await axios.get<DshGrantsResponse>('/api/dsh/grants', { withCredentials: true })
    return data
  }

  async function saveTeamGrants({ team_id: teamId, environments }: DshTeamGrant): Promise<DshTeamGrant> {
    const { data } = await axios.put<DshTeamGrant>(
      `/api/dsh/grants/${encodeURIComponent(teamId)}`,
      { environments },
      { withCredentials: true },
    )
    return data
  }

  async function checkAccess(q: string): Promise<DshAccessResult[]> {
    const { data } = await axios.get<{ users: DshAccessResult[] }>('/api/dsh/access-check', {
      params: { q: q.trim() }, withCredentials: true,
    })
    return data.users
  }

  async function fetchLimits(): Promise<DshLimitsResponse> {
    const { data } = await axios.get<DshLimitsResponse>('/api/dsh/limits', { withCredentials: true })
    return data
  }

  async function saveLimits(limits: DshConcurrencyLimits): Promise<DshLimitsResponse> {
    const { data } = await axios.put<DshLimitsResponse>('/api/dsh/limits', limits, { withCredentials: true })
    if (status.value) {
      status.value = { ...status.value, limits: data.limits, load: data.load }
    }
    return data
  }

  function reset() {
    inFlight?.abort()
    inFlight = null
    loading.value = false
    clearPollTimer()
    status.value = null
  }

  return {
    status,
    loading,
    availability,
    refresh,
    startPolling,
    stopPolling,
    fetchGrants,
    saveTeamGrants,
    checkAccess,
    fetchLimits,
    saveLimits,
    reset,
  }
})
