#!/usr/bin/env bash
# Checks the marketplaces, the plugin and the MCP Registry entry. Run it from the repository root: .github/scripts/check-plugin.sh [base]
# It needs claude on PATH. With a base commit (CI passes the base branch of the pull request), it also checks that a change to the
# plugin or to server.json raises the version, and it checks a changed server.json against the MCP Registry, for which it downloads
# mcp-publisher unless it is on PATH. REGISTRY_CHECK=always runs the registry check without a base.
set -euo pipefail

PLUGIN_DIR='plugins/redocly'
REFERENCE="$PLUGIN_DIR/.claude-plugin/plugin.json"
SERVER_JSON='server.json'
REGISTRY='https://registry.modelcontextprotocol.io'
SKILL_BODY_LIMIT=24000
base="${1:-}"

fail() {
  echo "$1" >&2
  exit 1
}

# Prints the keys that both JSON values have but with different values. A key in only one of them is not compared.
different_keys() {
  jq -rn --argjson a "$1" --argjson b "$2" \
    '[$a | keys[] | select(. as $key | $b | has($key)) | select($a[.] != $b[.])] | join(", ")'
}

# When the change since the base commit touches the path, checks that the version is higher than the one in the JSON file on the base.
version_raised() {
  local path="$1" file="$2" version="$3" advice="$4" base_version highest
  { [ -n "$base" ] && ! git diff --quiet "$base" HEAD -- "$path" && git cat-file -e "$base:$file" 2> /dev/null; } || return 0
  echo "The version in $file is higher than on $base."
  base_version="$(git show "$base:$file" | jq -r .version)"
  highest="$(printf '%s\n%s\n' "$base_version" "$version" | sort -V | tail -1)"
  if [ "$version" = "$base_version" ] || [ "$highest" != "$version" ]; then
    fail "This change touches $path. Raise the version above $base_version $advice."
  fi
}

echo 'Every JSON file parses.'
git ls-files -z '*.json' | xargs -0 -n1 jq empty

echo 'The plugin manifests share one x.y.z version.'
versions="$(jq -r .version "$PLUGIN_DIR"/.*-plugin/plugin.json | sort -u)"
[[ "$versions" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Found these versions: ${versions//$'\n'/, }"
version="$versions"

echo 'The MCP server sends the plugin version.'
mcp="$PLUGIN_DIR/.mcp.json"
codex="$PLUGIN_DIR/.codex-plugin/plugin.json"
jq -e --arg version "$version" '[.mcpServers[].headers["X-Redocly-Plugin-Version"]] | length > 0 and all(. == $version)' "$mcp" > /dev/null \
  || fail "Set X-Redocly-Plugin-Version to $version in the headers in $mcp."

echo 'The Codex manifest has the same MCP servers inline, with http_headers, because Codex reads no other header field.'
jq -e --slurpfile claude "$mcp" \
  '(.mcpServers | type) == "object" and (.mcpServers | map_values({url, headers: .http_headers})) == ($claude[0].mcpServers | map_values({url, headers}))' \
  "$codex" > /dev/null \
  || fail "Set mcpServers in $codex to the servers of $mcp as an inline object, with http_headers in place of headers."

echo 'The Antigravity MCP config has the same MCP servers, with only serverUrl and headers, because Antigravity does not read .mcp.json.'
antigravity_mcp="$PLUGIN_DIR/mcp_config.json"
jq -e --slurpfile claude "$mcp" \
  '(.mcpServers | all(.[]; keys == ["headers", "serverUrl"]))
    and (.mcpServers | map_values({url: .serverUrl, headers})) == ($claude[0].mcpServers | map_values({url, headers}))' \
  "$antigravity_mcp" > /dev/null \
  || fail "Set mcpServers in $antigravity_mcp to the servers of $mcp, each with only serverUrl (in place of url) and headers."

echo 'The Antigravity manifest has the fields that the Antigravity Marketplace requires.'
antigravity="$PLUGIN_DIR/.antigravity-plugin/plugin.json"
jq -e '(.name | test("^[a-z0-9]+(-[a-z0-9]+)*$")) and has("displayName") and has("author") and (.logo | startswith("./"))
  and (.suggestedPrompts | type == "array" and length >= 1 and length <= 3 and all(.[]; type == "string" and length > 0))' \
  "$antigravity" > /dev/null \
  || fail "$antigravity needs a kebab-case name, displayName, author, a logo path that starts with ./ and 1 to 3 suggestedPrompts."

echo 'The Claude MCP config has only the server fields that the Claude plugin directory allows.'
jq -e '[.mcpServers[] | keys[] | select(IN("type", "url", "headers", "timeout", "alwaysLoad", "oauth", "name", "title", "displayName", "description") | not)] == []' "$mcp" > /dev/null \
  || fail "$mcp has a server field that the Claude plugin directory refuses. Put Codex-only fields in the mcpServers of $codex."

echo 'Every plugin manifest has a name, a version and a description, and every ./ path in it exists.'
for manifest in "$PLUGIN_DIR"/.*-plugin/plugin.json; do
  jq -e 'has("name") and has("version") and has("description")' "$manifest" > /dev/null \
    || fail "$manifest needs name, version and description."
  while read -r path; do
    [ -e "$PLUGIN_DIR/$path" ] || fail "$manifest points at $path, which does not exist in $PLUGIN_DIR."
  done < <(jq -r '.. | strings | select(startswith("./"))' "$manifest")
done

echo 'The Claude icon is the same image as the logo, because the Claude plugin directory asks for the icon in .claude-plugin.'
cmp -s "$PLUGIN_DIR/assets/logo.png" "$PLUGIN_DIR/.claude-plugin/icon.png" \
  || fail "Copy $PLUGIN_DIR/assets/logo.png to $PLUGIN_DIR/.claude-plugin/icon.png."

echo "The plugin manifests and the marketplace entries agree with $REFERENCE."
reference="$(jq -c . "$REFERENCE")"
name="$(jq -r .name <<< "$reference")"
for manifest in "$PLUGIN_DIR"/.*-plugin/plugin.json; do
  filter=.
  expected="$reference"
  [ "$manifest" != "$codex" ] || filter='del(.mcpServers)'
  # Cursor's plugin schema allows only name and email in author.
  [ "$manifest" != "$PLUGIN_DIR/.cursor-plugin/plugin.json" ] || expected="$(jq -c 'del(.author.url)' <<< "$reference")"
  keys="$(different_keys "$expected" "$(jq -c "$filter" "$manifest")")"
  [ -z "$keys" ] || fail "$manifest has other values for: $keys"
done
for marketplace in .claude-plugin/marketplace.json .cursor-plugin/marketplace.json .agents/plugins/marketplace.json; do
  entry="$(jq -c --arg name "$name" '.plugins[] | select(.name == $name) | del(.source)' "$marketplace")"
  [ -n "$entry" ] || fail "$marketplace has no entry for the plugin $name."
  keys="$(different_keys "$reference" "$entry")"
  [ -z "$keys" ] || fail "The $name entry in $marketplace has other values for: $keys"
done

skills="$PLUGIN_DIR/skills"
echo "Every entry in $skills is a skill folder with SKILL.md."
for skill in "$skills"/*; do
  { [ -d "$skill" ] && [ ! -L "$skill" ] && [ -f "$skill/SKILL.md" ]; } || fail "Make $skill a skill folder with SKILL.md, or remove it."
done

echo "The skill folders hold only regular files with the extension .md, .png, .jpg, .jpeg, .gif or .webp, and no hidden or executable file."
invalid="$(find "$skills" -mindepth 1 \( -name '.*' -o -type l -o \( ! -type f ! -type d \) \
  -o \( -type f \( -perm -u=x -o -perm -g=x -o -perm -o=x \) \) \
  -o \( -type f ! \( -iname '*.md' -o -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.gif' -o -iname '*.webp' \) \) \) \
  -print | sort)"
[ -z "$invalid" ] || fail "Remove these paths, or make each a regular, not executable file with an allowed extension: ${invalid//$'\n'/, }"

echo "No two paths in $skills differ only by case, because a clone on macOS or Windows keeps only one of them."
same_case="$(find "$skills" -mindepth 1 | LC_ALL=C sort | awk '{ key = tolower($0) } key in seen { print seen[key] " and " $0 } { seen[key] = $0 }')"
[ -z "$same_case" ] || fail "Rename or remove one path of each pair that differs only by case: ${same_case//$'\n'/, }"

echo "The body of every SKILL.md is at most $SKILL_BODY_LIMIT bytes, because Google Antigravity loads no more of it."
for skill in "$skills"/*/SKILL.md; do
  body_bytes="$(awk 'closed { print } /^---[ \t\r]*$/ && NR > 1 { closed = 1 }' "$skill" | wc -c | tr -d ' ')"
  [ "$body_bytes" -le "$SKILL_BODY_LIMIT" ] \
    || fail "$(basename "$(dirname "$skill")") has a body of $body_bytes bytes. The limit is $SKILL_BODY_LIMIT bytes. Shorten the skill at its source, because the sync overwrites this file."
done

echo "Every link in a SKILL.md to a file in references/, assets/ or scripts/ points at a file in the skill folder, because the mirror gets those files only from an archive."
for skill in "$skills"/*/SKILL.md; do
  while read -r link; do
    target="${link#\]\(}"
    target="${target%%[ )]*}"
    target="${target%%#*}"
    [ -f "$(dirname "$skill")/$target" ] \
      || fail "$(basename "$(dirname "$skill")") links to $target, which is not in the skill folder. Fix it at the skill source or in the sync, because the sync overwrites the skill."
  done < <(grep -oE '\]\((references|assets|scripts)/[^)]*\)' "$skill" || true)
done

echo "$SERVER_JSON has the fields that the MCP Registry requires, and its description fits in 100 characters."
[ -f "$SERVER_JSON" ] || fail "$SERVER_JSON is missing. The MCP Registry entry needs it."
jq -e '.name | test("^com\\.redocly/[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$")' "$SERVER_JSON" > /dev/null \
  || fail "$SERVER_JSON needs a name in the form com.redocly/<name>, because the key of the publish workflow proves only redocly.com."
server_version="$(jq -r .version "$SERVER_JSON")"
[[ "$server_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "$SERVER_JSON needs an x.y.z version."
jq -e '.description | type == "string" and length > 0 and length <= 100' "$SERVER_JSON" > /dev/null \
  || fail "$SERVER_JSON needs a description of 1 to 100 characters."
jq -e '.remotes | length > 0' "$SERVER_JSON" > /dev/null || fail "$SERVER_JSON needs a remote."

echo "$SERVER_JSON points at the MCP server of the plugin, and its icons are https URLs."
server_url="$(jq -r '.remotes[0].url' "$SERVER_JSON")"
jq -e --arg url "$server_url" '.mcpServers[] | select(.url == $url)' "$PLUGIN_DIR/.mcp.json" > /dev/null \
  || fail "$SERVER_JSON points at $server_url, which is not in $PLUGIN_DIR/.mcp.json."
jq -e '.icons // [] | type == "array" and all(.[]; .src | type == "string" and startswith("https://"))' "$SERVER_JSON" > /dev/null \
  || fail "$SERVER_JSON needs icons as a list with an https URL in each src."

if [ -n "$base" ]; then
  git rev-parse --verify --quiet "$base^{commit}" > /dev/null || fail "The base $base is not a commit."
fi
version_raised "$PLUGIN_DIR" "$REFERENCE" "$version" 'in every plugin manifest'
version_raised "$SERVER_JSON" "$SERVER_JSON" "$server_version" "in $SERVER_JSON, because the MCP Registry keeps every version it has seen"

echo 'Claude Code accepts the marketplace and the plugin.'
claude plugin validate . --strict
claude plugin validate "./$PLUGIN_DIR" --strict

# The checks below call the icon host and the MCP Registry, so an outage of either would block every merge.
# They run only when the change touches server.json, or when REGISTRY_CHECK=always. A registry outage skips the registry check.
if [ "${REGISTRY_CHECK:-}" != 'always' ] && { [ -z "$base" ] || git diff --quiet "$base" HEAD -- "$SERVER_JSON"; }; then
  echo "The checks of the icons and against the MCP Registry run only for a change to $SERVER_JSON, or with REGISTRY_CHECK=always."
  exit 0
fi

echo "The icons in $SERVER_JSON are images."
while read -r icon; do
  curl -fsSIL "$icon" | grep -iq '^content-type: image/' \
    || fail "$SERVER_JSON points at the icon $icon, which does not serve an image."
done < <(jq -r '.icons[]?.src' "$SERVER_JSON")

echo "The MCP Registry accepts $SERVER_JSON."
if ! curl -fsS --max-time 10 --retry 2 "$REGISTRY/v0/health" > /dev/null; then
  echo "${GITHUB_ACTIONS:+::warning::}The MCP Registry is down, so $SERVER_JSON was not checked against it. The publish workflow checks it again."
  exit 0
fi
if ! command -v mcp-publisher > /dev/null; then
  publisher_dir="$(mktemp -d)"
  trap 'rm -rf "$publisher_dir"' EXIT
  .github/scripts/install-mcp-publisher.sh "$publisher_dir"
  PATH="$publisher_dir:$PATH"
fi
mcp-publisher validate "$SERVER_JSON"
