import { useEffect, useRef, useState } from 'react'
import type { FBItem } from '../api'
import { ByName, videoVariants } from '../variants'
import { errorMessage, formatSize, kindOf } from '../util'

export interface ViewerProps {
  items: FBItem[]
  index: number
  byName: ByName
  urlFor: (item: FBItem, download: boolean) => Promise<string>
  textFor?: (item: FBItem) => Promise<string>
  onShare?: (item: FBItem) => void
  onClose: () => void
}

const QUALITY_KEY = 'vault.quality'

export default function Viewer(props: ViewerProps) {
  const [index, setIndex] = useState(props.index)
  const item = props.items[index]
  const kind = kindOf(item.name)
  const variants = videoVariants(item, props.byName)
  const [quality, setQuality] = useState<'small' | 'hd'>(
    () => (localStorage.getItem(QUALITY_KEY) as 'small' | 'hd' | null) ?? 'small',
  )
  const shown = kind === 'video' ? ((quality === 'small' ? variants.small : variants.hd) ?? item) : item
  const [loaded, setLoaded] = useState<{ path: string; url: string }>({ path: '', url: '' })
  const src = loaded.path === shown.path ? loaded.url : ''
  const [loadedText, setLoadedText] = useState<{ path: string; text: string }>({ path: '', text: '' })
  const text = loadedText.path === shown.path ? loadedText.text : null
  const [error, setError] = useState('')
  const resumeAt = useRef(0)
  const videoRef = useRef<HTMLVideoElement>(null)
  const touchX = useRef<number | null>(null)

  const go = (delta: number) => {
    const n = index + delta
    if (n >= 0 && n < props.items.length) {
      resumeAt.current = 0
      setIndex(n)
    }
  }

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') props.onClose()
      else if (e.key === 'ArrowRight' && kind !== 'video') go(1)
      else if (e.key === 'ArrowLeft' && kind !== 'video') go(-1)
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  })

  useEffect(() => {
    let live = true
    setError('')
    if (kind === 'text' && props.textFor) {
      props
        .textFor(shown)
        .then((t) => live && setLoadedText({ path: shown.path, text: t }))
        .catch((e) => live && setError(errorMessage(e)))
    } else if (kind !== 'other' && kind !== 'archive') {
      props
        .urlFor(shown, false)
        .then((url) => live && setLoaded({ path: shown.path, url }))
        .catch((e) => live && setError(errorMessage(e)))
    }
    return () => {
      live = false
    }
  }, [shown.path])

  const switchQuality = (q: 'small' | 'hd') => {
    resumeAt.current = videoRef.current?.currentTime ?? 0
    localStorage.setItem(QUALITY_KEY, q)
    setQuality(q)
  }

  const download = async () => {
    try {
      const url = await props.urlFor(shown, true)
      const a = document.createElement('a')
      a.href = url
      a.rel = 'noreferrer'
      document.body.appendChild(a)
      a.click()
      a.remove()
    } catch (e) {
      setError(errorMessage(e))
    }
  }

  return (
    <div
      className="viewer"
      onTouchStart={(e) => (touchX.current = e.touches[0].clientX)}
      onTouchEnd={(e) => {
        if (touchX.current === null || kind === 'video') return
        const dx = e.changedTouches[0].clientX - touchX.current
        touchX.current = null
        if (Math.abs(dx) > 60) go(dx < 0 ? 1 : -1)
      }}
    >
      <div className="viewer-bar">
        <button className="icon" onClick={props.onClose} aria-label="关闭">
          ✕
        </button>
        <div className="viewer-title" title={shown.name}>
          {shown.name}
          <span className="muted"> · {formatSize(shown.size)}</span>
        </div>
        {kind === 'video' && variants.small && variants.hd && (
          <div className="segmented">
            <button className={quality === 'small' ? 'on' : ''} onClick={() => switchQuality('small')}>
              流畅
            </button>
            <button className={quality === 'hd' ? 'on' : ''} onClick={() => switchQuality('hd')}>
              高清
            </button>
          </div>
        )}
        {props.onShare && (
          <button onClick={() => props.onShare!(shown)} title="分享">
            🔗<span className="hide-sm"> 分享</span>
          </button>
        )}
        <button onClick={download} title="下载">
          ⬇<span className="hide-sm"> 下载</span>
        </button>
      </div>

      <div className="viewer-body">
        {props.items.length > 1 && index > 0 && (
          <button className="nav prev" onClick={() => go(-1)} aria-label="上一个">
            ‹
          </button>
        )}
        {error && <div className="error">{error}</div>}
        {!error && kind === 'video' && src && (
          <video
            key={src}
            ref={videoRef}
            src={src}
            controls
            autoPlay
            playsInline
            preload="metadata"
            onLoadedMetadata={(e) => {
              if (resumeAt.current) e.currentTarget.currentTime = resumeAt.current
            }}
          />
        )}
        {!error && kind === 'image' && src && <img key={src} src={src} alt={shown.name} />}
        {!error && kind === 'audio' && src && <audio key={src} src={src} controls autoPlay />}
        {!error && kind === 'text' && text !== null && <pre className="text-view">{text}</pre>}
        {!error && (kind === 'pdf' || (kind === 'text' && !props.textFor)) && src && (
          <a className="button primary" href={src} target="_blank" rel="noreferrer">
            在新标签页打开
          </a>
        )}
        {!error && !src && text === null && kind !== 'other' && kind !== 'archive' && (
          <div className="muted">加载中…</div>
        )}
        {(kind === 'other' || kind === 'archive') && <div className="muted">这个文件不能预览，可以下载后查看。</div>}
        {props.items.length > 1 && index < props.items.length - 1 && (
          <button className="nav next" onClick={() => go(1)} aria-label="下一个">
            ›
          </button>
        )}
      </div>
      {props.items.length > 1 && (
        <div className="viewer-foot muted">
          {index + 1} / {props.items.length}
        </div>
      )}
    </div>
  )
}
