import { ChangeEvent, DragEvent, useCallback, useEffect, useMemo, useRef, useState } from 'react'
import {
  currentUser,
  FBItem,
  fileUrl,
  folderZipUrl,
  listDir,
  logout,
  mkdir,
  moveCopy,
  readText,
  remove,
  search,
  thumbnail,
  usage,
} from '../api'
import { indexByName, isFoldedVariant, isViewable, playableTarget } from '../variants'
import { asDir, baseName, encodePath, errorMessage, formatSize, joinPath, parentDir } from '../util'
import FileList, { SortKey, sortItems } from './FileList'
import Viewer from './Viewer'
import { FolderPicker, PromptDialog, ShareDialog } from './Dialogs'
import { UploadPanel, useUploads } from './Uploads'

type Dialog =
  | { type: 'mkdir' }
  | { type: 'rename'; item: FBItem }
  | { type: 'share'; item: FBItem }
  | { type: 'move' | 'copy'; items: FBItem[] }
  | null

const PREFS_KEY = 'vault.prefs'
interface Prefs {
  view: 'list' | 'grid'
  sort: SortKey
  asc: boolean
  showAll: boolean
}
const loadPrefs = (): Prefs => ({
  view: 'list',
  sort: 'name',
  asc: true,
  showAll: false,
  ...(JSON.parse(localStorage.getItem(PREFS_KEY) ?? '{}') as Partial<Prefs>),
})

export function navigate(dir: string) {
  location.hash = encodePath(asDir(dir))
}

function triggerDownload(url: string) {
  const a = document.createElement('a')
  a.href = url
  a.rel = 'noreferrer'
  document.body.appendChild(a)
  a.click()
  a.remove()
}

/** Reads dropped files, including the contents of dropped folders. */
async function droppedFiles(dt: DataTransfer): Promise<{ file: File; rel: string }[]> {
  const out: { file: File; rel: string }[] = []
  const walk = async (entry: FileSystemEntry, prefix: string): Promise<void> => {
    if (entry.isFile) {
      const file = await new Promise<File>((res, rej) => (entry as FileSystemFileEntry).file(res, rej))
      out.push({ file, rel: prefix + file.name })
    } else if (entry.isDirectory) {
      const reader = (entry as FileSystemDirectoryEntry).createReader()
      let batch: FileSystemEntry[]
      do {
        batch = await new Promise<FileSystemEntry[]>((res, rej) => reader.readEntries(res, rej))
        for (const e of batch) await walk(e, prefix + entry.name + '/')
      } while (batch.length > 0)
    }
  }
  const entries = [...dt.items].map((i) => i.webkitGetAsEntry?.()).filter((e): e is FileSystemEntry => !!e)
  if (entries.length === 0) return [...dt.files].map((file) => ({ file, rel: file.name }))
  for (const e of entries) await walk(e, '')
  return out
}

export default function Browser({ dir }: { dir: string }) {
  const [items, setItems] = useState<FBItem[]>([])
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState('')
  const [notice, setNotice] = useState('')
  const [prefs, setPrefs] = useState<Prefs>(loadPrefs)
  const [selected, setSelected] = useState<Set<string>>(new Set())
  const lastToggled = useRef<number | null>(null)
  const [dialog, setDialog] = useState<Dialog>(null)
  const [viewer, setViewer] = useState<{ items: FBItem[]; index: number } | null>(null)
  const [query, setQuery] = useState('')
  const [results, setResults] = useState<FBItem[] | null>(null)
  const [disk, setDisk] = useState<{ total: number; used: number } | null>(null)
  const [dragging, setDragging] = useState(false)
  const fileInput = useRef<HTMLInputElement>(null)
  const folderInput = useRef<HTMLInputElement>(null)
  const user = currentUser()

  const updatePrefs = (p: Partial<Prefs>) => {
    const next = { ...prefs, ...p }
    setPrefs(next)
    localStorage.setItem(PREFS_KEY, JSON.stringify(next))
  }

  const load = useCallback(
    async (quiet = false) => {
      if (!quiet) setLoading(true)
      setError('')
      try {
        const res = await listDir(dir)
        setItems(res.items ?? [])
      } catch (e) {
        setError(errorMessage(e))
        setItems([])
      }
      setLoading(false)
    },
    [dir],
  )

  const refreshUsage = useCallback(() => {
    usage().then(setDisk, () => undefined)
  }, [])

  useEffect(() => {
    setSelected(new Set())
    setResults(null)
    setQuery('')
    void load()
  }, [load])
  useEffect(refreshUsage, [refreshUsage])

  const uploads = useUploads(
    useCallback(() => {
      void load(true)
      refreshUsage()
    }, [load, refreshUsage]),
  )

  const byName = useMemo(() => indexByName(items), [items])
  const visible = useMemo(() => {
    const base = results ?? items.filter((i) => prefs.showAll || !isFoldedVariant(i, byName))
    return results ? base : sortItems(base, prefs.sort, prefs.asc)
  }, [items, results, prefs, byName])

  const flash = (msg: string) => {
    setNotice(msg)
    window.setTimeout(() => setNotice((n) => (n === msg ? '' : n)), 4000)
  }

  const open = (item: FBItem) => {
    if (item.isDir) return navigate(item.path)
    if (results) {
      // Search hit: show the file in its folder context.
      return navigate(parentDir(item.path))
    }
    const target = playableTarget(item, byName)
    if (!target) {
      flash('浏览器不能直接播放这个视频格式，请下载后用 VLC 等播放器观看。')
      return
    }
    const list = visible.filter(isViewable)
    const index = list.findIndex((i) => i.path === target.path)
    setViewer(index >= 0 ? { items: list, index } : { items: [target], index: 0 })
  }

  const toggle = (item: FBItem, range: boolean) => {
    const idx = visible.findIndex((i) => i.path === item.path)
    setSelected((prev) => {
      const next = new Set(prev)
      if (range && lastToggled.current !== null) {
        const [a, b] = [Math.min(lastToggled.current, idx), Math.max(lastToggled.current, idx)]
        visible.slice(a, b + 1).forEach((i) => next.add(i.path))
      } else if (next.has(item.path)) next.delete(item.path)
      else next.add(item.path)
      return next
    })
    lastToggled.current = idx
  }

  const selectedItems = visible.filter((i) => selected.has(i.path))
  const allSelected = visible.length > 0 && selectedItems.length === visible.length

  const enqueue = (files: { file: File; rel: string }[]) => {
    if (files.length === 0) return
    const names = new Set(items.map((i) => i.name.toLowerCase()))
    const clashes = files.filter((f) => names.has(f.rel.split('/')[0].toLowerCase()))
    let override = false
    if (clashes.length > 0) {
      override = window.confirm(
        `当前文件夹里已有 ${clashes.length} 个同名项目（例如 “${clashes[0].rel.split('/')[0]}”）。\n` +
          `确定 = 覆盖同名文件；取消 = 跳过已存在的文件。`,
      )
    }
    // Skipping only drops top-level files; files inside an existing folder are checked by the server.
    const queue = override ? files : files.filter((f) => f.rel.includes('/') || !names.has(f.rel.toLowerCase()))
    uploads.add(
      queue.map((f) => ({ file: f.file, dest: joinPath(dir, f.rel) })),
      override,
    )
  }

  const onPick = (e: ChangeEvent<HTMLInputElement>) => {
    const files = [...(e.target.files ?? [])].map((file) => ({ file, rel: file.webkitRelativePath || file.name }))
    e.target.value = ''
    enqueue(files)
  }

  const onDrop = async (e: DragEvent) => {
    e.preventDefault()
    setDragging(false)
    try {
      enqueue(await droppedFiles(e.dataTransfer))
    } catch (err) {
      setError(errorMessage(err))
    }
  }

  const runBatch = async (label: string, fn: (item: FBItem) => Promise<void>, list = selectedItems) => {
    let failed = 0
    let lastError = ''
    for (const item of list) {
      try {
        await fn(item)
      } catch (e) {
        failed++
        lastError = errorMessage(e)
      }
    }
    setSelected(new Set())
    await load(true)
    refreshUsage()
    if (failed) setError(`${label}：${failed} 项失败（${lastError}）`)
    else flash(`${label}完成`)
  }

  const downloadSelected = async () => {
    for (const item of selectedItems) {
      try {
        triggerDownload(item.isDir ? await folderZipUrl(item.path) : await fileUrl(item.path, true))
        await new Promise((r) => setTimeout(r, 800))
      } catch (e) {
        setError(errorMessage(e))
      }
    }
  }

  const deleteSelected = () => {
    const n = selectedItems.length
    const what = n === 1 ? `“${selectedItems[0].name}”` : `这 ${n} 项`
    if (window.confirm(`确定删除${what}吗？删除后无法恢复。`)) void runBatch('删除', (i) => remove(i.path))
  }

  const runSearch = async () => {
    const q = query.trim()
    if (!q) return setResults(null)
    setLoading(true)
    try {
      const hits = await search(dir, q)
      setResults(
        hits.slice(0, 500).map((h) => {
          const rel = h.path.replace(/^\/+/, '')
          const path = joinPath(dir, rel)
          return { path, name: rel, size: -1, extension: '', modified: '', isDir: h.dir, type: '' }
        }),
      )
    } catch (e) {
      setError(errorMessage(e))
    }
    setLoading(false)
  }

  const crumbs = dir.split('/').filter(Boolean)
  const usedPct = disk && disk.total ? Math.round((disk.used / disk.total) * 100) : 0

  return (
    <div
      className="app"
      onDragOver={(e) => {
        if (e.dataTransfer.types.includes('Files')) {
          e.preventDefault()
          setDragging(true)
        }
      }}
      onDragLeave={(e) => e.currentTarget === e.target && setDragging(false)}
      onDrop={onDrop}
    >
      <header className="topbar">
        <a className="brand" href="#/">
          🗄️ Vault
        </a>
        {disk && (
          <div className="disk" title={`已用 ${formatSize(disk.used)} / 共 ${formatSize(disk.total)}`}>
            <div className="disk-bar">
              <div style={{ width: `${usedPct}%` }} className={usedPct > 85 ? 'bad' : ''} />
            </div>
            <span className="muted small hide-sm">剩余 {formatSize(disk.total - disk.used)}</span>
          </div>
        )}
        <span className="spacer" />
        <a className="button" href="#shares">
          🔗<span className="hide-sm"> 分享管理</span>
        </a>
        <button onClick={logout} title={`退出 ${user.username}`}>
          退出
        </button>
      </header>

      <div className="toolbar">
        <nav className="crumbs">
          <a href="#/">根目录</a>
          {crumbs.map((c, i) => (
            <span key={i}>
              {' / '}
              <a href={'#' + encodePath(asDir(crumbs.slice(0, i + 1).join('/')))}>{c}</a>
            </span>
          ))}
        </nav>
        <span className="spacer" />
        <form
          className="search"
          onSubmit={(e) => {
            e.preventDefault()
            void runSearch()
          }}
        >
          <input
            type="search"
            placeholder="在此文件夹中搜索"
            value={query}
            onChange={(e) => {
              setQuery(e.target.value)
              if (!e.target.value) setResults(null)
            }}
          />
        </form>
      </div>

      <div className="toolbar">
        {selectedItems.length === 0 ? (
          <>
            <button className="primary" onClick={() => fileInput.current?.click()}>
              ⬆ 上传文件
            </button>
            <button onClick={() => folderInput.current?.click()}>
              📂<span className="hide-sm"> 上传文件夹</span>
            </button>
            <button onClick={() => setDialog({ type: 'mkdir' })}>
              ＋<span className="hide-sm"> 新建文件夹</span>
            </button>
            <span className="spacer" />
            <select
              value={`${prefs.sort}:${prefs.asc ? 'asc' : 'desc'}`}
              onChange={(e) => {
                const [sort, dirn] = e.target.value.split(':')
                updatePrefs({ sort: sort as SortKey, asc: dirn === 'asc' })
              }}
              aria-label="排序"
            >
              <option value="name:asc">名称 ↑</option>
              <option value="name:desc">名称 ↓</option>
              <option value="modified:desc">最新在前</option>
              <option value="modified:asc">最旧在前</option>
              <option value="size:desc">最大在前</option>
              <option value="size:asc">最小在前</option>
            </select>
            <button
              onClick={() => updatePrefs({ view: prefs.view === 'list' ? 'grid' : 'list' })}
              title={prefs.view === 'list' ? '网格视图' : '列表视图'}
            >
              {prefs.view === 'list' ? '▦' : '☰'}
            </button>
          </>
        ) : (
          <>
            <strong>已选 {selectedItems.length} 项</strong>
            <button onClick={downloadSelected}>⬇ 下载</button>
            {selectedItems.length === 1 && (
              <>
                <button onClick={() => setDialog({ type: 'share', item: selectedItems[0] })}>🔗 分享</button>
                <button onClick={() => setDialog({ type: 'rename', item: selectedItems[0] })}>✎ 重命名</button>
              </>
            )}
            <button onClick={() => setDialog({ type: 'move', items: selectedItems })}>移动</button>
            <button onClick={() => setDialog({ type: 'copy', items: selectedItems })}>复制</button>
            <button className="danger" onClick={deleteSelected}>
              删除
            </button>
            <span className="spacer" />
            <button className="link" onClick={() => setSelected(new Set())}>
              取消选择
            </button>
          </>
        )}
      </div>

      {notice && <div className="notice">{notice}</div>}
      {error && (
        <div className="error banner">
          {error}
          <button className="link" onClick={() => setError('')}>
            关闭
          </button>
        </div>
      )}

      <main className="content">
        {!loading && visible.length > 0 && !results && (
          <div className="select-all muted small">
            <label>
              <input
                type="checkbox"
                checked={allSelected}
                onChange={() => setSelected(allSelected ? new Set() : new Set(visible.map((i) => i.path)))}
              />
              全选
            </label>
            {items.some((i) => isFoldedVariant(i, byName)) && (
              <label>
                <input type="checkbox" checked={prefs.showAll} onChange={(e) => updatePrefs({ showAll: e.target.checked })} />
                显示单独的流畅版文件
              </label>
            )}
          </div>
        )}
        {results && (
          <div className="muted small pad">
            搜索 “{query}”：{results.length} 个结果{' '}
            <button className="link" onClick={() => (setResults(null), setQuery(''))}>
              返回文件夹
            </button>
          </div>
        )}
        {loading ? (
          <div className="empty muted">加载中…</div>
        ) : (
          <FileList
            items={visible}
            byName={byName}
            view={results ? 'list' : prefs.view}
            selected={results ? undefined : selected}
            onToggle={toggle}
            onOpen={open}
            thumbFor={(i) => thumbnail(i.path)}
          />
        )}
      </main>

      {dragging && <div className="dropzone">松开鼠标即可上传到 “{crumbs[crumbs.length - 1] ?? '根目录'}”</div>}

      <input ref={fileInput} type="file" multiple hidden onChange={onPick} />
      <input
        ref={folderInput}
        type="file"
        hidden
        onChange={onPick}
        {...({ webkitdirectory: '', directory: '' } as Record<string, string>)}
      />

      <UploadPanel {...uploads} />

      {viewer && (
        <Viewer
          items={viewer.items}
          index={viewer.index}
          byName={byName}
          urlFor={(i, download) => fileUrl(i.path, download)}
          textFor={(i) => readText(i.path)}
          onShare={(item) => setDialog({ type: 'share', item })}
          onClose={() => setViewer(null)}
        />
      )}

      {dialog?.type === 'mkdir' && (
        <PromptDialog
          title="新建文件夹"
          label="文件夹名称"
          submitText="创建"
          onSubmit={async (name) => {
            await mkdir(joinPath(dir, name))
            await load(true)
          }}
          onClose={() => setDialog(null)}
        />
      )}
      {dialog?.type === 'rename' && (
        <PromptDialog
          title="重命名"
          label="新名称"
          initial={dialog.item.name}
          onSubmit={async (name) => {
            if (name !== dialog.item.name) await moveCopy(dialog.item.path, joinPath(parentDir(dialog.item.path), name), 'rename')
            setSelected(new Set())
            await load(true)
          }}
          onClose={() => setDialog(null)}
        />
      )}
      {dialog?.type === 'share' && <ShareDialog item={dialog.item} onClose={() => setDialog(null)} />}
      {(dialog?.type === 'move' || dialog?.type === 'copy') && (
        <FolderPicker
          title={dialog.type === 'move' ? `移动 ${dialog.items.length} 项到…` : `复制 ${dialog.items.length} 项到…`}
          actionText={dialog.type === 'move' ? '移到这里' : '复制到这里'}
          start={dir}
          exclude={dialog.items.filter((i) => i.isDir).map((i) => i.path.replace(/\/$/, ''))}
          onPick={async (dest) => {
            const label = dialog.type === 'move' ? '移动' : '复制'
            const list = dialog.items
            if (dialog.type === 'move' && asDir(dest) === asDir(dir)) throw new Error('目标就是当前文件夹')
            if (list.some((i) => i.isDir && asDir(dest).startsWith(asDir(i.path)))) {
              throw new Error('不能把文件夹移动到它自己里面')
            }
            await runBatch(
              label,
              (i) => moveCopy(i.path, joinPath(dest, baseName(i.path)), dialog.type === 'move' ? 'rename' : 'copy'),
              list,
            )
          }}
          onClose={() => setDialog(null)}
        />
      )}
    </div>
  )
}
