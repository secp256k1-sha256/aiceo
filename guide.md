<div align="center">

# 🔌 Connecting AiCeo to Jira and Slack

**From a fresh install to the first "any updates?" message in about 20 minutes.**

![Jira Cloud](https://img.shields.io/badge/Jira-Cloud-0052CC?style=for-the-badge&logo=jira&logoColor=white)
![Slack](https://img.shields.io/badge/Slack-bot%20app-4A154B?style=for-the-badge&logo=slack&logoColor=white)
![PostgreSQL](https://img.shields.io/badge/configured%20in-SQL-336791?style=for-the-badge&logo=postgresql&logoColor=white)
![Time](https://img.shields.io/badge/time-~20%20min-e11d48?style=for-the-badge)

</div>

---

## 🗺️ The route

| | Step | Where | Time |
|---|---|---|---|
| 🟦 | [1. Prepare Jira](#-1-prepare-jira) | Atlassian website | 5 min |
| 💬 | [2. Create the Slack app](#-2-create-the-slack-app) | Slack website | 5 min |
| 🐘 | [3. Tell AiCeo about both](#-3-tell-aiceo-about-both) | `psql` | 3 min |
| 👥 | [4. Map your people](#-4-map-your-people) | `psql` | 1 min per person |
| ✅ | [5. Check and resume](#-5-check-and-resume) | Dashboard | 1 min |
| 🎬 | [6. Watch it work](#-6-watch-it-work) | Slack | 5 min |

> [!NOTE]
> You need a running AiCeo (`./aiceo.sh up` or `sudo ./aiceo.sh native`) and admin rights on the Jira site
> and the Slack workspace. Free plans of both are enough.

When this guide says **open psql**, use the line for your install:

```bash
docker compose exec db psql -U postgres -d aiceo          # Docker
sudo -u postgres psql -p 5433 -d aiceo                    # native
```

---

## 🟦 1. Prepare Jira

By default AiCeo only **reads** Jira. It can optionally post status comments ([see below](#-optional-let-aiceo-write-updates-into-jira)); it never creates or edits tickets.

1. **Know your site address.** It looks like `https://yourteam.atlassian.net`.
2. **Decide which projects AiCeo may see.** Note their keys, for example `BUG` and `INFRA`.
   Tickets in any other project are never requested.
3. **Create an API token.** Open
   [id.atlassian.com → Security → API tokens](https://id.atlassian.com/manage-profile/security/api-tokens),
   click **Create API token**, name it `aiceo` and copy it.
4. **Note the email** of the account that owns the token.

> [!TIP]
> Use a dedicated service account with read access to the chosen projects. AiCeo sees exactly what that
> account sees.

**You now have:** site address · project keys · account email · API token.

---

## 💬 2. Create the Slack app

AiCeo talks through your own internal Slack app. Nothing is published to the Slack marketplace.

1. Open [api.slack.com/apps](https://api.slack.com/apps) → **Create New App** → **From a manifest**.
2. Pick your workspace, switch to the **YAML** tab and paste:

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

3. Click **Next** → **Create** → **Install to Workspace** → **Allow**.
4. **Let people answer the bot.** In the left menu open **App Home** → **Show Tabs**, turn on
   **Messages Tab** and tick *Allow users to send Slash commands and messages from the messages tab*.
5. **Copy the bot token.** Left menu → **OAuth & Permissions** → **Bot User OAuth Token** (starts with `xoxb-`).

| Scope | Why AiCeo needs it |
|---|---|
| `chat:write` | send the follow-up message |
| `im:write` | open a direct message with one person |
| `im:history` | read that person's reply in the same DM |

> [!NOTE]
> That is the whole list. AiCeo cannot read channels, list users or see anyone else's messages.
> An app-level token (`xapp-…`) is **not** needed: AiCeo polls, it does not use Socket Mode.

**You now have:** bot token.

---

## 🐘 3. Tell AiCeo about both

**Open psql** and paste the block below, replacing the site address and project keys.
Secrets are typed at a prompt, so they never land in your shell history.

```sql
-- 🟦 Jira
SELECT aiceo.configure_integration('jira', 'jira', 'https://yourteam.atlassian.net',
                                   '{"projects":["BUG","INFRA"]}');
\prompt 'Jira account email: ' v
SELECT aiceo.set_secret('jira', 'email', :'v');
\prompt 'Jira API token: ' v
SELECT aiceo.set_secret('jira', 'token', :'v');

-- 💬 Slack
SELECT aiceo.configure_integration('slack', 'slack', 'https://slack.com');
\prompt 'Slack bot token: ' v
SELECT aiceo.set_secret('slack', 'token', :'v');
```

Within five minutes AiCeo runs its first Jira scan. It imports **every unresolved ticket** in those
projects, however old, and keeps them up to date from then on.

```sql
-- 👀 See what arrived
SELECT key, status, left(title, 50) AS title FROM aiceo.tickets ORDER BY key;
```

---

## 👥 4. Map your people

AiCeo never guesses who someone is from a display name. It messages a person only when their Jira
account **and** their Slack account are both mapped by ID.

| ID | Where to find it | Looks like |
|---|---|---|
| 🟦 Jira account ID | Jira → your avatar → **Profile**. It is the last part of the page address | `5b10ac8d82e05b22cc7d4ef5` |
| 💬 Slack member ID | Slack → your picture → **Profile** → **⋮** → **Copy member ID** | `U012AB3CDE4` |

```sql
SELECT aiceo.add_person('Erin Example', 'Europe/Prague', 'Platform') AS p \gset
SELECT aiceo.map_identity(:'p', 'jira',  '<jira account id>');
SELECT aiceo.map_identity(:'p', 'slack', '<slack member id>');
```

The timezone matters: messages are sent only during **that person's** working hours.
Repeat the three lines for each person.

> [!TIP]
> Tickets assigned to someone you have not mapped show up as *unassigned or unmapped* and are simply left alone.

---

## ✅ 5. Check and resume

Outbound messaging is **off** until you switch it on, and it refuses to switch on while anything is broken.

1. Open the dashboard at `http://127.0.0.1:8080/` and sign in with the token from `./aiceo.sh token`.
2. Wait until the **Jira**, **Slack** and **model** chips are green (checks run every five minutes).
3. Press **Resume**.

Prefer SQL?

```sql
SELECT jsonb_pretty(aiceo.readiness());     -- jira_ok, slack_ok, model_ok must be true
SELECT aiceo.resume('your name');           -- {} means it worked; otherwise it lists what is missing
```

---

## 🎬 6. Watch it work

With the default policy AiCeo is patient: a ticket is stale after **5 business days** without a comment or
status change, and stale tickets are looked for once an hour.

<details>
<summary>⏩ <b>Just testing? Make it impatient for a moment</b></summary>

On a test install with freshly created tickets, shorten the wait and speed up the schedule:

```sql
-- keep a copy of the policy
CREATE TEMP TABLE policy_before AS SELECT value FROM aiceo.settings WHERE key = 'policy';

UPDATE aiceo.settings
   SET value = value || '{"inactivity_business_days":1,"working_days":[1,2,3,4,5,6,7],
                          "working_hours_start":"00:00","working_hours_end":"23:59"}'
 WHERE key = 'policy';
SELECT aiceo.schedule_jobs(true);           -- fast schedule: seconds instead of minutes
```

Tickets need to be at least a day old. When you are done, put everything back **in the same session**:

```sql
UPDATE aiceo.settings SET value = (SELECT value FROM policy_before) WHERE key = 'policy';
SELECT aiceo.schedule_jobs(false);
```
</details>

### What happens next

```mermaid
flowchart LR
    A[🟦 Stale ticket<br/>in Jira] --> B[🧠 Model drafts<br/>the question]
    B --> C[💬 One DM<br/>per person per day]
    C --> D[🙋 Person replies<br/>in the DM]
    D --> E[🧠 Reply classified]
    E --> F[🔗 Blocker recorded,<br/>nagging stops]
    F --> G[📊 Daily report]
```

1. **You get a DM** from the AiCeo app listing your stale tickets, for example:

   > **AiCeo follow-up**
   > Hi Erin, could you share a quick status update on BUG-1, INFRA-1, and INFRA-3? Specifically, is
   > anything blocking progress? Please reply here and name the ticket. Thanks!
   > - BUG-1: Oracle to PostgreSQL migration: NUMBER columns lose scale in the ora2pg export
   > - INFRA-1: Provision the PostgreSQL 18 cluster for the MongoDB to FerretDB migration rehearsal
   > - INFRA-3: Sharding strategy for the multi-tenant events table

2. **Just reply in the DM**, like you would to a person. Name the ticket, and the one you are
   waiting on if you are blocked:

   > BUG-1 is waiting for INFRA-1, I can't re-run the export until the rehearsal cluster exists.

3. **AiCeo reads the reply** within a couple of minutes, records `BUG-1 → INFRA-1` as a blocker once it has
   confirmed that `INFRA-1` really exists, and stops asking about `BUG-1` until the blocker is done.
4. **The daily report** lists the blocker with its real Jira status.

```sql
-- 🔎 Follow along
SELECT t.key, f.state, f.classification, f.summary
  FROM aiceo.followups f JOIN aiceo.tickets t ON t.id = f.ticket_id ORDER BY f.created_at;

SELECT s.key AS blocked, t.key AS waiting_on, d.origin
  FROM aiceo.dependencies d
  JOIN aiceo.tickets s ON s.id = d.source_ticket_id
  JOIN aiceo.tickets t ON t.id = d.target_ticket_id;
```

---

## 📝 Optional: let AiCeo write updates into Jira

When someone answers on Slack, AiCeo can leave the answer on the ticket, so the update is where the
team looks for it:

> **AiCeo update**
> Erin replied on Slack: Work is waiting for the test database from INFRA-456.
> Reported status: blocked, waiting on INFRA-456.

```sql
SELECT aiceo.update_policy('{"post_updates_to_jira": true}');    -- '{}' means it worked
```

| Good to know | |
|---|---|
| 🪪 Whose name is on the comment | the account that owns the Jira API token. Give AiCeo **its own Jira account** (invite a user named *AiCeo*, create the token as that user) to see its name instead of yours |
| 🔓 Permission | that account needs *Add comments* in the chosen projects; a read-only account makes the comment fail visibly, reading keeps working |
| 🧹 What is posted | only replies understood as progress, blocked or finished. Unclear replies are never posted |
| ⏱️ Staleness | the comment counts as activity, so an answered ticket is not chased again straight away |
| ⏸️ Pause | stops Jira comments together with Slack messages |

---

## 🧰 When something is not happening

Ask AiCeo why. This lists, per ticket, every reason it is **not** being followed up; an empty value means it is eligible.

```sql
SELECT t.key, array_to_string(aiceo.followup_blockers(t.id), ', ') AS not_asked_because
  FROM aiceo.tickets t ORDER BY t.key;
```

| It says | Meaning | What to do |
|---|---|---|
| `unassigned_or_unmapped` | nobody mapped to the ticket's assignee | [map the person](#-4-map-your-people) |
| `no_verified_slack_identity` | Jira is mapped, Slack is not | add the Slack member ID |
| `recent_progress` | commented on or moved recently | nothing, it is not stale yet |
| `not_in_progress` | backlog or done | nothing, only in-progress work is chased |
| `blocked_by_known_dependency` | already known to be waiting on another ticket | nothing, that is the point |
| `outside_working_hours` | evening, weekend or holiday for that person | wait for their morning |
| `followup_open` | already asked, waiting for the answer | reply to the DM; it expires after 48 h |
| `cooldown` · `weekly_limit` | asked recently | at most 2 per ticket per week, 48 h apart |
| `jira_sync_stale` | Jira has not answered lately | check the Jira chip on the dashboard |

| Symptom | Likely cause |
|---|---|
| 🔴 Jira chip red, `auth_failed` | wrong email or token, or the account cannot see the projects |
| 🔴 Slack chip red, `invalid_auth` | token copied incompletely, or the app was reinstalled (new token) |
| 💬 "Sending messages to this app has been turned off" | step 2.4 was skipped: enable the **Messages Tab** |
| 🤷 Reply ignored | it did not name a ticket while several questions were open, or it came after the question expired |
| ⏸️ Nothing is sent at all | outbound is off or paused: press **Resume** |

```sql
-- Anything AiCeo wants a human to know
SELECT created_at::timestamp(0), event_type, left(detail::text, 120)
  FROM aiceo.audit WHERE severity = 'alert' ORDER BY created_at DESC LIMIT 10;
```

---

## 🔐 Good housekeeping

- 🔑 Tokens are stored in the database only, never in settings, logs, prompts or API answers.
  Database backups contain them: keep dumps protected.
- ♻️ To rotate a token, create a new one and run the matching `aiceo.set_secret(...)` line again.
- 🧹 Finished testing? Revoke the Jira API token on the Atlassian page and regenerate the Slack bot token
  under **OAuth & Permissions**.
- ⏸️ **Pause** on the dashboard stops all outbound messages immediately.

<div align="center">

**That's it. Management has been automated. 🎉**

</div>
