# Clone a live WordPress site to your computer

One command makes a working local copy of a live site. Run updates on the copy, see what breaks, and the real site is never touched.

**Status: first draft.** Tested against a practice site, not yet against a real client site.

## Start here: the map

`clone-flow.canvas` is a map of the whole script: every step, every option and what happens when something goes wrong. Read it first to see how everything fits together.

1. Install [Obsidian](https://obsidian.md) (free).
2. Choose **Open folder as vault** and pick this folder.
3. Open `clone-flow.canvas`.

Each numbered box on the map matches a `STEP N` banner in `clone.sh`.

## Setup (once per computer)

You need **Git for Windows** (git, ssh, tar and curl) and **Docker Desktop**. This PowerShell line installs whichever one is missing:

```powershell
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { winget install -e --id Git.Git }; if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { winget install -e --id Docker.DockerDesktop }
```

Then:

1. Restart the computer if Docker asks you to.
2. Open Docker Desktop once and wait until it says it's running. It must be running whenever you use the script.
3. Open a new PowerShell window and download this repo:

   ```powershell
   git clone https://github.com/Chit-Thway/clone-script
   cd clone-script
   ```

On a Mac, install Docker Desktop from docker.com. Git, ssh, tar and curl are already there.

## You need from the hosting

- SSH access to the live server, and the server must run bash. FTP-only or cPanel-only hosting won't work.
- `mysql` and `mysqldump` (or the MariaDB versions) on the server
- WP-CLI on the server, but only if you leave the `DB_` settings empty

## Clone a site

Each website gets its own settings file in `sites/`, and the file's name is the name you use in the command (`sites/acme-shop.env` → `.\clone acme-shop`). If you already have the site's `.env` file, skip to step 3.

1. Make a settings file for the site by copying the template (replace `acme-shop` with a short name for the site):

   ```powershell
   Copy-Item sites\example.env sites\acme-shop.env
   ```

2. Open the copied file and fill in the 5 required settings: `LIVE_URL`, `SSH_HOST`, `SSH_USER`, `REMOTE_PATH` and `LOCAL_PORT`. Each setting is explained in the file. Save it.

   ```powershell
   notepad sites\acme-shop.env
   ```

3. Run it:

   ```powershell
   .\clone acme-shop
   ```

The copy opens at `http://localhost:<LOCAL_PORT>`. Log in at `/wp-admin` as `localadmin`, with the password the script prints (also in `clones/<site>/login.txt`).

On Mac or Linux, use `./clone.sh` instead of `.\clone`. If `clone.sh` won't run, run `chmod +x clone.sh` once.

| Command | What it does |
|---|---|
| `.\clone <site>` | Makes the copy, or starts it again if you already have one |
| `.\clone <site> --fresh` | Downloads a new copy. The old one stays until the new one works |
| `.\clone <site> --update` | Updates WordPress and all plugins, on the copy only |
| `.\clone <site> --restore` | Undoes the last `--update` |
| `.\clone <site> --restore-original` | Undoes every `--update` since the first one |
| `.\clone <site> --stop` | Stops it and keeps everything |
| `.\clone <site> --delete` | Removes the copy and its database |

Two things that `--update` handles and are easy to miss by hand:

- **WordPress has to be updated before the plugins.** New plugin versions can refuse to install on an old WordPress.
- **WP-CLI skips plugins when the site is in a Git folder**, unless you add `--include-vcs`.

## What the script does

1. **Reads the settings** in `sites/<site>.env`.
2. **Downloads the database** over SSH.
3. **Downloads the code** over SSH, except the uploads folder, because images can be many gigabytes.
4. **Puts the Git version on top**, if `GIT_REMOTE` is set. The whole site or only the theme can be in Git. If live and Git differ, the differences are listed in `clones/<site>/live-vs-git.txt`.
5. **Writes local settings**, including the `.htaccess` rule that fetches missing images from the live site.
6. **Switches off live-only plugins** such as Wordfence, LiteSpeed Cache, InfiniteWP and Turnstile, which can break a local copy or lock you out.
7. **Starts the site in Docker and loads the database.**
8. **Changes the live address to the local one** throughout the database, then checks that the home page loads.
9. **Runs the smoke test, if you turned it on.** With `SMOKE_TEST=yes` in the site's `.env`, it opens the copy in a real browser and checks the home page, login and dashboard. The first run on a computer downloads about 330 MB, once.

## Safety

- The script only reads from the live site. It never uploads, and never pushes to Git.
- `git push` is blocked inside a copy, because a push can deploy straight to the live site. To push from a copy anyway, use `git push --no-verify`.
- The copy doesn't send WordPress emails or run scheduled tasks. A plugin that talks directly to an outside service (payments, CRM, some mailers) can still reach it, so don't place test orders on a copy until you've checked its keys.
- The copy contains the client's real data. Run `--delete` when you're finished.
- `sites/*.env` can hold passwords. Git ignores those files, except `example.env`. Never commit, email or paste them.

## Limitations

- WordPress multisite isn't supported (the script stops and says so).
- Sites in a subfolder, like `client.com/shop`, aren't supported.
- If one database holds several sites, set `TABLE_PREFIX`.
- Uploads aren't downloaded. Images load from the live site instead.
- With `GIT_REMOTE` set, the live files go in first and Git's files are written over them. So the copy can match neither live nor Git exactly: files deleted in Git, or added only on live, stay in the copy. The database always comes from live.
- `--fresh` can't see content edited in wp-admin, because that lives in the database.
- `--update` doesn't update themes.
- Not handled yet: images kept on Amazon S3, unusual folder layouts such as Bedrock, custom settings in the live `wp-config.php`, and sending tested updates back to the live site.
