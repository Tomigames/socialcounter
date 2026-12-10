# FIRST Robotics follower counter

Tracks Instagram follower counts for [@first.texas](https://www.instagram.com/first.texas/)
and [@firstroboticscalifornia](https://www.instagram.com/firstroboticscalifornia/) against
their starting points, via the brightdata Instagram profiles dataset.

Live at **https://socialcounter.ariasi.org**

| Account | Started at |
| --- | --- |
| FIRST Texas | 6,168 |
| FIRST Robotics California | 6,706 |

---

## Running it on your own machine

Put your brightdata key on the first blank line of `api-key.txt`, then:

```powershell
.\Update-Counts.ps1
```

| Flag | What it does |
| --- | --- |
| *(none)* | Pulls both accounts, logs to `history.csv`, writes `counter.html`, opens it |
| `-NoOpen` | Same, without opening the browser |
| `-PageOnly` | Rebuilds the page from `history.csv`. No API call, no credits, logs nothing |
| `-OutFile x.html` | Writes to a different filename. CI uses `index.html` |
| `-MockTest` | Fake numbers, for checking the layout renders |

`api-key.txt` is gitignored and must stay that way. In CI the key comes from
the `BD_TOKEN` secret instead.

---

## First-time deploy

### 1. Create the repo

Free GitHub Pages needs a **public** repo. That's fine here — both Instagram
accounts are public and `history.csv` is just follower numbers — but it does
mean anyone can read the repo and the page.

```powershell
git init
git add .
git commit -m "Follower counter"
git branch -M main
git remote add origin https://github.com/Tomigames/socialcounter.git
git push -u origin main
```

Before that first push, run `git status` and confirm **`api-key.txt` is not
listed**. If it is, stop — `.gitignore` is missing or wrong.

### 2. Add the brightdata key as a secret

Repo → **Settings** → **Secrets and variables** → **Actions** → **New repository secret**

| Field | Value |
| --- | --- |
| Name | `BD_TOKEN` |
| Secret | your brightdata API key |

The name must match exactly; the workflow fails with a clear message if it's missing.

### 3. Turn on Pages

Repo → **Settings** → **Pages**

- **Source:** Deploy from a branch
- **Branch:** `main`, folder `/ (root)`

The `CNAME` file in this repo sets the custom domain automatically. Once DNS
resolves, tick **Enforce HTTPS** on the same page.

### 4. Point the domain at GitHub (Namecheap)

Namecheap → **Domain List** → `ariasi.org` → **Manage** → **Advanced DNS** →
**Add New Record**

| Type | Host | Value | TTL |
| --- | --- | --- | --- |
| CNAME Record | `socialcounter` | `tomigames.github.io` | Automatic |

Only the subdomain is involved, so nothing about `ariasi.org` itself changes.

Propagation is usually minutes but can take up to an hour. GitHub then issues a
Let's Encrypt certificate on its own, which can take another 15 minutes or so —
until it does, the page may warn about the certificate. That's expected, not broken.

### 5. Run it once by hand

Repo → **Actions** → **Update follower counts** → **Run workflow**

That's also your refresh button from here on. The run posts the latest rows of
`history.csv` to its own summary page, so you can see what it fetched.

---

## How refreshing works

Three things start a run, and they don't all behave the same:

| Trigger | What it does | Credits |
| --- | --- | --- |
| **Push to `main`** | Rebuilds `index.html` from the existing `history.csv`, so a layout or script change republishes itself | none |
| **Every 3 hours** | Live pull of both accounts, appended to `history.csv` | 2 records |
| **Run workflow** button | Live pull, on demand | 2 records |

A push rebuilds rather than re-pulls because pushing is normally a code change,
not a request for fresh numbers. The one exception is the very first push, when
there is no `history.csv` yet — that does a live pull so the page isn't empty.

Every run commits `index.html` and `history.csv` back if anything changed, and
Pages redeploys from that commit.

### Why the push trigger doesn't loop

The job commits to the repo, and the repo's pushes trigger the job, which looks
like a cycle. Two things stop it. GitHub never triggers a workflow from a push
made with `GITHUB_TOKEN`, which is what the commit step uses. And `paths-ignore`
excludes the generated files, so even a hand-edited commit to `index.html` or
`history.csv` starts nothing.

### No button on the page itself

Triggering a workflow needs a GitHub token, and a token in a public web page is
a token anyone can use. The Actions "Run workflow" button is the manual path.

### Things that will eventually surprise you

- **Scheduled runs are best-effort.** GitHub delays or drops cron jobs under
  load, especially on the free tier. A run being 20 minutes late is normal.
- **Cron stops after 60 days of repo inactivity.** GitHub disables scheduled
  workflows on repos with no recent human commits. Bot commits may not count.
  If the numbers go stale for days, check whether Actions has been disabled.
- **Credits.** Every 3 hours is 8 runs a day, 2 records each, so about 480
  records a month against the 5,000 free. Changing the cron to hourly would be
  roughly 1,440 — still inside the allowance, but less headroom.
- **This is a scraper.** brightdata reads Instagram's internal endpoints, so a
  run can fail through nobody's fault. When that happens the page keeps the last
  good number and labels it stale in amber rather than showing a zero, and
  nothing is written to `history.csv`.
