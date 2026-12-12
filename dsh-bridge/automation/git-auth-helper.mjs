import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { isMain, readJson } from './config.mjs'

function createAskpass(config) {
  const directory = mkdtempSync(join(tmpdir(), 'workfollow-git-askpass-'))
  const windows = process.platform === 'win32'
  const askpass = join(directory, windows ? 'askpass.cmd' : 'askpass')
  try {
    writeFileSync(askpass, windows
      ? '@echo off\r\nsetlocal DisableDelayedExpansion\r\n"%WF_DSH_ASKPASS_NODE%" "%WF_DSH_ASKPASS_SCRIPT%" %*\r\nexit /b %errorlevel%\r\n'
      : '#!/bin/sh\nexec "$WF_DSH_ASKPASS_NODE" "$WF_DSH_ASKPASS_SCRIPT" "$@"\n',
    { mode: 0o700 })
    const env = {
      GIT_ASKPASS: askpass,
      WF_DSH_ASKPASS_NODE: process.execPath,
      WF_DSH_ASKPASS_SCRIPT: fileURLToPath(import.meta.url),
      WF_DSH_ASKPASS_CREDENTIALS: config.credentialsFile,
      WF_DSH_ASKPASS_ALLOW_HTTP: config.allowInsecureHttp ? '1' : '0',
    }
    return { directory, env, gitOptions: ['-c', 'credential.helper=', '-c', 'http.followRedirects=false'] }
  } catch (error) {
    rmSync(directory, { recursive: true, force: true })
    throw error
  }
}

export function withGitCredentials(config, fn) {
  if (config.authMode === 'credential_manager') return fn([], {})
  const { directory, gitOptions, env } = createAskpass(config)
  try {
    return fn(gitOptions, env)
  } finally {
    rmSync(directory, { recursive: true, force: true })
  }
}

export async function withGitCredentialsAsync(config, fn) {
  if (config.authMode === 'credential_manager') return fn([], {})
  const { directory, gitOptions, env } = createAskpass(config)
  try {
    return await fn(gitOptions, env)
  } finally {
    rmSync(directory, { recursive: true, force: true })
  }
}

if (isMain(import.meta.url)) {
  try {
    const prompt = process.argv.slice(2).join(' ')
    const [, kind, url] = /^(Username|Password) for '([^']+)':\s*$/.exec(prompt) ?? []
    if (!kind) throw new Error()
    const remote = new URL(url)
    const allowHttp = process.env.WF_DSH_ASKPASS_ALLOW_HTTP === '1'
    if (remote.protocol !== 'https:' && !(remote.protocol === 'http:' && allowHttp)) throw new Error()
    const credentials = readJson(process.env.WF_DSH_ASKPASS_CREDENTIALS)
    const entry = credentials[remote.host] ?? credentials.default
    const value = entry?.[kind.toLowerCase()]
    if (typeof value !== 'string' || !value || /[\r\n\0]/.test(value)) throw new Error()
    process.stdout.write(`${value}\n`)
  } catch {
    process.exitCode = 1
  }
}
