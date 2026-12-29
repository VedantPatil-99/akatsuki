# Local Development Setup (Fresh Fork)

This guide covers running **Akatsuki Canvas** from scratch on a fresh fork — including a new Supabase project, external API keys, the Python asset extractor service, and **ngrok** tunneling.

## What Runs Locally vs. Through ngrok

- **Canvas, handwriting OCR, and ghost-text predictions** run directly on `http://localhost:3000`.
- **Document uploads (`/api/upload`) and Scribble Notes PDF generation (`/api/scribble/generate`)** are **not** purely local:
  1. Upstash QStash delivers webhooks from the public internet to `NEXT_PUBLIC_SITE_URL/api/process` and `NEXT_PUBLIC_SITE_URL/api/scribble/worker`.
  2. `/api/upload` simultaneously publishes an extraction webhook to `EXTRACTOR_SERVICE_URL` (`akatsuki-extractor`, `/api/extract`) via QStash. Because `Promise.all` awaits both QStash publish calls, `EXTRACTOR_SERVICE_URL` **must** point to a reachable HTTPS endpoint (not `127.0.0.1`), otherwise `/api/upload` fails.
  3. Browserless.io opens `NEXT_PUBLIC_SITE_URL/scribble/render/<jobId>` from a remote headless Chrome instance to render A4 Scribble Notes PDFs.

If you only want to draw and test ghost text, `localhost:3000` is enough. To upload documents or generate Scribble PDFs locally, expose the app (and optionally a local `akatsuki-extractor`) with ngrok.

---

## 1. Clone and Install

Prerequisites:

- [Node.js 20+](https://nodejs.org/)
- [Bun](https://bun.sh/) (`bun.lock` is committed)
- [Python 3.12+](https://www.python.org/) (if running `akatsuki-extractor` locally)
- [ngrok](https://ngrok.com/) (for uploads and Scribble PDFs locally)

```bash
git clone https://github.com/VedantPatil-99/akatsuki.git
cd akatsuki
bun install
```

Create your local env file:

- **macOS / Linux:** `cp .env.example .env`
- **Windows (Command Prompt):** `copy .env.example .env`
- **Windows (PowerShell):** `Copy-Item .env.example .env`

---

## 2. Accounts and Environment Variables

Create your own projects for each service below and paste keys into `.env`:

| Service                                                                    | Purpose                                                                                               | Required env vars                                                                                 |
| -------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| [Supabase](https://supabase.com/)                                          | Auth, Postgres + pgvector, Storage                                                                    | `NEXT_PUBLIC_SUPABASE_URL`, `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_DEFAULT_KEY`, `SUPABASE_SECRET_KEY` |
| [Cohere](https://dashboard.cohere.com/)                                    | Embeddings (`embed-v4.0`, 1536 dims)                                                                  | `COHERE_API_KEY`                                                                                  |
| [Google AI Studio](https://aistudio.google.com/)                           | Handwriting OCR (`gemini-2.5-flash`)                                                                  | `GEMINI_API_KEY`                                                                                  |
| [Groq](https://console.groq.com/)                                          | Autocomplete (`llama-3.1-8b-instant`) & Scribble agents (`llama-3.3-70b-versatile`, `qwen/qwen3-32b`) | `GROQ_API_KEY`                                                                                    |
| [LlamaCloud](https://cloud.llamaindex.ai/)                                 | PDF / PPTX / DOCX parsing (LlamaParse)                                                                | `LLAMA_CLOUD_API_KEY`                                                                             |
| [Upstash QStash](https://console.upstash.com/qstash)                       | Background webhook queues                                                                             | `QSTASH_URL`, `QSTASH_TOKEN`, `QSTASH_CURRENT_SIGNING_KEY`, `QSTASH_NEXT_SIGNING_KEY`             |
| [Browserless](https://www.browserless.io/)                                 | Remote Chromium for Scribble PDF capture                                                              | `BROWSERLESS_TOKEN`                                                                               |
| [akatsuki-extractor](https://github.com/VedantPatil-99/akatsuki-extractor) | Image & URL extraction from uploaded files                                                            | `EXTRACTOR_SERVICE_URL` (must end with `/api/extract`)                                            |

### Important env gotchas

- **Supabase keys (`Settings -> API Keys`):** Use the **Project URL**, **Publishable key** (`sb_publishable_...`), and **Secret key** (`sb_secret_...`). Note that `/api/ai/autocomplete` runs on the Edge runtime and reads `SUPABASE_SECRET_KEY` directly (without falling back to `SUPABASE_SERVICE_ROLE_KEY`).
- **QStash URL:** Keep `QSTASH_URL="https://qstash.upstash.io"` without `/v2/publish`. The `@upstash/qstash` client appends `/v2/publish` itself.
- **Extractor URL:** Must include `/api/extract` at the end (e.g. `https://your-extractor.onrender.com/api/extract` or `https://your-extractor.ngrok-free.dev/api/extract`).
- **Unused variables in `.env.example`:** `AI_GATEWAY_API_KEY` and `NEXT_PUBLIC_TLDRAW_LICENSE_KEY` are currently unused by the codebase (`Tldraw` mounts without a license key, showing the watermark in production builds).

---

## 3. Set Up Supabase (Database, Auth, Storage)

### 3a. Apply the SQL Migration

All tables, indexes, triggers, RLS policies, hybrid search RPC, and storage buckets live in [`supabase/migrations/20261229143000_init.sql`](../supabase/migrations/20261229143000_init.sql).

**Option A — Supabase Dashboard (fastest):**

1. Create a new project at [supabase.com](https://supabase.com/dashboard).
2. Open **SQL Editor -> New query**.
3. Paste the full contents of [`supabase/migrations/20261229143000_init.sql`](../supabase/migrations/20261229143000_init.sql) and run it.

**Option B — Supabase CLI:**

```bash
supabase login
supabase link --project-ref <your-project-ref>
supabase db push --remote
```

#### What the migration creates

- **Extension:** `vector` (`pgvector`) in `extensions`.
- **Enum:** `public.scribble_job_status` (`pending`, `processing`, `rendering`, `uploading`, `ready`, `failed`).
- **Tables:**
  - `public.profiles` — synced automatically from `auth.users` via `on_auth_user_created` (`public.handle_new_user()`).
  - `public.canvases` — canvas metadata/snapshots with `update_last_modified_column` trigger.
  - `public.documents` — uploaded file records (`processing` / `ready` / `failed`), with `enforce_guest_upload_limit` trigger (anonymous guests are limited to 1 document upload).
  - `public.document_sections` — text chunks, `vector(1536)` embeddings (HNSW cosine index), and generated `fts` `tsvector` column (GIN index).
  - `public.document_assets` — extracted `image` and `url` records populated by `akatsuki-extractor`.
  - `public.scribble_jobs` — background Scribble Note job state and AI agent outputs (`metadata`).
  - `public.scribble_notes` — finalized Scribble Note records and PDF URLs.
- **RPC:** `public.match_documents_hybrid(query_embedding, query_text, match_count, p_user_id)` (RRF fusion of cosine similarity + English full-text search).
- **RLS policies:** Least-privilege policies scoped to `(select auth.uid())`, including `UPDATE` on `scribble_jobs` so cancelling a generation from the UI works.
- **Storage buckets:**
  - `documents` (**private**, 50 MB limit) — source files; LlamaParse and `akatsuki-extractor` read via 1-hour signed URLs.
  - `extracted_assets` (**public**, 50 MB limit, `image/*`) — extracted images uploaded by `akatsuki-extractor`.
  - `scribble-notes` (**public**) — generated A4 Scribble PDFs linked via `getPublicUrl`.

### 3b. Configure Supabase Auth

In your Supabase Dashboard under **Authentication**:

1. **Providers / Sign-In settings:**
   - Enable **Anonymous Sign-Ins** (`src/proxy.ts` automatically creates a guest session on `/board`; without this, `userId` is undefined and the canvas does not mount).
   - Enable **Manual Linking** (required because `signInWithGoogle` calls `supabase.auth.linkIdentity` to upgrade an anonymous guest session into a Google account without losing their documents).
   - Optionally enable **Google** under **Authentication -> Providers** with your Google OAuth Client ID and Secret.
2. **URL Configuration -> Redirect URLs:**
   Add:
   - `http://localhost:3000/api/auth/callback`
   - `https://<your-ngrok-host>/api/auth/callback`

---

## 4. Set Up the Python Extractor (`akatsuki-extractor`)

If you already have `akatsuki-extractor` deployed (e.g., on Render), set `EXTRACTOR_SERVICE_URL` in `.env` to `https://<your-deployed-host>/api/extract` and skip this section.

To run it locally alongside Next.js:

```bash
git clone https://github.com/VedantPatil-99/akatsuki-extractor.git
cd akatsuki-extractor
python -m venv venv
```

Activate the virtual environment and install dependencies:

- **macOS / Linux:**
  ```bash
  source venv/bin/activate
  pip install -r requirements.txt
  ```
- **Windows (PowerShell):**
  ```powershell
  .\venv\Scripts\Activate.ps1
  pip install -r requirements.txt
  ```

Create `akatsuki-extractor/.env`:

```env
SUPABASE_URL="https://<your-project-ref>.supabase.co"
SUPABASE_SECRET_KEY="sb_secret_..."
QSTASH_CURRENT_SIGNING_KEY="sig_..."
QSTASH_NEXT_SIGNING_KEY="sig_..."
ENVIRONMENT="development"
```

> Keeping `ENVIRONMENT="development"` skips strict QStash signature verification in `core/security.py` during local tunneling. Set `ENVIRONMENT="production"` when deployed.

Start the extractor service on port `8000`:

```bash
uvicorn main:app --host 0.0.0.0 --port 8000 --reload
```

---

## 5. Run Locally

### Mode A: Board & Ghost-Text Only (no ngrok)

Keep `NEXT_PUBLIC_SITE_URL="http://localhost:3000"` in `.env`:

```bash
bun run dev
```

Open [http://localhost:3000/board](http://localhost:3000/board). Drawing, Gemini OCR, and Groq autocomplete work immediately. (Uploads will fail without an ngrok URL because QStash cannot call `localhost`.)

### Mode B: Full Pipeline with ngrok (Uploads, Asset Extraction & Scribble PDFs)

If you only need to expose Next.js (`3000`) because `akatsuki-extractor` is deployed remotely:

```bash
ngrok http 3000
```

If you are running **both** Next.js (`3000`) and `akatsuki-extractor` (`8000`) locally, a single ngrok agent can expose both ports via a quick ngrok config file (`ngrok.yml`):

```yaml
version: "2"
tunnels:
  web:
    addr: 3000
    proto: http
  extractor:
    addr: 8000
    proto: http
```

Run:

```bash
ngrok start --all --config ngrok.yml
```

_(Note: Free ngrok plans typically allow one online agent/tunnel at a time. If your plan only gives you one tunnel, deploy `akatsuki-extractor` to a free host like Render and point `ngrok http 3000` at the Next.js app.)_

Then update configuration with your active ngrok hostname(s):

1. In `.env`:
   - Set `NEXT_PUBLIC_SITE_URL="https://<your-web-ngrok-host>"` (no trailing slash).
   - Set `EXTRACTOR_SERVICE_URL="https://<your-extractor-host>/api/extract"` (either your deployed service or your extractor ngrok host + `/api/extract`).
2. In [`next.config.ts`](../next.config.ts), update `allowedDevOrigins` with the bare hostname (no `https://`):
   ```ts
   allowedDevOrigins: ["<your-web-ngrok-host>"],
   ```
   Next.js dev rejects cross-origin webhook/render requests from QStash and Browserless if the hostname is missing here.
3. Restart `bun run dev` so Next.js picks up `NEXT_PUBLIC_SITE_URL` and `next.config.ts`.
4. Add `https://<your-web-ngrok-host>/api/auth/callback` to Supabase **Authentication -> URL Configuration -> Redirect URLs** if testing Google/email auth through the ngrok URL.

> Free ngrok domains change every time ngrok restarts. Whenever your URL changes, update `NEXT_PUBLIC_SITE_URL`, `allowedDevOrigins` in `next.config.ts`, and restart `bun run dev`. Note that `captureScribblePdf` automatically sends the `ngrok-skip-browser-warning` header so Browserless bypasses the free-tier interstitial page.

---

## 6. Quick Share (WebRTC Mobile Upload)

The Quick Share QR button builds its link from `window.location.host` (`<origin>/share/mobile?peerId=...`).

- Access `/board` via your **ngrok HTTPS URL** when scanning from a phone on cellular or a separate network.
- On the same Wi-Fi without ngrok, you can temporarily return your machine's LAN IP in the commented helper inside [`QuickShareButton.tsx`](../src/components/canvas/ui/QuickShareWebRTC/QuickShareButton.tsx).

---

## 7. Verification Checklist

1. Open `/board` — canvas mounts and Supabase **Authentication -> Users** shows a new anonymous user + a corresponding row in `public.profiles`.
2. Draw text on the canvas and pause — ghost text appears; press `Tab` to accept it.
3. Open the Knowledge Panel and upload a small PDF:
   - Row appears in `documents` (`status = 'processing'`) and moves to `ready` once QStash calls `/api/process`.
   - `document_sections` receives chunk rows with `embedding` and `fts`.
   - `document_assets` receives extracted images (stored in `extracted_assets`) and URLs once QStash calls `EXTRACTOR_SERVICE_URL`.
4. Once `status = 'ready'`, click **Generate Scribble Notes** — `scribble_jobs` progresses `pending -> processing -> rendering -> ready`, and the generated PDF is uploaded to the `scribble-notes` bucket.
