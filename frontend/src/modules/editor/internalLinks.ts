const WORKFOLLOW_ROUTE_PREFIXES = [
  '/sql-validation',
  '/notes',
  '/reviews',
  '/todos',
  '/calendar',
  '/notifications',
  '/knowledge/',
  '/common',
  '/settings',
  '/assistant',
] as const

function isWorkFollowPath(pathname: string): boolean {
  return WORKFOLLOW_ROUTE_PREFIXES.some((prefix) => (
    prefix.endsWith('/') ? pathname.startsWith(prefix) : pathname === prefix || pathname.startsWith(`${prefix}/`)
  ))
}

/**
 * Resolve a link href inside a WorkFollow document to an internal Vue Router path
 * when it targets this WorkFollow application (same-origin SPA route, relative path,
 * or a SQL validation run deep-link generated under a different public origin/port).
 */
export function resolveInternalAppRoute(href: string | null | undefined, currentOrigin: string): string | null {
  const raw = (href ?? '').trim()
  if (!raw) return null

  if (raw.startsWith('/') && !raw.startsWith('//')) {
    try {
      const parsed = new URL(raw, currentOrigin)
      return isWorkFollowPath(parsed.pathname) ? `${parsed.pathname}${parsed.search}${parsed.hash}` : null
    } catch {
      return null
    }
  }

  if (!/^https?:\/\//i.test(raw)) return null
  try {
    const parsed = new URL(raw)
    if (parsed.origin === currentOrigin && isWorkFollowPath(parsed.pathname)) {
      return `${parsed.pathname}${parsed.search}${parsed.hash}`
    }
    if (parsed.pathname === '/sql-validation' && parsed.searchParams.has('run')) {
      return `${parsed.pathname}${parsed.search}${parsed.hash}`
    }
  } catch {
    return null
  }
  return null
}
