export function formatSize(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return ''
  const units = ['B', 'KB', 'MB', 'GB', 'TB']
  let i = 0
  let n = bytes
  while (n >= 1024 && i < units.length - 1) {
    n /= 1024
    i++
  }
  return `${n >= 100 || i === 0 ? Math.round(n) : n.toFixed(1)} ${units[i]}`
}

export function formatDate(iso: string): string {
  const d = new Date(iso)
  if (Number.isNaN(d.getTime())) return ''
  const pad = (x: number) => String(x).padStart(2, '0')
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`
}

export function formatExpiry(unixSeconds: number): string {
  if (!unixSeconds) return '永久'
  const ms = unixSeconds * 1000 - Date.now()
  if (ms <= 0) return '已过期'
  const h = ms / 3_600_000
  if (h < 1) return `${Math.max(1, Math.round(ms / 60_000))} 分钟后过期`
  if (h < 48) return `${Math.round(h)} 小时后过期`
  return `${Math.round(h / 24)} 天后过期`
}

/** Percent-encodes every segment of a slash-separated path. */
export function encodePath(path: string): string {
  return path.split('/').map(encodeURIComponent).join('/')
}

export function joinPath(dir: string, name: string): string {
  return `${dir.replace(/\/+$/, '')}/${name.replace(/^\/+/, '')}`
}

export function parentDir(path: string): string {
  const parts = path.split('/').filter(Boolean)
  parts.pop()
  return '/' + parts.map((p) => p + '/').join('')
}

/** "/a/b" or "/a/b/" -> "/a/b/" */
export function asDir(path: string): string {
  const clean = '/' + path.split('/').filter(Boolean).join('/')
  return clean === '/' ? '/' : clean + '/'
}

export function baseName(path: string): string {
  return path.split('/').filter(Boolean).pop() ?? ''
}

export function extOf(name: string): string {
  const i = name.lastIndexOf('.')
  return i > 0 ? name.slice(i + 1).toLowerCase() : ''
}

export type Kind = 'dir' | 'video' | 'image' | 'audio' | 'text' | 'pdf' | 'archive' | 'other'

const KINDS: Record<string, Kind> = {}
const add = (kind: Kind, exts: string) => exts.split(' ').forEach((e) => (KINDS[e] = kind))
add('video', 'mp4 m4v webm mov ogv mkv avi wmv flv 3gp ts mpg mpeg')
add('image', 'jpg jpeg png gif webp bmp svg avif heic ico')
add('audio', 'mp3 m4a aac wav ogg oga flac opus wma')
add('text', 'txt md log json csv tsv xml yml yaml ini conf cfg sh py js ts tsx jsx html css srt vtt nfo sfv md5 sha sql')
add('pdf', 'pdf')
add('archive', 'zip rar 7z tar gz tgz bz2 xz iso dmg')

export function kindOf(name: string, isDir = false): Kind {
  if (isDir) return 'dir'
  return KINDS[extOf(name)] ?? 'other'
}

/** Formats a browser can usually play directly. */
export function isPlayableVideo(name: string): boolean {
  return ['mp4', 'm4v', 'webm', 'mov', 'ogv'].includes(extOf(name))
}

export const KIND_ICON: Record<Kind, string> = {
  dir: '📁',
  video: '🎬',
  image: '🖼️',
  audio: '🎵',
  text: '📄',
  pdf: '📕',
  archive: '📦',
  other: '📎',
}

export function errorMessage(e: unknown): string {
  return e instanceof Error ? e.message : String(e)
}
