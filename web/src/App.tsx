import { useEffect, useState } from 'react'
import { isLoggedIn, onAuthChange } from './api'
import Browser from './components/Browser'
import Login from './components/Login'
import SharePage from './components/SharePage'
import Shares from './components/Shares'
import { asDir } from './util'

/** Routes: /s/<hash>#/sub/dir (public share), #shares, #/dir/path/ (file browser). */
function useLocationHash(): string {
  const [hash, setHash] = useState(location.hash)
  useEffect(() => {
    const on = () => setHash(location.hash)
    window.addEventListener('hashchange', on)
    return () => window.removeEventListener('hashchange', on)
  }, [])
  return hash
}

export function hashPath(hash: string): string {
  try {
    return asDir(decodeURIComponent(hash.replace(/^#/, '')) || '/')
  } catch {
    return '/'
  }
}

export default function App() {
  const hash = useLocationHash()
  const [loggedIn, setLoggedIn] = useState(isLoggedIn)
  useEffect(() => onAuthChange(() => setLoggedIn(isLoggedIn())), [])

  const share = location.pathname.match(/^\/s\/([^/]+)/)
  if (share) return <SharePage hash={decodeURIComponent(share[1])} subPath={hashPath(hash)} />
  if (!loggedIn) return <Login />
  if (hash === '#shares') return <Shares />
  return <Browser dir={hashPath(hash)} />
}
