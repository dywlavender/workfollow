import { createSSRApp, defineComponent, h, nextTick } from 'vue'
import { renderToString } from 'vue/server-renderer'
import { afterEach, describe, expect, it, vi } from 'vitest'

import type { KnowledgeCategory, TeamNote, TeamNoteSubmission, TeamNoteVersion } from '@/services/api'

const fetchKnowledgeNoteMock = vi.fn()
const fetchKnowledgeVersionsMock = vi.fn()

vi.mock('@/services/api', () => ({
  fetchKnowledgeNote: (...args: unknown[]) => fetchKnowledgeNoteMock(...args),
  fetchKnowledgeVersions: (...args: unknown[]) => fetchKnowledgeVersionsMock(...args),
}))

vi.mock('naive-ui', () => ({
  NModal: defineComponent({
    name: 'NModalStub',
    props: { show: Boolean },
    setup(props, { slots }) {
      return () => (props.show ? h('div', { class: 'n-modal-stub' }, slots.default?.()) : null)
    },
  }),
}))

import KnowledgeSnapshotComparison from './KnowledgeSnapshotComparison.vue'
import KnowledgeVersionHistory from './KnowledgeVersionHistory.vue'
import SubmissionWorkspace from './SubmissionWorkspace.vue'

const doc = (lines: string[]) => ({
  type: 'doc',
  content: lines.map((line) => ({ type: 'paragraph', content: [{ type: 'text', text: line }] })),
})

const syntheticUser = {
  id: 'u-1',
  username: 'alice',
  nickname: '测试作者',
  avatarUrl: null,
  systemRole: 'NORMAL' as const,
  canCreateTeam: false,
  onboardingVersion: 1,
  status: 'ACTIVE' as const,
  createdAt: '2026-01-01T00:00:00Z',
  lastLoginAt: null,
}

const syntheticCategories: KnowledgeCategory[] = [
  { id: 'cat-1', teamId: 't-1', name: '技术规范', sortOrder: 1, noteCount: 2, createdAt: '2026-01-01T00:00:00Z', updatedAt: '2026-01-01T00:00:00Z' },
]

function makeVersion(versionNo: number, title: string, lines: string[]): TeamNoteVersion {
  return {
    id: `ver-${versionNo}`,
    teamNoteId: 'kn-1',
    versionNo,
    title,
    contentJson: doc(lines),
    plainText: lines.join('\n'),
    attachmentIds: [],
    categoryId: 'cat-1',
    tags: ['规范'],
    changeType: versionNo === 1 ? 'CREATE' : 'UPDATE',
    changedById: 'u-1',
    sourceSubmissionId: null,
    createdAt: `2026-05-0${versionNo}T10:00:00Z`,
  }
}

function makeTeamNote(versionNo: number): TeamNote {
  return {
    id: 'kn-1',
    teamId: 't-1',
    title: '部署检查清单',
    contentJson: doc(['第一步：运行测试', '第二步：检查配置']),
    plainText: '第一步：运行测试\n第二步：检查配置',
    attachmentIds: [],
    attachments: [],
    categoryId: 'cat-1',
    category: syntheticCategories[0],
    tags: ['规范'],
    sourceType: 'ADMIN_CREATED',
    sourceNoteId: null,
    sourceAuthorId: 'u-1',
    sourceAuthor: syntheticUser,
    sourceSubmissionId: null,
    status: 'PUBLISHED',
    publishedAt: '2026-05-01T10:00:00Z',
    archivedAt: null,
    createdById: 'u-1',
    updatedById: 'u-1',
    createdAt: '2026-05-01T10:00:00Z',
    updatedAt: '2026-05-02T10:00:00Z',
    versionNo,
    myUpdateDraftNoteId: null,
    myUpdateSubmissionId: null,
    myUpdateSubmissionStatus: null,
    permissions: { canEdit: true, canCopy: true, canArchive: true, canDelete: true },
  }
}

function makeSubmission(patch: Partial<TeamNoteSubmission> = {}): TeamNoteSubmission {
  return {
    id: 'sub-1',
    teamId: 't-1',
    sourceNoteId: 'note-1',
    applicantId: 'u-1',
    sourceAuthorId: 'u-1',
    applicant: syntheticUser,
    submissionType: 'UPDATE',
    targetTeamNoteId: 'kn-1',
    baseTeamNoteVersionNo: 1,
    baseTeamNoteSnapshotHash: 'hash-v1',
    snapshotTitle: '部署检查清单（更新）',
    snapshotContentJson: doc(['第一步：运行测试', '第二步：检查配置与密钥', '第三步：灰度发布']),
    snapshotPlainText: '第一步：运行测试\n第二步：检查配置与密钥\n第三步：灰度发布',
    snapshotAttachmentIds: [],
    snapshotAttachments: [],
    snapshotHash: 'hash-sub',
    proposedCategoryId: 'cat-1',
    proposedTagsJson: ['规范'],
    submissionMessage: null,
    status: 'PENDING',
    reviewerId: null,
    reviewedAt: null,
    reviewReason: null,
    reviewReasonCode: null,
    reviewComment: null,
    revisionNo: 1,
    approvedTeamNoteId: null,
    createdAt: '2026-05-02T12:00:00Z',
    updatedAt: '2026-05-02T12:00:00Z',
    ...patch,
  }
}

async function flushPromises() {
  await Promise.resolve()
  await nextTick()
  await Promise.resolve()
  await nextTick()
}

describe('KnowledgeSnapshotComparison', () => {
  it('supports hideHeader and controlled diff/full viewMode without duplicate header bar', async () => {
    const before = { title: '旧标题', contentJson: doc(['旧段落']), attachmentIds: [] }
    const after = { title: '新标题', contentJson: doc(['新段落']), attachmentIds: [] }

    const diffHtml = await renderToString(createSSRApp({
      render: () => h(KnowledgeSnapshotComparison, {
        before,
        after,
        beforeLabel: 'V1',
        afterLabel: 'V2',
        viewMode: 'diff',
        hideHeader: true,
      }),
    }))
    expect(diffHtml).not.toContain('snapshot-comparison-bar')
    expect(diffHtml).toContain('标题')
    expect(diffHtml).toContain('旧标题')
    expect(diffHtml).toContain('新标题')

    const fullHtml = await renderToString(createSSRApp({
      render: () => h(KnowledgeSnapshotComparison, {
        before,
        after,
        beforeLabel: 'V1',
        afterLabel: 'V2',
        viewMode: 'full',
        hideHeader: true,
      }),
    }))
    expect(fullHtml).toContain('snapshot-full-pair')
    expect(fullHtml).toContain('旧段落')
    expect(fullHtml).toContain('新段落')
  })
})

describe('KnowledgeVersionHistory', () => {
  afterEach(() => {
    vi.clearAllMocks()
  })

  it('uses Teleport dialog without Naive UI focus-trap sentinel and avoids duplicate controls', async () => {
    fetchKnowledgeVersionsMock.mockResolvedValue([
      makeVersion(1, '部署检查清单', ['第一步：运行测试']),
      makeVersion(2, '部署检查清单', ['第一步：运行测试', '第二步：灰度发布']),
    ])

    const ctx: { teleports?: Record<string, string> } = {}
    await renderToString(createSSRApp({
      render: () => h(KnowledgeVersionHistory, {
        note: { id: 'kn-1', title: '部署检查清单' },
        teamId: 't-1',
      }),
    }), ctx)
    const teleported = ctx.teleports?.body ?? ''
    expect(teleported).toContain('role="dialog"')
    expect(teleported).toContain('知识版本')
    expect(teleported).not.toContain('<select')
    expect(teleported).not.toContain('对比两个版本')
    expect(teleported).not.toContain('只读预览')
    expect(teleported).not.toContain('n-modal')
  })
})

describe('SubmissionWorkspace review subtraction', () => {
  afterEach(() => {
    vi.clearAllMocks()
  })

  it('hides publish settings inputs, full text, and decision textarea by default and avoids duplicate target buttons', async () => {
    fetchKnowledgeNoteMock.mockResolvedValue(makeTeamNote(1))
    fetchKnowledgeVersionsMock.mockResolvedValue([makeVersion(1, '部署检查清单', ['第一步：运行测试', '第二步：检查配置'])])

    const html = await renderToString(createSSRApp({
      render: () => h(SubmissionWorkspace, {
        mode: 'review',
        submissions: [makeSubmission()],
        selected: makeSubmission(),
        categories: syntheticCategories,
        hideIndex: true,
      }),
    }))
    await flushPromises()

    expect(html).toContain('部署检查清单（更新）')
    expect(html).toContain('基于 V1 → 本次投稿')
    expect(html).toContain('查看全文')
    expect(html).toContain('发布设置')
    expect(html).toContain('退回或拒绝')
    expect(html).toContain('通过并发布')
    // Collapsed by default: no editable publish inputs, no textarea, no duplicate comparison header bar
    expect(html).not.toContain('<textarea')
    expect(html).not.toContain('<select')
    expect(html).not.toContain('snapshot-comparison-bar')
    expect(html).not.toContain('collab-native-btn')
  })

  it('keeps CREATE review collapsed to summary by default with clear full-text toggle', async () => {
    const createSub = makeSubmission({
      submissionType: 'CREATE',
      targetTeamNoteId: null,
      baseTeamNoteVersionNo: null,
      snapshotTitle: '新团队规范',
      snapshotPlainText: '这是一份新投稿的简要摘要。',
    })

    const html = await renderToString(createSSRApp({
      render: () => h(SubmissionWorkspace, {
        mode: 'review',
        submissions: [createSub],
        selected: createSub,
        categories: syntheticCategories,
        hideIndex: true,
      }),
    }))

    expect(html).toContain('新团队规范')
    expect(html).toContain('查看全文')
    expect(html).toContain('展开完整正文')
    expect(html).toContain('这是一份新投稿的简要摘要。')
    expect(html).toContain('通过并发布')
    expect(html).not.toContain('<textarea')
  })
})
