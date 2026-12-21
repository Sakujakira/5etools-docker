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
IMG_CACHE=${IMG_CACHE:-TRUE}

# Reserved paths used only for cacheless image installations.
image_dir=/usr/local/apache2/htdocs/img
image_git_dir=/root/.cache/git/.git
image_retired_cache=/root/.cache/git/.5etools-img-retired
image_stage=/usr/local/apache2/.5etools-img-stage
image_publish=/usr/local/apache2/htdocs/.5etools-img-publish
image_revision=.5etools-img-revision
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
    # In cacheless mode the image repository owns img independently of the
    # source release. Keep it until an image update has been staged.
    preserve_images=FALSE
    if [ "$IMG" = TRUE ] && [ "$IMG_CACHE" = FALSE ] && [ -d "$image_dir" ]; then
        preserve_images=TRUE
    fi
    # Remove the old version marker first. Publish the new one last so that a
    # failed install is retried rather than mistaken for a completed update.
    rm -f -- "$htdocs/package.json"
    for entry in "$htdocs"/* "$htdocs"/.[!.]* "$htdocs"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        [ "${entry##*/}" = homebrew ] && continue
        if [ "$preserve_images" = TRUE ] && [ "${entry##*/}" = img ]; then
            continue
        fi
        rm -rf -- "$entry"
    done

    for entry in ./* ./.[!.]* ./..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        case "${entry##*/}" in
            package.json) continue ;;
            img)
                if [ "$preserve_images" = TRUE ]; then
                    continue
                fi
                ;;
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
    # This function also runs against the temporary clone in cacheless mode.
    rm -rf -- "$1/LICENSE" "$1/.github" "$1/.gitignore" \
        "$1/.gitattributes" "$1/.dockerignore" "$1/.editorconfig" "$1/Dockerfile"
}

path_exists() {
    [ -e "$1" ] || [ -L "$1" ]
}

image_error() {
    printf ' === Image update error: %s\n' "$*" >&2
    exit 1
}

# Renaming a separately mounted img directory could turn into a copy/remove
# across filesystems. Refuse nested mounts before touching managed paths.
reject_image_mounts() {
    [ -r /proc/self/mountinfo ] || image_error 'Cannot verify image directory mount boundaries.'
    if awk -v path="$1" '$5 == path || index($5, path "/") == 1 { found=1 } END { exit !found }' /proc/self/mountinfo; then
        image_error "Separate or nested mount at $1; cacheless publication requires the normal htdocs and git-cache mounts."
    fi
}

# These fixed, reserved directories belong to a single container startup.
# Never delete a nonempty directory that we cannot identify as ours.
create_image_temp_dir() {
    mkdir -- "$1"
    printf '%s\n' '5etools-docker image update v1' > "$1/.managed"
}

check_image_temp_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] || image_error "Unexpected path: $1"
    reject_image_mounts "$1"
    if [ ! -f "$1/.managed" ] || [ -L "$1/.managed" ] || \
        [ "$(cat "$1/.managed")" != '5etools-docker image update v1' ]; then
        # A kill immediately after mkdir can leave an empty directory.
        rmdir -- "$1" || image_error "Unrecognized image update directory: $1"
        return 1
    fi
}

# Keep the ownership marker until payload deletion is complete, otherwise
# SIGKILL during cleanup could make an owned directory look unrecognized.
remove_image_temp_dir() {
    for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        path_exists "$entry" || continue
        [ "${entry##*/}" = .managed ] && continue
        rm -rf -- "$entry"
    done
    rm -f -- "$1/.managed"
    rmdir -- "$1"
}

cleanup_image_stage() {
    if path_exists "$image_stage" && check_image_temp_dir "$image_stage"; then
        remove_image_temp_dir "$image_stage"
    fi
}

cleanup_retired_image_cache() {
    # A previous successful publication may have been interrupted while
    # removing the retired cache. Complete only that already-authorized
    # cleanup; never remove a live .git directory here.
    if path_exists "$image_retired_cache" && check_image_temp_dir "$image_retired_cache"; then
        remove_image_temp_dir "$image_retired_cache"
    fi
}

image_revision_matches() {
    [ -d "$1" ] && [ ! -L "$1" ] && \
        [ -f "$1/$image_revision" ] && [ ! -L "$1/$image_revision" ] && \
        [ "$(cat "$1/$image_revision")" = "$2" ]
}

# Publication takes place on the htdocs filesystem: first prepare the new
# directory, then rename the old directory aside and rename the new one in.
# Recover before a source rebuild or Apache start, including offline mode.
recover_image_publish() {
    if ! path_exists "$image_publish" || ! check_image_temp_dir "$image_publish"; then
        return 0
    fi
    if path_exists "$image_publish/previous"; then
        reject_image_mounts "$image_dir"
        [ -d "$image_publish/previous" ] && [ ! -L "$image_publish/previous" ] || \
            image_error 'Unexpected previous image directory.'
        if ! path_exists "$image_dir"; then
            mv -- "$image_publish/previous" "$image_dir"
        elif path_exists "$image_publish/new" || \
            ! [ -f "$image_publish/expected" ] || \
            ! image_revision_matches "$image_dir" "$(cat "$image_publish/expected")"; then
            image_error 'Ambiguous image publication; inspect both directories before restarting.'
        else
            # Keep expected and .managed until previous is entirely gone,
            # so a kill during this cleanup can be recovered on restart.
            rm -rf -- "$image_publish/previous"
        fi
    fi
    remove_image_temp_dir "$image_publish"
}

check_cacheless_paths() {
    reject_image_mounts "$image_dir"
    reject_image_mounts "$image_git_dir"
    if path_exists "$image_dir"; then
        [ -d "$image_dir" ] && [ ! -L "$image_dir" ] || \
            image_error 'Cacheless mode requires a normal img directory in htdocs.'
        if path_exists "$image_dir/.git"; then
            image_error 'Unexpected .git in the image directory; inspect interrupted update.'
        fi
    fi
    # IMG_CACHE=FALSE opts in to removal of the derived cache, but only
    # when it is a recognizable Git directory for the configured remote.
    if path_exists "$image_git_dir"; then
        [ -d "$image_git_dir" ] && [ ! -L "$image_git_dir" ] || \
            image_error 'Unexpected Git cache path.'
        git --git-dir="$image_git_dir" rev-parse --git-dir >/dev/null || \
            image_error 'Unrecognized image Git cache.'
        cache_origin=$(git --git-dir="$image_git_dir" config --get remote.origin.url) || \
            image_error 'Image Git cache has no origin; inspect it before removing.'
        [ "$cache_origin" = "$IMG_LINK" ] || \
            image_error 'Image Git cache belongs to another origin; inspect it before removing.'
    fi
}

remove_image_git_cache() {
    # Called only after the installed revision has been verified/published.
    if path_exists "$image_git_dir"; then
        check_cacheless_paths
        # Rename in the cache volume first. A hard interruption during rm
        # cannot leave a half-deleted live repository blocking a restart.
        create_image_temp_dir "$image_retired_cache"
        mv -- "$image_git_dir" "$image_retired_cache/previous"
        cleanup_retired_image_cache
    fi
}

update_images_without_cache() (
    check_cacheless_paths
    # Only the URL hash and Git commit (not the URL or any credentials) are
    # stored beside the images so a marker follows its own htdocs volume.
    origin_hash=$(printf '%s' "$IMG_LINK" | sha256sum | awk '{ print $1 }')
    remote_head=$(git ls-remote --exit-code -- "$IMG_LINK" HEAD)
    remote_commit=$(printf '%s\n' "$remote_head" | awk '$2 == "HEAD" { print $1 }')
    case "$remote_commit" in
        ''|*[!0-9a-f]*) image_error 'Invalid remote image revision.' ;;
    esac
    case "${#remote_commit}" in 40|64) ;; *) image_error 'Invalid remote image revision length.' ;; esac

    if image_revision_matches "$image_dir" "$origin_hash $remote_commit"; then
        printf '%s\n' ' === Image revision unchanged, skipping image download.'
        remove_image_git_cache
        exit 0
    fi

    # Clone outside the document root, and publish only after a complete
    # checkout. The actual checkout commit, not the earlier HEAD query,
    # goes into the marker (the remote may have changed in the meantime).
    trap 'status=$?; trap - 0; recover_image_publish; cleanup_image_stage; exit "$status"' 0
    trap 'exit 1' HUP INT TERM
    create_image_temp_dir "$image_stage"
    git -c core.compression=6 clone --depth=1 --no-tags -- "$IMG_LINK" "$image_stage/new"
    installed_commit=$(git -C "$image_stage/new" rev-parse --verify HEAD)
    revision="$origin_hash $installed_commit"
    if path_exists "$image_stage/new/$image_revision"; then
        image_error 'Image repository contains the reserved revision marker.'
    fi
    cleanup_working_img_directory "$image_stage/new"
    rm -rf -- "$image_stage/new/.git"
    printf '%s\n' "$revision" > "$image_stage/new/$image_revision"

    # Copy to the target filesystem while the old directory remains intact.
    create_image_temp_dir "$image_publish"
    printf '%s\n' "$revision" > "$image_publish/expected"
    mv -- "$image_stage/new" "$image_publish/new"
    if path_exists "$image_dir"; then
        mv -- "$image_dir" "$image_publish/previous"
    fi
    mv -- "$image_publish/new" "$image_dir"
    image_revision_matches "$image_dir" "$revision" || image_error 'Published image revision missing.'
    recover_image_publish
    remove_image_git_cache
)

###################################################################################################
#################################### !Main script starts here! ####################################             
###################################################################################################

print_startup_info

# If User and group don't exist, create them. If they do exist, ignore the error and continue.
addgroup -g "$PGID" appgroup 2>/dev/null || true
adduser -D -u "$PUID" appuser -G appgroup  2>/dev/null || true

recover_image_publish
cleanup_image_stage
cleanup_retired_image_cache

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

if [ "$IMG" = TRUE ]; then
    case "$IMG_CACHE" in
        TRUE) ;;
        FALSE) check_cacheless_paths ;;
        *) image_error 'IMG_CACHE must be TRUE or FALSE.' ;;
    esac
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
if [ "$IMG" = TRUE ] && [ "$IMG_CACHE" = FALSE ]; then
    update_images_without_cache
elif [ "$IMG" = TRUE ]; then
    img_dir=$image_dir
    img_git_dir=$image_git_dir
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
    rm -f -- "$img_dir/$image_revision"
    img_git reset --hard "$img_tracking_ref"
    cleanup_working_img_directory "$img_dir"
fi

# Since git ran as root, we need to change ownership of the htdocs and logs directories to the non-root user.
# This must happen AFTER all git operations are complete.
printf " === Setting ownership of files to %s:%s\n" "$PUID" "$PGID"
chown -R "$PUID":"$PGID" /usr/local/apache2/htdocs
chown -R "$PUID":"$PGID" /usr/local/apache2/logs

ls -la /usr/local/apache2/htdocs

start_httpd_workers_unprevileged
