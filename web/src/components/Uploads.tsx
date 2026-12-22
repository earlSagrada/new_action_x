import { useCallback, useEffect, useRef, useState } from 'react'
import { discardUpload, UploadTask, uploadFile } from '../upload'
import { errorMessage, formatSize } from '../util'

let nextId = 1

/** Sequential upload queue (one file at a time keeps the small VPS responsive). */
export function useUploads(onFinished: () => void) {
  const [tasks, setTasks] = useState<UploadTask[]>([])
  const controllers = useRef(new Map<number, AbortController>())
  const running = useRef(false)
  const finished = useRef(onFinished)
  finished.current = onFinished

  const patch = (id: number, p: Partial<UploadTask>) =>
    setTasks((ts) => ts.map((t) => (t.id === id ? { ...t, ...p } : t)))

  const add = useCallback((files: { file: File; dest: string }[], override: boolean) => {
    const added = files.map(({ file, dest }) => ({
      id: nextId++,
      file,
      dest,
      override,
      loaded: 0,
      status: 'queued' as const,
    }))
    setTasks((ts) => [...ts, ...added])
  }, [])

  useEffect(() => {
    if (running.current) return
    const task = tasks.find((t) => t.status === 'queued')
    if (!task) return
    running.current = true
    const ctrl = new AbortController()
    controllers.current.set(task.id, ctrl)
    patch(task.id, { status: 'uploading' })
    uploadFile(task, ctrl.signal, (loaded, via) => patch(task.id, { loaded, via }))
      .then(() => {
        patch(task.id, { status: 'done', loaded: task.file.size })
        finished.current()
      })
      .catch((e) => {
        if (ctrl.signal.aborted) {
          patch(task.id, { status: 'canceled' })
          void discardUpload(task.dest).then(() => finished.current())
        } else patch(task.id, { status: 'error', error: errorMessage(e) })
      })
      .finally(() => {
        controllers.current.delete(task.id)
        running.current = false
        setTasks((ts) => [...ts])
      })
  }, [tasks])

  const cancel = (id: number) => {
    const c = controllers.current.get(id)
    if (c) c.abort()
    else patch(id, { status: 'canceled' })
  }
  const retry = (id: number) => patch(id, { status: 'queued', loaded: 0, error: undefined, override: true })
  const clear = () => setTasks((ts) => ts.filter((t) => t.status === 'uploading' || t.status === 'queued'))

  return { tasks, add, cancel, retry, clear }
}

const STATUS: Record<UploadTask['status'], string> = {
  queued: '等待中',
  uploading: '上传中',
  done: '完成',
  error: '失败',
  canceled: '已取消',
}

export function UploadPanel(props: ReturnType<typeof useUploads>) {
  const [collapsed, setCollapsed] = useState(false)
  const { tasks } = props
  const lastTick = useRef<{ t: number; loaded: number; id: number } | null>(null)
  const [speed, setSpeed] = useState(0)
  const active = tasks.find((t) => t.status === 'uploading')

  useEffect(() => {
    if (!active) return
    const now = Date.now()
    const prev = lastTick.current
    if (!prev || prev.id !== active.id) lastTick.current = { t: now, loaded: active.loaded, id: active.id }
    else if (now - prev.t > 1000) {
      setSpeed(((active.loaded - prev.loaded) * 1000) / (now - prev.t))
      lastTick.current = { t: now, loaded: active.loaded, id: active.id }
    }
  }, [active])

  if (tasks.length === 0) return null
  const pending = tasks.filter((t) => t.status === 'queued' || t.status === 'uploading').length

  return (
    <div className="card uploads">
      <div className="uploads-head" onClick={() => setCollapsed(!collapsed)}>
        <strong>{pending ? `上传中（剩余 ${pending} 个）` : '上传完成'}</strong>
        {active && speed > 0 && <span className="muted">{formatSize(speed)}/s</span>}
        <span className="spacer" />
        {!pending && (
          <button
            className="link"
            onClick={(e) => {
              e.stopPropagation()
              props.clear()
            }}
          >
            清除
          </button>
        )}
        <span>{collapsed ? '▴' : '▾'}</span>
      </div>
      {!collapsed && (
        <div className="uploads-list">
          {tasks.map((t) => {
            const pct = t.file.size ? Math.min(100, (t.loaded / t.file.size) * 100) : t.status === 'done' ? 100 : 0
            return (
              <div key={t.id} className="upload-item">
                <div className="row">
                  <span className="upload-name" title={t.dest}>
                    {t.dest.split('/').pop()}
                  </span>
                  <span className={'muted small' + (t.status === 'error' ? ' error-text' : '')}>
                    {t.status === 'error' ? t.error : STATUS[t.status]}
                    {t.status === 'uploading' && t.via === 'proxy' ? '（经 Vercel）' : ''}
                  </span>
                  {(t.status === 'queued' || t.status === 'uploading') && (
                    <button className="icon" onClick={() => props.cancel(t.id)} aria-label="取消">
                      ✕
                    </button>
                  )}
                  {t.status === 'error' && (
                    <button className="link" onClick={() => props.retry(t.id)}>
                      {t.error === '已存在同名文件' ? '覆盖' : '重试'}
                    </button>
                  )}
                </div>
                <div className="progress">
                  <div style={{ width: `${pct}%` }} className={t.status === 'error' ? 'bad' : ''} />
                </div>
                <div className="muted small">
                  {formatSize(t.loaded)} / {formatSize(t.file.size)}
                </div>
              </div>
            )
          })}
        </div>
      )}
    </div>
  )
}
