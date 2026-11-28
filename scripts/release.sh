#!/usr/bin/env bash
# Releases a version: the release commit and tag, the image on GHCR, the GitHub Release as a draft, and
# then (--tray) the sync tray's installer and Velopack feed on that draft, which is published once every
# asset is read back. Deploys nothing. Normally run by the Release workflow (.github/workflows/release.yml),
# which verifies the commit first and packs the tray on Windows in between; run by hand it runs
# scripts/verify.sh itself.
# Usage: scripts/release.sh --target ghcr --bump <patch|minor|major> [--skip-verify --expect-sha SHA] [--output FILE] [--dry-run]
#        scripts/release.sh --tray DIR --tag vX.Y.Z --expect-sha SHA [--dry-run]
set -euo pipefail

# shellcheck source=scripts/lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

REGISTRY="ghcr.io/shlomiporush"
SOURCE_URL="https://github.com/ShlomiPorush/adiutor"
# Dockerfile name under docker/ and image name under REGISTRY.
DOCKERFILE="adiutor"
IMAGE="adiutor"
LABEL_KEY="adiutor"
TARGET=""
BUMP=""
EXPECT_SHA=""
SKIP_VERIFY=0
DRY_RUN=0
RESUME=0
VERSION=""
TAG=""
OUTPUT=""
TRAY_DIR=""
# 0 for a tag from before releases carried the tray (no scripts/pack-tray.ps1): no tray is built for it.
TRAY=1
# The files of the tray's build (assets.win.json), set by read_tray_build.
TRAY_FILES=()
# "<name> <size>" of each tray asset read back from the draft, set by verify_tray_assets.
VERIFIED_ASSETS=""

usage() {
  cat <<'EOF'
Usage: scripts/release.sh --target ghcr --bump <patch|minor|major> [--skip-verify --expect-sha SHA] [--output FILE] [--dry-run]
       scripts/release.sh --tray DIR --tag vX.Y.Z --expect-sha SHA [--dry-run]

  --target ghcr     Publish the image to ghcr.io/shlomiporush/adiutor. Required without --tray.
  --bump KIND       Semantic version part to increase. Required without --tray.
  --expect-sha SHA  Refuse unless main is exactly this commit (the one the workflow verified). With
                    --tray: the commit the tray was built from, which the tag must name.
  --skip-verify     Do not run scripts/verify.sh. Only with --expect-sha.
  --output FILE     Write tag=, version=, sha= (the commit to build the tray from) and tray= (false
                    for a tag from before releases carried the tray) to FILE.
  --tray DIR        Upload the tray packed in DIR (scripts/pack-tray.ps1) to the draft of --tag, read
                    every asset back and publish the release. Real tray work (--tray, or removing the
                    tray assets a stopped run left on a draft) runs only in the Release workflow
                    (GITHUB_ACTIONS=true), which runs one release at a time; a dry run runs anywhere.
  --dry-run         Check everything and print the plan without changing anything.

Steps: preflight (clean main in sync with origin, release notes present, version unused), full
scripts/verify.sh, version and changelog update, release commit and tag
pushed together, the image built from the tag with the labels adiutor.compose-sha256 and
adiutor.rollout-from (docs/deployment.md, section 12), pushed by digest, checked for those labels, pulled and
checked for the pre-stop hook and the health check (check_image_contract), then tagged with
the version, then :latest, then the GitHub Release from the CHANGELOG section as a draft. Then, with
--tray, the tray's installer and Velopack feed go on the draft through `vpk upload github`; the
release is published only once every one of them is read back from GitHub and matches the local files. When the newest tag has no published GitHub Release, an
earlier run stopped halfway: this run finishes that version instead of starting a new one, reusing
what is already published, replacing the tray assets a stopped run left on the draft and refusing
anything that was not built from the tag. Needs docker with a buildx builder that can push by digest
(docker buildx create --use --driver docker-container), git, jq and gh (logged in to
GitHub and GHCR), and for --tray the .NET SDK (tray/global.json).
EOF
}

git_() { git -C "$REPO_ROOT" "$@"; }

image_ref() { echo "$REGISTRY/$IMAGE:$1"; }

# Reads the version from package.json content on stdin.
version_in() {
  sed -nE 's/^  "version": "([0-9]+\.[0-9]+\.[0-9]+)",$/\1/p' | head -1
}

next_version() {
  local major minor patch
  IFS=. read -r major minor patch <<<"$1"
  case "$BUMP" in
    major) echo "$((major + 1)).0.0" ;;
    minor) echo "$major.$((minor + 1)).0" ;;
    patch) echo "$major.$minor.$((patch + 1))" ;;
  esac
}

unreleased_notes() {
  awk '/^## \[Unreleased\]/ { on = 1; next } /^## \[/ { on = 0 } on && NF' "$REPO_ROOT/CHANGELOG.md"
}

# Prints the notes of one released version from CHANGELOG content on stdin. Fails unless the
# CHANGELOG has exactly one dated section for it, with at least one entry.
release_notes() {
  local version="$1" text count notes
  text="$(cat)"
  count="$(grep -cE "^## \[${version//./\\.}\] - [0-9]{4}-[0-9]{2}-[0-9]{2}$" <<<"$text" || true)"
  [ "$count" = 1 ] || die "CHANGELOG.md must have exactly one dated section for $version (found $count)"
  notes="$(awk -v head="## [$version] - " '
    index($0, head) == 1 { on = 1; next }
    on && /^## / { exit }
    on { lines[++n] = $0 }
    END {
      s = 1; while (s <= n && lines[s] ~ /^[[:space:]]*$/) s++
      e = n; while (e >= s && lines[e] ~ /^[[:space:]]*$/) e--
      for (i = s; i <= e; i++) print lines[i]
    }' <<<"$text")"
  grep -qvE '^[[:space:]]*(#.*)?$' <<<"$notes" || die "the CHANGELOG.md section for $version has no entries"
  printf '%s\n' "$notes"
}

# Prints "missing", "draft <id>" or "published <id>" for the GitHub Release of a tag, from the list of
# releases (drafts included), so a draft is found by its tag and never made twice. A list that cannot be
# read never counts as missing, and two releases of one tag stop the release for the owner to sort out.
release_state() {
  local tag="$1" out count
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$tag is not a release tag"
  out="$(gh api --paginate "repos/{owner}/{repo}/releases?per_page=100" \
    --jq ".[] | select(.tag_name == \"$tag\") | (if .draft then \"draft\" else \"published\" end) + \" \" + (.id | tostring)" 2>&1)" ||
    die "cannot read the GitHub Releases: $out"
  count="$(grep -c . <<<"$out" || true)"
  case "$count" in
    0) echo missing ;;
    1)
      grep -qxE '(draft|published) [0-9]+' <<<"$out" || die "cannot read the GitHub Release $tag: $out"
      echo "$out"
      ;;
    *) die "there are $count GitHub Releases for $tag; the owner keeps one and deletes the others, then runs the release again" ;;
  esac
}

# Prints "<asset id> <name>" for each asset of a GitHub Release, by its id.
release_assets() {
  local out
  out="$(gh api "repos/{owner}/{repo}/releases/$1" --jq '.assets[] | (.id | tostring) + " " + .name' 2>&1)" ||
    die "cannot read the assets of the GitHub Release $TAG: $out"
  printf '%s\n' "$out"
}

# Prints true or false: field $2 (prerelease or immutable) of the GitHub Release with id $1.
release_flag() {
  local out
  out="$(gh api "repos/{owner}/{repo}/releases/$1" --jq ".$2" 2>&1)" || die "cannot read the GitHub Release $1: $out"
  case "$out" in
    true | false) echo "$out" ;;
    *) die "cannot read $2 of the GitHub Release $1: $out" ;;
  esac
}

# release.sh makes full releases only, and installed trays read only those (Velopack's GitHub source
# without pre-releases). A draft someone marked as a pre-release is refused and left as it is, as
# anything release.sh did not make is.
require_full_release() {
  local flag
  flag="$(release_flag "$1" prerelease)" || die "cannot read whether the GitHub Release $TAG is a pre-release"
  [ "$flag" = false ] ||
    die "the draft GitHub Release $TAG is marked as a pre-release, which installed trays never read. Clear its pre-release mark on GitHub, then run the release again."
}

# A published GitHub Release (tag $1) that carries the tray but that GitHub did not make immutable: its
# installer and feed, which installed trays update from, could still be replaced, so it never counts as
# finished. GitHub's immutable releases are on for this repository and must stay on (owner's decision
# D-T7); the job's token cannot read that setting, only each release's own mark, so the run fails here.
# Turning the setting on does not change a release published before, so the way out is to publish it again.
published_not_immutable() {
  die "the GitHub Release $1 is published with the tray, but GitHub did not make it immutable, so its installer and feed could still be replaced. Immutable releases apply only to releases published while they are on: make sure they are on (the repository's Settings, Releases, Enable release immutability), move this release back to a draft (gh release edit $1 --draft=true) and run the Release workflow again, which publishes it again, immutable."
}

# Checks the state of a published GitHub Release (tag $1, id $2) before a run counts it as finished:
# one that carries the tray must be immutable and a full release, since the tray's updater skips
# pre-releases. One from before the tray carries none and is finished. A read that fails stops the run.
check_published() {
  local assets immutable prerelease
  assets="$(tray_assets_of "$2")" || die "cannot read the assets of the GitHub Release $1"
  [ -n "$assets" ] || return 0
  immutable="$(release_flag "$2" immutable)" || die "cannot read whether the GitHub Release $1 is immutable"
  [ "$immutable" = true ] || published_not_immutable "$1" "$2"
  prerelease="$(release_flag "$2" prerelease)" || die "cannot read whether the GitHub Release $1 is a pre-release"
  [ "$prerelease" = false ] ||
    die "the GitHub Release $1 is marked as a pre-release, which the tray's updater skips, so installed trays never see it. Clear the mark (gh release edit $1 --prerelease=false), then run the release again."
}

# The tray's assets on a GitHub Release: Velopack's packages and installer (pack id AdiutorSync) and the
# feed files `vpk upload github` writes for the win channel.
is_tray_asset() {
  [[ "$1" == AdiutorSync-* || "$1" == releases.win.json || "$1" == RELEASES ]]
}

# Prints the names of the tray assets among "<asset id> <name>" lines on stdin, sorted.
tray_names() {
  local id name
  while read -r id name; do
    if [ -n "$id" ] && is_tray_asset "$name"; then echo "$name"; fi
  done | sort
}

# Prints the tray assets of a GitHub Release, one name per line, sorted. Fails when the assets cannot be
# read: called inside $(...), where errexit is off, it must never answer "none" for an error.
tray_assets_of() {
  local assets
  assets="$(release_assets "$1")" || return 1
  tray_names <<<"$assets"
}

# Real tray work (removing, uploading or publishing a release's tray assets) runs only in the Release
# workflow, whose concurrency group runs one release at a time: two runs on one draft could publish it
# with assets the other removed. A dry run, and a release without the tray, run anywhere.
require_release_workflow() {
  [ "${GITHUB_ACTIONS:-}" = true ] ||
    die "real tray releases go through the Release workflow, whose concurrency group runs one release at a time. Run the workflow, or add --dry-run here."
}

# Removes the tray assets an earlier, stopped run left on the draft $1 of TAG: a package built again never
# matches them byte for byte, and `vpk upload github` refuses a draft that already holds a feed. Only from
# that draft, checked again before each removal, and only the tray's names.
clear_tray_assets() {
  local draft="$1" assets id name
  assets="$(release_assets "$draft")"
  while read -r id name; do
    if [ -z "$id" ] || ! is_tray_asset "$name"; then continue; fi
    require_release_workflow
    [ "$(release_state "$TAG")" = "draft $draft" ] || die "the GitHub Release $TAG is no longer the draft $draft; nothing more is removed"
    echo "    removing $name, left on the draft by an earlier run"
    gh api -X DELETE "repos/{owner}/{repo}/releases/assets/$id" >/dev/null ||
      die "removing $name from the draft $TAG failed. Run the release again."
  done <<<"$assets"
}

image_config() {
  local out
  out="$(docker buildx imagetools inspect "$1" --format '{{json .Image}}' 2>&1)" || die "cannot read the image $1: $out"
  tr -d '[:space:]' <<<"$out"
}

has_label() {
  grep -qF "\"$2\":\"$3\"" <<<"$1"
}

image_state() {
  local ref="$1" revision="$2" out config
  if ! out="$(docker buildx imagetools inspect --raw "$ref" 2>&1)"; then
    if grep -qiE "not found|manifest unknown" <<<"$out"; then
      echo missing
      return
    fi
    die "cannot read $ref from the registry: $out"
  fi
  config="$(image_config "$ref")" || exit 1
  if has_label "$config" org.opencontainers.image.revision "$revision"; then
    echo match
  else
    echo other
  fi
}

require_earlier_image() {
  local earlier ref out
  earlier="$(git_ tag -l 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | grep -vxF "$TAG" | head -1 || true)"
  [ -n "$earlier" ] || return 0
  ref="$(image_ref "${earlier#v}")"
  out="$(docker buildx imagetools inspect --raw "$ref" 2>&1)" ||
    die "the registry does not show $ref of the earlier release $earlier, so it cannot tell whether $VERSION is free: $out"
}

require_digest_builder() {
  local driver
  driver="$(docker buildx inspect 2>/dev/null | sed -nE 's/^Driver:[[:space:]]*//p' | head -1 || true)"
  if [ -z "$driver" ] || [ "$driver" = docker ]; then
    die "the buildx builder in use (driver ${driver:-unknown}) cannot push by digest. Create one with 'docker buildx create --use --driver docker-container' and run again."
  fi
}

compose_sha256() {
  local hash
  hash="$(git_ show "$1:docker-compose.yml" | sha256sum | cut -d' ' -f1)" || die "cannot read docker-compose.yml at $1"
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || die "cannot hash docker-compose.yml at $1"
  echo "$hash"
}

rollout_from() {
  local ref="$1" version="$2" change first=""
  change="$(git_ log -1 --format=%H "$ref" -- drizzle docker/rollout.txt)" || die "cannot read the history of $ref"
  if [ -n "$change" ]; then
    first="$(git_ tag -l 'v[0-9]*.[0-9]*.[0-9]*' --contains "$change" --merged "$ref" --sort=v:refname | head -1)" ||
      die "cannot read the release tags of $ref"
  fi
  if [ -n "$first" ]; then echo "${first#v}"; else echo "$version"; fi
}

newest_tag() {
  git_ tag -l 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | head -1
}

preflight() {
  info "Preflight"
  require_docker
  command -v gh >/dev/null 2>&1 || die "gh (the GitHub CLI) is required"
  [ "$(git_ rev-parse --abbrev-ref HEAD)" = main ] || die "releases are made from main"
  [ -z "$(git_ status --porcelain)" ] || die "the working tree is not clean"
  git_ fetch --quiet --tags origin main
  local head
  head="$(git_ rev-parse HEAD)"
  [ "$head" = "$(git_ rev-parse origin/main)" ] || die "main is not in sync with origin/main"
  if [ -n "$EXPECT_SHA" ] && [ "$head" != "$EXPECT_SHA" ]; then
    die "main is at $head, not at the verified $EXPECT_SHA: something was pushed meanwhile. Start a new release run."
  fi

  # A version is finished once its GitHub Release is published, which happens only after the tray's
  # assets are all on it and read back, and the published release passes check_published. Releases from
  # before the tray carry none and are finished too.
  local newest state held
  newest="$(newest_tag)"
  if [ -n "$newest" ]; then
    state="$(release_state "$newest")"
    if [ "${state%% *}" = published ]; then
      check_published "$newest" "${state#* }"
    else
      RESUME=1 TAG="$newest" VERSION="${newest#v}"
      git_ merge-base --is-ancestor "$TAG" HEAD || die "$TAG is not on main"
      [ "$(git_ show "$TAG:package.json" | version_in)" = "$VERSION" ] || die "package.json at $TAG is not $VERSION"
      echo "    $TAG was not finished: this run finishes it and ignores --bump $BUMP. Run again for the next version."
      if [ "${state%% *}" = draft ]; then
        held="$(tray_assets_of "${state#* }")" || die "cannot read the assets of the GitHub Release $TAG"
        echo "    its draft GitHub Release holds $(grep -c . <<<"$held" || true) tray asset(s); the tray is uploaded again"
      fi
      return
    fi
  fi

  [ -n "$(unreleased_notes)" ] || die "CHANGELOG.md has no entries under [Unreleased]"
  local current
  current="$(version_in <"$REPO_ROOT/package.json")"
  [ -n "$current" ] || die "cannot read the version from package.json"
  VERSION="$(next_version "$current")"
  TAG="v$VERSION"
  # Tags are immutable: an existing tag (origin's were fetched above) is never moved or reused.
  git_ rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists"
  require_earlier_image
  state="$(image_state "$(image_ref "$VERSION")" none)"
  [ "$state" = missing ] || die "$(image_ref "$VERSION") is already published"
  echo "    $current -> $VERSION ($TAG)"
}

create_tag() {
  if [ $SKIP_VERIFY -eq 0 ]; then
    info "Full verification"
    "$REPO_ROOT/scripts/verify.sh"
  fi
  info "Updating version and changelog"
  sed -i -E "0,/^  \"version\": \"[0-9.]+\",$/s//  \"version\": \"$VERSION\",/" "$REPO_ROOT/package.json"
  sed -i "s/^## \[Unreleased\]$/## [Unreleased]\n\n## [$VERSION] - $(date -u +%Y-%m-%d)/" "$REPO_ROOT/CHANGELOG.md"
  release_notes "$VERSION" <"$REPO_ROOT/CHANGELOG.md" >/dev/null
  git_ add package.json CHANGELOG.md
  git_ commit --quiet -m "Release $TAG"
  git_ tag -a "$TAG" -m "$TAG"
  info "Pushing the release commit and $TAG"
  # Both or neither: a tag on origin is what a later run finishes. Never forced.
  git_ push --quiet --atomic origin HEAD:refs/heads/main "refs/tags/$TAG" ||
    die "pushing the release commit and $TAG failed, so nothing was published. Run the release again."
}

build_checked_image() {
  local src="$1" revision="$2" ref="$3" meta="$4" compose from digest config label gap
  require_earlier_image
  require_digest_builder
  compose="$(compose_sha256 "$TAG")" || exit 1
  from="$(rollout_from "$TAG" "$VERSION")" || exit 1
  [[ "$from" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cannot work out $LABEL_KEY.rollout-from for $TAG"
  info "Building $ref by digest ($LABEL_KEY.rollout-from=$from)"
  docker buildx build --provenance=mode=max --sbom=true \
    -f "$src/docker/$DOCKERFILE.Dockerfile" --build-arg "VERSION=$VERSION" \
    --label "org.opencontainers.image.revision=$revision" \
    --label "org.opencontainers.image.source=$SOURCE_URL" \
    --label "org.opencontainers.image.version=$VERSION" \
    --label "$LABEL_KEY.compose-sha256=$compose" \
    --label "$LABEL_KEY.rollout-from=$from" \
    --output "type=image,name=$REGISTRY/$IMAGE,push-by-digest=true,push=true" \
    --metadata-file "$meta" "$src" || die "building or pushing $ref failed. Run the release again to finish $TAG."
  digest="$(jq -r '."containerimage.digest" // empty' "$meta")" || die "cannot read the build's metadata"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "the build of $ref gave no image digest"
  config="$(image_config "$REGISTRY/$IMAGE@$digest")" || exit 1
  for label in "org.opencontainers.image.revision=$revision" "$LABEL_KEY.compose-sha256=$compose" "$LABEL_KEY.rollout-from=$from"; do
    has_label "$config" "${label%%=*}" "${label#*=}" ||
      die "the image just built ($digest) lacks ${label%%=*}=${label#*=}, so $ref was not created. Run the release again."
  done
  docker pull --quiet "$REGISTRY/$IMAGE@$digest" >/dev/null ||
    die "pulling the image just built ($digest) failed, so $ref was not created. Start a new Release run on main (not a re-run) to finish $TAG."
  gap="$(check_image_contract "$REGISTRY/$IMAGE@$digest")" ||
    die "the image just built ($digest) does not hold the rollout contract: $gap. So $ref was not created. A new Release run on main builds $TAG again."
  docker buildx imagetools create --tag "$ref" "$REGISTRY/$IMAGE@$digest" ||
    die "creating $ref failed. Run the release again to finish $TAG."
}

publish_image() {
  local revision src meta ref state
  revision="$(git_ rev-parse "$TAG^{commit}")"
  ref="$(image_ref "$VERSION")"
  src="$(mktemp -d)"
  meta="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -rf '$src' '$meta'" EXIT
  git_ archive "$TAG" | tar -x -C "$src"
  state="$(image_state "$ref" "$revision")"
  case "$state" in
    match) echo "    $ref is already published from $TAG" ;;
    other) die "$ref exists but was not built from $TAG; it is left as it is" ;;
    missing) build_checked_image "$src" "$revision" "$ref" "$meta" ;;
  esac
  state="$(image_state "$ref" "$revision")"
  [ "$state" = match ] || die "$ref is not the image built from $TAG"
  info "Pointing $(image_ref latest) at $VERSION"
  docker buildx imagetools create --tag "$(image_ref latest)" "$ref" ||
    die "moving $(image_ref latest) failed. Run the release again to finish $TAG."
}

# The GitHub Release of TAG as a draft, from the CHANGELOG section: published by the --tray step once the
# tray is on it. A draft left by a stopped run is kept, without the tray assets it may hold.
create_draft() {
  local notes state
  state="$(release_state "$TAG")"
  case "$state" in
    draft*)
      echo "    the draft GitHub Release $TAG exists"
      require_full_release "${state#* }"
      clear_tray_assets "${state#* }"
      return
      ;;
    published*) die "the GitHub Release $TAG is published already" ;;
  esac
  notes="$(mktemp)"
  git_ show "$TAG:CHANGELOG.md" | release_notes "$VERSION" >"$notes"
  info "Creating the GitHub Release $TAG as a draft"
  if ! gh release create "$TAG" --verify-tag --draft --title "Adiutor $VERSION" --notes-file "$notes"; then
    # The request may have succeeded with its answer lost.
    state="$(release_state "$TAG")"
    [ "${state%% *}" = draft ] || die "creating the GitHub Release $TAG failed. Run the release again to finish it."
    echo "    the draft GitHub Release $TAG exists"
  fi
  rm -f "$notes"
}

# The GitHub Release of a tag made before releases carried the tray, from the CHANGELOG section, published
# at once as runs did then: such a tag has no tray to build, and is never moved or built from elsewhere.
publish_release_without_tray() {
  local notes state
  state="$(release_state "$TAG")"
  case "$state" in
    published*)
      echo "    the GitHub Release $TAG exists"
      return
      ;;
    draft*) die "the GitHub Release $TAG is a draft, but $TAG has no tray to put on it. Publish or delete the draft on GitHub, then run the release again." ;;
  esac
  notes="$(mktemp)"
  git_ show "$TAG:CHANGELOG.md" | release_notes "$VERSION" >"$notes"
  info "Creating the GitHub Release $TAG"
  if ! gh release create "$TAG" --verify-tag --title "Adiutor $VERSION" --notes-file "$notes"; then
    # The request may have succeeded with its answer lost.
    state="$(release_state "$TAG")"
    [ "${state%% *}" = published ] || die "creating the GitHub Release $TAG failed. Run the release again to finish it."
    echo "    the GitHub Release $TAG exists"
  fi
  rm -f "$notes"
}

# The commit the tray is built from: the tag's, or in a dry run of a new version the verified commit the
# release commit would follow.
build_commit() {
  if git_ rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    git_ rev-parse "$TAG^{commit}"
  else
    git_ rev-parse HEAD
  fi
}

# Whether a commit carries the tray's packaging: tags made before releases carried the tray do not.
has_tray_packaging() {
  git_ cat-file -e "$1:scripts/pack-tray.ps1" 2>/dev/null
}

# Writes the version, the commit to build the tray from and whether there is a tray to build (tray=true
# or tray=false, for a tag from before releases carried it).
write_output() {
  [ -n "$OUTPUT" ] || return 0
  printf 'tag=%s\nversion=%s\nsha=%s\ntray=%s\n' "$TAG" "$VERSION" "$(build_commit)" \
    "$([ $TRAY -eq 1 ] && echo true || echo false)" >"$OUTPUT"
}

# --- the tray (--tray) ----------------------------------------------------------------------------

sha256_of() { sha256sum "$1" | cut -d' ' -f1; }
sha1_of() { sha1sum "$1" | cut -d' ' -f1; }
size_of() { wc -c <"$1" | tr -d ' '; }

# The package type Velopack gives a package file: Full or Delta.
package_type() {
  case "$1" in
    *-full.nupkg) echo Full ;;
    *-delta.nupkg) echo Delta ;;
  esac
}

# Reads the tray's build from TRAY_DIR (scripts/pack-tray.ps1 for VERSION) into TRAY_FILES and checks it
# is whole: the installer and the full package of VERSION, every file present and named as the tray's,
# and each package listed with the type its name gives.
read_tray_build() {
  local list file type
  [ -f "$TRAY_DIR/assets.win.json" ] || die "$TRAY_DIR has no assets.win.json: pack the tray first (scripts/pack-tray.ps1)"
  list="$(jq -r '.[] | .RelativeFileName + " " + .Type' "$TRAY_DIR/assets.win.json")" || die "cannot read $TRAY_DIR/assets.win.json"
  TRAY_FILES=()
  while read -r file type; do
    TRAY_FILES+=("$file")
    [[ "$file" =~ ^AdiutorSync-[A-Za-z0-9.-]+$ ]] || die "the tray build names an unexpected file: $file"
    [[ "$file" != *.nupkg || "$file" =~ ^AdiutorSync-${VERSION//./\\.}-(full|delta)\.nupkg$ ]] ||
      die "the tray build holds $file, a package of another version than $VERSION"
    [[ "$file" != *.nupkg || "$type" = "$(package_type "$file")" ]] || die "the tray build lists $file as $type"
    [ -f "$TRAY_DIR/$file" ] || die "the tray build lists $file, which is not in $TRAY_DIR"
  done <<<"$list"
  for file in "AdiutorSync-$VERSION-full.nupkg" AdiutorSync-win-Setup.exe; do
    [[ " ${TRAY_FILES[*]} " == *" $file "* ]] || die "the tray build has no $file"
  done
}

# The tray assets the draft must hold: the build's files and the two feed files vpk writes.
expected_tray_assets() {
  printf '%s\n' "${TRAY_FILES[@]}" releases.win.json RELEASES | sort
}

# Reads every tray asset of the draft back from GitHub. The build's files must match the local ones by
# SHA-256. vpk writes the feed files at upload, so there is no local copy: releases.win.json must list
# exactly the build's packages of VERSION with their types, real SHA-256 and size, and RELEASES (Velopack's
# older feed, which vpk 1.2.161 writes as UTF-8 with a byte order mark and only the full package) only
# those packages, with their real SHA-1 and size, the full one included.
verify_tray_assets() {
  local draft="$1" assets got dir id name file want have line
  assets="$(release_assets "$draft")"
  got="$(tray_names <<<"$assets")"
  [ "$got" = "$(expected_tray_assets)" ] ||
    die "the draft $TAG holds the tray assets [$(tr '\n' ' ' <<<"$got")], not [$(expected_tray_assets | tr '\n' ' ')]. Run the release again."
  dir="$(mktemp -d)"
  while read -r id name; do
    if [ -z "$id" ] || ! is_tray_asset "$name"; then continue; fi
    gh api -H "Accept: application/octet-stream" "repos/{owner}/{repo}/releases/assets/$id" >"$dir/$name" ||
      die "reading $name back from the draft $TAG failed. Run the release again."
  done <<<"$assets"
  for file in "${TRAY_FILES[@]}"; do
    [ "$(sha256_of "$dir/$file")" = "$(sha256_of "$TRAY_DIR/$file")" ] ||
      die "$file on the draft $TAG does not match the local file. Run the release again."
  done
  want="$(for file in "${TRAY_FILES[@]}"; do
    if [[ "$file" == *.nupkg ]]; then
      echo "AdiutorSync $VERSION $(package_type "$file") $file $(sha256_of "$TRAY_DIR/$file" | tr a-f A-F) $(size_of "$TRAY_DIR/$file")"
    fi
  done | sort)"
  have="$(jq -r '.Assets[] | "\(.PackageId) \(.Version) \(.Type) \(.FileName) \(.SHA256 | ascii_upcase) \(.Size)"' "$dir/releases.win.json" | sort)" ||
    die "releases.win.json on the draft $TAG cannot be read"
  [ "$have" = "$want" ] || die "releases.win.json on the draft $TAG does not list the local packages. Run the release again."
  want="$(for file in "${TRAY_FILES[@]}"; do
    if [[ "$file" == *.nupkg ]]; then
      echo "$(sha1_of "$TRAY_DIR/$file" | tr a-f A-F) $file $(size_of "$TRAY_DIR/$file")"
    fi
  done)"
  have="$(LC_ALL=C sed $'1s/^\xef\xbb\xbf//' "$dir/RELEASES" | tr -d '\r' | awk 'NF { print toupper($1), $2, $3 }')"
  file="AdiutorSync-$VERSION-full.nupkg"
  grep -qxF "$(sha1_of "$TRAY_DIR/$file" | tr a-f A-F) $file $(size_of "$TRAY_DIR/$file")" <<<"$have" ||
    die "RELEASES on the draft $TAG does not list the full package. Run the release again."
  while IFS= read -r line; do
    grep -qxF "$line" <<<"$want" ||
      die "RELEASES on the draft $TAG lists $line, which is not a local package. Run the release again."
  done <<<"$have"
  VERIFIED_ASSETS="$(for name in $(expected_tray_assets); do echo "$name $(size_of "$dir/$name")"; done | sort)"
  rm -rf "$dir"
  echo "    $(expected_tray_assets | grep -c .) tray assets on the draft match the local files"
}

# The tray assets of this build, by name and size, must all be on the release just published (id $1): a
# run that changed the draft meanwhile cannot leave an incomplete version behind unnoticed.
require_published_complete() {
  local listed name size
  listed="$(gh api "repos/{owner}/{repo}/releases/$1" --jq '.assets[] | .name + " " + (.size | tostring)' 2>&1)" ||
    die "cannot read the assets of the GitHub Release $TAG: $listed"
  listed="$(while read -r name size; do if is_tray_asset "$name"; then echo "$name $size"; fi; done <<<"$listed" | sort)"
  [ "$listed" = "$VERIFIED_ASSETS" ] ||
    die "the GitHub Release $TAG was published without every tray asset of this build (it holds [$(tr '\n' ' ' <<<"$listed")]), so the published version is incomplete, and a published release is not changed. Release a new version."
}

tray_release() {
  local state draft repo held
  [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--tag must be a release tag such as v1.2.3"
  [ -n "$EXPECT_SHA" ] || die "--tray needs --expect-sha of the commit the tray was built from"
  VERSION="${TAG#v}"
  [ $DRY_RUN -eq 1 ] || require_release_workflow
  for tool in gh jq sha256sum sha1sum; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
  done
  info "The tray of $TAG"
  read_tray_build
  git_ fetch --quiet --tags origin
  if git_ rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    [ "$(git_ rev-parse "$TAG^{commit}")" = "$EXPECT_SHA" ] ||
      die "$TAG is at $(git_ rev-parse "$TAG^{commit}"), not at $EXPECT_SHA, which the tray was built from"
  elif [ $DRY_RUN -eq 0 ]; then
    die "$TAG does not exist. Run the release again."
  fi

  if [ $DRY_RUN -eq 1 ]; then
    info "Dry run. Would upload to the draft GitHub Release $TAG and publish it once each is read back:"
    expected_tray_assets | sed 's/^/    /'
    return 0
  fi

  state="$(release_state "$TAG")"
  case "$state" in
    missing) die "$TAG has no GitHub Release. Run the release again." ;;
    published*)
      held="$(tray_assets_of "${state#* }")" || die "cannot read the assets of the GitHub Release $TAG"
      [ "$held" = "$(expected_tray_assets)" ] ||
        die "the GitHub Release $TAG is published without the tray's assets of this build, and a published release is not changed"
      check_published "$TAG" "${state#* }"
      echo "    the GitHub Release $TAG is published with the tray"
      return 0
      ;;
  esac
  draft="${state#* }"
  require_full_release "$draft"
  clear_tray_assets "$draft"

  repo="$(gh api "repos/{owner}/{repo}" --jq .full_name)" || die "cannot read the repository's name"
  info "Uploading the tray to the draft $TAG"
  # vpk's documented GitHub upload into the existing draft (--merge, never --publish): the build's files,
  # then the feed files it writes. The token reaches vpk through its environment, not its arguments.
  (cd "$REPO_ROOT/tray" && dotnet tool restore >/dev/null &&
    VPK_TOKEN="${GH_TOKEN:-$(gh auth token)}" dotnet vpk "[win]" upload github --outputDir "$TRAY_DIR" --channel win \
      --repoUrl "https://github.com/$repo" --tag "$TAG" --merge) ||
    die "uploading the tray to the draft $TAG failed. Run the release again: it replaces what was uploaded."
  [ "$(release_state "$TAG")" = "draft $draft" ] || die "after the upload, $TAG is not the one draft $draft. Nothing was published."

  verify_tray_assets "$draft"

  info "Publishing the GitHub Release $TAG"
  # Published as a full release: the draft was checked to be one, and the tray's updater skips pre-releases.
  if ! gh api -X PATCH "repos/{owner}/{repo}/releases/$draft" -F draft=false -F prerelease=false >/dev/null; then
    # The request may have succeeded with its answer lost.
    [ "$(release_state "$TAG")" = "published $draft" ] || die "publishing the GitHub Release $TAG failed. Run the release again to finish it."
  fi
  [ "$(release_state "$TAG")" = "published $draft" ] || die "the GitHub Release $TAG is not published"
  require_published_complete "$draft"
  # The published release's own immutable mark, read a few times in case GitHub sets it a moment after
  # the publish, then the whole check a later run makes.
  local tries=0 immutable
  while :; do
    immutable="$(release_flag "$draft" immutable)" || die "cannot read whether the GitHub Release $TAG is immutable"
    [ "$immutable" = true ] && break
    tries=$((tries + 1))
    [ $tries -lt 3 ] || published_not_immutable "$TAG" "$draft"
    sleep 5
  done
  check_published "$TAG" "$draft"
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --target)
        TARGET="${2:-}"
        shift
        ;;
      --bump)
        BUMP="${2:-}"
        shift
        ;;
      --expect-sha)
        EXPECT_SHA="${2:-}"
        shift
        ;;
      --skip-verify) SKIP_VERIFY=1 ;;
      --output)
        OUTPUT="${2:-}"
        shift
        ;;
      --tray)
        TRAY_DIR="${2:-}"
        shift
        ;;
      --tag)
        TAG="${2:-}"
        shift
        ;;
      --dry-run) DRY_RUN=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage
        die "unknown option: $1"
        ;;
    esac
    shift
  done

  [ -z "$EXPECT_SHA" ] || [[ "$EXPECT_SHA" =~ ^[0-9a-f]{40}$ ]] || die "--expect-sha must be a full commit SHA"
  if [ -n "$TRAY_DIR" ]; then
    # Absolute, since vpk runs from tray/: it must read the folder read_tray_build checked.
    TRAY_DIR="$(cd "$TRAY_DIR" && pwd)" || die "--tray needs the folder of a packed tray"
    if [ -n "$TARGET$BUMP$OUTPUT" ] || [ $SKIP_VERIFY -eq 1 ]; then
      die "--tray takes only --tag, --expect-sha and --dry-run"
    fi
    tray_release
    [ $DRY_RUN -eq 1 ] || info "Released $TAG with the tray. Deploying is a separate step: see docs/deployment.md."
    return 0
  fi
  [ -z "$TAG" ] || die "--tag goes only with --tray"
  [ "$TARGET" = ghcr ] || die "an explicit target is required: --target ghcr"
  [[ "$BUMP" =~ ^(patch|minor|major)$ ]] || die "--bump must be patch, minor or major"
  [ $SKIP_VERIFY -eq 0 ] || [ -n "$EXPECT_SHA" ] || die "--skip-verify needs --expect-sha of the verified commit"

  preflight
  # A release commit only changes package.json and CHANGELOG.md, so the commit the tray is built from
  # tells for a new version too.
  if ! has_tray_packaging "$(build_commit)"; then
    TRAY=0
    echo "    $TAG has no tray packaging (scripts/pack-tray.ps1): it is from before releases carried the tray, so it is finished as runs did then, with the image and a published GitHub Release, and the tray is skipped"
  fi
  if [ $DRY_RUN -eq 1 ]; then
    if [ $RESUME -eq 1 ] && [ $TRAY -eq 0 ]; then
      info "Dry run. Would finish $TAG: the image if missing, :latest and the GitHub Release, without the tray."
    elif [ $RESUME -eq 1 ]; then
      info "Dry run. Would finish $TAG: the image if missing, :latest, the draft GitHub Release and the tray."
    else
      info "Dry run. Release notes for $TAG:"
      unreleased_notes | sed 's/^/    /'
      info "Would commit package.json and CHANGELOG.md, push them with $TAG, then publish:"
    fi
    local commit compose from
    commit="$(build_commit)"
    compose="$(compose_sha256 "$commit")" || exit 1
    from="$(rollout_from "$commit" "$VERSION")" || exit 1
    echo "    $(image_ref "$VERSION") and :latest, if missing built with $LABEL_KEY.compose-sha256=$compose $LABEL_KEY.rollout-from=$from"
    write_output
    return 0
  fi

  if [ $RESUME -eq 0 ]; then
    require_digest_builder
    create_tag
  fi
  publish_image
  if [ $TRAY -eq 0 ]; then
    publish_release_without_tray
    write_output
    info "Released $TAG without the tray. Deploying is a separate step: see docs/deployment.md."
    return 0
  fi
  create_draft
  write_output
  info "The image is published and the GitHub Release $TAG is a draft. Next: the tray, packed from $TAG on Windows (scripts/pack-tray.ps1), with scripts/release.sh --tray <dir> --tag $TAG --expect-sha <its commit>, which publishes the release."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
