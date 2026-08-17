# Managing Multiple OpenAI Codex Accounts on Windows 11

Running a personal and an employer-provided Codex account side by side on a single Windows user account — CLI and desktop app, both concurrently.

This guide is written for the **MSIX (Microsoft Store) build** of the Codex desktop app. The mechanism differs substantially from an unpackaged install, and most of the difficulty here comes from that.

## Scripts

| Script | Purpose |
|---|---|
| `Codex-Account-Manager.ps1` | Create and manage CLI accounts (`codex-<name>` launcher functions) |
| `Codex-Desktop-Launchers.ps1` | Create desktop shortcuts that run the packaged app per profile |
| `Codex-Migrate-Profile.ps1` | Move history/plugins/sessions between profiles, preserving credentials |
| `Codex-Desktop-Diagnose.ps1` | Inspect the install and report what's possible before you change anything |

All are PowerShell 5.1-compatible. Run with `powershell -ExecutionPolicy Bypass -File .\<script>.ps1`. None require admin.

---

## 0. Before you start

**Check your employer's policy.** Running a personal account alongside a corporate one on managed hardware is trivial technically and sensitive organisationally.

**What isolation you get.** Everything here separates *local state* — credentials, sessions, config, history. It is not a security boundary: every profile runs as your Windows user with full filesystem access. It is not an account boundary on OpenAI's side either; it only determines which token is presented.

---

## 1. How isolation works

### CLI

Codex CLI keeps all persistent state under one root, `CODEX_HOME`, defaulting to `%USERPROFILE%\.codex`:

`auth.json` (credentials) · `config.toml` · `history.jsonl` · `sessions/` · `memories/` · `plugins/` · `skills/` · `logs/` · SQLite state databases

Point `CODEX_HOME` at a different directory per account and you get independent installs sharing one binary. There is no built-in `--auth-profile` flag; `CODEX_HOME` is the whole multi-account story.

### Desktop app (MSIX)

Two mechanisms are required, not one:

| Mechanism | Isolates |
|---|---|
| `CODEX_HOME` | auth, config, sessions, history — the account |
| `--user-data-dir` | the Electron profile — and therefore the *window* |

Three facts make this work, each verified empirically rather than assumed:

1. The package declares `EntryPoint: Windows.FullTrustApplication` — an ordinary Electron app in an MSIX wrapper. So `Invoke-CommandInDesktopPackage` can launch its executable with arguments, **unelevated**, bypassing the `WindowsApps` ACL.
2. **`Invoke-CommandInDesktopPackage` does not propagate the calling process's environment.** Setting `$env:CODEX_HOME` in the launcher is silently ignored. The variable must be set *inside* the package context — which is why the generated launcher starts the app via `cmd.exe`.
3. Electron's single-instance lock is keyed to `--user-data-dir`, so a distinct user-data directory yields a genuinely separate window **even though the manifest does not declare `SupportsMultipleInstances`**. Shell activation is single-instance; a directly-spawned process is not.

Point 2 is the one that bites. If both windows show the same account, that's almost always the cause.

### What does *not* work on MSIX

- A `.cmd` or `.lnk` that sets `CODEX_HOME` and launches via shell activation — the broker doesn't inherit environment.
- A "portable copy" of the package payload — it loses package identity.
- Launching `app\ChatGPT.exe` directly from `WindowsApps` — blocked by ACL.

---

## 2. Diagnose first

Read-only. Writes a timestamped Markdown report next to itself.

```powershell
.\Codex-Desktop-Diagnose.ps1
```

Sections worth reading: **Manifest** (entry point, aliases, instancing), **CLI provenance** (whether your `codex` binary comes from the package or npm — they're independent), **Runtime framework** (Electron markers), **Package container state**, and **CODEX_HOME inventory** with per-directory sizes and migration hazards.

Optional live tests, with the app closed:

```powershell
.\Codex-Desktop-Diagnose.ps1 -Probe
```

Probe A checks whether the app honours a User-scope `CODEX_HOME`; it restores your previous value in a `finally` block.

---

## 3. Set up CLI accounts

```powershell
.\Codex-Account-Manager.ps1
```

**Add account** → name it (`work`, `personal`). The script:

1. Creates `%USERPROFILE%\.codex-<name>`, or **adopts** the directory if it already exists (reporting size and login status first) — which is what you want if a desktop launcher created it earlier
2. Backs up `$PROFILE` to `$PROFILE.<timestamp>.bak`
3. Writes a `codex-<name>` function inside a `#region CodexAccount:<name>` block
4. Adds `codex-which` / `codex-accounts` helpers if absent

Then:

```powershell
. $PROFILE
codex-work
codex-work login
```

> Log in to one account at a time. The OAuth callback returns to whichever process is waiting.

Daily use:

```powershell
codex-work         # work account
codex-personal       # personal account
codex-which          # which account is this shell on?
codex-accounts       # table of all accounts
```

A bare `codex` uses the default `~/.codex` — a third, unmanaged profile. Run `codex-which` before anything consequential.

### Verify

**Health check** reports whether `CODEX_HOME` is set *persistently* at User or Machine scope. That's the main CLI failure mode: a persistent value overrides every launcher function and silently collapses all accounts into one. To clear it:

```powershell
[Environment]::SetEnvironmentVariable('CODEX_HOME', $null, 'User')
```

### MCP servers are per-account automatically

User-level MCP servers live in `config.toml` inside `CODEX_HOME`:

```powershell
codex-work mcp add my-internal-tool -- <command>
codex-work mcp list
```

Caveat: a **trusted project's** `.codex/config.toml` still layers on top. `CODEX_HOME` isolates credentials and state, not project overrides. Mark a project untrusted to make Codex skip them.

---

## 4. Set up desktop profiles

```powershell
.\Codex-Desktop-Launchers.ps1 -Action New -Name work
```

Creates:

- `%USERPROFILE%\.codex-<name>` — the `CODEX_HOME` (shared with the CLI account of the same name, which is usually what you want)
- `%LOCALAPPDATA%\CodexUserData-<name>` — the Electron profile
- `%APPDATA%\CodexMultiProfile\launchers\codex-<name>.ps1` — the launcher
- `Desktop\Codex <name>.lnk` — shortcut with a generated coloured circle icon

To point at an existing `CODEX_HOME` explicitly:

```powershell
.\Codex-Desktop-Launchers.ps1 -Action New -Name personal -CodexHome "$env:USERPROFILE\.codex"
```

**No re-sync after Codex updates.** The launcher resolves the package path via `Get-AppxPackage` at launch time, so the version-stamped install folder changing doesn't matter.

### Retire the stock Start-menu tile

Give **both** accounts explicit launchers and unpin the tile. The tile has no explicit `CODEX_HOME`, so it inherits the system default — the exact ambiguity that makes misdiagnosis easy. It also uses a different Electron profile (`%APPDATA%\Codex\web\Codex`) from the launchers, so it isn't symmetric with them.

### Verify isolation properly

Do this before trusting it. Close all Codex windows, then:

```powershell
$t = Get-Date
```

Open **only** the new shortcut, let it load, then:

```powershell
"$env:USERPROFILE\.codex", "$env:USERPROFILE\.codex-work" | ForEach-Object {
    [pscustomobject]@{
        Profile = Split-Path $_ -Leaf
        Touched = @(Get-ChildItem $_ -Recurse -File -Force -EA SilentlyContinue |
                    Where-Object { $_.LastWriteTime -gt $t }).Count
    }
} | Format-Table -AutoSize
```

**Pass:** writes under `.codex-work`, zero under `.codex`. If it's the other way round, see §7.

Confirm the windows are separate instances:

```powershell
Get-Process | Where-Object { $_.Name -match 'Codex|ChatGPT' } |
  ForEach-Object {
    $c = (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)").CommandLine
    if ($c -match '--user-data-dir="?([^"]+?)"?(\s|$)') { $Matches[1] }
  } | Sort-Object -Unique
```

Two distinct paths = two independent instances.

### Remove a launcher

```powershell
.\Codex-Desktop-Launchers.ps1 -Action Remove
```

Deletes the shortcut, launcher and icon only. **Profile data is kept** unless you pass `-DeleteData` *and* type `DELETE <name>` when prompted.

---

## 5. Migrating history between profiles

For when an old profile holds the history but a new one holds the correct login.

```powershell
.\Codex-Migrate-Profile.ps1                                    # dry run, changes nothing
.\Codex-Migrate-Profile.ps1 -Execute                           # copy
.\Codex-Migrate-Profile.ps1 -Execute -PruneSource              # copy, then clear the source
```

Close the desktop app **and** all CLI sessions first — the preflight refuses otherwise, because SQLite databases are copied and copying them mid-write corrupts them.

Three categories:

- **Moves** — `sessions`, `archived_sessions`, `memories`, `plugins`, `skills`, `rules`, `attachments`, `visualizations`, `vendor_imports`, `dictation-history`, `sqlite/`, the `.sqlite` databases (main files only, never `-wal`/`-shm`), `config.toml`, `AGENTS.md`, `history.jsonl`, `session_index.jsonl`, `.codex-global-state.json`
- **Never copied** — `auth.json`, `installation_id`, `cap_sid`, `version.json`, `.sandbox-secrets`. The target's `auth.json` is SHA256-fingerprinted before the copy and re-verified after; if anything alters it, the script restores it from a vault automatically.
- **Skipped** — `.tmp`, `.sandbox-bin`, `cache`, `log`, locks, orphaned `.tmp-*` files. Typically ~500 MB of regenerable bulk.

It also lists anything it couldn't classify, so a future Codex version adding new state doesn't silently get left behind.

`-PruneSource` **renames** moved items into `_migrated-to-<target>__<timestamp>\` inside the source rather than deleting them. Fully reversible. Delete that folder only once both profiles are verified.

**Prune removes tooling too** — `plugins`, `skills`, `rules`, `config.toml`, `AGENTS.md`, `keybindings.json`. If you want those in both profiles, copy them back from the quarantine afterwards:

```powershell
$q = "$env:USERPROFILE\.codex\_migrated-to-.codex-work__<timestamp>"
'plugins','skills','rules','config.toml','AGENTS.md','keybindings.json' | ForEach-Object {
    $src = Join-Path $q $_
    if (Test-Path $src) { Copy-Item $src "$env:USERPROFILE\.codex\" -Recurse -Force }
}
```

### Credentials are a separate concern

Migration never touches `auth.json` in either profile. So if both profiles show the same account afterwards, **that is a login question, not a migration failure.** Check what's actually signed in where:

```powershell
"$env:USERPROFILE\.codex", "$env:USERPROFILE\.codex-work" | ForEach-Object {
    $a = Join-Path $_ 'auth.json'
    [pscustomobject]@{
        Profile  = Split-Path $_ -Leaf
        AuthHash = if (Test-Path $a) { (Get-FileHash $a).Hash.Substring(0,12) } else { '(none)' }
        Sessions = @(Get-ChildItem "$_\sessions" -Recurse -File -EA SilentlyContinue).Count
        SizeMB   = [math]::Round((@(Get-ChildItem $_ -Recurse -File -Force -EA SilentlyContinue) |
                    Measure-Object Length -Sum).Sum / 1MB, 1)
    }
} | Format-Table -AutoSize
```

Different hashes do **not** prove different accounts — two logins to the same account produce different token files. To separate them, log out and back in on the profile that's wrong:

```powershell
codex-which        # confirm which profile this shell targets FIRST
codex logout
codex login
```

---

## 6. Recommended end state

| Surface | Profile | Entry point |
|---|---|---|
| CLI personal | `~/.codex` | bare `codex`, or a `codex-personal` launcher |
| CLI work | `~/.codex-work` | `codex-work` |
| Desktop personal | `~/.codex` | `Codex personal` shortcut |
| Desktop work | `~/.codex-work` | `Codex work` shortcut |

Each `CODEX_HOME` is shared between the CLI and desktop app for that account, so you sign in once per account. No ambiguous entry points; the stock tile unpinned.

---

## 7. Troubleshooting

### Both desktop windows show the same account

The most common failure, and almost always cause 2 from §1. Check the generated launcher:

```powershell
Get-Content "$env:APPDATA\CodexMultiProfile\launchers\codex-work.ps1" |
  Select-String -Pattern 'CODEX_HOME|cmd.exe'
```

**Correct:** a `set "CODEX_HOME=..."` line inside a `cmd.exe` invocation.
**Broken:** a bare `$env:CODEX_HOME = ...` assignment — that's ignored by the package. Regenerate with a current `Codex-Desktop-Launchers.ps1`.

Verify the generator itself is current (expect `1`):

```powershell
(Select-String -Path .\Codex-Desktop-Launchers.ps1 -Pattern 'cmd\.exe sets CODEX_HOME' -AllMatches).Matches.Count
```

Then prove the variable reaches the package context — this launches `cmd.exe` in the package and dumps its environment, no app involved:

```powershell
$pkg = Get-AppxPackage | Where-Object { $_.Name -match 'Codex' } | Select-Object -First 1
$log = "$env:TEMP\codex-env-probe.txt"
Remove-Item $log -Force -EA SilentlyContinue
$inner = '/c set "CODEX_HOME=C:\Users\<you>\.codex-work" && set > "{0}"' -f $log
Invoke-CommandInDesktopPackage -PackageFamilyName $pkg.PackageFamilyName -AppId App `
  -Command "$env:SystemRoot\System32\cmd.exe" -Args $inner
Start-Sleep -Seconds 3
Select-String -Path $log -Pattern 'CODEX'
```

The variable appearing confirms the mechanism; the problem is then the launcher, not the package.

Third possibility: an instance was already running when you launched, absorbing the activation. Always check with `Get-Process`, not the tray.

### Only one system-tray icon, but two taskbar windows

Expected. The tray icon registers against **package identity**, which both instances share, so Windows deduplicates it. Consequences: tray click raises only one instance; tray "Quit" may close only its owner; notifications are attributed ambiguously. Use the taskbar or Alt-Tab, and verify shutdown with `Get-Process` before migrating.

There's no fix short of separate package identities, which MSIX doesn't allow within one package family.

### `codex-which` / `codex-work` not recognised

Those come from `Codex-Account-Manager.ps1`, which is separate from the desktop launchers. Run it, add the accounts, then `. $PROFILE`. Check what exists:

```powershell
Get-Command codex-* -CommandType Function | Select-Object Name
Select-String -Path $PROFILE -Pattern 'CodexAccount:' | Select-Object LineNumber, Line
```

### Every CLI launcher opens the same account

A persistent `CODEX_HOME` at User or Machine scope. Run **Health check**; it detects this specifically.

### Script errors after editing

Two classes accounted for in the current scripts, worth knowing if you modify them:

- **`Cannot overwrite variable HOME`** — `$home`, `$host`, `$input`, `$error`, `$args`, `$pwd`, `$profile`, `$matches` are read-only automatics. Don't assign to them.
- **`The property 'Count' cannot be found`** — under `Set-StrictMode -Version Latest`, `Measure-Object` on an empty pipeline returns `$null`, so `$m.Count` throws. Wrap collections in `@()` and guard `Measure-Object` results.

Parse-check before running. Note this validates against the host you invoke it with — use `powershell` to prove 5.1 compatibility:

```powershell
$errs = $null
[void][System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path .\script.ps1).Path, [ref]$null, [ref]$errs)
$errs
```

### `??` / ternary parse errors

`powershell` is Windows PowerShell 5.1; `pwsh` is 7.x. Null-coalescing and ternaries are 7-only. These scripts avoid both deliberately.

### Accidentally deleted a profile

`Codex-Migrate-Profile.ps1` vaults credentials and backs up the target before copying:

```powershell
Get-ChildItem "$env:USERPROFILE\.codex-backups" -Directory |
  Select-Object Name, LastWriteTime | Sort-Object LastWriteTime -Descending
```

An `auth-vault__<timestamp>\target-auth.json` restores the login without re-authenticating:

```powershell
New-Item -ItemType Directory -Force -Path "$env:USERPROFILE\.codex-work" | Out-Null
Copy-Item "$env:USERPROFILE\.codex-backups\auth-vault__<timestamp>\target-auth.json" `
          "$env:USERPROFILE\.codex-work\auth.json" -Force
```

If you pruned, the source data is in `_migrated-to-*__<timestamp>\` — move it back out.

### A project overrides account settings

Project-level `.codex/config.toml` in a trusted repo, by design. Mark the project untrusted to skip it.

---

## 8. Reference

### Paths

| Path | What |
|---|---|
| `%USERPROFILE%\.codex` | default `CODEX_HOME` — used by bare `codex` and the stock tile |
| `%USERPROFILE%\.codex-<name>` | managed account / desktop profile `CODEX_HOME` |
| `%USERPROFILE%\.codex-backups\` | account + migration backups, credential vaults |
| `$PROFILE.<timestamp>.bak` | PowerShell profile backups |
| `%LOCALAPPDATA%\CodexUserData-<name>` | Electron profile for a managed desktop launcher |
| `%APPDATA%\CodexMultiProfile\` | launcher registry, generated launchers, icons |
| `%APPDATA%\Codex\web\Codex` | Electron profile used by the stock tile |
| `%LOCALAPPDATA%\Packages\OpenAI.Codex_<hash>\` | MSIX container (mostly dormant; state lives in `CODEX_HOME`) |
| `<repo>\.codex\config.toml` | project config — layers on top, not isolated |

### Commands

| Command | Does |
|---|---|
| `codex-<name>` | launch Codex CLI on that account |
| `codex-<name> login` | sign that account in |
| `codex-<name> exec "..."` | non-interactive run on that account |
| `codex-which` | active account for this shell |
| `codex-accounts` | table of all accounts |

### Environment variable

`CODEX_HOME` — relocates all Codex persistent state. Shared by CLI, IDE extension and desktop app. **Never set it persistently at User or Machine scope**; that overrides every launcher and collapses all accounts into one.

### Links

- Codex CLI: <https://github.com/openai/codex>
- Multi-account feature request (why `CODEX_HOME` is the current answer): <https://github.com/openai/codex/issues/4432>
- Windows app install-location discussion: <https://github.com/openai/codex/discussions/21742>
-
