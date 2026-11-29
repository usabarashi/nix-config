#!/usr/bin/env bash
# Refresh packages/bins.json from each entry's latest GitHub release.
#
# Reads depName, tagPrefix, urlTemplate, and systems.*.platform, prefetches
# every supported system with `nix store prefetch-file`, and rewrites version,
# url, and hash. A second run against the same upstream releases leaves the
# file byte-for-byte unchanged.
#
# Run from the repository root:
#   nix run .#update-bins
#   nix run .#update-bins -- pi-bin
set -euo pipefail

data=packages/bins.json
if [[ ! -f $data ]]; then
  echo "error: $data not found (run from the repository root)" >&2
  exit 1
fi

if [[ $# -eq 0 ]]; then
  mapfile -t names < <(jq -r 'keys[]' "$data")
else
  names=("$@")
fi

work=$(mktemp)
cp "$data" "$work"
cleanup() {
  rm -f "$work"
}
trap cleanup EXIT

prefetch_hash() {
  local url=$1
  local json hash
  json=$(nix --extra-experimental-features nix-command store prefetch-file --json "$url")
  hash=$(jq -er '.hash' <<<"$json")
  case $hash in
    sha256-*) ;;
    *)
      echo "error: unexpected hash from nix store prefetch-file: ${hash}" >&2
      exit 1
      ;;
  esac
  printf '%s' "$hash"
}

for name in "${names[@]}"; do
  if ! jq -e --arg n "$name" 'has($n)' "$work" >/dev/null; then
    echo "error: unknown package: ${name}" >&2
    exit 1
  fi

  dep=$(jq -er --arg n "$name" '.[$n].depName' "$work")
  prefix=$(jq -er --arg n "$name" '.[$n].tagPrefix' "$work")
  template=$(jq -er --arg n "$name" '.[$n].urlTemplate' "$work")
  old_version=$(jq -er --arg n "$name" '.[$n].version' "$work")

  case $dep in
    */*) ;;
    *)
      echo "error: ${name}: depName must be owner/repo, got ${dep}" >&2
      exit 1
      ;;
  esac
  case $template in
    *'{version}'*) ;;
    *)
      echo "error: ${name}: urlTemplate is missing {version}" >&2
      exit 1
      ;;
  esac
  case $template in
    *'{platform}'*) ;;
    *)
      echo "error: ${name}: urlTemplate is missing {platform}" >&2
      exit 1
      ;;
  esac

  owner=${dep%%/*}
  repo=${dep#*/}
  echo "resolving ${name} from ${owner}/${repo}"
  release=$(
    curl -fsSL \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "https://api.github.com/repos/${owner}/${repo}/releases/latest"
  )
  tag=$(jq -er '.tag_name' <<<"$release")
  case $tag in
    "${prefix}"*) ;;
    *)
      echo "error: ${name}: tag ${tag} does not start with ${prefix}" >&2
      exit 1
      ;;
  esac
  version=${tag#"$prefix"}
  if [[ -z $version || $version == "$tag" ]]; then
    echo "error: ${name}: could not strip prefix ${prefix} from tag ${tag}" >&2
    exit 1
  fi
  if [[ $old_version == "$version" ]]; then
    echo "${name}: version ${version} (unchanged)"
  else
    echo "${name}: ${old_version} -> ${version}"
  fi

  urls=$(jq -n '{}')
  hashes=$(jq -n '{}')
  while IFS= read -r system; do
    platform=$(jq -er --arg n "$name" --arg s "$system" '.[$n].systems[$s].platform' "$work")
    old_url=$(jq -er --arg n "$name" --arg s "$system" '.[$n].systems[$s].url' "$work")
    old_hash=$(jq -er --arg n "$name" --arg s "$system" '.[$n].systems[$s].hash' "$work")
    url=${template//\{version\}/$version}
    url=${url//\{platform\}/$platform}
    case $url in
      *"$version"*) ;;
      *)
        echo "error: ${name}: rendered url does not contain version ${version}: ${url}" >&2
        exit 1
        ;;
    esac
    echo "prefetch ${name} ${system}"
    hash=$(prefetch_hash "$url")
    if [[ $url == "$old_url" && $hash == "$old_hash" ]]; then
      echo "  ${system}: unchanged"
    else
      echo "  ${system}: ${hash}"
    fi
    urls=$(jq -c --arg s "$system" --arg u "$url" '. + {($s): $u}' <<<"$urls")
    hashes=$(jq -c --arg s "$system" --arg h "$hash" '. + {($s): $h}' <<<"$hashes")
  done < <(jq -er --arg n "$name" '.[$n].systems | keys[]' "$work")

  updated=$(
    jq \
      --arg n "$name" \
      --arg version "$version" \
      --argjson urls "$urls" \
      --argjson hashes "$hashes" \
      '.[$n].version = $version
       | .[$n].systems |= with_entries(
           .value.url = $urls[.key]
           | .value.hash = $hashes[.key]
         )' "$work"
  )
  printf '%s\n' "$updated" >"$work"
done

if cmp -s "$data" "$work"; then
  echo "packages/bins.json unchanged"
else
  trap - EXIT
  mv "$work" "$data"
  echo "updated packages/bins.json"
fi
