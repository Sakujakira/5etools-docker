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
    git config --global core.compression 0 # Disable compression to speed up git operations, since we are throwing away the .git directory after pulling the latest version, we don't need the compression and it can actually slow down the process.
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

    cd "$stage"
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
    # Since the img Repo is very large, we will move the .git directory to a different location to save space and reduce the attack surface. 
    # We will also remove any other files that are not needed for the server to run, such as README.md or LICENSE files.
    if [ -d /usr/local/apache2/htdocs/img/.git ]; then
        mv /usr/local/apache2/htdocs/img/.git /root/.cache/git/.git
    fi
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

# Since the img Project doesnt have package.json, we can't check for the version.
# Instead, we will pull the Project information from the API and save it to a file. 
# If the file already exists, we will check if the version matches the remote version. 
# If it doesn't match, we will pull the new version. If it does match, we will skip pulling the new version.
# Since this Repo is very large, we will use git but with --depth=1 to only pull the latest version without the history.
# This should reduce the amount of data we need to download and speed up the process.
# From a security perspective, we should move everything that could contain sensitive metadata to a different directory
# and only temporarily retrieve it to the working directory when the container starts.  
# Since we are throwing away the .git directory from 5etools-src we cant use git submodules to manage the img Repo, but
#  we can still use git to pull the latest version of the img Repo and then move away the .git directory. 
if [ "$IMG" = "TRUE" ]; then # if user wants images
    if [ -d /root/.cache/git/.git ]; then
        printf " === Existing git cache for img repository found, using it to speed up the pull\n"
        mkdir -p /usr/local/apache2/htdocs/img
        mv /root/.cache/git/.git /usr/local/apache2/htdocs/img/.git
        git -C /usr/local/apache2/htdocs/img fetch --depth=1 origin main && git -C /usr/local/apache2/htdocs/img reset --hard origin/main
        cleanup_working_img_directory
    else
        printf " === No existing git cache for img repository, creating one\n"
        printf " === This will take a while, since the img repository is very large.\n"
        mkdir -p /root/.cache/git
        printf " === Cloning img repository (%s) into /usr/local/apache2/htdocs/img ...\n" "$IMG_LINK"
        git clone --depth=1 --progress "$IMG_LINK" /usr/local/apache2/htdocs/img
        printf " === Img repository clone complete. Current HEAD:\n"
        git -C /usr/local/apache2/htdocs/img rev-parse --short HEAD || true
        cleanup_working_img_directory
    fi  
fi

# Since git ran as root, we need to change ownership of the htdocs and logs directories to the non-root user.
# This must happen AFTER all git operations are complete.
printf " === Setting ownership of files to %s:%s\n" "$PUID" "$PGID"
chown -R "$PUID":"$PGID" /usr/local/apache2/htdocs
chown -R "$PUID":"$PGID" /usr/local/apache2/logs

ls -la /usr/local/apache2/htdocs

start_httpd_workers_unprevileged
