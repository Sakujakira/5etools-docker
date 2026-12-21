#!/bin/sh
set -e # Exit on error
set -o xtrace    # Debugging: Befehle anzeigen

PUID=${PUID:-1000}
PGID=${PGID:-1000}
DL_LINK=${DL_LINK:-https://github.com/5etools-mirror-3/5etools-src.git}
IMG_LINK=${IMG_LINK:-https://github.com/5etools-mirror-3/5etools-img.git}
VERSION=""
OFFLINE_MODE=${OFFLINE_MODE:-FALSE}
IMG=${IMG:-FALSE}
SEO_OPTION=${SEO_OPTION:-FALSE}
NPM_AUDIT_FORCE_FIX=${NPM_AUDIT_FORCE_FIX:-FALSE}

# Function to get the latest version number from the GitHub repository using the GitHub API
# We dont want to have .git artifacts in htdocs, so we can't use git commands to get the version number. 
# Instead, we will use the GitHub API to get the latest release tag.
# TODO: This function currently only works with Github, we should expand the functionality to gitlab and gitea.
get_remote_version() {
    OWNER=$(echo "$DL_LINK" | sed -E 's#^https://github.com/(.*)/(.*)\.git$#\1#')
    REPO=$(echo "$DL_LINK" | sed -E 's#^https://github.com/(.*)/(.*)\.git$#\2#')
    VERSION=$(curl -s "https://api.github.com/repos/$OWNER/$REPO/releases/latest" | jq -r .tag_name)
}

# Function to print startup information
# This includes the PUID/PGID being used, the links for the source code and images, and the versions of Node.js and NPM.
# Purpose is to provide useful information for debugging and to confirm that the container is using the expected configuration.
print_startup_info() {
    printf " === Starting 5etools Docker Container ===\n"
    if [ "$PUID" -eq 1000 ] && [ "$PGID" -eq 1000 ]; then
        printf " === No PUID or PGID provided, using defaults (1000:1000)\n"
    else
        printf " === Custom PUID or PGID provided, using %s:%s\n" "$PUID" "$PGID"
    fi

    printf " === These Links will be used:\n"
    printf " === DL_LINK: %s\n" "$DL_LINK"
    printf " === IMG_LINK: %s\n" "$IMG_LINK"

    printf " === Node.js: %s\n" "$(node -v)"
    printf " === NPM: %s\n" "$(npm -v)"
}

# Since there are multiple places where we need to configure git, we will use a function to do it. This ensures that all git operations use the same configuration and reduces code duplication.
init_git() {
    git config --global http.postBuffer 524288000 # Set postBuffer to 500MB to prevent issues with large repositories
    git config --global user.email "autodeploy@localhost"
    git config --global user.name "AutoDeploy"
    git config --global pull.rebase false # Squelch nag message
    git config --global --add safe.directory '/usr/local/apache2/htdocs' # Disable directory ownership checking, required for mounted volumes
    git clone --depth=1 "$DL_LINK" . # Clone into the empty staging directory.
}

start_httpd_workers_unprevileged() {
    printf " === Starting version %s\n" "$VERSION"
    printf " === Configuring Apache to run as user %s:%s\n" "$PUID" "$PGID"
    # Configure Apache to run worker processes as the specified user/group
    sed -i "s/^User .*/User #$PUID/" /usr/local/apache2/conf/httpd.conf
    sed -i "s/^Group .*/Group #$PGID/" /usr/local/apache2/conf/httpd.conf
    httpd-foreground
}

build_project() {
    printf " === Building project with npm...\n"
    npm ci 
    if [ "$NPM_AUDIT_FORCE_FIX" = "TRUE" ]; then
        printf " === Running npm audit fix with --force...\n"
        npm audit fix --force
    else
        printf " === Running npm audit fix...\n"
        npm audit fix || true # We ignore the exit code of npm audit fix, since it can return a non-zero exit code if there are vulnerabilities that cannot be fixed, but we still want to continue with the build process.
    fi
    npm run build:sw:prod
    if [ "$SEO_OPTION" = "TRUE" ]; then
        npm run build:seo
    fi
    cleanup_working_build_directory
}

cleanup_working_build_directory() {
    # Remove any build artifacts that are not needed for the server to run
    rm -rf ./node_modules \
        ./.git \
        ./.github \
        ./.gitignore \
        ./.gitattributes \
        ./.dockerignore \
        ./.editorconfig \
        ./Dockerfile \
        ./CONTRIBUTING.md \
        ./favicon_source_files.zip \
        ./ISSUE_TEMPLATE.md \
        ./img/.node-version \
        ./img/NOTES_AUTOMATION.md \
        ./img/NOTES_FAVICON.md \
        ./img/SVGs.zip \
        ./LICENSE.md

    sed -i '/globalThis\.IS_DEPLOYED = undefined;/s/undefined/"'"${VERSION}"'"/' "./js/utils.js"
}

# Build outside the document root before modifying the mounted installation.
# Keep the user-managed homebrew entry in place, even if it is a separate mount.
rebuild_project() (
    stage=$(mktemp -d /usr/local/apache2/.5etools-build.XXXXXX)
    trap 'rm -rf -- "$stage"' 0
    trap 'exit 1' HUP INT TERM

    # Keep npm download data inside the disposable staging tree, not in
    # /root/.npm (which survives a restart of the same container).
    export npm_config_cache="$stage/npm-cache"
    mkdir "$stage/src"
    cd "$stage/src"
    init_git
    build_project
    # Do not publish a build with missing or malformed version metadata.
    jq -e '.version | strings | length > 0' package.json >/dev/null

    htdocs=/usr/local/apache2/htdocs
    # Remove the old version marker first. Publish the new one last so that a
    # failed install is retried rather than mistaken for a completed update.
    rm -f -- "$htdocs/package.json"
    for entry in "$htdocs"/* "$htdocs"/.[!.]* "$htdocs"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        [ "${entry##*/}" = homebrew ] && continue
        rm -rf -- "$entry"
    done

    for entry in ./* ./.[!.]* ./..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        case "${entry##*/}" in
            package.json) continue ;;
            homebrew)
                if [ -e "$htdocs/homebrew" ] || [ -L "$htdocs/homebrew" ]; then
                    continue
                fi
                ;;
        esac
        mv -- "$entry" "$htdocs/"
    done
    mv -- package.json "$htdocs/"
)

cleanup_working_img_directory() {
    # Git metadata stays outside the document root throughout the update.
    # Remove files that are not needed by the server.
    rm -rf /usr/local/apache2/htdocs/img/LICENSE \
        /usr/local/apache2/htdocs/img/.github \
        /usr/local/apache2/htdocs/img/.gitignore \
        /usr/local/apache2/htdocs/img/.gitattributes \
        /usr/local/apache2/htdocs/img/.dockerignore \
        /usr/local/apache2/htdocs/img/.editorconfig \
        /usr/local/apache2/htdocs/img/Dockerfile
}

###################################################################################################
#################################### !Main script starts here! ####################################             
###################################################################################################

print_startup_info

# If User and group don't exist, create them. If they do exist, ignore the error and continue.
addgroup -g "$PGID" appgroup 2>/dev/null || true
adduser -D -u "$PUID" appuser -G appgroup  2>/dev/null || true

# If the user doesn't want to update from a source, 
# check for local version.
# If local version is found, print version and start server.
# If no local version is found, print error message and exit.
# TODO: Outsource this to a separate function for better readability and maintainability.
if [ "$OFFLINE_MODE" = "TRUE" ]; then 
  printf " === Offline mode is enabled. Will try to launch from local files. Checking for local version...\n"
  if [ -f /usr/local/apache2/htdocs/package.json ]; then
    VERSION=$(jq -r .version /usr/local/apache2/htdocs/package.json) # Get version from package.json
    printf " === Starting version %s\n" "$VERSION"
    printf " === Configuring Apache to run as user %s:%s\n" "$PUID" "$PGID"
    start_httpd_workers_unprevileged
  else
    printf " === No local version detected. Exiting.\n"
    exit 1
  fi
fi

get_remote_version

# Move to the working directory for working with files.
cd /usr/local/apache2/htdocs || exit

printf " === Checking directory permissions for /usr/local/apache2/htdocs\n"
ls -ld /usr/local/apache2/htdocs

# Use package.json to identify a completed local installation without retaining .git.
local_version=
if [ -f /usr/local/apache2/htdocs/package.json ]; then
    local_version=$(jq -er '.version | strings | select(length > 0)' /usr/local/apache2/htdocs/package.json) || local_version=
fi

printf " === Using GitHub mirror at %s\n" "$DL_LINK"
if [ -n "$local_version" ] && [ "$local_version" = "${VERSION#v}" ]; then
    printf " === Local version matches remote version (%s), skipping git pull\n" "$VERSION"
else
    printf " === Building missing or outdated installation (target: %s)\n" "$VERSION"
    rebuild_project
fi

# Now we should have a package.json file in place, we can check for the version and print it. 
# If the version is not found, we will print "unknown (no package.json)".
if [ -f /usr/local/apache2/htdocs/package.json ]; then
    VERSION=$(jq -r .version /usr/local/apache2/htdocs/package.json) # Get version from package.json
    printf " === Detected version %s\n" "$VERSION" 
    printf " === 5eTools src should now be up to date and ready to use.\n"
else 
    VERSION="unknown (no package.json)"
    printf " === No package.json found, cannot determine version. Exiting.\n"
    exit 1
fi

# Use the existing cache format, but operate on the image worktree directly.
# Fetch/reset are separate commands so a failed fetch cannot start Apache.
if [ "$IMG" = "TRUE" ]; then
    img_dir=/usr/local/apache2/htdocs/img
    img_git_dir=/root/.cache/git/.git
    if [ -e "$img_dir/.git" ] || [ -L "$img_dir/.git" ]; then
        printf '%s\n' 'Unexpected image .git in document root; inspect interrupted update before proceeding.' >&2
        exit 1
    fi

    mkdir -p "$img_dir" /root/.cache/git
    if [ ! -e "$img_git_dir" ]; then
        git init --bare --initial-branch=main "$img_git_dir"
    fi

    # Legacy caches are non-bare repositories; specifying both paths works
    # without migrating or copying their multi-GB object database.
    img_git() {
        git -c core.compression=6 --git-dir="$img_git_dir" --work-tree="$img_dir" "$@"
    }
    img_git rev-parse --git-dir >/dev/null
    img_origin=$(img_git config --get remote.origin.url) || img_origin=
    if [ -z "$img_origin" ]; then
        img_git config remote.origin.url "$IMG_LINK"
    elif [ "$img_origin" != "$IMG_LINK" ]; then
        printf '%s\n' 'IMG_LINK differs from the cached origin; inspect the cache before switching repositories.' >&2
        exit 1
    fi
    # Follow the remote's default branch (including custom repositories
    # using master or another branch), rather than hard-coding main.
    img_remote_head=$(img_git ls-remote --symref --exit-code origin HEAD)
    img_ref=$(printf '%s\n' "$img_remote_head" | awk '$1 == "ref:" && $3 == "HEAD" { print $2 }')
    case "$img_ref" in
        refs/heads/*) git check-ref-format "$img_ref" ;;
        *) printf '%s\n' 'Cannot resolve image repository default branch.' >&2; exit 1 ;;
    esac
    img_tracking_ref="refs/remotes/origin/${img_ref#refs/heads/}"
    img_git fetch --depth=1 --no-tags origin "+$img_ref:$img_tracking_ref"
    img_git reset --hard "$img_tracking_ref"
    cleanup_working_img_directory
fi

# Since git ran as root, we need to change ownership of the htdocs and logs directories to the non-root user.
# This must happen AFTER all git operations are complete.
printf " === Setting ownership of files to %s:%s\n" "$PUID" "$PGID"
chown -R "$PUID":"$PGID" /usr/local/apache2/htdocs
chown -R "$PUID":"$PGID" /usr/local/apache2/logs

ls -la /usr/local/apache2/htdocs

start_httpd_workers_unprevileged
