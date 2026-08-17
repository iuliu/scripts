# Managing Multiple Claude Accounts on Windows 11

A practical guide to running a personal and an employer-provided Claude account side by side on a single Windows user account — for both Claude Code CLI and Claude Desktop.

**Scripts referenced in this document**

| Script | Covers |
|---|---|
| `Claude-Account-Manager.ps1` | Claude Code CLI accounts |
| `Claude-Desktop-MultiProfile.ps1` | Claude Desktop instances |

---

## 0. Before you start

**Check your employer's policy.** Running a personal Claude account alongside a corporate one on managed hardware is technically trivial and organisationally sensitive. Many acceptable-use policies specifically prohibit it, because a personal session sitting next to MCP servers holding corporate credentials complicates compliance, auditing and incident response. This guide assumes you've confirmed it's allowed.

**Understand what isolation you're getting.** Everything below separates *state*: credentials, chat history, settings, MCP configuration. None of it is a security boundary — every instance still runs as your Windows user with full filesystem access. It prevents accidents, not a malicious MCP server. If you need a genuine boundary, you need a separate Windows user account or a VM.

---

## 1. How Claude Code CLI account isolation works

Claude Code keeps all of its per-user state in one directory. On Windows that's `%USERPROFILE%\.claude`, and the `CLAUDE_CONFIG_DIR` environment variable relocates it. Everything moves with it:

- `.credentials.json` — the OAuth tokens (on Windows these live on disk, not in a keychain)
- `settings.json` — permissions, hooks, model defaults, env vars
- `agents/`, `skills/`, `commands/`, `rules/` — your extensions
- `projects/` — transcripts and auto-memory, per project
- `history.jsonl` — prompt history
- `plugins/` — installed plugins

Point `CLAUDE_CONFIG_DIR` at a different directory per account and you get fully independent installs sharing one binary.

**Why this is better than swapping `USERPROFILE`:** `CLAUDE_CONFIG_DIR` affects only Claude Code. Overriding `USERPROFILE` also changes where git, SSH, and anything else Claude spawns look for *their* config, which causes subtle breakage.

**One caveat to verify.** There have been reports of some versions writing `~/.claude.json` — which holds OAuth session state, per-project trust, and personal MCP servers — to the home directory rather than under `CLAUDE_CONFIG_DIR`. If that happens on your version, the two accounts share that file and will fight over it. The **Health check** menu item exists specifically to detect this. Run it after your first session.

---

## 2. Setting up Claude Code CLI accounts

```powershell
pwsh -ExecutionPolicy Bypass -File .\Claude-Account-Manager.ps1
```

No admin rights needed.

### 2.1 Add an account

Menu → **Add account** → enter a name (`work`, `personal`).

The script:

1. Creates `%USERPROFILE%\.claude-<name>`
2. Backs up `$PROFILE` to `$PROFILE.<timestamp>.bak`
3. Writes a `claude-<name>` launcher function into `$PROFILE` inside a `#region ClaudeAccount:<name>` block
4. Adds the `claude-which` / `claude-accounts` helpers if they aren't already there

Then:

```powershell
. $PROFILE          # or just open a new terminal
claude-work         # launches Claude Code under that account
```

Inside the session, run `/login`.

> **Log in to one account at a time.** The OAuth callback returns to whichever process is waiting. If two are waiting, both end up on the same account.

Repeat for the second account.

### 2.2 Daily use

```powershell
claude-work          # work account
claude-personal      # personal account
claude-which         # which account is this shell on?
claude-accounts      # table of all accounts, login status, last used
```

Two terminal windows running two different launcher functions gives you two concurrent sessions on two accounts. The environment variable is set per-shell, so they never collide.

**Habit worth forming:** run `claude-which` before anything consequential. A bare `claude` uses the *default* `~/.claude`, which is a third, unmanaged account — usually not what you want.

### 2.3 Verify the isolation

Menu → **Health check**. It reports:

- whether `claude` is on `PATH`
- whether a shared `~/.claude.json` exists and when it was last written
- per account: presence of `.claude.json`, `.credentials.json`, and the launcher block

The important test: start a session under a launcher, exit, then re-run the health check. If the *home-directory* `.claude.json` timestamp updated, that version isn't fully isolating and you should fall back to a `USERPROFILE`-swapping wrapper instead.

### 2.4 Scope MCP servers per account

This is the strongest practical reason to run separate accounts rather than logging in and out. Add a work-only MCP server at user scope under the work account:

```powershell
claude-work mcp add --scope user my-internal-tool -- <command>
```

Because the personal account loads a different config directory entirely, that server does not exist for it. That's a structural guarantee, not a convention — better than relying on which folder you happened to launch from.

---

## 3. Managing Claude Code accounts over time

All destructive operations back up first. Backups live in `%USERPROFILE%\.claude-backups\<name>__<yyyyMMdd-HHmmss>\`, copied with `robocopy` rather than zipped, because transcript paths under `projects\` get deep enough to break `Compress-Archive`.

### 3.1 Migrate (rename) an account

Menu → **Migrate account** → pick the account → enter the new name.

1. Backs up the account
2. Moves `.claude-<old>` → `.claude-<new>`
3. Removes the old launcher block, writes the new one

Close any running session on that account first. Reload `$PROFILE` afterwards.

### 3.2 Restore from backup

Menu → **Restore account**. The list shows account name, backup date and size.

If an account of that name already exists, you get a clear warning and two options: overwrite (a safety backup is taken first) or restore under a different name. If the backup predates a token refresh, you may need to `/login` again.

### 3.3 Remove an account

Menu → **Remove account**. Requires typing the account name to confirm. Backs up, deletes the directory, removes the launcher block. The backup is retained, so this is reversible via Restore.

### 3.4 Recovering from a bad profile edit

Every write leaves `$PROFILE.<timestamp>.bak` next to your profile. To roll back:

```powershell
Get-ChildItem "$PROFILE.*.bak" | Sort-Object LastWriteTime -Descending | Select-Object -First 5
Copy-Item "<chosen backup>" $PROFILE -Force
. $PROFILE
```

Because each account lives in its own `#region ClaudeAccount:<name>` block, you can also just delete a block by hand — nothing else in your profile is ever rewritten.

---

## 4. How Claude Desktop isolation works

Claude Desktop is an Electron app, so it honours `--user-data-dir`. Each instance pointed at its own data directory gets its own account, chat history, MCP servers and settings — auth tokens included, since Electron stores all per-instance state under that directory.

Two Windows-specific wrinkles:

**Install type matters.** A standard per-user install exposes a launchable `claude.exe`. An MSIX (Store) install lives under `C:\Program Files\WindowsApps`, where Windows blocks launching executables directly — so a portable copy outside that folder is required. The script detects which case you're in.

**Versioned paths go stale.** Some installs expose only `app-<version>\claude.exe`, which changes on every update. The script's Re-sync mode repoints all shortcuts when that happens.

---

## 5. Setting up Claude Desktop instances

```powershell
pwsh -ExecutionPolicy Bypass -File .\Claude-Desktop-MultiProfile.ps1
```

Run **as Administrator only if** you have an MSIX install (the script tells you).

### 5.1 Create an instance

Menu → **New instance** → name it → pick an icon colour.

You get:

- `%APPDATA%\Claude-<name>` — the isolated profile
- `Desktop\Claude <name>.lnk` — shortcut with `--user-data-dir` and a generated coloured icon
- a portable copy at `C:\ClaudePortable`, if MSIX

Your existing Start-menu Claude keeps using `%APPDATA%\Claude` and stays on your current account, untouched.

### 5.2 First login — the step that breaks

Claude's login opens your browser and returns to the app via a `claude://` deep link. That link goes to whichever instance is currently running. If several are open, the login lands on the wrong one and both instances end up on the same account.

1. Close **all** Claude windows. Check the system tray (`^` near the clock) and end any leftover `claude.exe` in Task Manager.
2. Open **only** the new shortcut. Sign in. Let it fully load.
3. Now open your normal Claude — it should still be on the original account.

After that one clean handoff, both persist and can run simultaneously in any order.

### 5.3 Per-instance MCP configuration

Each instance reads `claude_desktop_config.json` from its own data directory:

```
%APPDATA%\Claude\claude_desktop_config.json          <- default instance
%APPDATA%\Claude-Work\claude_desktop_config.json     <- work instance
```

Same benefit as the CLI: corporate tooling is unreachable from the personal instance.

### 5.4 After a Claude Desktop update

Menu → **Re-sync**. For MSIX installs this re-mirrors the portable copy (which does not auto-update). For versioned installs it repoints every shortcut at the new executable. Logins and chat history are untouched — only the target path changes.

Run **List** at any time; it flags stale shortcuts.

### 5.5 Remove an instance

Menu → **Remove**. Deletes the shortcut and icon; asks separately about the profile data and requires typing the instance name before deleting it. Defaults to keeping data.

---

## 6. Isolation options for Claude Desktop, ranked

| Approach | Real boundary? | Persistent? | Verdict |
|---|---|---|---|
| `--user-data-dir` (this script) | No — state only | Yes | **The right answer.** Five minutes, no third-party trust. |
| Third-party GUI wrappers | No | Yes | Automates the same flag. Skip unless you dislike re-running Re-sync. |
| Windows Sandbox | Yes | **No** | Ephemeral by design — reinstall and re-auth every launch. Wrong tool. |
| Sandboxie-Plus | Yes | Yes | Genuine boundary, but Electron + `claude://` deep links break in exactly the ways that matter. |
| Second Windows user + `runas` | Yes | Yes | The only persistent OS-level boundary. Correct if your employer actually requires isolation. |
| Browser profile for one account | No | Yes | Zero-effort fallback. Costs you MCP servers and Cowork on the web side. |

---

## 7. Troubleshooting

**`claude-work` isn't recognised**
Reload the profile: `. $PROFILE`. If it's still missing, run **List** — it flags accounts whose launcher block is absent.

**Both CLI accounts show the same identity**
You logged in to both while both were waiting for the OAuth callback. Fix: `/logout` in one, close it, then log in to the other alone. Then run **Health check** to confirm the config directories really are separate.

**Both Desktop instances show the same account**
Same cause. Close everything (including the tray icon), open one instance alone, sign out and back in with the correct account, then start the other.

**Desktop shortcut fails with "Windows cannot access the specified device, path, or file"**
The shortcut points into `WindowsApps`. Run the Desktop script as Administrator so it can create the portable copy.

**Desktop shortcut opens the wrong (default) profile**
The `--user-data-dir` argument was lost — check the shortcut's Target field includes it, quoted. Re-sync rewrites it correctly.

**Claude Desktop updated and the shortcut no longer launches**
Run **Re-sync**.

**Something went wrong with my `$PROFILE`**
See §3.4. A timestamped backup was written before every change.

---

## 8. Reference

**Paths**

| Path | What |
|---|---|
| `%USERPROFILE%\.claude` | default, unmanaged CLI account |
| `%USERPROFILE%\.claude-<name>` | managed CLI account |
| `%USERPROFILE%\.claude-backups\` | CLI account backups |
| `$PROFILE.<timestamp>.bak` | PowerShell profile backups |
| `%APPDATA%\Claude` | default Desktop profile |
| `%APPDATA%\Claude-<name>` | managed Desktop profile |
| `%APPDATA%\ClaudeMultiInstance\` | Desktop instance registry + generated icons |
| `C:\ClaudePortable` | portable copy (MSIX installs only) |

**Commands**

| Command | Does |
|---|---|
| `claude-<name>` | launch Claude Code on that account |
| `claude-which` | show the active account for this shell |
| `claude-accounts` | table of all accounts |

**Environment variable**

`CLAUDE_CONFIG_DIR` — relocates every `~/.claude` path. Never set it persistently at User or Machine scope; that defeats per-shell switching.

**Official documentation**

- Claude Code settings and directory layout: <https://code.claude.com/docs/en/claude-directory>
- Environment variables: <https://code.claude.com/docs/en/env-vars>
