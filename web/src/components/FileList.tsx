import { useEffect, useState } from 'react'
import type { FBItem } from '../api'
import { ByName, videoVariants } from '../variants'
import { formatDate, formatSize, isPlayableVideo, KIND_ICON, kindOf } from '../util'

export type SortKey = 'name' | 'modified' | 'size'

export function sortItems(items: FBItem[], key: SortKey, asc: boolean): FBItem[] {
  const collator = new Intl.Collator('zh-CN', { numeric: true, sensitivity: 'base' })
  const dir = asc ? 1 : -1
  return [...items].sort((a, b) => {
    if (a.isDir !== b.isDir) return a.isDir ? -1 : 1
    let c = 0
    if (key === 'size') c = a.size - b.size
    else if (key === 'modified') c = new Date(a.modified).getTime() - new Date(b.modified).getTime()
    if (c === 0) c = collator.compare(a.name, b.name)
    return c * dir
  })
}

function Badges({ item, byName }: { item: FBItem; byName: ByName }) {
  if (item.isDir || kindOf(item.name) !== 'video') return null
  const v = videoVariants(item, byName)
  if (!isPlayableVideo(item.name)) {
    return v.hd || v.small ? <span className="badge">已转 MP4</span> : <span className="badge warn">浏览器不能播放</span>
  }
  return v.small && v.hd?.path === item.path ? <span className="badge">含流畅版</span> : null
}

function Thumb({ item, thumbFor }: { item: FBItem; thumbFor?: (i: FBItem) => Promise<string> }) {
  const [src, setSrc] = useState('')
  const kind = kindOf(item.name, item.isDir)
  useEffect(() => {
    let live = true
    if (kind === 'image' && thumbFor) thumbFor(item).then((u) => live && setSrc(u), () => undefined)
    return () => {
      live = false
    }
  }, [item, kind, thumbFor])
  return src ? <img className="thumb" src={src} alt="" loading="lazy" /> : <span className="thumb icon-big">{KIND_ICON[kind]}</span>
}

export default function FileList(props: {
  items: FBItem[]
  byName: ByName
  view: 'list' | 'grid'
  selected?: Set<string>
  onToggle?: (item: FBItem, range: boolean) => void
  onOpen: (item: FBItem) => void
  thumbFor?: (item: FBItem) => Promise<string>
}) {
  const { items, byName, selected } = props
  if (items.length === 0) return <div className="empty muted">这个文件夹是空的</div>

  if (props.view === 'grid') {
    return (
      <div className="grid">
        {items.map((item) => (
          <div
            key={item.path}
            className={'tile' + (selected?.has(item.path) ? ' selected' : '')}
            onClick={() => props.onOpen(item)}
          >
            {selected && (
              <input
                type="checkbox"
                className="tile-check"
                checked={selected.has(item.path)}
                onClick={(e) => e.stopPropagation()}
                onChange={(e) => props.onToggle?.(item, (e.nativeEvent as MouseEvent).shiftKey)}
                aria-label={`选择 ${item.name}`}
              />
            )}
            <Thumb item={item} thumbFor={props.thumbFor} />
            <div className="tile-name" title={item.name}>
              {item.name}
            </div>
            <Badges item={item} byName={byName} />
          </div>
        ))}
      </div>
    )
  }

  return (
    <div className="list" role="table">
      {items.map((item) => (
        <div
          key={item.path}
          role="row"
          className={'row-item' + (selected?.has(item.path) ? ' selected' : '')}
          onClick={() => props.onOpen(item)}
        >
          {selected && (
            <input
              type="checkbox"
              checked={selected.has(item.path)}
              onClick={(e) => e.stopPropagation()}
              onChange={(e) => props.onToggle?.(item, (e.nativeEvent as MouseEvent).shiftKey)}
              aria-label={`选择 ${item.name}`}
            />
          )}
          <span className="file-icon">{KIND_ICON[kindOf(item.name, item.isDir)]}</span>
          <span className="file-name" title={item.name}>
            {item.name}
            <Badges item={item} byName={byName} />
          </span>
          <span className="file-size muted">{item.isDir ? '' : formatSize(item.size)}</span>
          <span className="file-date muted">{formatDate(item.modified)}</span>
        </div>
      ))}
    </div>
  )
}
