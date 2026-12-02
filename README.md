# mbentley/apt-repo

A Docker image for running a small, signed apt repository with `apt-ftparchive` (from `apt-utils`) and `gpg`. It runs one-shot commands (`docker run --rm ...`) with no long-running daemon, and any web server can serve the result as static files.

There is no database. The `.deb` files under `pool/` are the repo. Every command regenerates and re-signs the indexes from whatever is there, and **every version you publish is kept** until you remove it, so clients can pin or downgrade with `apt install <package>=<version>`.

The examples below use these placeholders. Substitute your own:

| Placeholder            | Meaning                                                  |
|------------------------|----------------------------------------------------------|
| `/srv/apt-repo/state`  | host directory for the repo's private state              |
| `/srv/apt-repo/public` | host directory your web server serves                    |
| `repo-host`            | the machine that runs this container and the web server  |
| `apt.example.com`      | the hostname clients use to reach the repo               |
| `my-repo`              | the name for the repo's keyring/sources files on clients |

## Layout

The image keeps the repo's private state apart from what gets served, as two mounts:

| Mount     | Contents                                                                                                   |
|-----------|------------------------------------------------------------------------------------------------------------|
| `/repo`   | `repo.conf` (settings), `gnupg/` (**private signing key**), `incoming/` (upload drop zone). Never serve this. |
| `/public` | `dists/`, `pool/`, `apt-key.asc`. Your web server's document root.                                         |

Packages are stored per codename as `pool/<codename>/<component>/<prefix>/<source>/<package>_<version>_<arch>.deb`. Files are renamed to that canonical name whatever they were uploaded as.

To back up the repo, copy `/public` and the signing key. Nothing else holds state, and you can rebuild the indexes at any time with `export`.

Run the container as the user that owns the state directory (`--user "$(id -u):$(id -g)"`). gpg refuses to use a `gnupg/` directory it doesn't own. Everything written to `/public` is world-readable (umask 022), so the web server can read it.

If the public directory is group-writable rather than owned by you (e.g. owned by `www-data`, mode `2770`), add `--group-add "$(stat -c %g /srv/apt-repo/public)"`. `docker run --user` drops your supplementary groups, so without it the container can't write there even when your host user is in that group.

## Build

```sh
docker build --pull -t mbentley/apt-repo .
```

## One-time setup

```sh
docker run --rm --user "$(id -u):$(id -g)" \
  -v /srv/apt-repo/state:/repo \
  -v /srv/apt-repo/public:/public \
  -e REPO_ORIGIN=my-repo \
  mbentley/apt-repo init
```

`init` is idempotent. It creates the directories, generates a passphraseless ed25519 signing key (only if `gnupg/` has none), writes `repo.conf` (only if missing), exports the public key to `/public/apt-key.asc`, and publishes empty, signed indexes.

You can override these environment variables on the first `init`. After that, edit `repo.conf` in the state directory and run `export`:

| Variable             | Default                              |
|----------------------|--------------------------------------|
| `REPO_CODENAMES`     | `trixie` (space-separated)           |
| `REPO_ARCHITECTURES` | `amd64` (space-separated)            |
| `REPO_COMPONENT`     | `main`                               |
| `REPO_ORIGIN`        | `apt-repo`                           |
| `REPO_LABEL`         | same as `REPO_ORIGIN`                |
| `REPO_DESCRIPTION`   | `Personal packages`                  |
| `GPG_KEY_UID`        | `<label> apt repository signing key` |
| `PUBLIC_KEY_FILE`    | `apt-key.asc`                        |

`repo.conf` also records `REPO_SIGN_KEY`, the fingerprint used to sign.

**Back up the private key** somewhere other than `repo-host`, too. If you lose it, every client has to be re-keyed:

```sh
docker run --rm --user "$(id -u):$(id -g)" -v /srv/apt-repo/state:/repo \
  mbentley/apt-repo gpg --armor --export-secret-keys > apt-repo-signing-key.asc
```

## Web server

Point a static vhost's document root at the public directory. nginx example:

```nginx
server {
  listen 80;
  server_name apt.example.com;
  root /srv/apt-repo/public;

  # optional: browsable directory listings
  autoindex on;

  # optional: show the public key in a browser instead of downloading it
  location = /apt-key.asc {
    default_type text/plain;
  }
}
```

Plain HTTP is fine. apt checks the `InRelease` signature against the key pinned on each client, whatever the transport.

## Publishing packages

Copy the `.deb` into `incoming/`, then `include` it by its bare filename. Once it's published, the file is removed from `incoming/`:

```sh
scp example_1.0.0-1_amd64.deb repo-host:/srv/apt-repo/state/incoming/
ssh repo-host docker run --rm --user '$(id -u):$(id -g)' \
  -v /srv/apt-repo/state:/repo -v /srv/apt-repo/public:/public \
  mbentley/apt-repo include trixie example_1.0.0-1_amd64.deb
```

Paths that contain a `/` are used as-is (from inside the container) and are not removed. You can include several files in one command. They're all checked before any of them is added.

`include` refuses a file when:

- the same package, version and architecture is already in that codename with **different** contents. Rebuilds need a new, higher version. Re-including an identical file is a no-op, so retried CI jobs are safe.
- its architecture isn't in `REPO_ARCHITECTURES`. `Architecture: all` packages go into every architecture's index.
- the codename isn't in `REPO_CODENAMES`.

Commands that change the repo take a lock in the state directory, so overlapping jobs wait for each other instead of interleaving.

## Other commands

```sh
... mbentley/apt-repo list [<codename>]                   # every version of every package
... mbentley/apt-repo remove trixie <package>=<version>   # remove one version
... mbentley/apt-repo remove trixie <package>             # remove every version
... mbentley/apt-repo export                              # regenerate + re-sign all indexes
... mbentley/apt-repo shell
```

`remove` accepts versions with or without the epoch.

**Adding another codename or architecture:** add it to `REPO_CODENAMES` or `REPO_ARCHITECTURES` in `repo.conf`, then run `export`. Removing one from `repo.conf` stops publishing it but leaves its `dists/<codename>` and `pool/<codename>` in place for you to delete.

## Client setup

```sh
sudo curl -fsSL http://apt.example.com/apt-key.asc \
  | sudo gpg --dearmor -o /etc/apt/keyrings/my-repo.gpg
```

`/etc/apt/sources.list.d/my-repo.sources`:

```text
Types: deb
URIs: http://apt.example.com/
Suites: trixie
Architectures: amd64
Components: main
Signed-By: /etc/apt/keyrings/my-repo.gpg
```

```sh
sudo apt update
apt policy <package>                   # lists every published version
sudo apt install <package>=<version>   # install, or downgrade to, a specific one
```

For unattended-upgrades, add the repo's origin (`REPO_ORIGIN`) to `Unattended-Upgrade::Origins-Pattern`:

```text
"origin=my-repo,label=my-repo,codename=trixie";
```
