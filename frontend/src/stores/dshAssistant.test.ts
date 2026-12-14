import axios from 'axios'
import { createPinia, setActivePinia } from 'pinia'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { useDshAssistantStore, type DshStatus } from './dshAssistant'

function fixture(isAdmin: boolean): DshStatus {
  return {
    enabled: true,
    online: true,
    is_admin: isAdmin,
    environments: ['SITA'],
    allowed_envs: ['SITA'],
    limits: { max_concurrent: 2, admin_reserved_concurrent: 1, max_per_user: 1, max_queue_size: 3, queue_wait_timeout_seconds: 120 },
    load: { running: 2, queued: 1, standard_running: 2, standard_queued: 1, admin_running: 0, admin_queued: 0 },
  }
}

describe('DSH pool availability', () => {
  beforeEach(() => setActivePinia(createPinia()))
  afterEach(() => { vi.restoreAllMocks() })

  it('saves one grant per environment and queries effective member permissions', async () => {
    const store = useDshAssistantStore()
    const put = vi.spyOn(axios, 'put').mockResolvedValue({ data: {} })
    await store.saveTeamGrants({ team_id: 'a', team_name: '研发', environments: ['MASTER'], log_envs: [], database_envs: [] })
    expect(put).toHaveBeenCalledWith('/api/dsh/grants/a', { environments: ['MASTER'] }, { withCredentials: true })
    const get = vi.spyOn(axios, 'get').mockResolvedValue({ data: { users: [{ username: 'test', bridge: null }] } })
    expect(await store.checkAccess(' test ')).toEqual([{ username: 'test', bridge: null }])
    expect(get).toHaveBeenCalledWith('/api/dsh/access-check', { params: { q: 'test' }, withCredentials: true })
  })

  it('preserves the current account on a failed probe but clears it when access expires', async () => {
    const store = useDshAssistantStore()
    store.status = fixture(true)
    vi.spyOn(axios, 'get')
      .mockRejectedValueOnce(new Error('timeout'))
      .mockRejectedValueOnce({ isAxiosError: true, response: { status: 401 } })
    await store.refresh({ silent: true })
    expect(store.status).toMatchObject({ enabled: true, is_admin: true, online: false, load: null })
    await store.refresh({ silent: true })
    expect(store.status).toBeNull()
  })

  it('discards an old account probe that completes after a user switch', async () => {
    const store = useDshAssistantStore()
    vi.spyOn(axios, 'get')
      .mockResolvedValueOnce({ data: fixture(true) })
      .mockResolvedValueOnce({ data: fixture(false) })
    const previous = store.refresh()
    store.reset()
    await store.refresh()
    expect(await previous).toBeNull()
    expect(store.status?.is_admin).toBe(false)
  })

  it('only offers a reserved seat to an administrator when the standard pool is full', () => {
    const store = useDshAssistantStore()
    store.status = fixture(false)
    expect(store.availability?.headline).toBe('AI 排队中')
    expect(store.availability?.free).toBe(0)
    store.status = fixture(true)
    expect(store.availability?.headline).toBe('管理可用')
    expect(store.availability?.detail).toBe('普通满 · 专属余 1/1')
  })

  it('shows reserved users without letting them fill the standard pool indicator', () => {
    const store = useDshAssistantStore()
    const status = fixture(false)
    status.load = {
      running: 1, queued: 0, admin_running: 1, admin_queued: 1,
      active_users: [{ user_id: 'root', display_name: '管理员', kind: 'user', pool: 'admin', count: 1, is_me: false }],
      queued_users: [{ user_id: 'root-2', display_name: '二号管理员', kind: 'user', pool: 'admin', count: 1, is_me: false }],
    }
    store.status = status
    expect(store.availability?.headline).toBe('AI 有空位')
    expect(store.availability?.queuedUsers).toEqual([])
    expect(store.availability?.tooltip).toContain('管理员（专属席位）')
  })

  it('falls back to ordinary counts on a bridge without pool fields', () => {
    const store = useDshAssistantStore()
    const status = fixture(true)
    delete status.limits?.admin_reserved_concurrent
    status.load = { running: 2, queued: 1 }
    store.status = status
    expect(store.availability?.headline).toBe('AI 排队中')
    expect(store.availability?.free).toBe(0)
  })
})
