import { FB_ORIGIN, getToken, renew } from './api'
import { encodePath } from './util'

export type UploadStatus = 'queued' | 'uploading' | 'done' | 'error' | 'canceled'

export interface UploadTask {
  id: number
  file: File
  /** Full destination path, e.g. "/photos/2024/a.jpg". */
  dest: string
  override: boolean
  loaded: number
  status: UploadStatus
  error?: string
  via?: 'direct' | 'proxy'
}

type Mode = 'direct' | 'proxy'

// Vercel limits request bodies to 4.5 MB; the VPS has no limit.
const CHUNK: Record<Mode, number> = { direct: 16 * 1024 * 1024, proxy: 3 * 1024 * 1024 }
// FileBrowser drops an unfinished upload after 3 idle minutes, so retries must stay below that.
const RETRY_DELAYS = [1, 2, 4, 8, 15, 30, 30, 30]

/** null = not tried yet. Becomes false when the VPS is unreachable directly (e.g. blocked). */
let directWorks: boolean | null = FB_ORIGIN ? null : false

class HttpError extends Error {
  constructor(public status: number) {
    super(status === 0 ? '网络连接失败' : `上传失败（${status}）`)
  }
}

class Canceled extends Error {}

interface Res {
  status: number
  header: (name: string) => string | null
}

function tusRequest(
  mode: Mode,
  method: string,
  path: string,
  headers: Record<string, string>,
  body: Blob | null,
  signal: AbortSignal,
  onProgress?: (sent: number) => void,
  query: Record<string, string> = {},
): Promise<Res> {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest()
    const encoded = '/api/tus' + encodePath(path)
    if (mode === 'direct') {
      const qs = new URLSearchParams(query).toString()
      xhr.open(method, FB_ORIGIN + encoded + (qs ? '?' + qs : ''))
    } else {
      xhr.open(method, '/api/fb?' + new URLSearchParams({ _fb: encoded, ...query }).toString())
    }
    for (const [k, v] of Object.entries(headers)) xhr.setRequestHeader(k, v)
    const token = getToken()
    if (token) xhr.setRequestHeader('X-Auth', token)
    if (onProgress) xhr.upload.onprogress = (e) => onProgress(e.loaded)
    const abort = () => xhr.abort()
    signal.addEventListener('abort', abort, { once: true })
    xhr.onload = () => {
      signal.removeEventListener('abort', abort)
      if (xhr.getResponseHeader('X-Renew-Token') === 'true') void renew()
      resolve({ status: xhr.status, header: (n) => xhr.getResponseHeader(n) })
    }
    xhr.onerror = xhr.ontimeout = () => {
      signal.removeEventListener('abort', abort)
      reject(new HttpError(0))
    }
    xhr.onabort = () => reject(new Canceled())
    xhr.send(body)
  })
}

const sleep = (s: number, signal: AbortSignal) =>
  new Promise<void>((resolve, reject) => {
    const t = setTimeout(resolve, s * 1000)
    signal.addEventListener('abort', () => (clearTimeout(t), reject(new Canceled())), { once: true })
  })

export async function uploadFile(
  task: UploadTask,
  signal: AbortSignal,
  onProgress: (loaded: number, via: Mode) => void,
): Promise<void> {
  const size = task.file.size
  let mode: Mode = directWorks === false ? 'proxy' : 'direct'

  const create = async (override: boolean) => {
    const query = { override: String(override) }
    const headers = { 'Upload-Length': String(size), 'Tus-Resumable': '1.0.0' }
    let res: Res
    try {
      res = await tusRequest(mode, 'POST', task.dest, headers, null, signal, undefined, query)
    } catch (e) {
      // Blocked VPS domain or missing CORS setup: fall back to the Vercel proxy.
      if (e instanceof HttpError && mode === 'direct' && directWorks !== true) {
        directWorks = false
        mode = 'proxy'
        res = await tusRequest(mode, 'POST', task.dest, headers, null, signal, undefined, query)
      } else throw e
    }
    if (res.status === 409) throw new Error('已存在同名文件')
    if (res.status === 403) throw new Error('没有上传权限')
    if (res.status !== 201) throw new HttpError(res.status)
    if (mode === 'direct') directWorks = true
  }

  /** Current server-side size, or -1 if FileBrowser has dropped the unfinished upload. */
  const serverOffset = async (): Promise<number> => {
    const res = await tusRequest(mode, 'HEAD', task.dest, { 'Tus-Resumable': '1.0.0' }, null, signal)
    if (res.status === 404) return -1
    if (res.status !== 200) throw new HttpError(res.status)
    return Number(res.header('Upload-Offset') ?? 0)
  }

  await create(task.override)
  let offset = 0
  let attempt = 0
  onProgress(0, mode)

  // A zero-byte file still needs one PATCH so FileBrowser marks the upload complete.
  do {
    const chunk = task.file.slice(offset, Math.min(size, offset + CHUNK[mode]))
    try {
      const res = await tusRequest(
        mode,
        'PATCH',
        task.dest,
        { 'Content-Type': 'application/offset+octet-stream', 'Upload-Offset': String(offset), 'Tus-Resumable': '1.0.0' },
        chunk,
        signal,
        (sent) => onProgress(offset + sent, mode),
      )
      if (res.status === 204) {
        const next = Number(res.header('Upload-Offset'))
        offset = Number.isFinite(next) && next > offset ? next : offset + chunk.size
        attempt = 0
        onProgress(offset, mode)
        continue
      }
      if (res.status === 403) throw new Error('没有上传权限')
      if (res.status === 404 || res.status === 409 || res.status >= 500) throw new HttpError(res.status)
      throw new Error(`上传失败（${res.status}）`)
    } catch (e) {
      if (e instanceof Canceled || !(e instanceof HttpError)) throw e
      if (attempt >= RETRY_DELAYS.length) throw e
      await sleep(RETRY_DELAYS[attempt++], signal)
      // The VPS stopped answering directly (e.g. network switched): continue via the proxy.
      if (mode === 'direct' && e.status === 0 && attempt >= 2) mode = 'proxy'
      try {
        const o = await serverOffset()
        if (o < 0) {
          // Expired on the server (file removed): start over.
          await create(true)
          offset = 0
        } else offset = o
        onProgress(offset, mode)
      } catch (inner) {
        if (inner instanceof Canceled) throw inner
        // Still offline; the next loop iteration retries the PATCH (and fails into here again).
      }
    }
  } while (offset < size)
}

/** Removes a partially uploaded file after the user cancels. */
export async function discardUpload(dest: string): Promise<void> {
  const mode: Mode = directWorks === true ? 'direct' : 'proxy'
  await tusRequest(mode, 'DELETE', dest, { 'Tus-Resumable': '1.0.0' }, null, new AbortController().signal).catch(
    () => undefined,
  )
}
