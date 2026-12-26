import { randomUUID } from 'node:crypto'
import { dirname, resolve } from 'node:path'
import { setTimeout as sleep } from 'node:timers/promises'
import { isSameOrInsideReal, readJson } from './config.mjs'

export async function postJson(url, body, headers, signal, service) {
  let response
  try {
    response = await fetch(url, {
      method: 'POST',
      headers: { 'content-type': 'application/json', ...headers },
      body: JSON.stringify(body),
      redirect: 'error',
      signal,
    })
  } catch {
    throw new Error(signal.aborted ? `${service} 请求超时` : `无法连接 ${service}`)
  }
  if (!response.ok) throw new Error(`${service} 返回 HTTP ${response.status}`)
  try {
    return { status: response.status, body: await response.json() }
  } catch {
    throw new Error(`${service} 返回了无效的 JSON`)
  }
}

export function loadBridge(config) {
  const bridge = readJson(config.bridgePath)
  const internalToken = process.env.WF_DSH_INTERNAL_TOKEN || bridge.internal_token
  if (typeof internalToken !== 'string' || internalToken.length < 16 || internalToken.startsWith('REPLACE_')) {
    throw new Error('请配置 bridge.json 的 internal_token')
  }
  return { bridge, internalToken }
}

function selectModel(catalog, preferred) {
  const models = catalog.groups
    .filter((group) => catalog.routableProviders.includes(group.id))
    .flatMap((group) => group.models.map((model) => ({ provider: group.id, model: model.id })))
  if (preferred) {
    const matches = models.filter(({ provider, model }) => preferred === model || preferred === `${provider}/${model}`)
    if (matches.length !== 1) throw new Error('DSH preferred_model 未配置或不唯一，请填写「提供方/模型」')
    return matches[0]
  }
  const defaultModel = catalog.default
  if (models.some(({ provider, model }) => provider === defaultModel.provider && model === defaultModel.model)) {
    return defaultModel
  }
  if (!models.length) throw new Error('DSH 没有可用模型，请在助手管理中配置模型')
  return models[0]
}

function readTurn(page) {
  const events = page.records.map((record) => record.event)
  const end = events.findLast((event) => event.type === 'turn/end')
  if (!end) return null
  if (end.data.reason.kind !== 'completed') {
    const reason = end.data.reason ?? {}
    const kind = typeof reason.kind === 'string' ? reason.kind : 'unknown'
    const rawDetail = reason.error?.message ?? reason.message ?? reason.detail ?? ''
    const detail = typeof rawDetail === 'string' && rawDetail.trim()
      ? `：${rawDetail.trim().replace(/\s+/g, ' ').slice(0, 240)}`
      : ''
    throw new Error(`DSH 评审没有正常完成（${kind}${detail}）`)
  }
  const finalMessage = events
    .filter((event) => event.type === 'assistant/message' && event.data.turn === end.data.turn && !event.data.interrupted)
    .map((event) => event.data.message.content.filter((part) => part.type === 'text').map((part) => part.text).join('').trim())
    .findLast(Boolean)
  if (!finalMessage) throw new Error('DSH 未返回评审正文')
  return finalMessage
}

export function resolveEnvironmentRoot(config, bridge, envCode) {
  const configuredPath = bridge.environments?.[envCode]?.path
  if (!configuredPath || typeof configuredPath !== 'string') return null
  return resolve(dirname(config.bridgePath), configuredPath)
}

export async function reviewWithDsh(config, targetOrGroup, prompt, { bridge, internalToken }, pollMs = 1000) {
  const envCode = targetOrGroup.envCode
  const targets = Array.isArray(targetOrGroup.targets) ? targetOrGroup.targets : [targetOrGroup]
  const envRoot = resolveEnvironmentRoot(config, bridge, envCode)
  if (!envRoot || targets.some((item) => !isSameOrInsideReal(item.path, envRoot))) {
    throw new Error('Git 镜像目录必须与 DSH 代码环境目录一致或位于其内部')
  }
  const headers = {
    'x-wf-internal-token': internalToken,
    'x-wf-user-id': config.review.reviewerId,
    'x-wf-user-role': 'USER',
    'x-wf-allowed-envs': envCode,
    'x-wf-automation': 'code-review',
  }
  const timeout = AbortSignal.timeout(config.review.timeoutMs)
  const perCallMs = Math.min(30_000, Math.max(5_000, config.review.timeoutMs))
  const call = async (method, request, signal = timeout, requestTimeoutMs = perCallMs) => {
    const rpcId = randomUUID()
    const combinedSignal = requestTimeoutMs
      ? AbortSignal.any([signal, AbortSignal.timeout(requestTimeoutMs)])
      : signal
    const { body } = await postJson(`${config.dshUrl}/api/${method}`, {
      type: 'client-request',
      rpcId,
      method,
      payload: { args: request ? { request } : {} },
    }, headers, combinedSignal, `DSH ${method}`)
    if (body?.type !== 'server-response' || body.rpcId !== rpcId || body.result?.ok !== true) {
      const code = body?.result?.error?.code
      const rawMsg = body?.result?.error?.message
      const detail = typeof code === 'string' && /^[a-zA-Z0-9_/.-]{1,80}$/.test(code) ? `（${code}）` : ''
      const reason = typeof rawMsg === 'string' && rawMsg.trim() ? `：${rawMsg.trim().replace(/\s+/g, ' ').slice(0, 200)}` : ''
      const err = new Error(`DSH ${method} 调用失败${detail}${reason}`)
      if (typeof code === 'string') err.rpcCode = code
      throw err
    }
    return body.result.value
  }
  const model = selectModel(await call('session/modelCatalog'), config.review.preferredModel)
  const hasReviewSkill = (skills) =>
    Array.isArray(skills) && skills.some((skill) => skill.name === 'knowledge-code-review' && skill.modelInvocable)

  let sessionId = null
  let lastSessionError = null
  for (const preset of ['workfollow-code-review', 'standard']) {
    let created
    try {
      created = await call('session/create', { cwd: envRoot, agentPreset: preset })
    } catch (err) {
      lastSessionError = err
      if (preset === 'workfollow-code-review' && ['agent-preset/not-found', 'agent-preset/invalid'].includes(err.rpcCode)) {
        continue
      }
      throw err
    }
    const { skills } = await call('skills/list', { sessionId: created.sessionId })
    if (hasReviewSkill(skills)) {
      sessionId = created.sessionId
      break
    }
    lastSessionError = new Error('当前 DSH 会话未加载可用的 knowledge-code-review Skill')
    if (preset !== 'workfollow-code-review') break
  }
  if (!sessionId) throw lastSessionError ?? new Error('当前 DSH 会话未加载可用的 knowledge-code-review Skill')
  await call('session/selectModel', { ...model, sessionId })
  try {
    // session/prompt may wait in the bridge concurrency queue, so allow the full review timeout.
    const receipt = await call('session/prompt', {
      sessionId,
      requestId: randomUUID(),
      mode: 'queue',
      content: [{ type: 'text', text: prompt }],
    }, timeout, 0)
    if (receipt.accepted !== true) throw new Error('DSH 没有接受评审请求')
    const address = { kind: 'session', sessionId }
    let consecutivePollErrors = 0
    while (!timeout.aborted) {
      let page
      try {
        page = await call('session/page', { address, maxMessages: 15 })
        consecutivePollErrors = 0
      } catch (pollError) {
        if (timeout.aborted || ++consecutivePollErrors >= 3) throw pollError
        await sleep(pollMs, undefined, { signal: timeout })
        continue
      }
      const text = readTurn(page)
      if (text) return text
      await sleep(pollMs, undefined, { signal: timeout })
    }
    throw new Error('DSH 评审超时')
  } catch (error) {
    try {
      await call('session/cancel', { sessionId }, AbortSignal.timeout(5000), 0)
    } catch {
      if (timeout.aborted) throw new Error('DSH 评审超时，取消请求未确认')
    }
    throw timeout.aborted ? new Error('DSH 评审超时，已请求取消') : error
  }
}
