import type { FBItem } from './api'
import { isPlayableVideo, kindOf } from './util'

const SMALL = '.small.mp4'

const stem = (name: string) => {
  const lower = name.toLowerCase()
  if (lower.endsWith(SMALL)) return lower.slice(0, -SMALL.length)
  const i = lower.lastIndexOf('.')
  return i > 0 ? lower.slice(0, i) : lower
}

export type ByName = Map<string, FBItem>

export function indexByName(items: FBItem[]): ByName {
  return new Map(items.map((i) => [i.name.toLowerCase(), i]))
}

/** HD and "smooth" (480p, *.small.mp4) versions of a video; AVI originals map to their MP4s. */
export function videoVariants(item: FBItem, byName: ByName): { hd?: FBItem; small?: FBItem } {
  if (kindOf(item.name) !== 'video') return {}
  const s = stem(item.name)
  const small = byName.get(s + SMALL)
  const hd = byName.get(s + '.mp4')
  if (item.name.toLowerCase().endsWith(SMALL)) return { hd, small: item }
  if (isPlayableVideo(item.name)) return { hd: item, small }
  return { hd, small }
}

/** "X.small.mp4" is folded into "X.mp4" when both exist. */
export function isFoldedVariant(item: FBItem, byName: ByName): boolean {
  return item.name.toLowerCase().endsWith(SMALL) && byName.has(stem(item.name) + '.mp4')
}

/** Item that opens in the viewer: an AVI with a converted MP4 opens the MP4. */
export function playableTarget(item: FBItem, byName: ByName): FBItem | null {
  if (kindOf(item.name) !== 'video') return item
  if (isPlayableVideo(item.name)) return item
  const v = videoVariants(item, byName)
  return v.hd ?? v.small ?? null
}

export function isViewable(item: FBItem): boolean {
  if (item.isDir) return false
  const k = kindOf(item.name)
  if (k === 'video') return isPlayableVideo(item.name)
  return k === 'image' || k === 'audio' || k === 'text' || k === 'pdf'
}
