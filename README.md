This is a Docker image for hosting your own 5eTools instance. It is based on the Apache `httpd` Alpine image and follows the official [5eTools installation guidance](https://wiki.tercept.net/en/5eTools/InstallGuide). The container builds the 5eTools project at runtime using npm, ensuring you always get a properly built version with the latest updates. This image is built from [this GitHub repository](https://github.com/Sakujakira/5etools-docker).

This project is based on the original repository: https://github.com/Jafner/5etools-docker.

## Comparison with Original Image

This fork provides several improvements over the original implementation:

### Image Size & Security

Current measurements use the `latest` images built from commit `bdda12a` on
October 25, 2026. The original image was measured from its published `latest`
tag (created February 17, 2024). Image size and package counts are directly
comparable; vulnerability counts are intentionally not compared because they
depend on the scanner database and scan configuration at a point in time.

| Metric | This Image | Original Image | Improvement |
|--------|------------|----------------|-------------|
| **Local image size** | 152.2 MB | 278.5 MB | **1.8x smaller** |
| **amd64 registry download** | 53.3 MB | 111.8 MB | **2.1x smaller** |
| **Installed OS packages** | 60 | 154 | **2.6x fewer** |
| **Open Trivy code-scanning alerts** | 0 | Not scanned with the same current database | — |
| **HTTP2Shell components** | `brotli-libs 1.2.1-r0`, Node.js `24.22.1` | Not evaluated | Fixed in this image |

The build refreshes Alpine packages with `apk upgrade --no-cache` before
installing dependencies. This closes security fixes that have reached Alpine's
repositories but are not yet present in the moving `httpd:2-alpine` base-image
manifest. The current GitHub Actions Trivy scan found no open alerts at the
configured Critical/High/Medium severities; it uses `ignore-unfixed: true`.

### Key Differences
- **Base Image**: Moving Apache `httpd:2-alpine` plus an Alpine package refresh during each build
- **Runtime Build**: Builds project at startup following official 5eTools installation flow (npm ci, build:sw:prod, optional SEO)
- **Current Security Scan**: No open Trivy findings at the configured Critical/High/Medium severities ✅
- **Smaller Attack Surface**: 60 installed OS packages versus 154 in the original image
- **Active Maintenance**: Daily rebuilds pull the current base image and refresh Alpine security packages
- **Automated Security**: Dependabot plus pinned Trivy scanning on every published build
- **Security Hardening**: Removes git metadata (.git, .github) and build artifacts after installation
- **Smart Updates**: Compares local `package.json` version with remote release tag and rebuilds only when different
- **Enhanced Security Model**: See Security section below

### Why Alpine?
Alpine Linux is purpose-built for containers with minimal bloat. The smaller footprint means:
- Faster image pulls and container startup
- Reduced disk space usage
- Fewer packages to patch and maintain
- Smaller attack surface for security vulnerabilities

### CI/CD & Automated Security
This project implements comprehensive automated security monitoring:

**Continuous Integration/Deployment:**
- Multi-architecture builds (linux/amd64, linux/arm64) on relevant pushes/PRs to `main`, stable Git tags, manual dispatches, and a daily scheduled rebuild at 04:17 UTC
- Published builds pushed to both GitHub Container Registry and Docker Hub; pull requests and manually dispatched feature branches validate without pushing
- Docker Buildx pulls the current moving base image before every build while retaining build caching for unchanged layers

**Docker image versioning:**
- Push a stable semantic Git tag (for example `v0.9.0`) on the intended release commit to publish `:0.9.0`, `:0.9`, and a `:sha-…` tag to both registries. GitHub Releases that create a new tag also trigger this build.
- Main branch builds (including the daily security rebuild) publish `:latest`, `:main`, and `:sha-…`. Release builds do not change `:latest` or `:main`.
- `:0.9` is a moving minor-series alias; publishing an older patch again can move it back. Use an exact patch tag for a specific source release, or pin the image digest for an immutable image. Numbered tags are not updated by the daily main rebuild.
- The Docker image version describes this container wrapper, not the 5eTools content downloaded at startup. Create the Git tag after the workflow change is merged; pre-release Git tags are not published by this workflow.

**Automated Vulnerability Scanning:**
- **Trivy scanner** runs after every published build (push, schedule, or manual dispatch)
- Scans for OS and library vulnerabilities (Critical, High, Medium severity)
- Results automatically uploaded to GitHub Security tab as SARIF reports
- Build artifacts are scanned using image digest for accuracy
- Secondary summary report scans the same image digest without manufacturing a failed workflow step

**Dependency Management:**
- **Dependabot** monitors declared Docker and GitHub Actions dependencies daily/weekly
- The scheduled rebuild covers updates to moving base-image tags that do not produce a Dockerfile change for Dependabot
- Automatic pull requests for security updates
- Keeps dependencies current with minimal manual intervention

**Security Visibility:**
View real-time security scan results in your repository's **Security → Code scanning** tab. All vulnerability findings are tracked and can trigger alerts for new CVEs.

## Security

This implementation follows Docker security best practices:

### Non-Root Execution
- **Apache worker processes run as non-root** (PUID/PGID specified user)
- Apache master process runs as root only for initial setup (standard Apache practice)
- All web content files owned by non-root user (PUID:PGID)
- Privilege separation via Apache's native User/Group directives

### File Permissions
- Downloaded files are owned by the user specified via `PUID`/`PGID` environment variables
- Apache logs directory properly permissioned for non-root access
- Git operations complete before ownership transfer to ensure consistent permissions

### Container Security
- Minimal package installation (git, jq, su-exec, npm, curl)
- **Build artifact cleanup**: Removes .git, .github, node_modules after build to reduce attack surface
- **Git cache isolation**: Image repository .git stored in separate cache directory
- `.dockerignore` prevents sensitive files in build context
- Healthcheck monitors container status
- Idempotent startup script handles container restarts gracefully

### Comparison with Original
The original implementation runs Apache entirely as root, while this fork properly segregates privileges:
- **Original**: All Apache processes run as root
- **This fork**: Master as root (required), workers as PUID:PGID (least privilege)

This follows the principle of least privilege and reduces the impact of potential Apache vulnerabilities.

# Usage
Below we talk about how to install and configure the container. 

## Default Configuration
You can quick-start this image by running:

```bash
curl -o docker-compose.yml https://raw.githubusercontent.com/Sakujakira/5etools-docker/refs/heads/main/docker-compose.yml
docker-compose up -d && docker logs -f 5etools-docker
```

**First startup takes 5-10 minutes** as the container:
1. Clones the 5eTools source repository from GitHub
2. Installs npm dependencies
3. Builds the project (service worker, optional SEO optimization)
4. Cleans up build artifacts

Subsequent restarts are much faster as the container detects the existing version and only rebuilds if an update is available.

The site will be accessible at `localhost:8080` once the build completes. Monitor progress with `docker logs -f 5etools-docker`.

Files persist in Docker-managed named volumes. Use `docker-compose down -v` to remove volumes and start fresh.

## Volume Mapping

### Default: Named Volumes (Recommended)
By default, the container uses **Docker-managed named volumes** for data persistence:
- `htdocs`: Built 5eTools files
- `logs`: Apache logs
- `git-cache`: Git repository cache for faster image updates (empty apart from unrelated/temporary files in cacheless mode)

This is the recommended approach as it:
- Persists data between container restarts
- Works seamlessly across different host systems
- Keeps volumes separate from your file system

To start fresh, remove volumes with: `docker-compose down -v`

### Alternative: Host Directory Mapping
If you need direct file access (e.g., for adding homebrew), use host-mounted volumes:

```yaml
volumes:
  - ~/5etools-docker/htdocs:/usr/local/apache2/htdocs
  - ~/5etools-docker/logs:/usr/local/apache2/logs
  - ~/5etools-docker/git-cache:/root/.cache/git
```

**Note**: With host volumes, you can access built files directly, but you'll need to handle file permissions correctly (use PUID/PGID environment variables).

### External Docker Volumes
To use pre-created Docker volumes:

```bash
docker volume create 5etools-htdocs
docker volume create 5etools-logs
docker volume create 5etools-git-cache
```

Then in `docker-compose.yml`:
```yaml
volumes:
  htdocs:
    external: true
    name: 5etools-htdocs
  logs:
    external: true
    name: 5etools-logs
  git-cache:
    external: true
    name: 5etools-git-cache
```

## Environment Variables
The image uses environment variables for configuration. By default, it automatically downloads and builds the latest 5eTools version from GitHub. All variables are optional with sensible defaults.

### IMG (default: FALSE)
Controls whether to download image files alongside the main content.

```yaml
environment:
  - IMG=TRUE   # Download images (several GB, size varies by upstream version)
  - IMG=FALSE  # Skip images (default, faster startup)
```

- `TRUE`: Clones image repository from https://github.com/5etools-mirror-3/5etools-img
- `FALSE`: Skip image repository updates. Existing images and cache data are not automatically deleted on a same-version restart.

Image files are served from `htdocs/img`; by default Git objects and metadata
live in the separate `git-cache` volume. The cache keeps a packed copy of image data for
incremental updates, so total storage is larger than the served image files
alone. Existing caches from prior releases are reused in place. If `IMG_LINK`
changes, inspect/backup the existing cache and use a separate cache for the new
repository; the entrypoint will not silently switch an existing cache.

Online source rebuilds use a temporary staging directory outside `htdocs`,
including an npm download cache that is removed with staging on normal exit.
Allow free disk space for the old site, the new build and dependencies, as well
as temporary Git objects during image updates. Staging and npm cache cleanup
does not remove an existing `/root/.npm` from older container versions.
Do not share a writable image cache between concurrently running instances.

### IMG_CACHE (default: TRUE)

Applies only when `IMG=TRUE` in online mode.

```yaml
environment:
  - IMG=TRUE
  - IMG_CACHE=FALSE
```

| Mode | Persistent image storage | Update behavior |
| --- | --- | --- |
| `TRUE` (default) | Checked-out images and packed Git objects | Incremental Git fetch/reset |
| `FALSE` | Checked-out images and a small revision marker | Query the remote HEAD; download a shallow checkout only when it changes |

With `IMG_CACHE=FALSE`, a user opting in on an existing installation gets a
complete staged image checkout. Only after successful publication is the
existing, regenerable `/root/.cache/git/.git` for the configured image origin
removed. The named cache volume itself and unrelated files in it are kept.
A different or unrecognized cache origin is rejected rather than deleted.
Switching back to `TRUE` rebuilds the Git cache.

Cacheless mode manages the entire `htdocs/img` directory as an image-repository
checkout; keep custom content under `homebrew`, not in `img`. It preserves
installed images during source-only rebuilds. The hidden file
`htdocs/img/.5etools-img-revision` records the installed commit and a hash of
the origin URL (not the URL). Delete that marker to force an image reinstall if
individual image files have been manually removed or damaged.

The new checkout is staged outside the webroot, stripped of its Git metadata,
then copied to a temporary directory on the same htdocs filesystem before the
old image directory is replaced. An interrupted replacement is recovered on
the next start. This requires normal htdocs and git-cache mounts; do not mount
`htdocs/img` or nested directories separately, and do not share writable
htdocs or cache volumes among concurrent containers. Reserve
`.5etools-img-publish` in htdocs, `.5etools-img-stage` beside htdocs and
`.5etools-img-retired` in git-cache for interrupted-update recovery.

**Disk-space tradeoff:** cacheless mode eliminates the persistent Git object
database but may need substantial temporary free space for both old and new
images and a temporary shallow clone. The first switch from cached mode
temporarily retains the old cache as well. Updates require a full shallow
checkout rather than an incremental fetch. An unchanged remote revision skips
the clone, even on a source-only rebuild. Offline mode and `IMG=FALSE` skip
image updates and do not purge a live Git cache.

### OFFLINE_MODE (default: FALSE)
Skip GitHub updates and use existing built files.

```yaml
environment:
  - OFFLINE_MODE=TRUE
```

Useful for air-gapped environments. Requires pre-built files in the volume. Container exits if no local version exists.

In `OFFLINE_MODE=TRUE`, the container does not call the GitHub API and does not attempt repository updates.

### SEO_OPTION (default: FALSE)
Build SEO-optimized version of the site.

```yaml
environment:
  - SEO_OPTION=TRUE
```

Runs `npm run build:seo` after the standard build. See [5eTools Install Guide](https://wiki.tercept.net/en/5eTools/InstallGuide) for details.

### NPM_AUDIT_FORCE_FIX (default: FALSE)
Force npm to fix vulnerabilities that may introduce breaking changes.

```yaml
environment:
  - NPM_AUDIT_FORCE_FIX=TRUE
```

**⚠️ Use with caution**: May introduce breaking changes. By default, the container runs `npm audit fix` without `--force` flag for safer updates.

### PUID and PGID (default: 1000)
Control file ownership and Apache worker process user/group.

```yaml
environment:
  - PUID=1001  # User ID
  - PGID=1001  # Group ID
```

The container dynamically creates a user/group with specified IDs and:
- Sets ownership of all built files to PUID:PGID
- Configures Apache worker processes to run as PUID:PGID
- Ensures proper file permissions for host-mounted volumes

**Why this matters**: Match your host user's UID/GID to access files without permission issues when using host-mounted volumes.

## Reverse Proxy and TLS (Recommended)
Do not expose this container directly to the public internet.

Recommended deployment pattern:
- Run this container on an internal Docker network
- Terminate TLS at a reverse proxy
- Publish only the reverse proxy ports (80/443)

This project recommends using one of these reverse proxies:
- `linuxserver/swag`
- `Caddy`
- `Traefik`

Examples for these proxy options are planned in the repository examples section.

### Why this is recommended
- Centralized TLS certificate management and HTTPS redirects
- Cleaner security controls (headers, access rules, optional auth)
- Better separation between application container and internet-facing edge

# Auto-loading homebrew
To use auto-loading homebrew, you will need to use a **host directory mapping** (not named volumes). Update your `docker-compose.yml` to use host-mounted volumes as described in the Volume Mapping section above.

1. Start the container and wait for the build to complete. Monitor progress with `docker logs -f 5etools-docker` (first build takes 5-10 minutes).
2. Once running, assuming you are using the mapping `~/5etools-docker/htdocs:/usr/local/apache2/htdocs`, place your homebrew JSON files into the `~/5etools-docker/htdocs/homebrew/` folder.
3. Add the filenames to the `~/5etools-docker/htdocs/homebrew/index.json` file.
For example, if your homebrew folder contains:
```
index.json
'Jafner; JafnerBrew Campaigns.json'
'Jafner; JafnerBrew Collection.json'
'Jafner; Legendary Tomes of Knowledge.json'
'KibblesTasty; Artificer (Revised).json'
```
Then your `index.json` should look like:
```json
{
    "readme": [
        "NOTE: This feature is designed for use in user-hosted copies of the site, and not for integrating \"official\" 5etools content.",
        "This file contains an index for other homebrew files, which should be placed in the same directory.",
        "For example, add \"My Homebrew.json\" to the \"toImport\" array below, and have a valid JSON homebrew file in this (\"homebrew/\") directory."
    ],
    "toImport": [
        "Jafner; JafnerBrew Collection.json",
        "Jafner; JafnerBrew Campaigns.json",
        "Jafner; Legendary Tomes of Knowledge.json",
        "KibblesTasty; Artificer (Revised).json"
    ]
}
```

Online rebuilds preserve an existing `htdocs/homebrew/` directory, including its `index.json` and custom files. On a fresh install without that directory, any upstream `homebrew/` directory is installed normally.

**Note**: The `IS_DEPLOYED` flag in `js/utils.js` is automatically set to the deployed version number during the build process (properly quoted as a string literal), enabling homebrew support. You don't need to manually edit this file.

Note the commas after each entry except the last in each array.
See the [5eTools Install Guide](https://wiki.tercept.net/en/5eTools/InstallGuide) for more information.

---

## Reproducible Metrics Note
To reproduce the comparison table on your machine, run:

```bash
# Build current image from this repository
docker build -t 5etools-doc-review:local .

# Current image metrics
docker image inspect 5etools-doc-review:local --format '{{.Size}}'
docker run --rm 5etools-doc-review:local sh -lc "apk info | wc -l"
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:latest \
  image --ignore-unfixed --severity CRITICAL,HIGH,MEDIUM,LOW --format table 5etools-doc-review:local

# Original image metrics
docker pull jafner/5etools-docker:latest
docker image inspect jafner/5etools-docker:latest --format '{{.Size}}'
docker run --rm jafner/5etools-docker:latest sh -lc "dpkg-query -W -f='${binary:Package}\n' | wc -l"
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:latest \
  image --ignore-unfixed --severity CRITICAL,HIGH,MEDIUM,LOW --format table jafner/5etools-docker:latest
```

Use one scanner/toolchain consistently for both images. CVE counts can change daily as vulnerability databases and base image tags are updated.

## AI-Assisted Development Disclaimer

This project was developed with assistance from Claude (Anthropic's AI assistant) for:
- Documentation writing and formatting
- Code reviews and security analysis
- Identifying potential issues and suggesting improvements

**However, all architectural decisions, implementation choices, and code changes were made by the repository maintainer.** The AI served as a development tool for analysis and documentation, not as the primary author of the codebase.

The core improvements (Alpine migration, security enhancements, git operation fixes, and privilege separation) were designed and implemented by human developers. 
