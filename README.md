# mbentley/reprepro

A Docker image for running a small, signed apt repository with [reprepro](https://salsa.debian.org/debian/reprepro). It runs one-shot commands (`docker run --rm ...`) with no long-running daemon, and any web server can serve the result as static files.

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

| Mount     | Contents                                                                                                                                 |
|-----------|------------------------------------------------------------------------------------------------------------------------------------------|
| `/repo`   | `conf/` (reprepro config), `db/` (reprepro state), `gnupg/` (**private signing key**), `incoming/` (upload drop zone). Never serve this. |
| `/public` | `dists/`, `pool/`, `apt-key.asc`. Your web server's document root.                                                                       |

`db/` and `/public/pool/` must stay consistent with each other. If you restore one from a backup, restore the other from the same point in time.

Run the container as the user that owns the state directory (`--user "$(id -u):$(id -g)"`). gpg refuses to use a `gnupg/` directory it doesn't own. Everything written to `/public` is world-readable (umask 022), so the web server can read it.

If the public directory is group-writable rather than owned by you (e.g. owned by `www-data`, mode `2770`), add `--group-add "$(stat -c %g /srv/apt-repo/public)"`. `docker run --user` drops your supplementary groups, so without it the container can't write there even when your host user is in that group.

## Build

```sh
docker build --pull -t mbentley/reprepro .
```

## One-time setup

```sh
docker run --rm --user "$(id -u):$(id -g)" \
  -v /srv/apt-repo/state:/repo \
  -v /srv/apt-repo/public:/public \
  -e REPO_ORIGIN=my-repo -e REPO_LABEL=my-repo-label \
  mbentley/reprepro init
```

`init` is idempotent. It creates the directories, generates a passphraseless ed25519 signing key (only if `gnupg/` has none), writes `conf/distributions` (only if missing), exports the public key to `/public/apt-key.asc`, and publishes empty, signed indexes.

You can override these environment variables on the first `init`. After that, edit `conf/distributions` directly and run `export`:

| Variable             | Default                              |
|----------------------|--------------------------------------|
| `REPO_CODENAMES`     | `trixie` (space-separated)           |
| `REPO_ARCHITECTURES` | `amd64` (space-separated)            |
| `REPO_COMPONENTS`    | `main`                               |
| `REPO_ORIGIN`        | `apt-repo`                           |
| `REPO_LABEL`         | `apt-repo`                           |
| `REPO_DESCRIPTION`   | `Personal packages`                  |
| `GPG_KEY_UID`        | `<label> apt repository signing key` |
| `PUBLIC_KEY_FILE`    | `apt-key.asc`                        |

**Back up the private key** somewhere other than `repo-host`, too. If you lose it, every client has to be re-keyed:

```sh
docker run --rm --user "$(id -u):$(id -g)" -v /srv/apt-repo/state:/repo \
  mbentley/reprepro gpg --armor --export-secret-keys > apt-repo-signing-key.asc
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

Copy the `.deb` into `incoming/`, then `include` it by its bare filename. Once it's added to the repo, the file is removed from `incoming/`:

```sh
scp example_1.0.0-1_amd64.deb repo-host:/srv/apt-repo/state/incoming/
ssh repo-host docker run --rm --user '$(id -u):$(id -g)' \
  -v /srv/apt-repo/state:/repo -v /srv/apt-repo/public:/public \
  mbentley/reprepro include trixie example_1.0.0-1_amd64.deb
```

Paths that contain a `/` are used as-is (from inside the container) and are not removed.

reprepro keeps **one version per package per codename**, so including a newer version replaces the old one. It also refuses to add a different file under a version that's already in the repo, so every rebuild needs a new, higher version.

## Other commands

```sh
... mbentley/reprepro list trixie
... mbentley/reprepro remove trixie <package>
... mbentley/reprepro export              # after editing conf/distributions
... mbentley/reprepro reprepro <args>     # anything else; basedir/outdir preset
... mbentley/reprepro shell
```

**Adding another distro or architecture:** append a stanza to (or extend `Architectures:` in) `conf/distributions` in the state directory, then run `export`.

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
apt policy <package>   # should list http://apt.example.com trixie/main
```

For unattended-upgrades, add the repo's origin (`REPO_ORIGIN`) to `Unattended-Upgrade::Origins-Pattern`:

```text
"origin=my-repo,label=my-repo,codename=trixie";
```
