# Vault (web/)

A React front end for the FileBrowser instance on the VPS, hosted on **Vercel** so it stays
reachable on networks that block the VPS domain but not `*.vercel.app`.

Log in with the **FileBrowser account** (no second password). Features: folder browsing,
list/grid view with thumbnails, video player with **流畅 (480p `*.small.mp4`) / 高清**
switching, image gallery (arrow keys / swipe), text preview, resumable uploads (files and
folders, drag and drop), new folder, rename, move, copy, delete, search, share links with
expiry and password, and a public share page for friends (no account needed).

## How traffic flows

| What | Path |
|---|---|
| App (HTML/JS) | Vercel |
| Login, listings, rename/move/copy/delete, shares, thumbnails, search | Browser → Vercel Function [`api/fb.ts`](api/fb.ts) → `file.<domain>` |
| Videos, images, downloads | Browser → `file.<domain>/api/public/dl/…` directly |
| Uploads | Browser → `file.<domain>/api/tus/…` directly (CORS); falls back to the Vercel proxy in 3 MB chunks when the VPS is unreachable |

Why it is built this way:

- FileBrowser only accepts the login token in the `X-Auth` header, so `<video>`/`<img>`/download
  links use **short-lived share links** (6 h, one per file, reused while valid). They show
  up under 分享管理 → 临时链接 and can be deleted there. The login token never appears in a URL.
- Folder shares must be created as `/path/` (trailing slash): FileBrowser roots a share at
  `filepath.Dir(path)`, so `/path` would expose the parent folder. [`createShare`](src/api.ts)
  enforces this.
- The proxy only forwards an allow-list of FileBrowser endpoints (no user management,
  settings or `/api/command`). Big transfers never pass through Vercel (4.5 MB body limit,
  100 GB/month on Hobby, and its fair-use rules).
- The VPS domain is configured as a Vercel environment variable, not in this public repo.

## Vercel setup

1. Vercel → project → **Settings → Git**: connect `earlSagrada/new_action_x`.
2. **Settings → Build and Deployment → Root Directory**: `web` (framework: Vite is detected
   from [`vercel.json`](vercel.json); build `npm run build`, output `dist`).
3. **Settings → Environment Variables**: `VITE_FILEBROWSER_URL` = `https://file.<domain>`
   (all environments). It is read at build time, so **redeploy** after changing it.
4. Deploy (push to `main` or **Deployments → Redeploy**).
5. On the VPS, allow direct uploads from the app's production domain:

   ```bash
   sudo new-action-x --update-no-xray --vault-origin https://<app>.vercel.app --yes
   ```

   Preview deployments have other domains; their uploads use the proxy fallback.

## Development

Needs Node.js 20+. `npm install`, then `npm run build` (type check + production build).
`npm run dev` serves the UI but not `api/fb.ts`; use `vercel dev` for the full stack.
