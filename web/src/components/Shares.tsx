import { useEffect, useState } from 'react'
import { deleteShare, isTempShare, listShares, ShareLink, shareUrl } from '../api'
import { errorMessage, formatExpiry } from '../util'

export default function Shares() {
  const [links, setLinks] = useState<ShareLink[] | null>(null)
  const [error, setError] = useState('')
  const [copied, setCopied] = useState('')

  const load = () =>
    listShares()
      .then((l) => setLinks(l.filter((s) => s.expire === 0 || s.expire * 1000 > Date.now())))
      .catch((e) => setError(errorMessage(e)))
  useEffect(() => {
    void load()
  }, [])

  const del = async (hashes: string[]) => {
    setError('')
    for (const h of hashes) await deleteShare(h).catch((e) => setError(errorMessage(e)))
    await load()
  }

  const mine = links?.filter((l) => !isTempShare(l)) ?? []
  const temp = links?.filter(isTempShare) ?? []

  const row = (l: ShareLink) => (
    <div key={l.hash} className="row-item share-row">
      <span className="file-name" title={l.path}>
        {l.path}
        {l.password_hash && <span className="badge">有密码</span>}
      </span>
      <span className="muted small">{formatExpiry(l.expire)}</span>
      <button
        className="link"
        onClick={async () => {
          await navigator.clipboard.writeText(shareUrl(l.hash)).catch(() => undefined)
          setCopied(l.hash)
        }}
      >
        {copied === l.hash ? '已复制 ✓' : '复制链接'}
      </button>
      <button className="link danger-text" onClick={() => del([l.hash])}>
        删除
      </button>
    </div>
  )

  return (
    <div className="app">
      <header className="topbar">
        <a className="brand" href="#/">
          🗄️ Vault
        </a>
        <span className="spacer" />
        <a className="button" href="#/">
          ← 返回文件
        </a>
      </header>
      <main className="content">
        <h2>我的分享链接</h2>
        {error && <div className="error banner">{error}</div>}
        {links === null && !error && <div className="muted">加载中…</div>}
        {links && mine.length === 0 && <div className="muted pad">还没有分享。选中一个文件或文件夹后点 “分享” 即可创建。</div>}
        <div className="list">{mine.map(row)}</div>

        {temp.length > 0 && (
          <>
            <h2>
              临时链接 <span className="muted small">（在线播放 / 下载时自动创建，6 小时内过期）</span>
            </h2>
            <button onClick={() => del(temp.map((l) => l.hash))}>全部删除</button>
            <div className="list">{temp.map(row)}</div>
          </>
        )}
      </main>
    </div>
  )
}
