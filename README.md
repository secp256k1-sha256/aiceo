<div align="center">

# 🏢🤖 AiCeo

### *They wanted AI to replace their employees. We automated management instead.*

**Your CEO is a database. Your middle manager is a cron job.**

![PostgreSQL 18](https://img.shields.io/badge/PostgreSQL-18-336791?style=for-the-badge&logo=postgresql&logoColor=white)
![Omnigres](https://img.shields.io/badge/Omnigres-HTTP%20in%20Postgres-7c3aed?style=for-the-badge)
![PgQue](https://img.shields.io/badge/PgQue-0.2.2-0ea5e9?style=for-the-badge)
![pg_cron](https://img.shields.io/badge/pg__cron-1.6-f59e0b?style=for-the-badge)
![Ollama](https://img.shields.io/badge/Ollama-qwen3%3A4b-111827?style=for-the-badge)
![Version](https://img.shields.io/badge/version-2.0.0-e11d48?style=for-the-badge)
![License](https://img.shields.io/badge/license-PostgreSQL-22c55e?style=for-the-badge)

![SQL tests](https://img.shields.io/badge/SQL%20checks-passing-brightgreen?style=flat-square)
![HTTP tests](https://img.shields.io/badge/HTTP%20checks-passing-brightgreen?style=flat-square)
![E2E](https://img.shields.io/badge/E2E%20with%20real%20model-passing-brightgreen?style=flat-square)
![No Python/Go/Node](https://img.shields.io/badge/app%20runtime-SQL%20%2B%20PL%2FpgSQL%20only-ff69b4?style=flat-square)

</div>

---

## 🎯 What is this?

**AiCeo** is a free, self-hosted AI management system whose default personality is corporate satire — but the
automation underneath is real. It watches your **Jira** tickets, notices when work has quietly stalled, asks
the assignee a short question in **Slack**, understands the answer ("*waiting for INFRA-456*"), records the
blocker, stops nagging, and writes a **daily report** with exact facts plus a suitably executive narrative.

The twist: **the entire application lives inside PostgreSQL.** No Python, Go, Node.js, ORM, Redis, Kafka or
custom app server. The web UI, the outbound HTTP calls, the event queue, the scheduler and every management
decision are SQL and PL/pgSQL.

> [!NOTE]
> *"We are navigating temporary operational headwinds."* — AiCeo, in a report that also lists every open
> blocker, its owner and the stale-data warnings. The spin never replaces the facts.

<table>
<tr><td>

**🧠 SQL decides** who, when and whether.<br>
**🗣️ The model** only drafts wording and reads replies.<br>
**🛑 A kill switch** is checked right before every side effect.

</td><td>

**📬 PgQue** delivers organisational events.<br>
**⏰ pg_cron** makes sure management never sleeps.<br>
**🌐 Omnigres** talks to the outside world.

</td></tr>
</table>

---

## ✨ The first loop: *"Any Updates?"*

```mermaid
sequenceDiagram
    autonumber
    participant J as 🟦 Jira
    participant DB as 🐘 PostgreSQL (AiCeo)
    participant M as 🦙 Ollama
    participant S as 💬 Slack
    participant E as 👩‍💻 Employee
    DB->>J: sync tickets (cron, paged, read-only)
    Note over DB: BUG-123 · In Progress · 8 business days without progress
    DB->>DB: find_stale_tickets() → PgQue event ticket.stale
    DB->>DB: consumer → action ledger (deterministic key)
    DB->>M: draft a short, polite question (JSON schema)
    DB->>J: re-check ticket just before sending
    DB->>S: chat.postMessage (DM, action id in metadata)
    S->>E: "Hi Erin, could you share a status update for BUG-123?…"
    E->>S: "Waiting for INFRA-456 to provision the test DB."
    DB->>S: poll replies (REST, no websockets)
    DB->>M: classify reply → blocked, dependency INFRA-456
    DB->>DB: verify INFRA-456 exists → record dependency, pause follow-ups
    DB->>M: daily report narrative from exact SQL facts
```

This exact loop runs in the test suite against the **real `qwen3:4b` model**, driven only by pg_cron
(see [Test results](#-test-results)). Real output from that run:

```text
AiCeo follow-up
Hi Erin, could you share a status update for BUG-123? The ticket has been in progress for 8 business days.
Is there anything blocking progress? Please reply here and name the ticket. Thanks!
- BUG-123: Checkout fails for EUR invoices
```

```json
{ "classification": "blocked", "ticket_key": "BUG-123", "dependency_key": "INFRA-456",
  "dependency_verified": true,
  "summary": "Employee states they are waiting for INFRA-456 to provision the test DB." }
```

---

## 🚀 Install

Pick one. Both end with a URL and a sign-in token.

### 🐳 Option A — Docker (two containers)

```bash
git clone <this repo> aiceo && cd aiceo
./aiceo.sh up                    # fetches the pinned Omnigres package, builds, starts PostgreSQL + Ollama
```

Want a hosted model instead of local inference? `./aiceo.sh up --external` starts **one** container
(database only); then configure the provider (see below).

### 🐧 Option B — Native on Debian / Ubuntu (amd64)

```bash
git clone <this repo> aiceo && cd aiceo
sudo ./aiceo.sh native
```

This installs PostgreSQL 18 from the official PGDG repository, `pg_cron`, the checksum-pinned Omnigres package
(no unsigned repository is added), creates a dedicated cluster `18/aiceo` on port 5433, installs Ollama
(release checksum verified) as `aiceo-ollama.service`, pulls `qwen3:4b` on first start, and runs the
database bootstrap. Supported codenames: **bookworm**, **noble**, **resolute**.

<details>
<summary>🧾 What you see when it finishes</summary>

```text
✔ AiCeo is running:  http://127.0.0.1:8080/
✔ Sign-in token:     /var/lib/aiceo/setup_token  (show it with ./aiceo.sh token)
! Outbound messages are OFF until Jira, Slack and the model pass setup checks
! and an operator presses Resume.
  Try it without Jira/Slack first:  ./aiceo.sh demo
```
</details>

### 🎮 Try it in 2 minutes without Jira or Slack

```bash
./aiceo.sh demo                                   # simulated Jira + Slack, real local model
# open http://127.0.0.1:8080, sign in with ./aiceo.sh token, wait for green chips, press Resume
./aiceo.sh demo-reply 'Waiting for INFRA-456 to provision the test DB.'
```

> [!WARNING]
> Demo mode loads test fixtures (mock endpoints served by PostgreSQL). Use a throw-away install.

### 🧰 Everyday commands

| Command | What it does |
|---|---|
| `./aiceo.sh status` | readiness booleans and action counts |
| `./aiceo.sh token` | print the dashboard sign-in token |
| `./aiceo.sh smoke` | liveness, readiness, protected API, UI |
| `./aiceo.sh backup` | `pg_dump -Fc` into a protected file (contains credentials!) |
| `./aiceo.sh down` | stop, keep data |
| `scripts/upgrade.sh` | pause → backup → checksum-verified migrations → smoke test |

---

## 📊 The dashboard

> [!TIP]
> **Open http://127.0.0.1:8080** and sign in with the token from `./aiceo.sh token`. Everything AiCeo does is visible here.

| On the page | What you see |
|---|---|
| 🌹 **Monday note to shareholders** | this week's rose-tinted note, with the real price figures under it |
| 🚦 **Readiness** | green chips for Jira, Slack, model and scheduler, plus **Pause** / **Resume** |
| 🔢 **Numbers** | tickets tracked, awaiting answer, open blockers, messages sent, replies |
| 🧱 **Blockers** | which ticket waits on which, and since when |
| 📰 **Daily reports** | the manager's report: narrative on top, exact facts below |
| 🗂️ **Management activity** | every question, reply and Jira comment, with its state |

It listens on this machine only (`127.0.0.1`).

---

## 🔌 Configure

> 📘 **New here? Follow the step-by-step [Jira and Slack integration guide](guide.md)**: accounts, tokens,
> the Slack app, people mapping, a first test message and troubleshooting.

Everything is configured with SQL as an operator (`psql` as the install role or an `aiceo_admin` member).
Secrets are typed at an interactive prompt so they never land in shell history.

```sql
-- Jira Cloud (read-only service account, selected projects only)
SELECT aiceo.configure_integration('jira', 'jira', 'https://acme.atlassian.net', '{"projects":["BUG","INFRA"]}');
\prompt 'Jira account email: ' v
SELECT aiceo.set_secret('jira', 'email', :'v');
\prompt 'Jira API token: '     v
SELECT aiceo.set_secret('jira', 'token', :'v');

-- Slack: your own internal app, bot token (xoxb) with chat:write, im:write, im:history
SELECT aiceo.configure_integration('slack', 'slack', 'https://slack.com');
\prompt 'Slack bot token: ' v
SELECT aiceo.set_secret('slack', 'token', :'v');

-- People: verified identity mapping only (never by display name)
SELECT aiceo.add_person('Erin Example', 'Europe/Prague', 'Platform') AS p \gset
SELECT aiceo.map_identity(:'p', 'jira',  '<jira accountId>');
SELECT aiceo.map_identity(:'p', 'slack', '<slack user id U…>');
```

<details>
<summary>☁️ External model provider (OpenAI-compatible)</summary>

```sql
SELECT aiceo.configure_integration('openai', 'openai', 'https://api.openai.com');
\prompt 'API key: ' v
SELECT aiceo.set_secret('openai', 'api_key', :'v');
SELECT aiceo.configure_model('openai', '<model name>', true);
```
The dashboard shows a banner whenever inference leaves the machine.
</details>

<details>
<summary>🧭 Slack app manifest (paste at api.slack.com/apps)</summary>

```yaml
display_information:
  name: AiCeo
  description: Management, now database-driven.
features:
  bot_user:
    display_name: AiCeo
    always_online: false
oauth_config:
  scopes:
    bot: [chat:write, im:write, im:history]
settings:
  socket_mode_enabled: false
```
</details>

Then open the dashboard, check that every readiness chip is green, and press **Resume**. Outbound messaging
is impossible before that: the kill switch is off by default and `resume()` refuses while any setup check fails.

### 🌹 Optional: the Monday note to shareholders

Give AiCeo the company's ticker symbol and it does one genuinely executive thing: every Monday it reads the
share price chart and writes a relentlessly positive note to shareholders, whatever the price did.

```sql
SELECT aiceo.configure_integration('market', 'market', 'https://query1.finance.yahoo.com', '{"symbol":"MSTR"}');
```

The note appears at the top of the dashboard (**Monday note to shareholders**) and is kept in
`aiceo.shareholder_notes`. The line with the actual figures (price, one-week and one-month change) is assembled
in SQL from the quote and always shown under the note. AiCeo sends the note nowhere; people read it and decide.
`SELECT aiceo.check_market();` writes this week's note right away instead of waiting for Monday.

### ⚖️ Policy defaults (change in `POST /api/config` or `aiceo.update_policy()`)

| Rule | Default |
|---|---|
| Stale after | **5 business days** without comments or status changes (not mere edits) |
| Cooldown per ticket | 48 h, max 2 follow-ups per ticket per 7 days |
| Unanswered question | expires after 48 h (`unanswered_timeout_hours`); the ticket may then be asked again within the limits above. A reply that arrives after expiry is stored but not interpreted |
| First Jira sync | every unresolved ticket in the configured projects, however old; then incremental |
| Jira comments | **off**. With `post_updates_to_jira` on, an interpreted reply (progress, blocked, finished) is posted to its ticket as a comment, authored by the account that owns the Jira token |
| Per person | one aggregated DM per working day |
| Working hours | 09:00–17:00 Mon–Fri **in the person's timezone** (DST-safe), holidays table |
| Never | outside scope, unmapped people, stale Jira data, known blockers, opted-out/snoozed people |

---

## 🏗️ Architecture

```mermaid
flowchart LR
    B[🖥️ Browser] -- same-origin JSON --> H
    subgraph PG["🐘 PostgreSQL 18 — the AiCeo application"]
      H[omni_httpd<br/>UI + API] --> W[aiceo_web<br/>handlers as aiceo_http]
      C[pg_cron<br/>background workers] --> P[aiceo PL/pgSQL<br/>policy · consumer · executor]
      P <--> Q[(PgQue<br/>aiceo_events)]
      P --> L[(action ledger)]
      P --> X[omni_httpc<br/>allow-listed operations]
    end
    X -- read-only --> J[🟦 Jira Cloud]
    X -- DM + polling --> S[💬 Slack Web API]
    X -- JSON schema --> O[🦙 Ollama / OpenAI-compatible]
```

| Piece | Where | Notes |
|---|---|---|
| 📬 Events | `PgQue` queue `aiceo_events`, consumer `management` | acked only after every event is handled, nacked or quarantined |
| 📒 Side effects | `aiceo.actions` ledger | `pending → claimed → sending → done`, leases, `uncertain` + reconciliation, operator approval |
| ⏰ Scheduling | pg_cron jobs as `aiceo_worker` | top-level `CALL` with `COMMIT` between claim, network call and result |
| 🌐 Outbound | `aiceo_private.http_call` | enumerated operations, server-side URLs, no redirects, TLS with CA bundle, size cap |
| 🧠 Models | `aiceo_private.generate` | Ollama `/api/chat` (`format` = JSON schema, `think:false`) and OpenAI-compatible; SQL re-validates everything |
| 🖥️ UI | `omni_httpd` + `aiceo.assets` | vanilla JS, strict CSP, `textContent` only, HttpOnly session cookie, CSRF + Origin checks |

<details>
<summary>📁 Repository layout</summary>

```text
aiceo.sh                 one-command installer / operator CLI
Dockerfile, compose*.yaml
versions.lock            pinned versions and SHA-256 checksums
vendor/pgque/            PgQue 0.2.2 installer + licenses (verified)
scripts/                 install · upgrade · smoke · fetch-deps · ollama-start
sql/bootstrap.sql        roles, schemas, extensions, migration ledger
sql/migrations/          0001 schema … 0012 Monday shareholder note (immutable once released)
web/                     index.html · style.css · app.js (served from the database)
prompts/                 ceo.txt · manager.txt (the shared executive personality)
tests/                   SQL suites · http.sh · e2e.sh · fixtures (mock Jira/Slack/Ollama in SQL)
```
</details>

---

## 🛡️ Security model

- 👤 **Roles:** `aiceo_owner` (owns objects, NOLOGIN) · `aiceo_worker` (cron jobs) · `aiceo_http` (web
  handlers: may execute only `aiceo_web` helpers — no tables, no secrets, no outbound HTTP, no queue) ·
  `aiceo_admin` (operator API).
- 🔑 **Secrets** live in `aiceo_private.secrets`, never in settings, events, prompts, logs or API responses.
  They are plaintext to database superusers and inside backups — protect the volume and dumps.
- 🧱 **Model output is untrusted:** fixed JSON schemas, SQL re-validation, no links/mentions/markup, one
  controlled regeneration then a visible failure. Recipients, URLs and policy always come from SQL.
- 🚦 **No exactly-once fairy tales:** an ambiguous Slack delivery becomes `uncertain`, is reconciled against
  Slack history by the action id in message metadata, and otherwise waits for an operator — never a blind repost.
- 🌍 **Exposure:** the HTTP listener binds to `127.0.0.1`. Omnigres documents incomplete HTTP-server hardening;
  put a company TLS/access proxy in front for remote access. Public internet exposure is not supported.

---

## 🧪 Test results

Run locally on **5 December 2026**, Ubuntu 26.04 (WSL2, x86_64, 24 cores, 31 GB RAM), PostgreSQL 18.7,
Omnigres 20260212 (omni 0.2.14, omni_httpd 0.4.11, omni_httpc 0.1.11), pg_cron 1.6.8, PgQue 0.2.2,
Ollama 0.40.19 with `qwen3:4b`, each on a **fresh install made by `sudo ./aiceo.sh native`**.

| Suite | What it proves | Result |
|---|---|---|
| 🔐 `01_install_security` | migrations, checksum fail-closed, role boundaries (HTTP role cannot read secrets, call `omni_httpc`, touch the queue or proxy), URL allow-list | ✅ 32/32 |
| 📅 `02_policy` | business days, holidays, working hours per timezone, **DST**, policy validation | ✅ 12/12 |
| 📬 `03_queue_ledger` | rollback before ack → redelivery, replay dedupe, quarantine, nack, leases, kill switch | ✅ 15/15 |
| 🧠 `04_models` | JSON-schema validation, one regeneration, injected recipients/links rejected, provider failures | ✅ 18/18 |
| 🟦 `05_jira` | paging, cursor after full scan, rescan idempotency, real progress vs. edits, 429 backoff, 401 disable, deleted tickets | ✅ 20/20 |
| 💬 `06_management_flow` | full BUG-123 loop, crash between send and commit → reconciled (no repost), lost send → operator approval, pause before side effect, Slack 429 / `ok:false` / `invalid_auth`, ambiguous replies, unverified dependencies, prompt injection | ✅ 43/43 |
| ⏳ `07_review_fixes` | first Jira scan and one-time upgrade backfill import old unresolved tickets (Done and out-of-scope ones stay out), unanswered questions expire after the timeout, limits and cooldown still hold, late replies ignored, failed drafts/posts release their follow-up, uncertain deliveries are never reposted | ✅ |
| 📝 `08_jira_comments` | off by default (no Jira writes), one comment per interpreted reply with SQL-assembled wording, paused → nothing posted, 429 retried, no permission → visible failure, unclear replies never posted | ✅ |
| 🌹 `09_market_commentary` | ticker symbol validated, figures computed exactly from the quote, one note per week, positive-tone prompt with no price predictions, nothing sent anywhere, failed draft keeps the figures, rate limit and unknown symbol handled | ✅ |
| 🌐 `http.sh` | sessions, HttpOnly/SameSite cookie, CSRF + Origin, CSP/nosniff, traversal, size limits, rate limiting, handlers run as `aiceo_http` | ✅ 36/36 |
| 🦙 `e2e.sh` | the whole loop on **real qwen3:4b**, driven only by pg_cron: DM in 8 s, dependency verified, report lists the blocker, dashboard 0.03 s while the model is busy | ✅ 13/13 (139 s) |
| 🔁 operations | PostgreSQL restart (routes + cron resume), Ollama restart offline with cached model, `upgrade.sh` twice, tampered migration refused | ✅ |
| ⬆️ upgrade | `upgrade.sh` from v1.0.0 with existing data: migration 0010 applied, backfill flagged, smoke test green | ✅ |
| 🐳 Docker | `./aiceo.sh up` as a normal user (Docker Engine 29.1, Compose 2.40, same WSL2 host): image build, first-time setup, smoke test, model check, `e2e.sh` against the containers (13/13, 137 s), `down` + `up` keeps data, settings, schedules, token and the cached model | ✅ |

**Total: 197 SQL checks + 36 HTTP checks + 13 end-to-end checks, all passing on the final code.**

Real report narrative from the e2e run (facts were computed by SQL beforehand):

> *Today's engineering progress: 3 tickets in progress, 1 ticket done, 3 open tickets (including 1 blocked). The
> only blocker is BUG-123 dependent on INFRA-456, which is currently in progress. … BUG-123 remains blocked
> until INFRA-456 completes.*

```bash
# reproduce (test database only — loads mock services)
PGPORT=5433 PGDATABASE=aiceo PGUSER=postgres tests/run.sh
AICEO_SETUP_TOKEN_FILE=/var/lib/aiceo/setup_token tests/http.sh
AICEO_SETUP_TOKEN_FILE=/var/lib/aiceo/setup_token tests/e2e.sh      # on another fresh install
```

---

## 🗺️ Roadmap

| Version | Codename | Scope |
|---|---|---|
| v1.0 | 🔁 *Any Updates?* | Jira + Slack, blocker tracking, daily reports |
| **v2.0** | 🌹 *Rose-Tinted Glasses* | Monday note to shareholders, updates written into Jira, old tickets picked up on first sync, unanswered questions expire — **this release** |
| v2.1 | 🔄 *Let's Circle Back* | multi-team dependencies, async stand-ups, GitHub/GitLab |
| v2.2 | 🎯 *Strategic Alignment* | objectives, department reports, CEO roll-up, Teams feasibility |
| v2.3 | 📉 *Buy the Dip* | KPI feeds, board reports, facts vs. spin made explicit |
| v2.4 | 🚀 *Digital Transformation* | SQL skill interface, optional semantic memory (pg_vectorsearch) |
| v3.0 | 🏁 *Management Redundancy* | audited security, validated upgrades, full operations docs |

---

## 🙏 Credits

AiCeo is a thin layer of SQL on top of remarkable open-source work. Thank you to:

| | Project | What it gives AiCeo | License |
|---|---|---|---|
| 🐘 | [**PostgreSQL**](https://www.postgresql.org/) | the database *is* the application server | PostgreSQL |
| 🌐 | [**Omnigres**](https://github.com/omnigres/omnigres) | `omni_httpd` (UI/API) and `omni_httpc` (outbound HTTP) inside Postgres | Apache-2.0 |
| 📬 | [**PgQue**](https://github.com/NikolayS/pgque) by Nikolay Samokhvalov | the event queue, ticker and rotation | Apache-2.0 |
| 🧬 | [**PgQ**](https://github.com/pgq/pgq) by Marko Kreen / Skype | the queue design PgQue derives from | ISC |
| ⏰ | [**pg_cron**](https://github.com/citusdata/pg_cron) by Citus Data | every scheduled management ritual | PostgreSQL |
| 🦙 | [**Ollama**](https://github.com/ollama/ollama) | local inference with structured outputs | MIT |
| 🤖 | [**Qwen3**](https://github.com/QwenLM/Qwen3) by the Qwen team | the default `qwen3:4b` model | see model card |
| 📦 | [**Pigsty**](https://pigsty.io/) | PostgreSQL 18 Omnigres packages | see Pigsty terms |
| 🔐 | [pgcrypto](https://www.postgresql.org/docs/current/pgcrypto.html) | random session tokens | PostgreSQL |
| 💡 | [*Just Use Postgres for Everything*](https://www.amazingcto.com/postgres-for-everything/) | the design inspiration | — |

See [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES) for license details.

---

## 📜 License

AiCeo's own code is released under the [PostgreSQL License](LICENSE) — permissive enough for private forks
and commercial hosting. The full distribution includes third-party components under their own licenses.

<div align="center">

**PostgreSQL decides what needs doing. PgQue delivers the event. pg_cron makes sure management never sleeps.
Omnigres communicates with the outside world. Ollama supplies the corporate vocabulary.**

*Your management hierarchy now fits inside two containers.* 🏢➡️🐘

</div>
