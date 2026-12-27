import { api } from '@/services/api'

export type ScanStatus = 'QUEUED' | 'STARTING' | 'PENDING' | 'RUNNING' | 'DONE' | 'FAILED' | 'CANCELLED'
export type ResultStatus = 'PASS' | 'FAIL' | 'SKIP' | 'ERROR'
export type SqlType = 'SELECT' | 'INSERT' | 'UPDATE' | 'DELETE' | 'UNKNOWN'

export interface ScanRepository {
  id: number
  name: string
  branch: string | null
}

export interface ScanProject {
  id: string
  name: string
  gitConfigId: number
  defaultBranch: string
}

export interface ScanWorkspace {
  configured: boolean
  externalEnabled: boolean
  timezone: string
  canManage: boolean
  canBind: boolean
  projects: ScanProject[]
  members: { id: string; name: string }[]
}

export interface ScanRun {
  id: string
  teamId: string
  projectId: string
  projectName: string
  branch: string
  status: ScanStatus
  scheduled: boolean
  counts: { total: number; pass: number; fail: number; skip: number; error: number }
  errorMessage: string | null
  createdAt: string
  finishedAt: string | null
  hasResults: boolean
  reportPath: string | null
  externalQueued: number
}

export interface ScanResult {
  id: number
  mapperFile: string | null
  mapperPath: string | null
  datasourceName: string | null
  schemaName: string | null
  namespace: string | null
  statementId: string
  sqlType: string | null
  status: ResultStatus
  rawXml: string | null
  renderedSql: string | null
  filledSql: string | null
  errorMsg: string | null
  aiDiagnosis: string | null
  executeMs: number | null
}

export interface ScanResultQuery {
  page: number
  size: number
  status?: ResultStatus | null
  keyword?: string | null
  sqlType?: SqlType | null
}

export interface ScanPlanInput {
  projectId: string
  branch: string
  dailyTime: string
  recipientIds: string[]
  enabled: boolean
}

export interface ScanPlan extends ScanPlanInput {
  id: string
  projectName: string
  recipientNames: string[]
  nextRunAt: string | null
}

interface Page<T> {
  total: number
  items: T[]
}

const prefix = '/sql-validation'
const teamPath = (id: string) => `${prefix}/teams/${encodeURIComponent(id)}`
const runPath = (id: string) => `${prefix}/runs/${encodeURIComponent(id)}`
const planPath = (id: string) => `${prefix}/schedules/${encodeURIComponent(id)}`

export const sqlValidation = {
  workspace: async (teamId: string) => (await api.get<ScanWorkspace>(`${teamPath(teamId)}/workspace`)).data,
  repositories: async () => (await api.get<ScanRepository[]>(`${prefix}/repositories`)).data,
  bind: async (teamId: string, gitConfigId: number) =>
    (await api.post<ScanProject>(`${teamPath(teamId)}/projects`, { gitConfigId })).data,
  unbind: async (teamId: string, projectId: string) => {
    await api.delete(`${teamPath(teamId)}/projects/${encodeURIComponent(projectId)}`)
  },
  runs: async (teamId: string, page: number, size: number) =>
    (await api.get<Page<ScanRun>>(`${teamPath(teamId)}/runs`, { params: { page, size } })).data,
  run: async (id: string) => (await api.get<ScanRun>(runPath(id))).data,
  start: async (teamId: string, projectId: string, branch: string) =>
    (await api.post<ScanRun>(`${teamPath(teamId)}/runs`, { projectId, branch })).data,
  cancelRun: async (id: string) => (await api.post<ScanRun>(`${runPath(id)}/cancel`)).data,
  results: async (id: string, query: ScanResultQuery) => {
    const params: Record<string, string | number> = { page: query.page, size: query.size }
    if (query.status) params.status = query.status
    if (query.keyword?.trim()) params.keyword = query.keyword.trim()
    if (query.sqlType) params.sqlType = query.sqlType
    return (await api.get<Page<ScanResult>>(`${runPath(id)}/results`, { params })).data
  },
  plans: async (teamId: string) => (await api.get<ScanPlan[]>(`${teamPath(teamId)}/schedules`)).data,
  addPlan: async (teamId: string, plan: ScanPlanInput) =>
    (await api.post<ScanPlan>(`${teamPath(teamId)}/schedules`, plan)).data,
  updatePlan: async (id: string, plan: ScanPlanInput) => (await api.put<ScanPlan>(planPath(id), plan)).data,
  setPlanEnabled: async (id: string, enabled: boolean) =>
    (await api.patch<ScanPlan>(`${planPath(id)}/enabled`, { enabled })).data,
  deletePlan: async (id: string) => {
    await api.delete(planPath(id))
  },
  runPlan: async (id: string) => (await api.post<ScanRun>(`${planPath(id)}/run`)).data,
}
