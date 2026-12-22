import { FormEvent, useEffect, useMemo, useState } from 'react'
import { ApiError, FBItem, FBResource, publicDlUrl, publicShare } from '../api'
import { indexByName, isFoldedVariant, isViewable, playableTarget } from '../variants'
import { asDir, encodePath, errorMessage, formatSize, KIND_ICON, kindOf } from '../util'
import FileList, { sortItems } from './FileList'
import Viewer from './Viewer'

const PW_KEY = (hash: string) => `vault.sharepw.${hash}`

/** Public page for a share link: no login, media streamed straight from the VPS. */
export default function SharePage({ hash, subPath }: { hash: string; subPath: string }) {
  const [password, setPassword] = useState(() => sessionStorage.getItem(PW_KEY(hash)) ?? '')
  const [input, setInput] = useState('')
  const [needPassword, setNeedPassword] = useState(false)
  const [res, setRes] = useState<FBResource | null>(null)
  const [error, setError] = useState('')
  const [viewer, setViewer] = useState<{ items: FBItem[]; index: number } | null>(null)

  useEffect(() => {
    let live = true
    setError('')
    publicShare(hash, subPath, password)
      .then((r) => {
        if (!live) return
        setRes(r)
        setNeedPassword(false)
      })
      .catch((e) => {
        if (!live) return
        if (e instanceof ApiError && e.status === 401) {
          setNeedPassword(true)
          if (password) setError('密码不正确')
        } else setError(e instanceof ApiError && e.status === 404 ? '链接不存在或已过期' : errorMessage(e))
      })
    return () => {
      live = false
    }
  }, [hash, subPath, password])

  const items = res?.items ?? []
  const byName = useMemo(() => indexByName(items), [items])
  const visible = useMemo(
    () => sortItems(items.filter((i) => !isFoldedVariant(i, byName)), 'name', true),
    [items, byName],
  )
  const token = res?.token || undefined
  const urlFor = async (item: FBItem, download: boolean) =>
    publicDlUrl(hash, res?.isDir ? item.path : item.name, { download, token })

  const submit = (e: FormEvent) => {
    e.preventDefault()
    sessionStorage.setItem(PW_KEY(hash), input)
    setPassword(input)
  }

  const open = (item: FBItem) => {
    if (item.isDir) {
      location.hash = encodePath(asDir(item.path))
      return
    }
    const target = playableTarget(item, byName)
    if (!target) {
      setError('浏览器不能直接播放这个视频格式，请下载后用 VLC 等播放器观看。')
      return
    }
    const list = visible.filter(isViewable)
    const index = list.findIndex((i) => i.path === target.path)
    setViewer(index >= 0 ? { items: list, index } : { items: [target], index: 0 })
  }

  const crumbs = subPath.split('/').filter(Boolean)

  return (
    <div className="app">
      <header className="topbar">
        <span className="brand">🗄️ 分享的文件</span>
      </header>
      <main className="content">
        {needPassword ? (
          <form className="card login-card" onSubmit={submit}>
            <p>这个分享需要密码</p>
            <input type="password" value={input} onChange={(e) => setInput(e.target.value)} autoFocus />
            {error && <div className="error">{error}</div>}
            <button className="primary">打开</button>
          </form>
        ) : error ? (
          <div className="error banner">{error}</div>
        ) : !res ? (
          <div className="empty muted">加载中…</div>
        ) : res.isDir ? (
          <>
            <nav className="crumbs pad">
              <a href="#/">{res.name || '分享'}</a>
              {crumbs.map((c, i) => (
                <span key={i}>
                  {' / '}
                  <a href={'#' + encodePath(asDir(crumbs.slice(0, i + 1).join('/')))}>{c}</a>
                </span>
              ))}
            </nav>
            <FileList items={visible} byName={byName} view="list" onOpen={open} />
          </>
        ) : (
          <SingleFile item={res} urlFor={urlFor} onOpen={() => open(res)} />
        )}
      </main>
      {viewer && (
        <Viewer
          items={viewer.items}
          index={viewer.index}
          byName={byName}
          urlFor={urlFor}
          onClose={() => setViewer(null)}
        />
      )}
    </div>
  )
}

function SingleFile(props: { item: FBItem; urlFor: (i: FBItem, d: boolean) => Promise<string>; onOpen: () => void }) {
  const [dl, setDl] = useState('')
  useEffect(() => {
    void props.urlFor(props.item, true).then(setDl)
  }, [props.item.path])
  return (
    <div className="card single">
      <div className="icon-big">{KIND_ICON[kindOf(props.item.name)]}</div>
      <h2>{props.item.name}</h2>
      <p className="muted">{formatSize(props.item.size)}</p>
      <div className="row center">
        {isViewable(props.item) && (
          <button className="primary" onClick={props.onOpen}>
            ▶ 在线查看
          </button>
        )}
        {dl && (
          <a className="button" href={dl} rel="noreferrer">
            ⬇ 下载
          </a>
        )}
      </div>
    </div>
  )
}
