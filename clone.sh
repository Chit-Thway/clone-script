#!/usr/bin/env bash
# Makes a local copy of a live WordPress site. It only ever READS from the live site.
#
#   ./clone.sh mysite                     make the copy (or start it again if it exists)
#   ./clone.sh mysite --fresh             download a new copy; the old one stays until the new one works
#   ./clone.sh mysite --fresh --discard   the same, even if the old copy has local work that would be lost
#   ./clone.sh mysite --update            update WordPress and the plugins ON THE COPY, one at a time
#   ./clone.sh mysite --restore           undo the last --update
#   ./clone.sh mysite --restore-original  undo every --update since the first one
#   ./clone.sh mysite --stop              stop it, keep everything
#   ./clone.sh mysite --delete            remove the copy completely
#
# "mysite" means: read the settings in sites/mysite.env
# From cmd or PowerShell, use clone.cmd instead:  .\clone mysite --update
#
# The copy has no internet access, so it can't email, charge or sync with real
# customers or services. Only --update gets internet, to download the updates.
#
# What happens, in order (search for "STEP 6" etc. to jump to a step):
#    1. Read the command
#    2. Read the site's .env file
#    3. Check the required software
#    4. Stop / delete / update / restore / restart   (these finish here)
#         --restore: back to before the last update.  --restore-original: before the first one
#         --update: U1 snapshot > U2 update WordPress > U3 each plugin: update + check (put back if it breaks) > U4 report
#    5. Connect through SSH
#    6. Download the database             (only this site's tables)
#    7. Download the website files
#    8. Put the Git version on top        (only if GIT_REMOTE is set; live edits kept in a branch;
#                                         git push from the copy is blocked)
#    9. Set the old copy aside            (it comes back if steps 10-14 fail)
#   10. Write the local safety and image rules
#   11. Start Docker
#   12. Import the database
#   13. Configure WordPress and replace the URLs
#   14. Check the home page, run the smoke test (if SMOKE_TEST=yes), report   (old copy deleted only now)
#
# How the comments are laid out (the map is clone-flow.canvas):
#   #### STEP N ####      a numbered box on the map
#   #### MAIN: ... ####   a part of a step:
#                           MAIN    = the real work
#                           CHECK   = stops with an error if something is wrong
#                           TIDY    = small clean-ups the main work needs
#                           HELPERS = functions used further down
#   # --- ...             a smaller part inside
#   # map: "..."          the map box for this code. Search for a box's title to find it.

################################################################################
#  SETUP - shell options and message helpers
################################################################################
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$PWD
export MSYS_NO_PATHCONV=1   # stops Git Bash on Windows rewriting /var/www/... paths
exec 3>&2   # the real error output: finish_up (step 4) writes here, even mid-redirect

say()  { printf '\n==> [%ss] %s\n' "$SECONDS" "$*"; }   # progress message
die()  { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }   # error message, then quit


################################################################################
#  STEP 1 - Read the command   (./clone.sh <site> [option])
################################################################################

######################## MAIN: Read the site and option ########################

SITE=${1:-}; ACTION=${2:-}; DISCARD=

###################### CHECK: Valid site name and options ######################

[[ $SITE =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "Usage: ./clone.sh <site> [--fresh [--discard]|--update|--restore|--restore-original|--stop|--delete]   (lowercase letters, numbers, dashes)"
case $ACTION in ''|--fresh|--update|--restore|--restore-original|--stop|--delete) ;; *) die "Unknown option: $ACTION" ;; esac
case ${3:-} in
  '') ;;
  --discard) [ "$ACTION" = --fresh ] || die "--discard only goes with --fresh"; DISCARD=yes ;;
  *) die "Unknown option: $3" ;;
esac
[ $# -le 3 ] || die "Too many options"


################################################################################
#  STEP 2 - Read the site's .env file   (sites/<site>.env)
################################################################################

####################### MAIN: Find the file and read it ########################

# Read as plain text (never run), so odd characters in passwords are safe.
ENV_FILE=sites/$SITE.env
[ -f "$ENV_FILE" ] || die "No $ENV_FILE. Copy sites/example.env to that name and fill it in."

# --- Defaults, used when the .env leaves a setting out
LIVE_URL= SSH_HOST= SSH_USER= SSH_PORT=22 SSH_KEY= REMOTE_PATH= GIT_REMOTE= GIT_BRANCH=deploy-production GIT_PATH=.
LOCAL_PORT= PHP_VERSION=8.3 DB_HOST= DB_NAME= DB_USER= DB_PASSWORD= TABLE_PREFIX= SMOKE_TEST=no
LIVE_ONLY_PLUGINS='wordfence litespeed-cache iwp-client simple-cloudflare-turnstile'

# --- Read each KEY=value line, keep only known settings
while IFS= read -r line || [ -n "$line" ]; do
  # --- TIDY: clean the line and split it into key and value
  #     (Windows line ending, blank lines, comments, "quotes" around the value)
  line=${line%$'\r'}
  [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
  [[ $line == *=* ]] || die "Can't read this line in $ENV_FILE: ${line%%[[:space:]]*}..."
  key=${line%%=*}; val=${line#*=}
  if [[ $val =~ ^\"(.*)\"$ || $val =~ ^\'(.*)\'$ ]]; then val=${BASH_REMATCH[1]}; fi
  # --- Store it (an unknown key stops with an error)
  case $key in
    LIVE_URL|SSH_HOST|SSH_USER|SSH_PORT|SSH_KEY|REMOTE_PATH|GIT_REMOTE|GIT_BRANCH|GIT_PATH|LOCAL_PORT|PHP_VERSION|DB_HOST|DB_NAME|DB_USER|DB_PASSWORD|TABLE_PREFIX|LIVE_ONLY_PLUGINS|SMOKE_TEST)
      printf -v "$key" '%s' "$val" ;;
    *) die "Unknown setting '$key' in $ENV_FILE" ;;
  esac
done < "$ENV_FILE"

##################### CHECK: Settings filled in and valid ######################

for key in LIVE_URL SSH_HOST SSH_USER REMOTE_PATH LOCAL_PORT; do
  [ -n "${!key}" ] || die "$key is empty in $ENV_FILE"
done
# --- TIDY: drop a trailing / from LIVE_URL
LIVE_URL=${LIVE_URL%/}
# --- Each setting has the right format
[[ $LIVE_URL =~ ^https?://[A-Za-z0-9.:-]+$ ]] || die "LIVE_URL should look like https://www.client.com, with nothing after the domain (sites in a subfolder, like client.com/shop, aren't supported)"
[[ $LOCAL_PORT =~ ^[0-9]+$ ]] || die "LOCAL_PORT must be a number"
[[ /$GIT_PATH/ != */../* && $GIT_PATH != /* ]] || die "GIT_PATH must be a folder inside the site"
[[ $LIVE_ONLY_PLUGINS =~ ^[A-Za-z0-9_\ -]*$ ]] || die "LIVE_ONLY_PLUGINS should be folder names separated by spaces"
[[ $SMOKE_TEST =~ ^(yes|no)$ ]] || die "SMOKE_TEST should be yes or no"

##################### MAIN: Work out addresses and folders #####################

LOCAL_URL=http://localhost:$LOCAL_PORT
[ "$LIVE_URL" != "$LOCAL_URL" ] || die "LIVE_URL and the local address are the same. Change LOCAL_PORT."
LIVE_HOST=${LIVE_URL#*://}; LIVE_HOST=${LIVE_HOST#www.}   # client.com
DIR=$ROOT/clones/$SITE              # the copy
STAGE=$ROOT/clones/$SITE.download   # new downloads wait here until they are complete
OLD=$ROOT/clones/$SITE.old          # during --fresh, the old copy waits here (step 9)
LIVE_CHANGES=0                      # files edited directly on live (counted in step 8)
export PHP_VERSION LOCAL_PORT

# --- Docker project name of a copy (saved in .project; older copies use the default)
#     --fresh switches between two names, so the old and new copy never share a database.
project_of() { cat "$1/.project" 2>/dev/null || echo "wpclone-$SITE"; }
PROJECT=$(project_of "$DIR")


################################################################################
#  STEP 3 - Check the required software
################################################################################
command -v docker >/dev/null || die "Docker is not installed. Install Docker Desktop (https://www.docker.com/products/docker-desktop/), start it, then try again."
for tool in git ssh tar curl; do
  command -v $tool >/dev/null || die "$tool is missing. On Windows it comes with Git for Windows (https://git-scm.com/download/win): run this in Git Bash, or use clone.cmd."
done
docker info >/dev/null 2>&1 || die "Docker isn't running. Open Docker Desktop, wait for it to start, then try again."


################################################################################
#  STEP 4 - Stop / delete / update / restore / restart
#           Each of these finishes here. Only a new copy carries on to step 5.
#           map: "4. What was asked?" and the boxes to its right
################################################################################

######################### HELPERS: Used by later steps #########################

# --- Docker for this copy
dc() { (cd "$DIR" && docker compose -p "$PROJECT" "$@"); }   # docker compose for this copy
# Removes the copy, its database and any leftover one-off containers (they keep the folder busy)
remove_copy() {
  docker rm -f $(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT") >/dev/null 2>&1 || true
  [ ! -f "$DIR/docker-compose.yml" ] || dc down -v --remove-orphans; rm -rf "$DIR"
}
# Removes the old copy that --fresh set aside in clones/<site>.old
remove_old() {
  (cd "$OLD" && docker compose -p "$(project_of "$OLD")" down -v --remove-orphans) >/dev/null 2>&1 || true
  rm -rf "$OLD"
}

# --- Block "git push" from a copy (also step 8)
#     template/pre-push explains why when someone tries.
#     $1 = the copy's site folder. Does nothing if the copy has no Git.
block_push() {
  [ -d "$1/$GIT_PATH/.git" ] || return 0
  mkdir -p "$1/$GIT_PATH/.git/hooks"
  cp template/pre-push "$1/$GIT_PATH/.git/hooks/pre-push"
  chmod +x "$1/$GIT_PATH/.git/hooks/pre-push"   # Mac and Linux ignore it otherwise
}

# --- Start the copy (also step 11)
#     Copies in the latest Docker setup first, so older copies get the same protections.
start_copy() {
  cp template/docker-compose.yml template/gate.conf template/smoke-test.py "$DIR/"
  block_push "$DIR/site"
  dc up -d --wait --quiet-pull --remove-orphans gate
}

# --- Smoke test in a real browser (also step 14 and --update)
#     Off unless the .env has SMOKE_TEST=yes.
#     Runs template/smoke-test.py. One line per check. Screenshots: clones/<site>/checks
#     Returns 0 = all fine, 1 = the site has problems, 2 = the test is off or couldn't run.
smoke_test() {
  local image pass=localadmin rc=0
  if [ "$SMOKE_TEST" != yes ]; then
    echo "      SKIP  The smoke test is off. To turn it on, add SMOKE_TEST=yes to $ENV_FILE"
    return 2
  fi
  image=$(sed -n 's/^ *image: *\(wpclone-smoke[^ ]*\).*/\1/p' "$DIR/docker-compose.yml")
  docker image inspect "$image" >/dev/null 2>&1 \
    || echo "    First smoke test on this computer: setting up the test browser (about 330 MB to download, once)."
  [ ! -f "$DIR/login.txt" ] || pass=$(sed 's/.*\/ //' "$DIR/login.txt")
  mkdir -p "$DIR/checks"
  dc run --rm -T --quiet-pull -e SITE_URL="$LOCAL_URL" -e WP_USER=localadmin -e WP_PASSWORD="$pass" \
    smoke python3 /smoke-test.py </dev/null || rc=$?
  case $rc in
    0)  return 0 ;;
    10) return 1 ;;   # smoke-test.py exits with 10 when a check failed
    *)  echo "      WARN  The smoke test couldn't run (message above), so it was skipped."; return 2 ;;
  esac
}

# --- Home page check (also step 14 and --update)
#     Loads the home page, following redirects. Fine = status 200 and still on the local site.
#     Sets HOME_CODE, HOME_URL (where it ended up) and HOME_PAGE (the HTML).
check_home() {
  local out last
  out=$(curl -sL --max-redirs 5 --max-time 60 -w '\n%{http_code} %{url_effective}' "$LOCAL_URL/" || true)
  last=${out##*$'\n'}; HOME_PAGE=${out%$'\n'*}
  HOME_CODE=${last%% *}; HOME_URL=${last#* }
  [ "$HOME_CODE" = 200 ] && [[ $HOME_URL == "$LOCAL_URL" || $HOME_URL == "$LOCAL_URL"/* ]]
}
# Says in words why check_home failed
home_problem() {
  if [ -z "$HOME_CODE" ] || [ "$HOME_CODE" = 000 ]; then echo "the site didn't answer"
  elif [[ $HOME_URL == http*://"$LIVE_HOST"* || $HOME_URL == http*://www."$LIVE_HOST"* ]]; then echo "it redirects to the LIVE site ($HOME_URL)"
  elif [[ $HOME_URL == https://localhost* ]]; then echo "it redirects to $HOME_URL (https), probably because of an SSL plugin"
  else echo "it returned '$HOME_CODE' at $HOME_URL"; fi
}

######################## MAIN: Finish a cut-off --fresh ########################

# Not on the map. A --fresh that was cut off (window closed, PC restarted)
# left the old copy in clones/<site>.old: finish the clean-up, or put it back.
rm -rf "$STAGE"   # downloads left by a run that was cut off: they hold customer data

if [ -d "$OLD" ]; then
  if [ -f "$DIR/.complete" ]; then
    say "Finishing the clean-up of an earlier --fresh"
    remove_old
  else
    say "An earlier --fresh was cut off, so I'm putting the old copy back first"
    remove_copy || die "Couldn't remove the unfinished copy in clones/$SITE. Close any editor or window that has it open, then try again."
    mv "$OLD" "$DIR" || die "Couldn't move clones/$SITE.old back to clones/$SITE. Close any editor or window that has it open, then try again."
    PROJECT=$(project_of "$DIR")
  fi
fi

########################## MAIN: --stop and --delete ###########################

# map: "--stop", "--delete"
if [ "$ACTION" = --stop ];   then [ -d "$DIR" ] || die "There is no copy of $SITE"; dc stop; exit; fi
if [ "$ACTION" = --delete ]; then remove_copy; rm -rf "$STAGE"; say "Deleted the local copy of $SITE"; exit; fi

############################## HELPERS: Snapshots ##############################

# Used by --update and --restore.
#   snapshot/last      before the most recent update   (--restore)
#   snapshot/original  before the first update         (--restore-original)
save_snapshot() {
  rm -rf "$1"; mkdir -p "$1"
  dc exec -T db mariadb-dump -uwordpress -pwordpress --max-allowed-packet=512M --single-transaction --databases wordpress --add-drop-database \
    > "$1/database.sql" || die "Couldn't save the database snapshot (message above)."
  # tar exit code 1 only means a file changed while it was read: fine
  tar -czf "$1/files.tgz" -C "$DIR/site" . || [ $? = 1 ] || die "Couldn't save the files snapshot."
}
restore_snapshot() {
  [ -f "$1/database.sql" ] && [ -f "$1/files.tgz" ] \
    || die "There is no snapshot to go back to. One is saved at the start of every --update."
  dc stop gate web
  rm -rf "$DIR/site"; mkdir "$DIR/site"
  tar -xzf "$1/files.tgz" -C "$DIR/site"
  start_copy || die "Couldn't start. Is another program using port $LOCAL_PORT?"
  dc exec -T db mariadb -uwordpress -pwordpress --max-allowed-packet=512M < "$1/database.sql" || die "Putting back the database failed (message above)."
}

################################ MAIN: --update ################################

# map: "--update", and the note "What --update does"
# Snapshot, then update WordPress and each plugin, checking the home page after each.
if [ "$ACTION" = --update ]; then
  [ -f "$DIR/.complete" ] || die "There is no finished copy of $SITE. Run ./clone.sh $SITE first."
  start_copy || die "Couldn't start. Is another program using port $LOCAL_PORT?"
  # --- Report and log files
  #     The report: one line per update, plus what to do on live.
  #     The log: everything WP-CLI printed, and the PHP error behind each break.
  REPORT=$DIR/update-report.txt     # this run's report (replaced each time)
  HISTORY=$DIR/update-history.txt   # every run's report, oldest first
  LOG=$DIR/update-log.txt           # this run's full log (replaced each time)
  printf 'Update of %s, %s\n\n' "$SITE" "$(date '+%Y-%m-%d %H:%M')" | tee "$LOG" > "$REPORT"
  report()  { printf '  %-12s %-30s %s\n' "$@" | tee -a "$REPORT"; }   # status, name, details
  section() { printf '\n===== %s =====\n' "$1" >> "$LOG"; }            # a heading in the log to search for
  # map: "Stop" (in the update lane)
  stop_update() {
    printf '\nSTOPPED: %s\nWhat went wrong: clones/%s/update-log.txt\n' "$1" "$SITE" >> "$REPORT"
    die "$1
         What went wrong: clones/$SITE/update-log.txt"
  }
  UPDATER=wpclone-$SITE-updater
  # However the update ends, remove the update container and add this run to the history
  finish_update() {
    docker rm -f "$UPDATER" >/dev/null 2>&1
    { cat "$REPORT"; echo; echo "------------------------------------------------------------"; } >> "$HISTORY"
  }
  trap finish_update EXIT

  # --- Catch the real PHP error
  #     PHP errors go to the web container's error output.
  #     mark_errors notes how much is there now; log_errors copies anything newer into the log.
  WEB=${PROJECT}-web-1
  mark_errors() { ERR_MARK=$(docker logs "$WEB" 2>&1 >/dev/null | wc -l); }
  log_errors() {
    local found
    found=$(docker logs "$WEB" 2>&1 >/dev/null | tail -n +$((ERR_MARK + 1)) | awk '{ gsub(/\\n/, "\n") } 1' | head -200)
    { echo "--- Errors the site logged:"
      echo "${found:-(none: no PHP error was logged, so open the page and look: $LOCAL_URL)}"; } >> "$LOG"
  }
  # --- Smoke test, shown and kept in the log (plus PHP errors if it failed)
  #     Returns like smoke_test: 0 = fine, 1 = problems, 2 = couldn't run.
  SMOKE_SKIPPED=
  smoke_logged() {
    local rc=0
    section "Smoke test $1"; mark_errors
    { smoke_test 2>&1 | tee -a "$LOG"; } || rc=$?
    [ "$rc" != 1 ] || log_errors
    [ "$rc" != 2 ] || SMOKE_SKIPPED=yes
    return $rc
  }

############################## MAIN: U1 Snapshot ###############################

  # map: "U1 Snapshot"
  # "last" every time, so --restore can undo this update.
  # "original" the first time, so --restore-original can undo them all.
  say "U1 Saving a snapshot first (undo this update with: ./clone.sh $SITE --restore)"
  save_snapshot "$DIR/snapshot/last"
  if [ ! -d "$DIR/snapshot/original" ]; then
    cp -r "$DIR/snapshot/last" "$DIR/snapshot/original"
    echo "    First update on this copy, so this is also kept as the original (--restore-original)."
  fi

####################### MAIN: Start the update container #######################

  # One container with internet does all the updating, so it only has to start once.
  # It idles until we're done; finish_update removes it even if something fails.
  docker rm -f "$UPDATER" >/dev/null 2>&1 || true
  dc run -d --rm --name "$UPDATER" cli-online tail -f /dev/null >/dev/null || stop_update "Couldn't start the update container."
  wp_online() { docker exec "$UPDATER" wp "$@"; }
  passed=(); broke=(); not_updated=()   # for the "what to do on live" part of the report

############################## MAIN: U2 WordPress ##############################

  # map: "U2 WordPress"
  # If this breaks the site, stop: nothing else can be tested on a broken core.
  say "U2 Updating WordPress itself"
  section "WordPress"
  # --- Update it
  before=$(wp_online core version 2>>"$LOG")
  mark_errors
  { wp_online core update && wp_online core update-db; } >>"$LOG" 2>&1 \
    || stop_update "The WordPress update hit a problem. Undo with: ./clone.sh $SITE --restore"
  after=$(wp_online core version 2>>"$LOG")
  # --- Check the home page, then the smoke test
  if ! check_home; then
    log_errors
    stop_update "After the WordPress update ($before -> $after), $(home_problem). Undo with: ./clone.sh $SITE --restore"
  fi
  if [ "$before" = "$after" ]; then report "UP TO DATE" WordPress "$after"
  else report UPDATED WordPress "$before -> $after"; passed+=("WordPress $before -> $after"); fi
  echo "    Smoke test after the WordPress update:"
  smoke_logged "after the WordPress update" || [ $? = 2 ] \
    || stop_update "The WordPress update broke something (FAIL above). Undo with: ./clone.sh $SITE --restore"

############################# MAIN: U3 Each plugin #############################

  # map: "U3 Each plugin"
  # One plugin at a time, home page checked after each.
  # If one breaks the page: log the error, put its old files back, go on.
  say "U3 Updating plugins one at a time, checking the home page after each"
  # --- The list of plugins with an update
  section "List of plugin updates"
  list=$(wp_online plugin list --update=available --fields=name,version,update_version --format=csv 2>>"$LOG") \
    || stop_update "Couldn't get the list of plugin updates."
  # The plugin's folder (or its one file, for single-file plugins), e.g. .../plugins/akismet
  plugin_files() { wp_online plugin path "$1" 2>>"$LOG" | sed 's|^\(/var/www/html/wp-content/plugins/[^/]*\).*|\1|'; }
  updated=0; put_back=0; failed=0
  while IFS=, read -r name from to; do
    [ "$name" = name ] && continue   # the header line
    section "$name $from -> $to"
    # --- Keep the current files, so this plugin alone can be put back
    files=$(plugin_files "$name")
    docker exec "$UPDATER" sh -c 'rm -rf /tmp/old-plugin && mkdir /tmp/old-plugin && cp -R "$1" /tmp/old-plugin/' sh "$files" \
      || stop_update "Couldn't keep a copy of $name before updating it."
    # --- Update it (--include-vcs: without it WP-CLI skips every plugin when the site is in a Git folder)
    mark_errors
    wp_online plugin update "$name" --include-vcs >>"$LOG" 2>&1 || true
    now=$(wp_online plugin get "$name" --field=version 2>>"$LOG" || echo "?")
    # --- map: "Next plugin"
    #     Home page fine: UPDATED (or NOT UPDATED if the update itself failed). Go on.
    if check_home; then
      if [ "$now" = "$to" ]; then
        report UPDATED "$name" "$from -> $to"; updated=$((updated+1)); passed+=("$name $from -> $to")
      else
        report "NOT UPDATED" "$name" "the update itself failed, still on $now"; failed=$((failed+1))
        not_updated+=("$name $to: the update itself failed")
      fi
      continue
    fi
    # --- map: "Put that plugin back"
    #     Home page broken: log the error, put the old files back, check again.
    #     Still broken: map "Stop", then "You run --restore".
    problem=$(home_problem)
    log_errors
    docker exec "$UPDATER" sh -c 'rm -rf "$1" && cp -R "/tmp/old-plugin/$(basename "$1")" "$1"' sh "$files" \
      || stop_update "$name $to broke the home page ($problem), and putting $from back failed. Undo with: ./clone.sh $SITE --restore"
    check_home || stop_update "$name $to broke the home page ($problem). Putting $from back didn't fix it, probably because the update changed the database. Undo with: ./clone.sh $SITE --restore"
    echo "--- Put back on $from: the home page works again." >> "$LOG"
    report "PUT BACK" "$name" "$to broke the home page ($problem), so it's back on $from"
    put_back=$((put_back+1)); broke+=("$name $to: broke the home page")
  done <<< "$list"
  [ $((updated + put_back + failed)) -gt 0 ] || echo "    All plugins were already up to date."

############################# MAIN: U4 Smoke test ##############################

  # map: "U4 Smoke test"
  # Runs once here: too slow to run after every plugin.
  say "U4 Running the smoke test on the updated site"
  smoke_logged "after the plugin updates" || [ $? = 2 ] \
    || stop_update "One of the updated plugins broke something (FAIL above; the home page check after each plugin didn't catch it). Undo with: ./clone.sh $SITE --restore, then update the plugins one by one in wp-admin to find which."

########################### MAIN: Done - the summary ###########################

  # map: "Done"
  # What to do on live, in plain words.
  checks="the home page loads, and logging in and the dashboard work"
  [ -z "$SMOKE_SKIPPED" ] || checks="the home page loads; the smoke test didn't run"
  {
    printf '\nPlugins: %s updated, %s put back because they broke the home page, %s failed to update\n' \
      "$updated" "$put_back" "$failed"
    echo
    echo "FOR WHOEVER UPDATES LIVE"
    if [ ${#passed[@]} -gt 0 ]; then
      echo "  These passed the basic checks on the copy ($checks):"
      printf '    %s\n' "${passed[@]}"
      echo "  The checks don't cover forms, checkout, bookings or other features."
      echo "  Test the ones that matter on the copy ($LOCAL_URL) before updating live."
    fi
    if [ $(( ${#broke[@]} + ${#not_updated[@]} )) -gt 0 ]; then
      echo "  Don't update these on live yet:"
      printf '    %s\n' ${broke[@]+"${broke[@]}"} ${not_updated[@]+"${not_updated[@]}"}   # Mac's bash 3.2 errors on an empty list otherwise
      echo "  What went wrong: clones/$SITE/update-log.txt (search for the plugin's name)"
    fi
    [ $(( ${#passed[@]} + ${#broke[@]} + ${#not_updated[@]} )) -gt 0 ] || echo "  Nothing needed updating."
  } | tee -a "$REPORT"
  # --- Where to find everything
  say "Done."
  echo "    Report:   clones/$SITE/update-report.txt   (every run: update-history.txt)"
  echo "    Full log: clones/$SITE/update-log.txt       Screenshots: clones/$SITE/checks"
  echo "    Undo this update: ./clone.sh $SITE --restore    Undo all updates: ./clone.sh $SITE --restore-original"
  if [ -d "$DIR/site/$GIT_PATH/.git" ]; then
    gitdir=clones/$SITE/site; [ "$GIT_PATH" = . ] || gitdir+=/$GIT_PATH
    echo "    Files changed: $(cd "$DIR/site/$GIT_PATH" && git status --short | wc -l) (see them with git status in $gitdir)"
  fi
  exit
fi

#################### MAIN: --restore and --restore-original ####################

# map: "--restore", "--restore-original"
if [ "$ACTION" = --restore ]; then
  say "Putting back the files and database from before the last update"
  restore_snapshot "$DIR/snapshot/last"
  say "Back to how it was before the last update: $LOCAL_URL"
  exit
fi
if [ "$ACTION" = --restore-original ]; then
  say "Putting back the files and database from before the first update"
  restore_snapshot "$DIR/snapshot/original"
  say "Back to how it was before any update: $LOCAL_URL"
  exit
fi

######################## MAIN: Already cloned: start it ########################

# map: "Already cloned: start it"
# Already cloned (and not --fresh): just start it.
if [ -f "$DIR/.complete" ] && [ "$ACTION" != --fresh ]; then
  start_copy || die "Couldn't start. Is another program using port $LOCAL_PORT?"
  say "Already cloned, so I just started it: $LOCAL_URL"
  if [ -f "$DIR/login.txt" ]; then echo "    Login:  $(cat "$DIR/login.txt")"; else echo "    Login:  localadmin / localadmin"; fi
  if [ -n "$(find "$DIR/.complete" -mtime +30)" ]; then
    echo "    NOTE: this copy is over 30 days old and holds real customer data."
    echo "          Delete it when you're done (--delete), or get a new one (--fresh)."
  fi
  echo "    For a new download: ./clone.sh $SITE --fresh"
  exit
fi

###################### CHECK: --fresh: any unsaved work? #######################

# map: "--fresh: any unsaved work?"
# Stops if the old copy has local work that would be lost (--discard skips this).
#   With Git: uncommitted changes and unpushed commits (live-snapshot doesn't count).
#   Without Git: files changed since the copy was made (uploads, caches and logs don't count).
#   Content edited in wp-admin lives in the database and can't be detected.
if [ "$ACTION" = --fresh ] && [ -f "$DIR/.complete" ] && [ "$DISCARD" != yes ]; then
  work=()
  # --- With Git
  if [ -d "$DIR/site/$GIT_PATH/.git" ]; then
    old_git() { (cd "$DIR/site/$GIT_PATH" && git "$@"); }
    n=$(( $(old_git status --porcelain --untracked-files=no | wc -l) ))
    [ "$n" = 0 ] || work+=("$n changed file(s) not committed")
    branches=$(old_git for-each-ref --format='%(refname)' refs/heads | grep -vx 'refs/heads/live-snapshot' || true)
    n=0; [ -z "$branches" ] || n=$(old_git rev-list --count $branches --not --remotes)
    [ "$n" = 0 ] || work+=("$n commit(s) not pushed")
  # --- Without Git
  else
    n=$(( $(find "$DIR/site" -type f -newer "$DIR/.complete" ! -path '*/wp-content/uploads/*' \
            ! -path '*/wp-content/cache/*' ! -name '*.log' | wc -l) ))
    [ "$n" = 0 ] || work+=("$n file(s) changed since the copy was made")
  fi
  # --- map: "Stop" - lists the work; old copy untouched
  if [ ${#work[@]} -gt 0 ]; then
    die "clones/$SITE has local work that --fresh would throw away:$(printf '\n    - %s' "${work[@]}")
    Save it first (with Git: commit and push), or throw it away with: ./clone.sh $SITE --fresh --discard"
  fi
fi

######################## MAIN: Get ready for a new copy ########################

# Download into a separate folder first. The old copy stays until step 14 passes.
rm -rf "$STAGE"; mkdir -p "$STAGE/site"

# --- map: "Old copy put back"
#     Runs when the script ends, however it ends (finished, failed, Ctrl+C):
#     removes the downloads (customer data), and if a --fresh failed after step 9,
#     throws away the unfinished new copy and puts the old one back.
STATE=
finish_up() {
  rm -rf "$STAGE"
  [ "$STATE" = building ] || return 0
  echo "    Removing the unfinished new copy and putting the old one back..." >&3
  remove_copy >/dev/null 2>&1 || true
  if [ ! -e "$DIR" ] && mv "$OLD" "$DIR"; then
    PROJECT=$OLD_PROJECT
    start_copy >/dev/null 2>&1 && echo "    Your old copy is back and running: $LOCAL_URL" >&3
  else
    echo "    Couldn't put it back by itself. Close anything that has clones/$SITE open, then run ./clone.sh $SITE" >&3
  fi
}
trap finish_up EXIT


################################################################################
#  STEP 5 - Connect through SSH
#           map: Limitations (step 5) - needs SSH and bash on the server
################################################################################

######################### MAIN: Build the SSH command ##########################

# --- TIDY: "~" in SSH_KEY means your home folder
SSH_KEY=${SSH_KEY/#\~/$HOME}
# --- The command
SSH=(ssh -p "$SSH_PORT" -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=.known_hosts)
[ -z "$SSH_KEY" ] || SSH+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
SSH+=("$SSH_USER@$SSH_HOST")

##################### HELPERS: Run a script on the server ######################

# Runs the script given on stdin on the server, inside REMOTE_PATH.
# Arguments name settings the script needs; they're written at its top, safely quoted.
# Everything goes through stdin, so passwords never show in the server's process list.
remote() {
  {
    for key in REMOTE_PATH "$@"; do printf '%s=%q\n' "$key" "${!key}"; done
    # --- TIDY: "~/public_html" means a folder in the server user's home folder
    echo 'case $REMOTE_PATH in "~") REMOTE_PATH=$HOME ;; "~/"*) REMOTE_PATH=$HOME/${REMOTE_PATH#"~/"} ;; esac'
    echo 'cd "$REMOTE_PATH" || { echo "REMOTE_PATH ($REMOTE_PATH) does not exist on the server" >&2; exit 1; }'
    cat
  } | "${SSH[@]}" 'bash -s'
}


################################################################################
#  STEP 6 - Download the database   (only this site's tables)
#           map: Limitations (step 6) - marked "map:" below
################################################################################

#################### MAIN: Dump the database on the server #####################

# Saved to clones/<site>.download/live.sql
# The DB login comes from the .env, or from the server's wp-config.php if blank.
say "6/14 Downloading the database from $SSH_HOST"
remote DB_NAME DB_USER DB_PASSWORD DB_HOST TABLE_PREFIX > "$STAGE/live.sql" <<'REMOTE' || die "Database download failed (message above)."
set -e
# --- DB login (map: no DB_ settings in .env, so the server needs WP-CLI)
name=$DB_NAME user=$DB_USER pass=$DB_PASSWORD host=${DB_HOST:-localhost}
if [ -z "$name" ]; then
  command -v wp >/dev/null || { echo "The server has no WP-CLI. Fill in the DB_ settings in the .env file." >&2; exit 1; }
  name=$(wp config get DB_NAME); user=$(wp config get DB_USER)
  pass=$(wp config get DB_PASSWORD); host=$(wp config get DB_HOST)
fi
# --- TIDY: WordPress allows "host:port" and "host:/path/to/socket"
case $host in
  *:/*) conn=(-S "${host#*:}") ;;
  *:*)  conn=(-h "${host%%:*}" -P "${host##*:}") ;;
  *)    conn=(-h "$host") ;;
esac
# --- The database tools (map: the server needs mysql and mysqldump)
client=$(command -v mysql || command -v mariadb) || { echo "No mysql client on the server" >&2; exit 1; }
dump=$(command -v mysqldump || command -v mariadb-dump) || { echo "No mysqldump on the server" >&2; exit 1; }
export MYSQL_PWD="$pass"
# --- TIDY: MySQL 8's dump tool needs two options off, or the copy can't use its file
#   --set-gtid-purged=OFF   leaves out a MySQL-only line that MariaDB refuses to import
#   --column-statistics=0   stops it asking a MariaDB server for a table it doesn't have
# Only added when this server's dump tool knows them (MariaDB's doesn't).
extra=()
dump_help=$("$dump" --help 2>/dev/null || true)
if grep -q -- '--set-gtid-purged' <<<"$dump_help"; then extra+=(--set-gtid-purged=OFF); fi
if grep -q -- '--column-statistics' <<<"$dump_help"; then extra+=(--column-statistics=0); fi

# --- Pick this site's tables (map: several sites in one database, set TABLE_PREFIX)
#     One database can hold several sites, each with its own
#     table prefix, and every site has a <prefix>usermeta table.
tables=$("$client" "${conn[@]}" -u "$user" -N -B -e 'SHOW TABLES' "$name")
prefixes=$(sed -n 's/usermeta$//p' <<<"$tables")
prefix=$TABLE_PREFIX
if [ -z "$prefix" ]; then
  [ "$(grep -c . <<<"$prefixes")" = 1 ] || { echo "This database holds more than one site. Set TABLE_PREFIX in the .env file." >&2; exit 1; }
  prefix=$prefixes
fi
mine=()
while IFS= read -r table; do
  [[ $table == "$prefix"* ]] || continue
  # Skip another site whose prefix starts with ours (wp_shop_ when ours is wp_)
  for other in $prefixes; do
    if [ "$other" != "$prefix" ] && [[ $other == "$prefix"* && $table == "$other"* ]]; then continue 2; fi
  done
  mine+=("$table")
done <<<"$tables"
[ ${#mine[@]} -gt 0 ] || { echo "No tables start with $prefix" >&2; exit 1; }

# --- Dump
"$dump" --single-transaction --no-tablespaces "${extra[@]}" "${conn[@]}" -u "$user" "$name" "${mine[@]}"
REMOTE

######################## CHECK: The whole file arrived #########################

tail -n 5 "$STAGE/live.sql" | grep -q 'Dump completed' || die "The database download was cut short. Try again."

######################### MAIN: Find the table prefix ##########################

# wp_ etc., read from the downloaded file
if [ -z "$TABLE_PREFIX" ]; then
  found=$(sed -n 's/^CREATE TABLE `\(.*\)usermeta`.*/\1/p' "$STAGE/live.sql")
  [ -n "$found" ] && [ "$(wc -l <<<"$found")" = 1 ] || die "Can't tell which tables belong to this site. Set TABLE_PREFIX in $ENV_FILE."
  TABLE_PREFIX=$found
fi
# --- CHECK: refuse multisite (map: multisite is not supported)
! grep -q "^CREATE TABLE \`${TABLE_PREFIX}blogs\`" "$STAGE/live.sql" || die "This is a WordPress multisite, which this script can't clone yet."


################################################################################
#  STEP 7 - Download the website files
#           map: Limitations (steps 7-8) - see step 8
################################################################################

###################### MAIN: Pack the files on the server ######################

say "7/14 Downloading the website files (everything except uploads)"
remote LIVE_ONLY_PLUGINS > "$STAGE/code.tgz" <<'REMOTE' || die "Code download failed (message above)."
# --- What to leave out
leave_out=(
  .git ./wp-config.php ./.htaccess ./.user.ini                        # live-only settings
  ./wp-content/uploads ./wp-content/cache ./wp-content/upgrade         # big or temporary
  ./wp-content/object-cache.php ./wp-content/advanced-cache.php        # live caching
  ./wp-content/mu-plugins/mu-iwp-client.php                            # remote management
  '*.log'                                                              # logs often hold customer details
  ./wp-content/updraft ./wp-content/ai1wm-backups ./wp-content/backup-db   # backups hold the whole
  ./wp-content/backups-dup-lite ./wp-content/backups-dup-pro               # database, customers included
  ./wp-content/wpvividbackups
)
for p in $LIVE_ONLY_PLUGINS; do leave_out+=("./wp-content/plugins/$p"); done
# --- Pack everything else
tar -cz "${leave_out[@]/#/--exclude=}" .
status=$?
# --- TIDY: tar exit 1 only means a file changed while it was read (a log or cache on a busy site): fine
[ $status = 1 ] && status=0
exit $status
REMOTE

############################ MAIN: Unpack the files ############################

tar -xzf "$STAGE/code.tgz" -C "$STAGE/site"
rm -f "$STAGE/code.tgz"
# --- CHECK: it really is WordPress
[ -f "$STAGE/site/wp-includes/version.php" ] || die "No WordPress found in $REMOTE_PATH"


################################################################################
#  STEP 8 - Put the Git version on top   (only if GIT_REMOTE is set)
#           map: Limitations (steps 7-8) - the copy is a mix of live and Git
################################################################################
if [ -n "$GIT_REMOTE" ]; then
  say "8/14 Putting the Git version ($GIT_BRANCH) on top, in $GIT_PATH"

#################### MAIN: Connect the folder to the branch ####################

  mkdir -p "$STAGE/site/$GIT_PATH"
  g() { (cd "$STAGE/site/$GIT_PATH" && git "$@"); }
  g init -q
  # --- TIDY: Git must not change line endings or file permissions
  g config core.autocrlf false
  g config core.fileMode false
  # --- Fetch the branch
  g remote add origin "$GIT_REMOTE"
  g fetch -q --depth 1 origin "$GIT_BRANCH" || die "Couldn't download from Git. Check GIT_REMOTE and GIT_BRANCH."
  g symbolic-ref HEAD "refs/heads/$GIT_BRANCH"
  g reset -q "origin/$GIT_BRANCH"
  g branch -q --set-upstream-to="origin/$GIT_BRANCH"

######################## MAIN: Find and save live edits ########################

  # --- Find files someone edited directly on the live site
  #     The folder still holds the LIVE code here, so Git sees live edits as changes.
  #     Only edited files count: files missing here were just left out of the download.
  g diff --stat --diff-filter=M > "$STAGE/live-vs-git.txt"
  LIVE_CHANGES=$(( $(g diff --name-only --diff-filter=M | wc -l) ))

  # --- Save them in the branch "live-snapshot", so nothing is lost
  if [ "$LIVE_CHANGES" -gt 0 ]; then
    g checkout -q -b live-snapshot
    (cd "$STAGE/site/$GIT_PATH" && git diff --name-only -z --diff-filter=M | xargs -0 git add --)
    g -c user.name=clone.sh -c user.email=clone.sh@localhost commit -q -m "Code on the live site, $(date +%F)"
  fi

######################### MAIN: Swap in the Git files ##########################

  g checkout -q -f "$GIT_BRANCH"
  if [ "$LIVE_CHANGES" -gt 0 ]; then
    echo "    WARNING: $LIVE_CHANGES file(s) were edited directly on the live site and differ from Git."
    echo "             The copy uses the Git version. The live version is in the branch live-snapshot."
  fi

#################### TIDY: Keep local-only files out of Git ####################

  # The local-only files written in step 10 must not be committed by accident
  for f in wp-config.php .htaccess; do
    if [ "$GIT_PATH" = . ] && g ls-files --error-unmatch "$f" >/dev/null 2>&1; then g update-index --skip-worktree "$f"; fi
  done
  printf '%s\n' local-safety.php /wp-config.php /.htaccess >> "$STAGE/site/$GIT_PATH/.git/info/exclude"

############################# MAIN: Block git push #############################

  # In these repos a push can deploy straight to the live site
  block_push "$STAGE/site"
else
  # --- No Git: keep the live server's code
  say "8/14 No GIT_REMOTE set, so using the live server's code"
fi


################################################################################
#  STEP 9 - Set the old copy aside
#           The old copy is stopped and moved to clones/<site>.old, untouched.
#           If anything in steps 10-14 fails, it's put back (see finish_up in step 4).
#           It's only deleted once the new copy passes step 14.
################################################################################
say "9/14 Setting the old copy aside (it comes back if anything below fails)"

######################## MAIN: Move the old copy aside #########################

if [ -f "$DIR/.complete" ]; then
  OLD_PROJECT=$PROJECT
  dc stop >/dev/null 2>&1 || die "Couldn't stop the old copy (message above)."
  mv "$DIR" "$OLD" || die "Couldn't move the old copy aside. Close any editor or window that has clones/$SITE open, then try again."
  STATE=building
  # The new copy gets the other project name, so it has its own database
  if [ "$OLD_PROJECT" = "wpclone-$SITE" ]; then PROJECT=wpclone-$SITE-b; else PROJECT=wpclone-$SITE; fi
else
  remove_copy   # a half-made copy from an earlier failed run: nothing worth keeping
fi

########################## MAIN: Move the new copy in ##########################

# --- TIDY: no leftover database under the new name
docker volume rm -f "${PROJECT}_db" >/dev/null 2>&1 || true
# --- Move the download into place
mkdir -p "$DIR"
echo "$PROJECT" > "$DIR/.project"
mv "$STAGE/site" "$DIR/site"
[ ! -f "$STAGE/live-vs-git.txt" ] || mv "$STAGE/live-vs-git.txt" "$DIR/"


################################################################################
#  STEP 10 - Write the local safety and image rules
#            Internet access is blocked by the Docker setup (template/docker-compose.yml).
################################################################################
say "10/14 Writing the local safety and image rules"

# --- Safety plugin (template/local-safety.php): no emails, not indexed by search engines
mkdir -p "$DIR/site/wp-content/mu-plugins" "$DIR/site/wp-content/uploads"
cp template/local-safety.php "$DIR/site/wp-content/mu-plugins/"

# --- .htaccess: images that aren't here load from the live site
cat > "$DIR/site/.htaccess" <<HTACCESS
# Written by clone.sh. If an uploaded file isn't here, fetch it from the live site.
<IfModule mod_rewrite.c>
RewriteEngine On
RewriteCond %{REQUEST_FILENAME} !-f
RewriteRule ^wp-content/uploads/(.+)$ $LIVE_URL/wp-content/uploads/\$1 [R=302,L]
</IfModule>

# BEGIN WordPress
<IfModule mod_rewrite.c>
RewriteEngine On
RewriteBase /
RewriteRule ^index\.php$ - [L]
RewriteCond %{REQUEST_FILENAME} !-f
RewriteCond %{REQUEST_FILENAME} !-d
RewriteRule . /index.php [L]
</IfModule>
# END WordPress
HTACCESS


################################################################################
#  STEP 11 - Start Docker
################################################################################
say "11/14 Starting Docker"
start_copy || die "Couldn't start. Is another program using port $LOCAL_PORT?"


################################################################################
#  STEP 12 - Import the database
################################################################################
say "12/14 Importing the database"
if ! dc exec -T db mariadb -uwordpress -pwordpress --max-allowed-packet=512M wordpress < "$STAGE/live.sql" 2> "$STAGE/import-error.txt"; then
  # --- CHECK: explain the common errors in plain words
  error=$(tail -n 5 "$STAGE/import-error.txt")
  printf '%s\n' "$error" >&2
  case $error in
    *"Unknown collation"*)
      die "The live database uses a text-sorting rule (collation) the local database doesn't know. This usually means live runs MySQL 8. This script can't handle that yet." ;;
    *"max_allowed_packet"*|*"server has gone away"*)
      die "One row in the live database is too big to import in one piece (over 512 MB). This script can't handle that yet." ;;
    *"No space left"*|*"Errcode: 28"*|*"disk is full"*|*"Disk full"*)
      die "Docker ran out of disk space. Delete copies you don't need (./clone.sh <site> --delete) or clean up in Docker Desktop (Troubleshoot > Clean / Purge data), then try again." ;;
    *"Row size too large"*)
      die "A table in the live database is wider than the local database allows. This script can't handle that yet." ;;
    *"SUPER privilege"*|*"DEFINER"*)
      die "The live database contains triggers or views tied to the live server's database user. This script can't handle that yet." ;;
    *)
      die "Importing the database failed. The database's own message is above." ;;
  esac
fi


################################################################################
#  STEP 13 - Configure WordPress and replace the URLs
#            Writes wp-config.php, swaps the live address for the local one,
#            switches off live-only plugins, adds a localadmin login.
################################################################################
say "13/14 Changing $LIVE_URL to $LOCAL_URL in the database"
# A new random password for every copy
ADMIN_PASS=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
# Everything runs inside one WP-CLI call, because starting WordPress each time is slow
dc run --rm -T cli sh -s -- "$TABLE_PREFIX" "$LOCAL_URL" "$LIVE_HOST" "$LIVE_ONLY_PLUGINS" "$ADMIN_PASS" <<'WPCLI' || die "Setting up the local database failed (message above)."
set -e
export LOCAL_URL="$2" LIVE_HOST="$3" LIVE_ONLY="$4" ADMIN_PASS="$5"
# --- wp-config.php for the local database
wp config create --dbhost=db --dbname=wordpress --dbuser=wordpress --dbpass=wordpress \
   --dbprefix="$1" --skip-check --force --quiet --extra-php <<'PHP'
define( 'WP_ENVIRONMENT_TYPE', 'local' );
define( 'DISABLE_WP_CRON', true );
PHP
cat > /tmp/localise.php <<'PHP'
<?php
// --- Replace every form of the live address with the local one
$new = getenv( 'LOCAL_URL' );
$swap = function ( $from, $to ) {
	$n = WP_CLI::runcommand(
		sprintf( 'search-replace %s %s --all-tables-with-prefix --skip-columns=guid --format=count', escapeshellarg( $from ), escapeshellarg( $to ) ),
		array( 'launch' => false, 'return' => true )
	);
	if ( (int) $n ) { echo "    $from  ($n changed)\n"; }
};
foreach ( array( 'www.' . getenv( 'LIVE_HOST' ), getenv( 'LIVE_HOST' ) ) as $host ) {
	foreach ( array( 'https://', 'http://' ) as $scheme ) {
		$swap( $scheme . $host, $new );
		// Page builders store addresses as http:\/\/site.com, so swap that style too
		$swap( str_replace( '/', '\/', $scheme . $host ), str_replace( '/', '\/', $new ) );
	}
}
wp_cache_flush();
update_option( 'home', $new );
update_option( 'siteurl', $new );

// --- Switch off the live-only plugins
$off = explode( ' ', getenv( 'LIVE_ONLY' ) );
update_option( 'active_plugins', array_values( array_filter( (array) get_option( 'active_plugins' ), function ( $p ) use ( $off ) {
	return ! in_array( dirname( $p ), $off, true );
} ) ) );

// --- A login you can use, since you won't know the client's password
$id = wp_insert_user( array( 'user_login' => 'localadmin', 'user_pass' => getenv( 'ADMIN_PASS' ), 'user_email' => 'localadmin@example.test', 'role' => 'administrator' ) );
if ( is_wp_error( $id ) ) { WP_CLI::error( $id->get_error_message() ); }
PHP
# --- Run it
wp --skip-plugins --skip-themes eval-file /tmp/localise.php
WPCLI
# --- Save the login
echo "localadmin / $ADMIN_PASS" > "$DIR/login.txt"


################################################################################
#  STEP 14 - Check the home page, run the smoke test, report
#            Home page loads and stays on the local site = ready. If not: stop with an error.
#            The smoke test's findings are reported but don't stop the copy: they may well
#            be on the live site too, and you'd want the copy to look into them.
#            map: the note "How step 14 decides"
################################################################################
say "14/14 Checking the home page"

############################# CHECK: The home page #############################

# map: "Stop with error" (and with --fresh, "Old copy put back": see finish_up in step 4)
# (after a --fresh rollback the new containers are gone, so no point suggesting their logs)
hint=" Try: docker logs ${PROJECT}-web-1"; [ "$STATE" != building ] || hint=
check_home || die "The copy was made, but $(home_problem).$hint"
left=$(grep -cF "$LIVE_URL" <<<"$HOME_PAGE" || true)

############################### MAIN: Smoke test ###############################

# In a real browser (template/smoke-test.py). Problems are reported, they don't stop the copy.
echo "    Smoke test:"
SMOKE_RESULT=0
smoke_test || SMOKE_RESULT=$?

############################### MAIN: Copy ready ###############################

# map: "Copy ready"
# The new copy works: mark it finished, and only now delete the old one.
touch "$DIR/.complete"
if [ "$STATE" = building ]; then
  STATE=done
  remove_old
fi

############################ MAIN: Print the result ############################

say "Done in $SECONDS seconds"
echo "    Site:   $LOCAL_URL"
echo "    Login:  $LOCAL_URL/wp-admin   (localadmin / $ADMIN_PASS, also in clones/$SITE/login.txt)"
echo "    Files:  clones/$SITE/site"
echo "    This copy has no internet: emails, payments and other outside connections are blocked."
[ "$left" = 0 ] || echo "    NOTE: the home page still mentions $LIVE_URL on $left line(s)."
if [ "$LIVE_CHANGES" -gt 0 ]; then
  echo "    WARNING: $LIVE_CHANGES file(s) were edited directly on live and differ from Git."
  echo "             Live version: branch live-snapshot. List: clones/$SITE/live-vs-git.txt"
  echo "             Check which version is right before you test or deploy."
fi
if [ "$SMOKE_RESULT" = 1 ]; then
  echo "    WARNING: the smoke test found problems (FAIL above). The copy is ready, but look"
  echo "             into them: they may be on the live site too. Screenshots: clones/$SITE/checks"
fi
