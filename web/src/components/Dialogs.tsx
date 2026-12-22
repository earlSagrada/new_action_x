import { FormEvent, ReactNode, useEffect, useState } from 'react'
import { createShare, FBItem, listDir, shareUrl } from '../api'
import { asDir, baseName, errorMessage, joinPath } from '../util'

export function Modal(props: { title: string; onClose: () => void; children: ReactNode; wide?: boolean }) {
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => e.key === 'Escape' && props.onClose()
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [props])
  return (
    <div className="backdrop" onMouseDown={(e) => e.target === e.currentTarget && props.onClose()}>
      <div className={'card modal' + (props.wide ? ' wide' : '')} role="dialog" aria-label={props.title}>
        <div className="modal-head">
          <h2>{props.title}</h2>
          <button className="icon" onClick={props.onClose} aria-label="关闭">
            ✕
          </button>
        </div>
        {props.children}
      </div>
    </div>
  )
}

export function PromptDialog(props: {
  title: string
  label: string
  initial?: string
  submitText?: string
  onSubmit: (value: string) => Promise<void>
  onClose: () => void
}) {
  const [value, setValue] = useState(props.initial ?? '')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')

  const submit = async (e: FormEvent) => {
    e.preventDefault()
    const v = value.trim()
    if (!v || v.includes('/') || v === '.' || v === '..') {
      setError('名称不能为空，也不能包含 “/”')
      return
    }
    setBusy(true)
    try {
      await props.onSubmit(v)
      props.onClose()
    } catch (err) {
      setError(errorMessage(err))
      setBusy(false)
    }
  }

  return (
    <Modal title={props.title} onClose={props.onClose}>
      <form onSubmit={submit} className="stack">
        <label>
          {props.label}
          <input
            value={value}
            onChange={(e) => setValue(e.target.value)}
            autoFocus
            onFocus={(e) => {
              const dot = e.target.value.lastIndexOf('.')
              e.target.setSelectionRange(0, dot > 0 ? dot : e.target.value.length)
            }}
          />
        </label>
        {error && <div className="error">{error}</div>}
        <div className="row end">
          <button type="button" onClick={props.onClose}>
            取消
          </button>
          <button className="primary" disabled={busy}>
            {props.submitText ?? '确定'}
          </button>
        </div>
      </form>
    </Modal>
  )
}

// Shares that expire within 6 hours are treated as the app's temporary playback links,
// so user-facing shares start at 1 day.
const EXPIRY_OPTIONS: { label: string; expires: string; unit: 'hours' | 'days' }[] = [
  { label: '1 天', expires: '1', unit: 'days' },
  { label: '7 天', expires: '7', unit: 'days' },
  { label: '30 天', expires: '30', unit: 'days' },
  { label: '永久', expires: '', unit: 'days' },
]

export function ShareDialog(props: { item: FBItem; onClose: () => void }) {
  const [expiry, setExpiry] = useState(1)
  const [password, setPassword] = useState('')
  const [link, setLink] = useState('')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const [copied, setCopied] = useState(false)

  const create = async (e: FormEvent) => {
    e.preventDefault()
    setBusy(true)
    setError('')
    try {
      const opt = EXPIRY_OPTIONS[expiry]
      const s = await createShare(props.item.path, {
        expires: opt.expires,
        unit: opt.unit,
        password,
        isDir: props.item.isDir,
      })
      setLink(shareUrl(s.hash))
    } catch (err) {
      setError(errorMessage(err))
    }
    setBusy(false)
  }

  const copy = async () => {
    await navigator.clipboard.writeText(link).catch(() => undefined)
    setCopied(true)
  }

  return (
    <Modal title={`分享 “${props.item.name}”`} onClose={props.onClose}>
      {link ? (
        <div className="stack">
          <p>分享链接已创建。对方不需要账号即可打开{password ? '（需要输入你设的密码）' : ''}：</p>
          <input readOnly value={link} onFocus={(e) => e.target.select()} />
          <div className="row end">
            <a className="button" href={link} target="_blank" rel="noreferrer">
              打开
            </a>
            <button className="primary" onClick={copy}>
              {copied ? '已复制 ✓' : '复制链接'}
            </button>
          </div>
        </div>
      ) : (
        <form className="stack" onSubmit={create}>
          <label>
            有效期
            <select value={expiry} onChange={(e) => setExpiry(Number(e.target.value))}>
              {EXPIRY_OPTIONS.map((o, i) => (
                <option key={o.label} value={i}>
                  {o.label}
                </option>
              ))}
            </select>
          </label>
          <label>
            密码（可选）
            <input value={password} onChange={(e) => setPassword(e.target.value)} placeholder="留空则不需要密码" />
          </label>
          {error && <div className="error">{error}</div>}
          <div className="row end">
            <button type="button" onClick={props.onClose}>
              取消
            </button>
            <button className="primary" disabled={busy}>
              创建链接
            </button>
          </div>
        </form>
      )}
    </Modal>
  )
}

/** Picks a destination folder for move/copy. */
export function FolderPicker(props: {
  title: string
  actionText: string
  start: string
  exclude: string[]
  onPick: (dir: string) => Promise<void>
  onClose: () => void
}) {
  const [dir, setDir] = useState(props.start)
  const [folders, setFolders] = useState<FBItem[] | null>(null)
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)

  useEffect(() => {
    let live = true
    setFolders(null)
    listDir(dir)
      .then((r) => live && setFolders((r.items ?? []).filter((i) => i.isDir)))
      .catch((e) => live && setError(errorMessage(e)))
    return () => {
      live = false
    }
  }, [dir])

  const crumbs = dir.split('/').filter(Boolean)
  const pick = async () => {
    setBusy(true)
    try {
      await props.onPick(dir)
      props.onClose()
    } catch (e) {
      setError(errorMessage(e))
      setBusy(false)
    }
  }

  return (
    <Modal title={props.title} onClose={props.onClose}>
      <div className="stack">
        <div className="crumbs">
          <button className="link" onClick={() => setDir('/')}>
            根目录
          </button>
          {crumbs.map((c, i) => (
            <span key={i}>
              {' / '}
              <button className="link" onClick={() => setDir(asDir(crumbs.slice(0, i + 1).join('/')))}>
                {c}
              </button>
            </span>
          ))}
        </div>
        <div className="picker">
          {folders === null && !error && <div className="muted pad">加载中…</div>}
          {folders?.length === 0 && <div className="muted pad">没有子文件夹</div>}
          {folders
            ?.filter((f) => !props.exclude.includes(f.path.replace(/\/$/, '')))
            .map((f) => (
              <button key={f.path} className="picker-item" onClick={() => setDir(asDir(joinPath(dir, baseName(f.path))))}>
                📁 {f.name}
              </button>
            ))}
        </div>
        {error && <div className="error">{error}</div>}
        <div className="row end">
          <button onClick={props.onClose}>取消</button>
          <button className="primary" disabled={busy} onClick={pick}>
            {props.actionText}
          </button>
        </div>
      </div>
    </Modal>
  )
}
