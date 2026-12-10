# AUREL production deployment

## Current managed deployment (no VPS)

AUREL is currently deployed without a VPS:

| Piece | Where | Address |
| --- | --- | --- |
| FastAPI API | Vercel (Mumbai `bom1`) | `https://aurel-api-nine.vercel.app` |
| Voice + interpreter workers | LiveKit Cloud (India South, `ap-south`) | agent `CA_SfU4igbqQPbg` |
| WebRTC media | LiveKit Cloud | `wss://budz-1piuqswl.livekit.cloud` |
| Postgres/Auth | Supabase | existing project |

The LiveKit free plan allows one deployed agent, so `backend/start_agents.py`
supervises both workers in one container on ports 8081 and 8082. Both register
separately (`aurel`, `aurel-translate`), so dispatch by agent name is unchanged.

The release APK is built with:

```powershell
.\tools\build-production.ps1 -ApiUrl "https://aurel-api-nine.vercel.app"
```

Only that URL is compiled into the app. Provider keys are **not** in the APK.

### Rotating API keys (no APK rebuild)

The API reads keys from Vercel environment variables:

```powershell
vercel env rm SARVAM_API_KEY production --yes --cwd backend
vercel env add SARVAM_API_KEY production --value "<new-key>" --sensitive --yes --cwd backend
.\tools\deploy-vercel.ps1
```

Changing an environment variable only affects new deployments, so run the
deploy script afterwards. It uploads `requirements.api.txt` as the temporary
`requirements.txt` and restores the full worker requirements locally.

The LiveKit workers read keys from LiveKit Cloud secrets. Update only the keys
you need to change (omit `--overwrite`, which would delete the others):

```powershell
$path = Join-Path $env:TEMP "aurel-livekit-secrets.env"
# Write the changed KEY=VALUE lines to $path, one per line, with no BOM.
Push-Location backend
lk agent update-secrets --id CA_SfU4igbqQPbg `
  --secrets-file $path --ignore-empty-secrets --yes --legacy-auth
Pop-Location
```

This restarts the agent container. The app keeps working after the workers
re-register; no reinstall is required.

### Redeploying code

```powershell
# API
.\tools\deploy-vercel.ps1

# LiveKit workers (builds backend/Dockerfile.agent remotely)
Copy-Item backend\Dockerfile.agent backend\Dockerfile -Force
Push-Location backend
lk agent deploy . --config livekit.agent.toml --yes --legacy-auth
Pop-Location
git checkout -- backend/Dockerfile
```

The VPS/Caddy instructions below remain a portable fallback if you move off
Vercel or LiveKit Cloud.

## Self-hosted VPS path

This is the production path for the AUREL app. It replaces:

- `http://127.0.0.1:8000` and `adb reverse` with a public HTTPS API
- `python agent.py dev` / `translation_agent.py dev` with supervised workers
- a laptop that sleeps with a small always-on server

The app still uses LiveKit Cloud for WebRTC and Supabase for Postgres/Auth.
Only the FastAPI API and the two LiveKit workers run on your server.

## What you need

1. A Linux VPS with a public IPv4 address (1 vCPU / 1 GB RAM is enough to
   start; 2 GB is safer for the two workers).
2. A DNS name pointing at it, for example `api.yourdomain.com`.
   If you do not own a domain yet, use an `sslip.io` name derived from the VPS
   IP, for example `api.203.0.113.10.sslip.io`. Caddy can get a certificate for
   that name automatically.
3. Ports 80 and 443 open in the VPS firewall. The LiveKit workers need
   outbound HTTPS/WSS only; do not expose their worker ports.
4. Your existing values for:
   - LiveKit Cloud URL/key/secret
   - Sarvam API key
   - Supabase URL/anon key/Postgres pooler URL/service role
5. A release keystore for Android signing.

## 1. Install Docker

On Ubuntu/Debian:

```bash
sudo apt update
sudo apt install -y docker.io docker-compose-plugin
sudo systemctl enable --now docker
sudo usermod -aG docker "$USER"
# log out and back in for the group change
```

## 2. Put the project on the server

```bash
git clone <your-repo-url> /opt/aurel
cd /opt/aurel
```

If the repository is private, copy it with `rsync`/`scp` instead.

## 3. Configure secrets

```bash
cp backend/.env.production.example backend/.env.production
chmod 600 backend/.env.production
nano backend/.env.production
```

Fill every required value. At minimum:

- `LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`
- `SARVAM_API_KEY`
- `SUPABASE_DB_URL`, `SUPABASE_URL`, `SUPABASE_ANON_KEY`
- `SUPABASE_SERVICE_ROLE_KEY` if billing/server-side admin is used
- `AUREL_ALLOWED_HOSTS=api.yourdomain.com,127.0.0.1,localhost`
- `AUREL_ALLOWED_ORIGINS=https://app.yourdomain.com` (or `*` only while testing)

Create the compose-level domain file:

```bash
cat > .env <<'EOF'
AUREL_DOMAIN=api.yourdomain.com
EOF
chmod 600 .env
```

`AUREL_DOMAIN` is the public API hostname. Caddy uses it for automatic HTTPS.

## 4. Start the stack

```bash
docker compose -f docker-compose.production.yml up -d --build
docker compose -f docker-compose.production.yml ps
docker compose -f docker-compose.production.yml logs -f api
```

Expected:

- `api` is healthy
- `agent` logs `registered worker` for `aurel`
- `translate` logs `registered worker` for `aurel-translate`
- `caddy` obtains a certificate and listens on 443

Verify from the public internet:

```bash
curl https://api.yourdomain.com/health
```

`ok`, `database`, `livekit` and `sarvam` must all be true.

## 5. Point the app at production

The app has no production URL hard-coded. Build a release with the API URL:

```powershell
# from the repository root on the build machine
.\tools\build-production.ps1 -ApiUrl "https://api.yourdomain.com" -BuildNumber 2005
```

Before the first production build:

```powershell
copy android\key.properties.example android\key.properties
# Put your release keystore at android\keys\aurel-release.jks
# and edit key.properties with the real passwords and alias.
```

If you need to create the release key:

```powershell
keytool -genkeypair -v -keystore android\keys\aurel-release.jks `
  -alias aurel -keyalg RSA -keysize 2048 -validity 10000
```

The script refuses:

- a non-HTTPS URL
- a missing `android/key.properties`

The output is `dist\aurel-release-arm64.apk`.

Debug builds still default to `http://127.0.0.1:8000` so USB development keeps
working. Release builds reject cleartext HTTP and ignore a saved development
URL from an older install.

You can also change the backend URL from **Settings → AUREL backend** on a
device, but production should ship with the HTTPS URL compiled in.

## 6. Why this removes the localhost/disconnection problem

- The phone talks directly to `https://api.yourdomain.com` over normal mobile
  data or Wi-Fi. No USB cable and no `adb reverse` are involved.
- LiveKit Cloud remains the media transport. Both workers have stable outbound
  connectivity from the VPS, so room dispatch/greetings do not depend on a
  laptop staying awake.
- Caddy terminates TLS with a valid certificate. Release Android builds block
  cleartext traffic.
- `docker compose` restarts the API, agent and translation worker with
  `restart: unless-stopped`; the API has a `/health` healthcheck.
- The app's live voice screen already has event-driven reconnect/backoff.
  A worker restart or temporary network loss does not require reinstalling or
  restarting the app.
- Supabase Postgres is already remote; the API does not need a local database.

## 7. Operations

### Updates

```bash
cd /opt/aurel
git pull
docker compose -f docker-compose.production.yml up -d --build
```

### Logs

```bash
docker compose -f docker-compose.production.yml logs -f api
docker compose -f docker-compose.production.yml logs -f agent
docker compose -f docker-compose.production.yml logs -f translate
```

### Monitoring

Point an uptime monitor at:

```text
https://api.yourdomain.com/health
```

Alert when the request fails or `ok` is not `true`.

### Backups

Supabase owns the database backup. Keep `backend/.env.production` and the
Android keystore backed up outside the repository.

### Security

- Never commit `backend/.env.production`, `.secrets/`, `android/key.properties`
  or the `.jks` keystore.
- Keep `AUREL_ALLOWED_HOSTS` restricted to the real API hostname.
- Native apps do not use browser CORS, but keep `AUREL_ALLOWED_ORIGINS` set to
  the real web origin if the web preview is deployed.
- Do not run the workers with `dev` in production; `docker-compose.production.yml`
  uses `start`.
- Keep the VPS timezone/clock synchronized; LiveKit tokens and TLS depend on it.

## 8. If you deliberately want a home server

A home server can work, but only with a tunnel or a public IP:

- Prefer a Cloudflare Tunnel or Tailscale Funnel for HTTPS without opening
  router ports.
- Set `AUREL_DOMAIN` to the tunnel hostname and point Caddy at the API, or run
  the API behind the tunnel directly.
- Do not rely on the PC sleeping. Disable sleep and use a UPS, or move the stack
  to a VPS.

The laptop + `adb reverse` setup remains for development only.
