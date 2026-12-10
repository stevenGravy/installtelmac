# installtelmac.sh

`installtelmac.sh` is a bash script that downloads and installs the Teleport `.pkg` for macOS from `cdn.teleport.dev`, after checking its SHA-256 checksum.
Before v17, `tsh` and `tctl` came in their own signed pkg. For those versions the script installs it after Teleport, so you get the signed `tsh` that enables Touch ID. From v17 the Teleport pkg includes it.

You can install a specific version, match the version a Teleport proxy runs, or use interactive mode to see what's installed and pick an upgrade.

## To install:

```bash
git clone https://github.com/stevenGravy/installtelmac
cd installtelmac
chmod +x installtelmac.sh
sudo cp installtelmac.sh /usr/local/bin
```

Copy `installtelmac.sh` to `/usr/local/bin` or another path. The script uses only tools that ship with macOS. It no longer needs `jq`.

## Example usage:

`installtelmac.sh --help` shows all the options.

### Interactive mode

Run it with no options, then answer `y`:

```bash
installtelmac.sh
```

Or go straight there:

```bash
installtelmac.sh --interactive
```

Interactive mode:

1. Shows the Teleport version and edition you have installed.
2. Reads the official list of releases from the [Teleport download page](https://goteleport.com/download/), including which major versions are still supported.
3. Asks which cluster to compare with. It suggests the one from `$TELEPORT_PROXY` or your current `tsh` profile. Press Enter to use it, type another proxy address, or type `none`.
4. Lists the upgrades: the latest patch of your minor version, the latest release of your major version, the latest release of each newer major version, and the release that matches your cluster. It marks one as recommended. Only versions newer than what's installed are listed, because the macOS installer can't downgrade Teleport.
5. Installs the one you pick. You can also type in a version.

```
Installed:  Teleport Enterprise 18.9.2
Checking https://goteleport.com/download/ for releases...
Releases:   newest is 19.0.3; Teleport supports v19, v18
Cluster to compare with [teleport.example.com:443] (Enter to use it, 'none' to skip, or another proxy):
Cluster:    teleport.example.com:443 runs 18.11.13

Upgrades for Teleport Enterprise 18.9.2:
  1) 18.11.13  matches your cluster  <- recommended
  2) 18.11.16  latest v18 release
  3) 19.0.3    newest v19 (major upgrade), newer than your cluster, so upgrade the cluster first

tsh and tctl can be one major version older than the cluster, but not newer.

  m) enter a version
  q) quit
Choose [1]:
```

The recommendation follows your cluster's major version, because `tsh` and `tctl` must not be on a newer major version than the cluster. If the cluster runs a dev or release-candidate build, which isn't on the CDN, it recommends the newest release of that major version instead. Without a cluster, it recommends the latest release of your current major version, or the next supported major version if yours is no longer supported. If you're already on or past your cluster's version, nothing is recommended.

### Downgrades

The macOS installer can't downgrade Teleport. It won't replace `tsh.app` or `tctl.app` with an older version, so an older install would leave the newer `tsh` in place. So the script never offers an older version. If you ask for one with `--version`, `--proxy` or by typing it in, it stops before downloading anything and prints the commands to [uninstall Teleport](https://goteleport.com/docs/installation/uninstall-teleport/) first:

```bash
sudo rm -f /usr/local/bin/tbot /usr/local/bin/tctl /usr/local/bin/teleport /usr/local/bin/tsh /usr/local/bin/fdpass-teleport /usr/local/bin/teleport-update
sudo rm -rf /Applications/tsh.app /Applications/tctl.app
```

Then run the script again. It compares against the newest of `teleport`, `tsh`, `tsh.app` and `tctl.app`, so a leftover newer `tsh.app` still counts. Reinstalling the version you already have is allowed.

### Check for upgrades without installing

```bash
installtelmac.sh --check
installtelmac.sh --check --proxy teleport.example.com
```

### Specific version
```bash
installtelmac.sh --version 18.11.16
installtelmac.sh -v 18.11.16
```

### Install to match a given proxy
```bash
installtelmac.sh --proxy teleport.example.com
installtelmac.sh -p teleport.example.com
```

### Install with community package (default is enterprise)
```bash
installtelmac.sh --version 18.11.16 --community
```

### See what would be installed
`--dry-run` (`-n`) checks that the packages and checksums exist, and prints the install steps without downloading or installing anything.

```bash
installtelmac.sh --version 18.11.16 --dry-run
```

## Options

| Option | Description |
| --- | --- |
| `-v`, `--version VERSION` | Install a specific version, e.g. `18.11.16` |
| `-p`, `--proxy HOST` | Install the version a Teleport proxy runs. With `--interactive` or `--check`, the cluster to compare with |
| `-i`, `--interactive` | Show the installed version and the upgrades available, then pick one to install |
| `--check` | Show the installed version and the upgrades available, then exit |
| `-e`, `--enterprise` | Install Teleport Enterprise (the default) |
| `--community`, `--oss` | Install Teleport Community Edition |
| `--no-checksum` | Don't check the SHA-256 of downloaded packages |
| `--no-tsh-pkg` | Don't install the separate `tsh` package (before v17) |
| `-n`, `--dry-run` | Check the packages exist and show what would be installed |
| `-h`, `--help` | Show help |

Options take their value either as the next argument or after `=`, for example `--version=18.11.16`.

The older forms still work, so existing scripts don't need to change: `-e true|false`, `-c true|false` and `-i true|false`. `-i` followed by `true` or `false` is the old tsh-pkg option. `-i` on its own starts interactive mode.

## When something goes wrong

Every download and lookup reports what failed and stops with a non-zero exit code. Nothing is installed after a failure, and the temporary download directory is removed however the script ends, including Ctrl-C.

- **Release list:** says whether goteleport.com couldn't be reached (DNS, refused connection, timeout or TLS), answered with an HTTP error, returned an empty page, or returned something that isn't the download page, such as a captive portal. It also says when the page's release data has changed format or is missing its versions. `--check` stops. Interactive mode carries on without recommendations and lets you type a version, defaulting to your cluster's version.
- **Proxy:** says whether the proxy couldn't be reached, had a TLS problem, isn't a Teleport proxy, or reported a version the script doesn't understand. `--proxy` installs stop. Interactive mode asks for another proxy, and `--check` carries on without the cluster.
- **Packages:** says whether a package or checksum doesn't exist for that version, the CDN couldn't be reached, the checksum file isn't a SHA-256, or the download failed part way, stalled, came back empty or doesn't match its checksum.
- **Prompts:** at end of input (Ctrl-D) interactive mode stops. It doesn't take the default answer.

Short requests retry transient failures twice. Package downloads retry three times, and give up if they stay under 1 KB/s for a minute.

## Environment

| Variable | Default | Use |
| --- | --- | --- |
| `INSTALLTELMAC_RELEASES_URL` | `https://goteleport.com/download/` | Page to read the release list from |
| `INSTALLTELMAC_CDN_URL` | `https://cdn.teleport.dev` | Where to download packages and checksums from |
| `INSTALLTELMAC_APPS_DIR` | `/Applications` | Where to look for `tsh.app` and `tctl.app`. Only useful for testing |

Installing a `.pkg` needs sudo.
