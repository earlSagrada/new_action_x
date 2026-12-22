// Same-origin proxy (Vercel Function) for the small FileBrowser API calls: login, listings,
// rename/move, shares, thumbnails. It keeps the app usable on networks that block the VPS
// domain. Videos, downloads and (when possible) uploads go straight to the VPS instead.
//
// The FileBrowser path travels in the `_fb` query parameter (e.g. "/api/resources/a/") so that
// every path has its own URL in the browser cache; all other parameters are forwarded.

const ORIGIN = (process.env.VITE_FILEBROWSER_URL ?? '').trim().replace(/\/+$/, '')

// Only what the app needs. User management, settings and /api/command stay unreachable.
const ALLOWED: RegExp[] = [
  /^\/api\/login$/,
  /^\/api\/renew$/,
  /^\/api\/resources\//,
  /^\/api\/usage\//,
  /^\/api\/search\//,
  /^\/api\/shares$/,
  /^\/api\/share\//,
  /^\/api\/public\/share\//,
  /^\/api\/preview\/thumb\//,
  /^\/api\/tus\//,
]

const REQUEST_HEADERS = ['x-auth', 'content-type', 'upload-length', 'upload-offset', 'tus-resumable', 'x-share-password']
const RESPONSE_HEADERS = ['content-type', 'x-renew-token', 'upload-offset', 'upload-length', 'etag', 'last-modified']

function error(status: number, message: string): Response {
  return new Response(JSON.stringify({ error: message }), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
  })
}

function validPath(path: string): boolean {
  if (!/^\/api\/[^?#\s\\]*$/.test(path)) return false
  if (/(^|\/)\.\.?(\/|$)/.test(path)) return false
  return ALLOWED.some((re) => re.test(path))
}

async function handle(request: Request): Promise<Response> {
  if (!/^https?:\/\/[A-Za-z0-9.-]+(:\d+)?$/.test(ORIGIN)) {
    return error(500, 'VITE_FILEBROWSER_URL is not configured on Vercel.')
  }
  const params = new URL(request.url).searchParams
  const path = params.get('_fb') ?? ''
  params.delete('_fb')
  if (!validPath(path)) return error(400, 'Path not allowed.')

  const headers = new Headers()
  for (const name of REQUEST_HEADERS) {
    const value = request.headers.get(name)
    if (value !== null) headers.set(name, value)
  }

  const method = request.method.toUpperCase()
  const body = method === 'GET' || method === 'HEAD' ? undefined : await request.arrayBuffer()
  const search = params.size ? '?' + params.toString() : ''

  let upstream: Response
  try {
    upstream = await fetch(ORIGIN + path + search, { method, headers, body, redirect: 'manual' })
  } catch {
    return error(502, 'The VPS could not be reached.')
  }

  const out = new Headers()
  for (const name of RESPONSE_HEADERS) {
    const value = upstream.headers.get(name)
    if (value !== null) out.set(name, value)
  }
  out.set('cache-control', path.startsWith('/api/preview/') && upstream.ok ? 'private, max-age=86400' : 'no-store')

  const noBody = method === 'HEAD' || upstream.status === 204 || upstream.status === 304
  return new Response(noBody ? null : upstream.body, { status: upstream.status, headers: out })
}

export const GET = handle
export const HEAD = handle
export const POST = handle
export const PUT = handle
export const PATCH = handle
export const DELETE = handle
