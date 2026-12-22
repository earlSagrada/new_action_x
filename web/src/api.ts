import { encodePath } from './util'

/** FileBrowser on the VPS. Large transfers go here directly. */
export const FB_ORIGIN = (import.meta.env.VITE_FILEBROWSER_URL ?? '').trim().replace(/\/+$/, '')

export interface FBItem {
  path: string
  name: string
  size: number
  extension: string
  modified: string
  isDir: boolean
  type: string
}

export interface FBResource extends FBItem {
  items?: FBItem[]
  content?: string
  token?: string
}

export interface ShareLink {
  hash: string
  path: string
  userID: number
  expire: number
  password_hash?: string
  token?: string
}

export interface SearchHit {
  dir: boolean
  path: string
}

export class ApiError extends Error {
  constructor(
    public status: number,
    message: string,
  ) {
    super(message)
  }
}

const TOKEN_KEY = 'vault.token'
let token: string | null = localStorage.getItem(TOKEN_KEY)
const authListeners = new Set<() => void>()

interface Claims {
  exp?: number
  user?: { username?: string; perm?: Record<string, boolean> }
}

function claims(t: string | null): Claims | null {
  if (!t) return null
  try {
    const b64 = t.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')
    const json = decodeURIComponent(
      [...atob(b64)].map((c) => '%' + c.charCodeAt(0).toString(16).padStart(2, '0')).join(''),
    )
    return JSON.parse(json) as Claims
  } catch {
    return null
  }
}

function setToken(t: string | null) {
  token = t
  if (t) localStorage.setItem(TOKEN_KEY, t)
  else localStorage.removeItem(TOKEN_KEY)
  mediaLinks.clear()
  authListeners.forEach((fn) => fn())
}

export function getToken(): string | null {
  return token
}

export function isLoggedIn(): boolean {
  const exp = claims(token)?.exp
  return !!exp && exp * 1000 > Date.now()
}

export function currentUser(): { username: string; perm: Record<string, boolean> } {
  const u = claims(token)?.user
  return { username: u?.username ?? '', perm: u?.perm ?? {} }
}

export function onAuthChange(fn: () => void): () => void {
  authListeners.add(fn)
  return () => authListeners.delete(fn)
}

export function logout() {
  setToken(null)
}

async function errorText(res: Response): Promise<string> {
  const text = (await res.text().catch(() => '')).trim()
  try {
    const j = JSON.parse(text) as { error?: string }
    if (j.error) return j.error
  } catch {
    /* plain text */
  }
  switch (res.status) {
    case 403:
      return '没有权限'
    case 404:
      return '文件不存在'
    case 409:
      return '已存在同名文件'
    case 413:
      return '文件太大'
    case 502:
    case 503:
    case 504:
      return '服务器暂时无法连接'
  }
  return text && text.length < 200 ? `${res.status} ${text}` : `请求失败（${res.status}）`
}

interface FbInit extends RequestInit {
  query?: Record<string, string>
  /** Send the login token (default true). */
  auth?: boolean
}

/** Calls FileBrowser through the same-origin Vercel proxy. `path` is the encoded part after /api. */
export async function fb(path: string, init: FbInit = {}): Promise<Response> {
  const { query, auth = true, ...rest } = init
  const headers = new Headers(rest.headers)
  if (auth && token) headers.set('X-Auth', token)
  const qs = new URLSearchParams({ _fb: '/api' + path, ...query })
  let res: Response
  try {
    res = await fetch('/api/fb?' + qs.toString(), { ...rest, headers })
  } catch {
    throw new ApiError(0, '网络连接失败')
  }
  if (auth && res.status === 401) {
    setToken(null)
    throw new ApiError(401, '登录已过期，请重新登录')
  }
  if (auth && res.headers.get('X-Renew-Token') === 'true') void renew()
  if (!res.ok) throw new ApiError(res.status, await errorText(res))
  return res
}

export async function login(username: string, password: string): Promise<void> {
  let res: Response
  try {
    res = await fb('/login', {
      method: 'POST',
      auth: false,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username, password, recaptcha: '' }),
    })
  } catch (e) {
    if (e instanceof ApiError && e.status === 403) throw new ApiError(403, '用户名或密码错误')
    throw e
  }
  setToken((await res.text()).trim())
}

let renewing: Promise<void> | null = null
export function renew(): Promise<void> {
  renewing ??= fb('/renew', { method: 'POST' })
    .then(async (res) => setToken((await res.text()).trim()))
    .catch(() => undefined)
    .finally(() => (renewing = null))
  return renewing
}

export async function listDir(dir: string): Promise<FBResource> {
  return (await fb('/resources' + encodePath(dir))).json()
}

export async function readText(path: string): Promise<string> {
  const res: FBResource = await (await fb('/resources' + encodePath(path))).json()
  return res.content ?? ''
}

export async function mkdir(dir: string): Promise<void> {
  await fb('/resources' + encodePath(dir.replace(/\/*$/, '/')), { method: 'POST' })
}

export async function remove(path: string): Promise<void> {
  await fb('/resources' + encodePath(path), { method: 'DELETE' })
}

/** Rename, move (action "rename") or copy a file/folder to `dest` (full new path). */
export async function moveCopy(src: string, dest: string, action: 'rename' | 'copy', override = false) {
  await fb('/resources' + encodePath(src), {
    method: 'PATCH',
    // FileBrowser decodes `destination` twice.
    query: { action, destination: encodePath(dest), override: String(override), rename: 'false' },
  })
}

export async function usage(): Promise<{ total: number; used: number }> {
  return (await fb('/usage/')).json()
}

export async function search(dir: string, q: string): Promise<SearchHit[]> {
  const res = await fb('/search' + encodePath(dir), { query: { query: q } })
  const text = await res.text()
  try {
    return JSON.parse(text) as SearchHit[]
  } catch {
    return text
      .split('\n')
      .filter(Boolean)
      .map((l) => JSON.parse(l) as SearchHit)
  }
}

export async function listShares(): Promise<ShareLink[]> {
  return (await fb('/shares')).json()
}

export async function sharesFor(path: string): Promise<ShareLink[]> {
  return (await fb('/share' + encodePath(path))).json()
}

export async function createShare(
  path: string,
  opts: { expires?: string; unit?: 'hours' | 'days' | 'minutes'; password?: string; isDir?: boolean } = {},
): Promise<ShareLink> {
  // FileBrowser roots a folder share at filepath.Dir(path): without the trailing slash
  // the link would expose the parent folder.
  const target = opts.isDir ? path.replace(/\/*$/, '/') : path.replace(/\/+$/, '')
  const res = await fb('/share' + encodePath(target), {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ expires: opts.expires ?? '', unit: opts.unit ?? 'hours', password: opts.password ?? '' }),
  })
  return res.json()
}

export async function deleteShare(hash: string): Promise<void> {
  await fb('/share/' + encodeURIComponent(hash), { method: 'DELETE' })
}

export function shareUrl(hash: string): string {
  return `${location.origin}/s/${encodeURIComponent(hash)}`
}

/** Direct VPS URL of a shared file or of a file inside a shared folder. */
export function publicDlUrl(
  hash: string,
  subPath: string,
  opts: { download?: boolean; token?: string; zip?: boolean } = {},
): string {
  const q = new URLSearchParams()
  if (opts.zip) q.set('algo', 'zip')
  else if (!opts.download) q.set('inline', 'true')
  if (opts.token) q.set('token', opts.token)
  const sub = subPath && subPath !== '/' ? encodePath('/' + subPath.replace(/^\/+/, '')) : ''
  return `${FB_ORIGIN}/api/public/dl/${encodeURIComponent(hash)}${sub}${q.size ? '?' + q : ''}`
}

// FileBrowser only accepts the login token in a header, so <video>/<img>/downloads on the
// VPS use short-lived share links instead (one per file, reused while still valid).
const MEDIA_TTL_HOURS = 6
const mediaLinks = new Map<string, { hash: string; expire: number }>()

async function mediaShare(path: string, isDir = false): Promise<string> {
  const key = isDir ? path.replace(/\/*$/, '/') : path
  const now = Date.now() / 1000
  const cached = mediaLinks.get(key)
  if (cached && (cached.expire === 0 || cached.expire > now + 1800)) return cached.hash
  const existing = (await sharesFor(key)).find(
    (l) => l.path === key && !l.password_hash && (l.expire === 0 || l.expire > now + 1800),
  )
  const link = existing ?? (await createShare(key, { expires: String(MEDIA_TTL_HOURS), unit: 'hours', isDir }))
  mediaLinks.set(key, { hash: link.hash, expire: link.expire })
  return link.hash
}

/** URL for viewing (inline) or downloading a file, served directly by the VPS. */
export async function fileUrl(path: string, download = false): Promise<string> {
  const hash = await mediaShare(path)
  // For a single-file share FileBrowser ignores the trailing name; it only names the download.
  return publicDlUrl(hash, path.split('/').filter(Boolean).pop() ?? '', { download })
}

/** ZIP download of a folder, served directly by the VPS. */
export async function folderZipUrl(path: string): Promise<string> {
  return publicDlUrl(await mediaShare(path, true), '', { zip: true })
}

export function isTempShare(l: ShareLink): boolean {
  return l.expire !== 0 && !l.password_hash && l.expire - Date.now() / 1000 <= MEDIA_TTL_HOURS * 3600
}

const thumbCache = new Map<string, Promise<string>>()
let thumbActive = 0
const thumbQueue: (() => void)[] = []

/** Object URL of FileBrowser's thumbnail (fetched via the proxy, max 4 at a time). */
export function thumbnail(path: string): Promise<string> {
  let p = thumbCache.get(path)
  if (!p) {
    p = new Promise<void>((resolve) => {
      if (thumbActive < 4) resolve()
      else thumbQueue.push(resolve)
    }).then(async () => {
      thumbActive++
      try {
        const res = await fb('/preview/thumb' + encodePath(path))
        return URL.createObjectURL(await res.blob())
      } finally {
        thumbActive--
        thumbQueue.shift()?.()
      }
    })
    p.catch(() => thumbCache.delete(path))
    thumbCache.set(path, p)
  }
  return p
}

// ---- Public share pages (no login) ----

export async function publicShare(hash: string, subPath: string, password: string): Promise<FBResource> {
  const headers: Record<string, string> = {}
  if (password) headers['X-SHARE-PASSWORD'] = encodeURIComponent(password)
  const sub = subPath && subPath !== '/' ? encodePath('/' + subPath.replace(/^\/+/, '')) : ''
  return (await fb(`/public/share/${encodeURIComponent(hash)}${sub}`, { auth: false, headers })).json()
}
