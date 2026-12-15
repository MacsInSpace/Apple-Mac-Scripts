# gh-install

Install the latest macOS build of anything on GitHub Releases: `owner/repo` in, app or tool out.

```sh
./gh-install.sh -n cli/cli                         # dry run: show how each asset scored
sudo ./gh-install.sh swiftDialog/swiftDialog --team PWA5E9TQ59
sudo ./gh-install.sh rxhanson/Rectangle --dock
sudo ./gh-install.sh BurntSushi/ripgrep             # CLI -> /usr/local/bin/rg
sudo ./gh-install.sh --file ~/Downloads/Thing.dmg   # same install logic, local file
```

**Jamf:** `$4` owner/repo, `$5` Team ID (optional), `$6` extra options, e.g. `--dock --dialog`

`./gh-install.sh -h` lists every option.

## How it picks the download

On this Mac (Apple silicon, detected via `hw.optional.arm64`, so Rosetta can't fool it):

| CPU in the asset name | score |
|---|---|
| this CPU (`arm64`/`aarch64`/`apple-silicon`, or `x86_64`/`x64`/`amd64`/`intel`) | 30 |
| universal (`universal`, or both CPUs named) | 25 |
| no CPU named | 20 |
| Intel-only on Apple silicon (only if nothing native exists and Rosetta is present) | 5 |

Then: +10 if the name says mac/macos/osx/darwin; type pkg +8, dmg +6, zip +4, tar +3, bare binary +2.
The highest score wins; on a tie the earlier asset wins.

Dropped outright: Windows/Linux/BSD/other OS builds, checksums, signatures, debug symbols, source, uninstallers,
and (when the release clearly has Mac builds) archives with no Mac hint, which are usually Linux.

## What it does with the download

- **pkg** -> `installer` (Team ID checked if `--team`, otherwise logged so you can pin it)
- **dmg / zip / tar** -> pkgs inside win; else every `.app` -> /Applications; else nested dmg/zip; else Mach-O CLI binaries -> /usr/local/bin
- **bare binary** -> /usr/local/bin/<repo name>
- **Everything it installs is made runnable**, including apps a pkg drops (found via the pkg's receipts):
  quarantine is stripped, so Gatekeeper never says "can't be opened" or "damaged", even for apps that aren't notarized.
  Apps or tools with no valid signature are ad-hoc signed, because Apple silicon kills unsigned arm64 code.
  A valid developer signature is never replaced. `--no-adhoc` turns signing off.
- `sudo ./gh-install.sh --fix /Applications/Foo.app ~/bin/tool` does just that step for things already installed
- **Uninstallers are never run or copied.** It checks the file name, the app's bundle name and bundle ID, and a pkg's own title.
- sha256 checked against GitHub's published digest
- a running app is asked to quit, replaced, then reopened
- `--dialog` shows a swiftDialog progress window, except when Jamf Setup Manager, DEPNotify or IBM Notifier is running (they already show progress); swiftDialog isn't even installed then
- a receipt in `/Library/Application Support/gh-install/` lets re-runs skip unchanged versions (`--force` overrides)
- if the API is rate-limited it scrapes the release page; set `GITHUB_TOKEN` to avoid that
- log: `/var/log/gh-install.log`
