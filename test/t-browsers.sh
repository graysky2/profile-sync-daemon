# shellcheck shell=bash
# Running browsers: detection, a clean shutdown before unsync, and processes
# that still use a profile.

P_A() { echo "$XDG_CONFIG_HOME/psdtest-a"; }

# fake_browser <name> <profile> <seconds>: a process named <name> that, when
# asked to quit, takes <seconds> to write a last file into <profile>
fake_browser() {
  cat > "$T_BIN/$1" <<EOS
#!/bin/bash
trap 'sleep $3; echo saved > "$2/saved-on-exit"; exit 0' TERM
while :; do sleep 0.1; done
EOS
  chmod 755 "$T_BIN/$1"
  "$T_BIN/$1" &
  FAKE_PID=$!
  sleep 0.3
}

test_browser_gets_time_to_save() {
  local P; P=$(P_A)
  profile_new "$P" v1
  assert_ok start_session
  fake_browser psdtst-a "$P" 1
  assert_ok psd unsync
  assert_realdir "$P"
  [[ -e "$P/saved-on-exit" ]] || fail "the browser was killed before it saved"
  kill "$FAKE_PID" 2>/dev/null
  wait "$FAKE_PID" 2>/dev/null
}

test_long_process_name_detected() {
  write_conf 'BROWSERS=(psdtest-long)'
  local P=$XDG_CONFIG_HOME/psdtest-long
  profile_new "$P" v1
  fake_browser psdtst-long-browser-name "$P" 0
  assert_fails psd startup
  grep -q 'Refusing to start' "$T_LOG" || fail "running browser not detected"
  kill "$FAKE_PID" 2>/dev/null
  wait "$FAKE_PID" 2>/dev/null
  assert_ok start_session
  fake_browser psdtst-long-browser-name "$P" 1
  assert_ok psd unsync
  [[ -e "$P/saved-on-exit" ]] || fail "the browser was not stopped before unsync"
  kill "$FAKE_PID" 2>/dev/null
  wait "$FAKE_PID" 2>/dev/null
}

test_holders_are_named() {
  local P pid; P=$(P_A)
  profile_new "$P" v1
  assert_ok start_session
  (cd "$P" && exec sleep 30) &
  pid=$!
  sleep 0.2
  assert_ok psd unsync
  grep -q "still in use by: $pid (sleep)" "$T_LOG" || fail "holder not reported"
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
}

# fake_df <percent used>
fake_df() {
  printf '#!/bin/sh\necho Use%%; echo %s%%\n' "$1" > "$T_BIN/df"
  chmod 755 "$T_BIN/df"
  ln -sf "$T_BIN/df" "$T_SHIMS/df"
}

test_full_runtime_dir_warned() {
  local P; P=$(P_A)
  profile_new "$P" v1
  fake_df 95
  assert_ok start_session
  assert_ok psd resync
  grep -q '95% full' "$T_LOG" || fail "no warning about the full runtime dir"
  assert_ok psd unsync
  assert_version "$P" v1
}

# fake_suspend_helper: an inhibit helper with a child, like the real one
# with its systemd-inhibit
fake_suspend_helper() {
  printf '#!/bin/bash\nsleep 300 &\nwait\n' > "$T_BIN/psd-suspend-sync"
  chmod 755 "$T_BIN/psd-suspend-sync"
}

test_suspend_helper_stopped_as_a_group() {
  local P pgid; P=$(P_A)
  profile_new "$P" v1
  write_conf 'BROWSERS=(psdtest-a)' 'USE_SUSPSYNC="yes"'
  fake_suspend_helper
  assert_ok start_session
  sleep 0.3
  pgid=$(cat "$XDG_RUNTIME_DIR/psd-suspend-sync.pid" 2>/dev/null)
  if [[ -z "$pgid" ]] || ! pgrep -g "$pgid" >/dev/null; then
    fail "helper not running"
    return
  fi
  assert_ok psd recycle-inhibit-lock
  sleep 0.3
  pgrep -g "$pgid" >/dev/null && fail "old helper group left running"
  pgid=$(cat "$XDG_RUNTIME_DIR/psd-suspend-sync.pid" 2>/dev/null)
  if [[ -z "$pgid" ]] || ! pgrep -g "$pgid" >/dev/null; then
    fail "no new helper"
  fi
  assert_ok psd unsync
  sleep 0.3
  pgrep -g "$pgid" >/dev/null && fail "helper group left running after unsync"
  assert_absent "$XDG_RUNTIME_DIR/psd-suspend-sync.pid"
}

test_roomy_runtime_dir_not_warned() {
  local P; P=$(P_A)
  profile_new "$P" v1
  fake_df 20
  assert_ok start_session
  assert_ok psd resync
  grep -q '% full' "$T_LOG" && fail "warned although there is room"
  assert_ok psd unsync
}

test_browser_ignoring_term_is_killed_in_time() {
  local P t0; P=$(P_A)
  profile_new "$P" v1
  assert_ok start_session
  cat > "$T_BIN/psdtst-a" <<'EOS'
#!/bin/bash
trap '' TERM
while :; do sleep 0.1; done
EOS
  chmod 755 "$T_BIN/psdtst-a"
  "$T_BIN/psdtst-a" &
  FAKE_PID=$!
  sleep 0.3
  t0=$SECONDS
  assert_ok psd unsync
  (( SECONDS - t0 <= 20 )) || fail "took $(( SECONDS - t0 ))s to kill the browser"
  grep -q 'did not quit within 10 seconds' "$T_LOG" || fail "no warning before the kill"
  kill -0 "$FAKE_PID" 2>/dev/null && fail "browser still running"
  wait "$FAKE_PID" 2>/dev/null
  assert_version "$P" v1
}

test_quitting_browser_not_signalled() {
  # at logout the session TERMs the browser while psd stops; a second TERM
  # would cut its shutdown short
  local P; P=$(P_A)
  profile_new "$P" v1
  assert_ok start_session
  cat > "$T_BIN/psdtst-a" <<EOS
#!/bin/bash
trap 'echo signalled > "$P/got-term"; exit 1' TERM
sleep 1.5 & wait
echo saved > "$P/saved-on-exit"
EOS
  chmod 755 "$T_BIN/psdtst-a"
  "$T_BIN/psdtst-a" &
  FAKE_PID=$!
  sleep 0.2
  assert_ok psd unsync
  wait "$FAKE_PID" 2>/dev/null
  assert_absent "$P/got-term"
  [[ -e "$P/saved-on-exit" ]] || fail "the quitting browser did not finish"
}

test_zombie_browser_not_waited_for() {
  local P t0; P=$(P_A)
  profile_new "$P" v1
  assert_ok start_session
  printf '#!/bin/sh\nexit 0\n' > "$T_BIN/psdtst-a"
  chmod 755 "$T_BIN/psdtst-a"
  # the parent never reaps its exited child
  ( "$T_BIN/psdtst-a" & exec sleep 8 ) &
  FAKE_PID=$!
  sleep 0.5
  t0=$SECONDS
  assert_ok psd unsync
  (( SECONDS - t0 <= 2 )) || fail "waited $(( SECONDS - t0 ))s for a zombie"
  kill "$FAKE_PID" 2>/dev/null
  wait "$FAKE_PID" 2>/dev/null
}

test_holders_scan_does_not_report_itself() {
  # the shells that cd'd into the profile are real holders, the scan is not
  local P; P=$(P_A)
  profile_new "$P" v1
  assert_ok start_session
  (cd "$P" && psd unsync 2>/dev/null) || fail "unsync failed"
  grep -E 'still in use by' "$T_LOG" | grep -qE '\(find\)|[0-9]+ \(\)' &&
    fail "the scan reported itself"
  assert_version "$P" v1
}

test_startup_after_stale_pid_uses_live_config() {
  # the session was started without suspend sync; the config now has it
  local P pgid; P=$(P_A)
  profile_new "$P" v1
  assert_ok start_session
  profile_write "$P" v2
  stub_cmd rsync '*-back-ovfs.new/'
  assert_fails psd unsync
  unstub_cmd rsync
  kill_daemons
  write_conf 'BROWSERS=(psdtest-a)' 'USE_SUSPSYNC="yes"'
  fake_suspend_helper
  assert_ok start_session
  sleep 0.3
  pgid=$(cat "$XDG_RUNTIME_DIR/psd-suspend-sync.pid" 2>/dev/null)
  if [[ -z "$pgid" ]] || ! pgrep -g "$pgid" >/dev/null; then
    fail "the restart used the old session's config"
  fi
  assert_ok psd unsync
  assert_version "$P" v2
}

test_manual_startup_of_live_session_refused_quietly() {
  local P before; P=$(P_A)
  profile_new "$P" v1
  assert_ok start_session
  before=$(tree_state "$XDG_CONFIG_HOME")
  assert_fails psd startup
  grep -q 'not stopped cleanly' "$T_LOG" && fail "claimed to recover a live session"
  assert_tree_unchanged "$before" "$XDG_CONFIG_HOME"
  assert_ok psd unsync
}

test_firefox_profiles() {
  local root=$XDG_CONFIG_HOME/mozilla/firefox other="$T/other profile"
  cp "$T_SRC/common/browsers/firefox" "$T_SHARE/browsers/psdtest-ff"
  profile_new "$root/one" v1
  profile_new "$root/two" v1
  profile_new "$other" v1
  printf 'Path=one\nPath=two\nPath=%s\n' "$other" > "$root/profiles.ini"
  write_conf 'BROWSERS=(psdtest-ff)' "FIREFOX_PROFILES=(\"$root/one\" \"$other\" \"$root/t*\")"
  assert_ok start_session
  assert_eq "$(grep -cF "FIREFOX_PROFILES entry $root/t* matches no firefox profile" "$T_LOG")" 1 "warnings for the glob entry"
  assert_symlink "$root/one"
  assert_symlink "$other"
  assert_realdir "$root/two"
  write_conf 'BROWSERS=(psdtest-ff)'
  assert_ok psd resync
  assert_realdir "$root/two"
  assert_ok psd unsync
  assert_realdir "$other"
  assert_realdir "$root/one"
  assert_ok start_session
  assert_symlink "$root/two"
  assert_ok psd unsync
}

test_firefox_profile_path_trailing_slash() {
  # "Path=one/" in profiles.ini names the same profile as "Path=one": the
  # backup dirs sit next to the profile, never inside it (with the stray slash
  # they were <profile>/-backup and <profile>/-back-ovfs, and the sync failed)
  local root=$XDG_CONFIG_HOME/mozilla/firefox
  cp "$T_SRC/common/browsers/firefox" "$T_SHARE/browsers/psdtest-ff"
  profile_new "$root/one" v1
  printf 'Path=one/\n' > "$root/profiles.ini"
  write_conf 'BROWSERS=(psdtest-ff)'
  assert_ok start_session
  assert_symlink "$root/one"
  profile_write "$root/one" v2
  assert_ok psd resync
  assert_realdir "$root/one-back-ovfs"
  assert_eq "$(find "$root" -name '-back*' | wc -l)" 0 "backup dirs inside the profile"
  assert_ok psd unsync
  assert_realdir "$root/one"
  assert_version "$root/one" v2
  assert_eq "$(find "$root" -name '-back*' | wc -l)" 0 "backup dirs inside the profile after unsync"
  # and FIREFOX_PROFILES selects it by the path without the slash
  write_conf 'BROWSERS=(psdtest-ff)' "FIREFOX_PROFILES=(\"$root/one\")"
  assert_ok start_session
  assert_eq "$(grep -cF 'matches no firefox profile' "$T_LOG")" 0 "warnings for the selected profile"
  assert_symlink "$root/one"
  assert_ok psd unsync
}

test_mozilla_defs_profile_path_trailing_slash() {
  # the same for every def that reads a profiles.ini under $HOME, with
  # firefox at its legacy path
  local spec def dir root
  for spec in common/browsers/firefox:.mozilla/firefox \
    common/browsers/firefox-trunk:.mozilla/firefox-trunk \
    common/browsers/icecat:.mozilla/icecat \
    common/browsers/seamonkey:.mozilla/seamonkey \
    common/browsers/palemoon:".moonchild productions/pale moon" \
    contrib/firefox-esr:.mozilla/firefox-esr \
    contrib/floorp:.floorp contrib/librewolf:.librewolf contrib/zen:.zen; do
    def=${spec%%:*} dir=${spec#*:}
    root=$T/home/$dir
    cp "$T_SRC/$def" "$T_SHARE/browsers/psdtest-mz"
    profile_new "$root/one" v1
    printf 'Path=one/\n' > "$root/profiles.ini"
    write_conf 'BROWSERS=(psdtest-mz)'
    assert_ok start_session
    assert_symlink "$root/one"
    profile_write "$root/one" v2
    assert_ok psd resync
    assert_realdir "$root/one-back-ovfs"
    assert_eq "$(find "$root" -name '-back*' | wc -l)" 0 "$def: backup dirs inside the profile"
    assert_ok psd unsync
    assert_realdir "$root/one"
    assert_version "$root/one" v2
    rm -rf "$T/home/.mozilla" "$T/home/.moonchild productions" "$T/home/.floorp" "$T/home/.librewolf" "$T/home/.zen"
  done
}

test_firefox_profiles_unmatched_warns() {
  local root=$XDG_CONFIG_HOME/mozilla/firefox n
  cp "$T_SRC/common/browsers/firefox" "$T_SHARE/browsers/psdtest-ff"
  profile_new "$root/one" v1
  profile_new "$root/two" v1
  printf 'Path=one\nPath=two\n' > "$root/profiles.ini"
  write_conf 'BROWSERS=(psdtest-ff)' "FIREFOX_PROFILES=(\"$root/one\" \"$root/two/\")"
  assert_ok start_session
  assert_ok psd resync
  n=$(grep -cF "FIREFOX_PROFILES entry $root/two/ matches no firefox profile" "$T_LOG")
  assert_eq "$n" 1 "warnings for the unmatched entry"
  assert_eq "$(grep -cF 'FIREFOX_PROFILES entry' "$T_LOG")" 1 "warnings in total"
  assert_symlink "$root/one"
  assert_realdir "$root/two"
  assert_ok psd unsync
}

# group_profile <dir> <version> <store>: write a profile that belongs to the
# Firefox profile group <store>
group_profile() {
  [[ -d "$1" ]] || mkdir -p "$1/storage/default"
  profile_write "$1" "$2"
  printf 'user_pref("toolkit.profiles.storeID", "%s");\n' "$3" >> "$1/prefs.js"
}

# group_ini <root> <path> <store> <member>...: a profiles.ini as Firefox 138
# and later writes it, naming one profile of the group, and a stand-in for the
# group's database, which names them all
group_ini() {
  local root=$1
  printf '[Profile0]\nName=default-release\nIsRelative=1\nPath=%s\nStoreID=%s\nShowSelector=1\n' \
    "$2" "$3" > "$root/profiles.ini"
  mkdir -p "$root/Profile Groups"
  printf 'SQLite format 3\0' > "$root/Profile Groups/$3.sqlite"
  printf '\1%sOriginal profile\0' "${@:4}" >> "$root/Profile Groups/$3.sqlite"
}

test_firefox_profile_group() {
  # profiles.ini names one profile of a group; the others are found, but not
  # copies, links, other groups or a profile with a backup made by hand
  local root dir n
  cp "$T_SRC/common/browsers/firefox" "$T_SHARE/browsers/psdtest-ff"
  for root in "$XDG_CONFIG_HOME/mozilla/firefox" "$T/home/.mozilla/firefox"; do
    dir="$root/QN8if4wn.Profile 1"
    group_profile "$root/one" one1 fd4b95ed
    group_profile "$dir" two1 fd4b95ed
    group_profile "$root/other" other1 00000000
    group_profile "$root/kept" kept2 fd4b95ed
    group_profile "$root/kept-backup" kept1 fd4b95ed
    for n in "$dir.bak" "$root/one-bad" "$root/one-old-profile-20260101_000000" \
      "$root/one-backup-crashrecovery-20260101_000000"; do
      group_profile "$n" copy1 fd4b95ed
    done
    ln -s "$dir" "$root/link"
    group_ini "$root" one fd4b95ed one "${dir##*/}" other kept link
    write_conf 'BROWSERS=(psdtest-ff)'

    # twice, since the first session leaves copies of its own
    for n in 2 3; do
      assert_ok start_session
      assert_symlink "$root/one"
      assert_symlink "$dir"
      assert_eq "$(find "$root" -maxdepth 1 -type l -lname "$XDG_RUNTIME_DIR/*" | wc -l)" 2 "synced profiles"
      group_profile "$dir" "two$n" fd4b95ed
      assert_ok psd resync
      assert_ok psd unsync
      assert_realdir "$root/one"
      assert_realdir "$dir"
      assert_version "$root/one" one1
      assert_version "$dir" "two$n"
    done
    assert_eq "$(readlink "$root/link")" "$dir" "the link made by hand"
    assert_version "$root/kept" kept2
    assert_version "$root/kept-backup" kept1

    # FIREFOX_PROFILES can select a profile that profiles.ini does not list
    write_conf 'BROWSERS=(psdtest-ff)' "FIREFOX_PROFILES=(\"$dir\")"
    assert_ok start_session
    assert_realdir "$root/one"
    assert_symlink "$dir"
    assert_ok psd unsync
    assert_eq "$(grep -cF 'matches no firefox profile' "$T_LOG")" 0 "warnings for the selected profile"
    rm -rf "$root"
  done
}

test_firefox_profile_group_path_swap() {
  # Firefox points Path at another profile of the group while psd runs (#442);
  # older psd versions leave no session file to recover from
  local root=$XDG_CONFIG_HOME/mozilla/firefox end
  cp "$T_SRC/common/browsers/firefox" "$T_SHARE/browsers/psdtest-ff"
  write_conf 'BROWSERS=(psdtest-ff)'
  for end in stop crash crash-no-session-file; do
    group_profile "$root/one" one1 fd4b95ed
    group_ini "$root" one fd4b95ed one
    assert_ok start_session
    group_profile "$root/two" two1 fd4b95ed
    group_ini "$root" two fd4b95ed one two
    group_profile "$root/one" one2 fd4b95ed
    assert_ok psd resync
    assert_symlink "$root/one"
    assert_realdir "$root/two"
    if [[ $end == stop ]]; then
      assert_ok psd unsync
    else
      reboot_sim
      [[ $end == crash ]] || rm -f "$XDG_CONFIG_HOME/psd/.psd-session"
      assert_ok psd startup
    fi
    assert_realdir "$root/one"
    assert_realdir "$root/two"
    assert_version "$root/one" one2
    assert_version "$root/two" two1
    # both are synced from the next start, whichever one Path names
    assert_ok start_session
    assert_symlink "$root/one"
    assert_symlink "$root/two"
    assert_ok psd unsync
    assert_version "$root/one" one2
    assert_version "$root/two" two1
    rm -rf "$root"
  done
}

test_firefox_profile_group_same_names() {
  # a group found twice must not make psd refuse to start
  local new=$XDG_CONFIG_HOME/mozilla/firefox old="$T/home/.mozilla/firefox" root
  cp "$T_SRC/common/browsers/firefox" "$T_SHARE/browsers/psdtest-ff"
  write_conf 'BROWSERS=(psdtest-ff)'
  # copied from the legacy dir to the XDG dir, then Path changed in one
  for root in "$new" "$old"; do
    group_profile "$root/one" one1 fd4b95ed
    group_profile "$root/two" two1 fd4b95ed
  done
  group_ini "$new" one fd4b95ed one two
  group_ini "$old" two fd4b95ed one two
  assert_ok start_session
  assert_symlink "$new/one"
  assert_symlink "$old/two"
  assert_realdir "$new/two"
  assert_realdir "$old/one"
  assert_ok psd unsync
  rm -rf "$new" "$old"

  # a linked Firefox dir, with the real path in profiles.ini
  group_profile "$T/data/one" one1 fd4b95ed
  group_profile "$T/data/two" two1 fd4b95ed
  group_ini "$T/data" "$T/data/one" fd4b95ed one two
  ln -s "$T/data" "$old"
  assert_ok start_session
  assert_symlink "$T/data/one"
  assert_symlink "$T/data/two"
  assert_ok psd unsync
  assert_version "$T/data/one" one1
  assert_version "$T/data/two" two1
}
