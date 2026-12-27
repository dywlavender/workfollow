import { describe, expect, it } from 'vitest'

import { resolveInternalAppRoute } from '@/modules/editor/internalLinks'

describe('resolveInternalAppRoute', () => {
  const origin = 'http://127.0.0.1:5173'

  it('resolves relative WorkFollow routes', () => {
    expect(resolveInternalAppRoute('/sql-validation?teamId=t1&run=r1', origin))
      .toBe('/sql-validation?teamId=t1&run=r1')
    expect(resolveInternalAppRoute('/notes?view=knowledge&knowledge=n1', origin))
      .toBe('/notes?view=knowledge&knowledge=n1')
  })

  it('resolves same-origin WorkFollow URLs into router paths', () => {
    expect(resolveInternalAppRoute('http://127.0.0.1:5173/sql-validation?teamId=t1&run=r1', origin))
      .toBe('/sql-validation?teamId=t1&run=r1')
  })

  it('resolves SQL validation report links generated under a different public origin or port', () => {
    expect(resolveInternalAppRoute('http://127.0.0.1:8123/sql-validation?teamId=t1&run=r1', origin))
      .toBe('/sql-validation?teamId=t1&run=r1')
    expect(resolveInternalAppRoute('https://workfollow.example.test/sql-validation?teamId=t1&run=r1', origin))
      .toBe('/sql-validation?teamId=t1&run=r1')
  })

  it('returns null for external links and unsafe schemes', () => {
    expect(resolveInternalAppRoute('https://example.com/docs', origin)).toBeNull()
    expect(resolveInternalAppRoute('//evil.example/sql-validation?run=1', origin)).toBeNull()
    expect(resolveInternalAppRoute('javascript:alert(1)', origin)).toBeNull()
  })
})
