# Paketo Buildpack for Apt

## Buildpack ID: `paketo-buildpacks/apt`
## Registry URLs: `docker.io/paketobuildpacks/apt`

The Paketo Buildpack for Apt is a Cloud Native Buildpack that allows you to install additional dependencies for both build and runtime using Apt. This *only* works on containers that include a shell and Apt itself.

## Behavior

This buildpack will participate if any of the following conditions are met:

* `<APPLICATION_ROOT>/Aptfile` exists
* `$BP_APT_PACKAGES` is set to a non-empty value
* `$BP_APT_REPOS` is set to a non-empty value

The buildpack will do the following:

* Read the `<APPLICATION_ROOT>/Aptfile` together with the packages and repositories specified via `$BP_APT_PACKAGES` and `$BP_APT_REPOS`.
* Optionally, redirect apt repository downloads to internal/regional mirrors using Paketo's standard dependency-mirror configuration (the `$BP_DEPENDENCY_MIRROR` default mirror plus per-repository `$BP_DEPENDENCY_MIRROR_<ENCODED_HOST>` overrides) before running apt, so builds work in restricted-network environments.
* For each package, it will download and install the package into a layer.

The `Aptfile` and the `$BP_APT_PACKAGES` / `$BP_APT_REPOS` environment variables can be used together. When both are provided, their entries are merged, sorted, and de-duplicated so there is no ambiguity.

## Configuration

| Environment Variable | Description |
| -------------------- | ----------- |
| `BP_APT_PACKAGES`    | Space-separated list of apt packages to install. Can be used instead of, or in addition to, `Aptfile` when that file cannot be included in the build container (e.g., Spring Boot Gradle plugin's `bootBuildImage`). |
| `BP_APT_REPOS`      | Pipe-separated list of custom apt repository entries. Supports `:repo:deb` and `:repo:key` formats. Can be used instead of, or in addition to, `Aptfile` for corporate/internal repositories. |
| `BP_APT_RUN_PACKAGES` | Comma-separated list of packages pre-installed in the run image (optional). Use when the run image differs from the build image. |
| `BP_DEPENDENCY_MIRROR` | Default dependency mirror: every apt repository download goes through this mirror unless the repository's hostname has its own `BP_DEPENDENCY_MIRROR_<ENCODED_HOST>` variable, which wins for that host. Same variable other Paketo buildpacks use for dependency downloads (see [Configuring Paketo Buildpacks](https://paketo.io/docs/howto/configuration/#dependency-mirrors)). |
| `BP_DEPENDENCY_MIRROR_<ENCODED_HOST>` | Per-repository mirror for one exact origin hostname, taking precedence over the default above. `<ENCODED_HOST>` is the hostname uppercased with dots (`.`) encoded as `_` and dashes (`-`) as `__` — e.g. `ARCHIVE_UBUNTU_COM`, `US_ARCHIVE_UBUNTU_COM`. See the mirror section below. |

### BP_APT_PACKAGES

The `BP_APT_PACKAGES` environment variable provides a way to specify apt packages when `Aptfile` is not available in the build container. This is especially useful with build tools that do not copy project files into the build container, such as the Spring Boot Gradle plugin's `bootBuildImage`. It can also be combined with a physical `Aptfile`; in that case the entries from both sources are merged.

```
BP_APT_PACKAGES="curl wget"
```

This will install the `curl` and `wget` packages. Each package is installed via `apt-get install`.

Note: `.deb` URLs are supported. For custom repositories (`:repo:deb`) and GPG keys (`:repo:key`), see `BP_APT_REPOS` below.

### BP_APT_REPOS

The `BP_APT_REPOS` environment variable provides a way to specify custom apt repositories and GPG keys. Use it alongside `$BP_APT_PACKAGES`, or alongside a physical `Aptfile`, to install packages from corporate or internal repositories. This is useful when you want to bake packages into an image via `Aptfile` but direct where they are fetched from at runtime (for example, different internal repos for dev/staging/prod).

Multiple entries are separated by the pipe character (`|`):

```
BP_APT_REPOS=":repo:deb https://binary.example.com/ubuntu noble main universe|:repo:key https://keyserver.example.com/repo-key.gpg"
```

This adds the repository and GPG key, which are then available to any packages from `BP_APT_PACKAGES` or from an `Aptfile`.

### BP_APT_RUN_PACKAGES

By default, the buildpack automatically detects the run image's base packages for standard Paketo stacks (jammy, noble). If you use a custom run image with additional packages, set `BP_APT_RUN_PACKAGES` to a comma-separated list of packages already present. You can generate this list from your run image:

```
docker run --rm <your-run-image> dpkg-query -W -f='${Package}\n' | sort | tr '\n' ','
```

### Mirroring repositories (BP_DEPENDENCY_MIRROR / BP_DEPENDENCY_MIRROR_<ENCODED_HOST>)

In network environments where the default Ubuntu archives are not reachable (e.g. behind a firewall) or where an internal/regional mirror is mandatory, this buildpack implements Paketo's standard [dependency-mirror](https://paketo.io/docs/howto/configuration/#dependency-mirrors) configuration exactly as documented for the other buildpacks. It rewrites the URIs of the apt sources **used by this build** before running `apt-get update`; the files inside the final image are not modified.

Two settings are supported and can be combined:

* `BP_DEPENDENCY_MIRROR=<mirror-url>` — the default mirror, applied to **every** repository whose hostname has no explicit variable below. Since the apt package index/debs *are* this buildpack's dependency downloads, the same platform-wide value used by the Java/Node.js buildpacks applies here as well — which intentionally also covers third-party apt repositories. If that umbrella behavior is not wanted, configure only per-host variables.
* `BP_DEPENDENCY_MIRROR_<ENCODED_HOST>=<mirror-url>` — a mirror for one **exact origin hostname**, overriding the default. `<ENCODED_HOST>` is that hostname uppercased with `.` encoded as `_` and `-` as `__` (so `archive.ubuntu.com` -> `ARCHIVE_UBUNTU_COM`). Variable names may be written in lowercase; they are uppercased before comparison. Country-code subdomains are distinct hosts (`us.archive.ubuntu.com` needs its own `US_ARCHIVE_UBUNTU_COM` variable). Hostnames without any match download directly; unknown-but-well-formed names simply never match. Variable names that cannot encode a legal hostname (leading/trailing `_`, runs of three or more `_`) are ignored with a warning.

Rewriting rules (identical for both settings):

* The mirror URL replaces only the **scheme+host part** of the source URI; the original path is appended unchanged. So `http://archive.ubuntu.com/ubuntu` with `BP_DEPENDENCY_MIRROR=https://proxy.corp.example` resolves to `https://proxy.corp.example/ubuntu` — point mirror values at the host/root under which the distro tree (`/ubuntu`, `/ubuntu-ports`) exists in place, as it does on most rsync-style mirrors. Use `{originalHost}` inside the value to keep the hostname as a path segment (handy for pull-through caches): `https://cache.corp.example/{originalHost}` yields `https://cache.corp.example/archive.ubuntu.com/ubuntu`. Trailing slashes on configured values are ignored.
* Rewriting covers every source used during the build: the image's `sources.list`, its `sources.list.d` fragments (classic one-line `deb`/`deb-src` entries incl. bracketed options such as `[signed-by=...]`; deb822 files are covered by the known gap below), and `:repo:deb` entries added from the `Aptfile`. Suites, components and everything unmatched are byte-preserved.
* Known gap: deb822 `.sources` files — Ubuntu's default apt source format since 24.04 — are **not** rewritten yet and pass through byte-for-byte untouched. Support ships as a follow-up to this change; meanwhile the buildpack's own `:repo:deb` additions and any classic `.list` fragments you manage still work normally.
* Invalid configuration fails the build immediately with an error naming the offending variable (instead of confusingly during `apt-get update`): non-absolute or space-containing URLs (must be absolute `http(s)://` or `file://`) and two variables encoding to the same hostname (e.g. differing only in case). Empty or whitespace-only variables behave as unset.
* Guardrail: URIs whose authority contains a port or userinfo (e.g. a local `http://localhost:3142/...` apt-cacher-ng endpoint) are deliberately **never** redirected, not even by the default mirror — silently rerouting a machine-local cache would break working setups.
* Mirror URLs containing basic-auth credentials may surface in apt's own fetch logs; prefer network-level authentication for protected mirrors.
* Any change to the mirror configuration busts the buildpack's apt cache fingerprint so indexes are refetched through the new mirror; the layer stores only a hash of the configuration, never the raw values.
* Environment variables are the supported interface today; the `dependency-mirror` binding form described in the Paketo docs is not consumed yet.

Examples:

```
# route everything (including third-party repos) through one umbrella proxy
BP_DEPENDENCY_MIRROR="https://proxy.corp.example"

# repositories served from dedicated roots get exact variables; they win over
# the default for their hostname (variable name = host uppercased, . -> _)
BP_DEPENDENCY_MIRROR_SECURITY_UBUNTU_COM="https://sec-mirror.corp.example"  # -> https://sec-mirror.corp.example/ubuntu
BP_DEPENDENCY_MIRROR_PORTS_UBUNTU_COM="https://arm-mirror.corp.example"     # arm64 stacks -> https://arm-mirror.corp.example/ubuntu-ports/
```

**Troubleshooting: `BP_DEPENDENCY_MIRROR` is set but there is no apt mirror.** That variable is shared by all Paketo buildpacks, so orgs often point it at a Maven/GitHub proxy that cannot serve Ubuntu packages — and because the default mirror also catches the three official Ubuntu hosts, apt fetches may start failing while direct access to Canonical would still work. Pin the Ubuntu hosts back to their official origins (path-preserving semantics mean giving just the scheme+authority restores the canonical URLs):

```
BP_DEPENDENCY_MIRROR_ARCHIVE_UBUNTU_COM="http://archive.ubuntu.com"
BP_DEPENDENCY_MIRROR_SECURITY_UBUNTU_COM="https://security.ubuntu.com"
BP_DEPENDENCY_MIRROR_PORTS_UBUNTU_COM="http://ports.ubuntu.com"   # arm64 stacks
```

With those pins, `scheme+host` plus the preserved `/ubuntu` or `/ubuntu-ports/` path resolves to the canonical URL again, disabling mirroring for exactly those repos while everything else still goes through `BP_DEPENDENCY_MIRROR`. Images using regional endpoints (e.g. `us.archive.ubuntu.com`) need matching per-host pins.

### Aptfile

Configuration is applied through the `Aptfile`. Each line contains one entry and the file uses `LF` as for a line ending.

The simplest configuration is to just add a package name. This will be looked up in the repos known to apt.

```
libexample-dev
```

You may also point to a `.deb` file.

```
http://downloads.sourceforge.net/project/wkhtmltopdf/0.12.1/wkhtmltox-0.12.1_linux-precise-amd64.deb
```

You can add custom apt repos as well. This is only required if you are using packages outside of the standard repositories available to the container. For Paketo projects, that would be the standard Ubuntu repositories.

```
:repo:deb http://cz.archive.ubuntu.com/ubuntu artful main universe
```

The buildpack also supports adding additional GPG keys, for use with custom repos. This first example uses the `.gpg` format.

```
:repo:key https://example.com/repo-signing-key.gpg
```

You may also use the `.asc` format.

```
:repo:key https://example.com/repo-signing-key.asc
```

You can even import from `keyserver.ubuntu.com`.

```
:repo:key CADA0F77901522B3
```

or from a file URL. This must be a relative link to a key that's bundled with the application. You cannot reference arbitrary full paths, i.e. `file:///etc/keys/foo.asc` will not work.

```
:repo:key file://key.asc
```

## Bindings

The buildpack optionally accepts the following bindings: None

## License

MIT

Please note that this is not the typical license for Paketo projects, but because this project was contributed to us under the MIT license, we need to continue using that license.
