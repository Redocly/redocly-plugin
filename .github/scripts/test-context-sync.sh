#!/usr/bin/env bash
# Tests context-sync.sh against fixture skills that a local HTTP server serves, and tests the skills check in check-plugin.sh.
# Run it from the repository root: .github/scripts/test-context-sync.sh. It needs curl, git, jq, python3 and sha256sum.
# shellcheck disable=SC2016 # The backticks in the expected text are Markdown, not a command.
set -euo pipefail

REPO="$PWD"
SCRIPTS="$REPO/.github/scripts"
MANIFEST='plugins/redocly/.claude-plugin/plugin.json'

work_dir="$(mktemp -d)"
server_pid=''
trap 'kill "$server_pid" 2> /dev/null || true; rm -rf "$work_dir"' EXIT
served="$work_dir/served"
entries="$work_dir/entries.jsonl"
passed=0
failed=0

cat > "$work_dir/build-archive.py" << 'EOF'
# Usage: build-archive.py <archive> [format:<format>] <kind>:<path>[:<value>]... Formats: ustar (default), gnu, pax (every
# entry gets a PAX header), base256 (the first header gets a base-256 uid). Kinds: file (value is the content), bytes and
# random (value is the size), link (value is the target), folder. Every entry gets mode 0755.
import gzip
import io
import os
import sys
import tarfile

FORMATS = {'ustar': tarfile.USTAR_FORMAT, 'gnu': tarfile.GNU_FORMAT, 'pax': tarfile.PAX_FORMAT, 'base256': tarfile.USTAR_FORMAT}

archive, *specifications = sys.argv[1:]
archive_format = 'ustar'
if specifications and specifications[0].startswith('format:'):
    archive_format = specifications.pop(0).split(':', 1)[1]
buffer = io.BytesIO()
with tarfile.open(fileobj=buffer, mode='w', format=FORMATS[archive_format], encoding='utf-8', errors='surrogateescape') as tar:
    for specification in specifications:
        kind, path, *rest = specification.split(':', 2)
        value = rest[0] if rest else ''
        info = tarfile.TarInfo(path)
        info.mode = 0o755
        if archive_format == 'pax':
            info.pax_headers = {'comment': 'fixture'}
        data = b''
        if kind == 'link':
            info.type = tarfile.SYMTYPE
            info.linkname = value
        elif kind == 'folder':
            info.type = tarfile.DIRTYPE
        elif kind == 'bytes':
            data = b'a' * int(value)
        elif kind == 'random':
            data = os.urandom(int(value))
        else:
            data = value.encode()
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
tar_bytes = bytearray(buffer.getvalue())
if archive_format == 'base256':
    tar_bytes[108:116] = b'\x80' + bytes(7)
    tar_bytes[148:156] = b' ' * 8
    tar_bytes[148:156] = b'%06o\x00 ' % sum(tar_bytes[:512])
with open(archive, 'wb') as file:
    file.write(gzip.compress(bytes(tar_bytes)))
EOF

# A curl that drops --max-filesize, to prove that the sync checks the size of the download itself.
mkdir "$work_dir/curl-without-cap"
cat > "$work_dir/curl-without-cap/curl" << EOF
#!/usr/bin/env bash
arguments=()
while [ \$# -gt 0 ]; do
  if [ "\$1" = --max-filesize ]; then shift 2; else arguments+=("\$1"); shift; fi
done
exec '$(command -v curl)' "\${arguments[@]}"
EOF
chmod +x "$work_dir/curl-without-cap/curl"

mkdir "$served"
python3 -I -u -m http.server 0 --bind 127.0.0.1 --directory "$served" > "$work_dir/server.log" 2>&1 &
server_pid=$!
port=''
for _ in $(seq 100); do
  port="$(sed -n 's/.* port \([0-9]*\) .*/\1/p' "$work_dir/server.log")"
  [ -z "$port" ] || break
  sleep 0.1
done
[ -n "$port" ] || { echo 'The local HTTP server did not start.' >&2; exit 1; }
BASE_URL="http://127.0.0.1:$port/agent-skills"

expect() {
  local description="$1"
  shift
  if "$@" > /dev/null 2>&1; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "not ok - $case_name: $description"
  fi
}

start_case() {
  case_name="$1"
  echo "# $case_name"
  case_dir="$work_dir/cases/$case_name"
  mkdir -p "$case_dir/plugins"
  cp -R "$REPO/plugins/redocly" "$case_dir/plugins/redocly"
  rm -rf "$case_dir/plugins/redocly/skills"
  mkdir "$case_dir/plugins/redocly/skills"
  rm -rf "${served:?}"/*
  mkdir "$served/agent-skills"
  : > "$entries"
}

mirror_file() {
  mkdir -p "$(dirname "$case_dir/plugins/redocly/skills/$1")"
  printf '%s' "$2" > "$case_dir/plugins/redocly/skills/$1"
}

digest_of() {
  echo "sha256:$(sha256sum < "$1" | cut -d ' ' -f 1)"
}

add_entry() {
  jq -nc --arg name "$1" --arg type "$2" --arg url "$3" --arg digest "$4" \
    '{name: $name, type: $type, description: "A fixture skill.", url: $url, digest: $digest}' >> "$entries"
}

publish_skill_md() {
  mkdir -p "$served/agent-skills/$1"
  printf '%s' "$2" > "$served/agent-skills/$1/SKILL.md"
  add_entry "$1" skill-md "$BASE_URL/$1/SKILL.md" "$(digest_of "$served/agent-skills/$1/SKILL.md")"
}

build_archive() {
  local name="$1"
  shift
  python3 -I "$work_dir/build-archive.py" "$served/agent-skills/$name.tar.gz" "$@"
}

publish_archive() {
  build_archive "$@"
  add_entry "$1" archive "$BASE_URL/$1.tar.gz" "$(digest_of "$served/agent-skills/$1.tar.gz")"
}

run_sync() {
  jq -s '{skills: .}' "$entries" > "$served/agent-skills/index.json"
  cp -R "$case_dir/plugins/redocly/skills" "$case_dir/skills-before"
  status=0
  # The umask 077 proves that the mirror sets the mode of an extra file, and does not get it from the umask.
  (umask 077 && cd "$case_dir" && PATH="${1:+$1:}$PATH" LC_ALL=C SKILLS_BASE_URL="$BASE_URL" GITHUB_OUTPUT="$case_dir/output" SYNC_BODY_FILE="$case_dir/body.md" \
    "$SCRIPTS/context-sync.sh") > "$case_dir/stdout" 2> "$case_dir/stderr" || status=$?
}

mirror_has() {
  printf '%s' "$2" | cmp -s - "$case_dir/plugins/redocly/skills/$1"
}

mirror_files_are() {
  local skill="$1"
  shift
  [ "$(cd "$case_dir/plugins/redocly/skills/$skill" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)" = "$(printf '%s\n' "$@")" ]
}

mirror_file_count_is() {
  [ "$(find "$case_dir/plugins/redocly/skills/$1" -type f | wc -l | tr -d ' ')" = "$2" ]
}

mirror_modes_are_0644() {
  local skill
  for skill in "$@"; do
    [ -z "$(find "$case_dir/plugins/redocly/skills/$skill" -type f ! -perm 644)" ] || return 1
  done
}

body_has() {
  grep -qxF -- "$1" "$case_dir/body.md"
}

version_is_unchanged() {
  cmp -s "$REPO/$MANIFEST" "$case_dir/$MANIFEST"
}

next_version() {
  local current
  current="$(jq -r .version "$REPO/$MANIFEST")"
  echo "${current%.*}.$((${current##*.} + 1))"
}

expect_refused() {
  expect 'the run fails' [ "$status" -ne 0 ]
  expect "the error says: $1" grep -qF -- "$1" "$case_dir/stderr"
  expect 'the mirror does not change' diff -r "$case_dir/skills-before" "$case_dir/plugins/redocly/skills"
  expect 'the version does not change' version_is_unchanged
}

# A fixture with a changed skill-md skill and a broken archive skill. A refusal of the archive must stop the whole run.
start_refusal_case() {
  start_case "$1"
  mirror_file alpha/SKILL.md 'alpha'
  publish_skill_md alpha 'alpha, version 2'
}

start_case skill-md-up-to-date
mirror_file alpha/SKILL.md 'alpha'
publish_skill_md alpha 'alpha'
run_sync
expect 'the run passes' [ "$status" -eq 0 ]
expect 'the script says that the skills are up to date' grep -qxF 'The skills are up to date.' "$case_dir/stdout"
expect 'the output is changed=false' grep -qxF 'changed=false' "$case_dir/output"
expect 'the mirror does not change' diff -r "$case_dir/skills-before" "$case_dir/plugins/redocly/skills"

start_case skill-md-changes
mirror_file alpha/SKILL.md 'alpha'
mirror_file gamma/SKILL.md 'gamma'
publish_skill_md alpha 'alpha, version 2'
publish_skill_md delta 'delta'
run_sync
version="$(next_version)"
expect 'the run passes' [ "$status" -eq 0 ]
expect 'the output is changed=true' grep -qxF 'changed=true' "$case_dir/output"
expect 'the output has the new version' grep -qxF "version=$version" "$case_dir/output"
expect 'the output has the title' grep -qxF 'title=chore: sync skills from redocly.com (removes gamma)' "$case_dir/output"
expect 'alpha has the new SKILL.md' mirror_has alpha/SKILL.md 'alpha, version 2'
expect 'delta is added' mirror_has delta/SKILL.md 'delta'
expect 'gamma is removed' [ ! -e "$case_dir/plugins/redocly/skills/gamma" ]
expect 'the manifest has the new version' grep -qF "\"version\": \"$version\"" "$case_dir/$MANIFEST"
cat > "$case_dir/expected-body.md" << EOF
This pull request mirrors the skills that redocly.com publishes at $BASE_URL/index.json, and raises the plugin version to $version. Each file matches its SHA-256 digest in the index.

- **Removed:** \`gamma\`. redocly.com no longer lists these skills. Make sure that this is intended: Realm also leaves a skill out of the index when an access rule hides it or when its front matter does not parse.
- **Added:** \`delta\`
- **Changed:** \`alpha\`

Do not push to this branch. The next run rebuilds it from \`main\` and replaces any commit on it.
EOF
expect 'the body is the same as for a skill-md index today' cmp -s "$case_dir/expected-body.md" "$case_dir/body.md"

start_case archive-changes
mirror_file alpha/SKILL.md 'alpha'
mirror_file beta/SKILL.md 'beta'
mirror_file beta/references/guide.md 'guide'
mirror_file beta/references/old.md 'old'
publish_skill_md alpha 'alpha'
publish_archive beta 'file:SKILL.md:beta' 'file:references/guide.md:guide, version 2' 'file:references/new.md:new' \
  'file:images/diagram.png:png'
publish_archive epsilon 'file:SKILL.md:epsilon' 'file:references/extra.md:extra'
run_sync
expect 'the run passes' [ "$status" -eq 0 ]
expect 'the output is changed=true' grep -qxF 'changed=true' "$case_dir/output"
expect 'beta has the files of the archive only' mirror_files_are beta SKILL.md images/diagram.png references/guide.md references/new.md
expect 'beta has the new guide' mirror_has beta/references/guide.md 'guide, version 2'
expect 'beta has the image' mirror_has beta/images/diagram.png 'png'
expect 'epsilon has the files of the archive' mirror_files_are epsilon SKILL.md references/extra.md
expect 'alpha does not change' mirror_has alpha/SKILL.md 'alpha'
expect 'every file of an archive skill has mode 0644' mirror_modes_are_0644 beta epsilon
expect 'the body lists the added skill' body_has '- **Added:** `epsilon`'
expect 'the body lists the files of the added skill' body_has '  - `epsilon`: added `SKILL.md`, `references/extra.md`'
expect 'the body lists the changed skill' body_has '- **Changed:** `beta`'
expect 'the body lists the files of the changed skill' \
  body_has '  - `beta`: added `images/diagram.png`, `references/new.md`; removed `references/old.md`; changed `references/guide.md`'

start_case archive-up-to-date
mirror_file beta/SKILL.md 'beta'
mirror_file beta/references/guide.md 'guide'
publish_archive beta 'file:SKILL.md:beta' 'file:references/guide.md:guide'
run_sync
expect 'the run passes' [ "$status" -eq 0 ]
expect 'the output is changed=false' grep -qxF 'changed=false' "$case_dir/output"

start_case archive-at-the-limits
specifications=('file:SKILL.md:b' 'bytes:references/big.md:2097151')
for number in $(seq 98); do specifications+=("file:references/$number.md:"); done
publish_archive beta "${specifications[@]}"
run_sync
expect 'the run passes with 100 files and 2 MiB' [ "$status" -eq 0 ]
expect 'beta has 100 files' mirror_file_count_is beta 100

start_refusal_case wrong-digest
build_archive beta 'file:SKILL.md:beta'
add_entry beta archive "$BASE_URL/beta.tar.gz" "sha256:$(printf '0%.0s' $(seq 64))"
run_sync
expect_refused 'The skill "beta" does not match its digest in the index.'

start_refusal_case parent-segment
publish_archive beta 'file:SKILL.md:beta' 'file:../escape.md:escape'
run_sync
expect_refused "The mirror refuses the archive of the skill \"beta\". The entry '../escape.md' has a '..' segment."
expect 'no file is written outside the skill folder' [ -z "$(find "$case_dir" -name escape.md)" ]

start_refusal_case absolute-path
publish_archive beta 'file:SKILL.md:beta' 'file:/tmp/escape.md:escape'
run_sync
expect_refused "The mirror refuses the archive of the skill \"beta\". The entry '/tmp/escape.md' has an absolute path."

start_refusal_case empty-segment
publish_archive beta 'file:SKILL.md:beta' 'file:references//guide.md:guide'
run_sync
expect_refused "The entry 'references//guide.md' has an empty segment."

start_refusal_case backslash
publish_archive beta 'file:SKILL.md:beta' 'file:references\guide.md:guide'
run_sync
expect_refused "The entry 'references\\\\guide.md' has a backslash."

start_refusal_case symbolic-link
publish_archive beta 'file:SKILL.md:beta' 'link:references/guide.md:../SKILL.md'
run_sync
expect_refused "The mirror refuses the archive of the skill \"beta\". The entry 'references/guide.md' is not a regular file."

start_refusal_case folder-entry
publish_archive beta 'folder:references' 'file:SKILL.md:beta'
run_sync
expect_refused "The entry 'references' is not a regular file."

start_refusal_case extension
publish_archive beta 'file:SKILL.md:beta' 'file:scripts/run.sh:echo'
run_sync
expect_refused "The entry 'scripts/run.sh' has an extension that is not .md, .png, .jpg, .jpeg, .gif or .webp."

start_refusal_case hidden-file
publish_archive beta 'file:SKILL.md:beta' 'file:references/.notes.md:notes'
run_sync
expect_refused "The entry 'references/.notes.md' has a hidden segment."

start_refusal_case duplicate-entry
publish_archive beta 'file:SKILL.md:beta' 'file:SKILL.md:other'
run_sync
expect_refused "The entry 'SKILL.md' is in the archive more than once."

start_refusal_case file-and-folder
publish_archive beta 'file:SKILL.md:beta' 'file:references.md:guide' 'file:references.md/guide.md:guide'
run_sync
expect_refused "The entry 'references.md' is a file and a folder."

start_refusal_case file-names-differ-only-by-case
publish_archive beta 'file:SKILL.md:beta' 'file:references/Guide.md:upper' 'file:references/guide.md:lower'
run_sync
expect_refused "The mirror refuses the archive of the skill \"beta\". The entries 'references/Guide.md' and 'references/guide.md' differ only by case."

start_refusal_case folder-names-differ-only-by-case
publish_archive beta 'file:SKILL.md:beta' 'file:References/a.md:upper' 'file:references/b.md:lower'
run_sync
expect_refused "The entries 'References' and 'references' differ only by case."

start_refusal_case too-many-files
specifications=('file:SKILL.md:beta')
for number in $(seq 100); do specifications+=("file:references/$number.md:$number"); done
publish_archive beta "${specifications[@]}"
run_sync
expect_refused 'The mirror refuses the archive of the skill "beta". The archive has more than 100 files.'

start_refusal_case too-large-unpacked
publish_archive beta 'file:SKILL.md:b' 'bytes:references/big.md:2097152'
run_sync
expect_refused 'The mirror refuses the archive of the skill "beta". The files in the archive are larger than 2 MiB.'

start_refusal_case too-large-download
publish_archive beta 'file:SKILL.md:beta' 'random:images/noise.png:2200000'
run_sync
expect_refused 'The mirror refuses the archive of the skill "beta". It does not download, or it is larger than 2 MiB.'

start_refusal_case no-root-skill-md
publish_archive beta 'file:references/SKILL.md:beta' 'file:references/guide.md:guide'
run_sync
expect_refused 'The mirror refuses the archive of the skill "beta". The archive has no SKILL.md at its root.'

start_refusal_case too-large-download-without-curl-cap
publish_archive beta 'file:SKILL.md:beta' 'random:images/noise.png:2200000'
run_sync "$work_dir/curl-without-cap"
expect_refused 'The mirror refuses the archive of the skill "beta". It does not download, or it is larger than 2 MiB.'

start_refusal_case gzip-bomb
head -c 3000000 /dev/zero | gzip > "$served/agent-skills/beta.tar.gz"
add_entry beta archive "$BASE_URL/beta.tar.gz" "$(digest_of "$served/agent-skills/beta.tar.gz")"
run_sync
expect_refused 'The mirror refuses the archive of the skill "beta". The archive unpacks to more than'

start_refusal_case corrupt-deflate
printf '\037\213\010\000\000\000\000\000\000\003not deflate data' > "$served/agent-skills/beta.tar.gz"
add_entry beta archive "$BASE_URL/beta.tar.gz" "$(digest_of "$served/agent-skills/beta.tar.gz")"
run_sync
expect_refused 'The mirror refuses the archive of the skill "beta". The archive is not a valid .tar.gz file.'
expect 'the error is one line' [ "$(wc -l < "$case_dir/stderr" | tr -d ' ')" = 1 ]

start_refusal_case pax-header
publish_archive beta 'format:pax' 'file:SKILL.md:beta'
run_sync
expect_refused "The mirror refuses the archive of the skill \"beta\". The entry 'SKILL.md' has a PAX or GNU extension header."

start_refusal_case gnu-long-name
long_name="references/$(printf 'a%.0s' $(seq 100)).md"
publish_archive beta 'format:gnu' "file:$long_name:long" 'file:SKILL.md:beta'
run_sync
expect_refused "The entry '$long_name' has a PAX or GNU extension header."

start_refusal_case gnu-header
publish_archive beta 'format:gnu' 'file:SKILL.md:beta'
run_sync
expect_refused "The entry 'SKILL.md' does not have a POSIX ustar header."

start_refusal_case base-256-number
publish_archive beta 'format:base256' 'file:SKILL.md:beta'
run_sync
expect_refused "The entry 'SKILL.md' has a base-256 number."

start_refusal_case path-longer-than-100-bytes
long_path="references/$(printf 'a%.0s' $(seq 90))/guide.md"
publish_archive beta 'file:SKILL.md:beta' "file:$long_path:guide"
run_sync
expect_refused "The entry '$long_path' is longer than 100 bytes."

start_refusal_case not-utf-8-name
publish_archive beta 'file:SKILL.md:beta' $'file:references/bad\xff.md:bad'
run_sync
expect_refused "The entry 'references/bad\\udcff.md' has a character that is not printable."
expect 'the error is one line' [ "$(wc -l < "$case_dir/stderr" | tr -d ' ')" = 1 ]

start_refusal_case bidi-name
publish_archive beta 'file:SKILL.md:beta' $'file:references/a\u202egnp.md:bidi'
run_sync
expect_refused "The entry 'references/a\\u202egnp.md' has a character that is not printable."

start_refusal_case c1-control-name
publish_archive beta 'file:SKILL.md:beta' $'file:references/a\u0085b.md:control'
run_sync
expect_refused "The entry 'references/a\\x85b.md' has a character that is not printable."

start_refusal_case backtick-name
publish_archive beta 'file:SKILL.md:beta' 'file:references/a`b.md:backtick'
run_sync
expect_refused "The entry 'references/a\`b.md' has a backtick."

start_case at-sign-in-body
publish_archive beta 'file:SKILL.md:beta' 'file:references/@team.md:team'
run_sync
expect 'the run passes' [ "$status" -eq 0 ]
expect 'the body prints the name in a code span' body_has '  - `beta`: added `SKILL.md`, `references/@team.md`'

start_refusal_case not-gzip
printf 'not an archive' > "$served/agent-skills/beta.tar.gz"
add_entry beta archive "$BASE_URL/beta.tar.gz" "$(digest_of "$served/agent-skills/beta.tar.gz")"
run_sync
expect_refused 'The mirror refuses the archive of the skill "beta". The archive is not a valid .tar.gz file.'

start_refusal_case zip-url
publish_archive beta 'file:SKILL.md:beta'
add_entry gamma archive "$BASE_URL/gamma.zip" "$(digest_of "$served/agent-skills/beta.tar.gz")"
run_sync
expect_refused 'The skills index has invalid entries: gamma'

start_refusal_case archive-url-in-skill-folder
publish_archive beta 'file:SKILL.md:beta'
add_entry gamma archive "$BASE_URL/gamma/gamma.tar.gz" "$(digest_of "$served/agent-skills/beta.tar.gz")"
run_sync
expect_refused 'The skills index has invalid entries: gamma'

start_refusal_case skill-md-type-with-archive-url
publish_archive beta 'file:SKILL.md:beta'
add_entry gamma skill-md "$BASE_URL/gamma.tar.gz" "$(digest_of "$served/agent-skills/beta.tar.gz")"
run_sync
expect_refused 'The skills index has invalid entries: gamma'

start_refusal_case unknown-type
publish_archive beta 'file:SKILL.md:beta'
add_entry gamma zip "$BASE_URL/gamma.tar.gz" "$(digest_of "$served/agent-skills/beta.tar.gz")"
run_sync
expect_refused 'The skills index has invalid entries: gamma'

checkout="$work_dir/checkout"
mkdir "$checkout"
git -C "$REPO" archive HEAD | tar -x -C "$checkout"
git -C "$checkout" init --quiet
git -C "$checkout" add --all

# Each case breaks a copy of the checkout and expects check-plugin.sh to fail with a message that names the path.
expect_check_fails() {
  case_name="check-plugin-$1"
  echo "# $case_name"
  local copy="$work_dir/cases/$case_name" path="$2"
  shift 2
  cp -R "$checkout" "$copy"
  (cd "$copy/plugins/redocly/skills" && "$@")
  status=0
  (cd "$copy" && "$SCRIPTS/check-plugin.sh") > /dev/null 2> "$copy.stderr" || status=$?
  expect 'the check fails' [ "$status" -ne 0 ]
  expect "the error names $path" grep -qF -- "$path" "$copy.stderr"
}

expect_check_fails symbolic-link plugins/redocly/skills/redocly/link.md ln -s SKILL.md redocly/link.md
expect_check_fails hidden-file plugins/redocly/skills/redocly/.notes.md touch redocly/.notes.md
expect_check_fails hidden-folder plugins/redocly/skills/redocly/.notes sh -c 'mkdir redocly/.notes && touch redocly/.notes/a.md'
expect_check_fails executable-file plugins/redocly/skills/redocly/run.md sh -c 'touch redocly/run.md && chmod +x redocly/run.md'
expect_check_fails extension plugins/redocly/skills/redocly/run.sh touch redocly/run.sh
expect_check_fails no-skill-md plugins/redocly/skills/empty sh -c 'mkdir -p empty/references && touch empty/references/a.md'
expect_check_fails loose-file plugins/redocly/skills/notes.md touch notes.md
touch "$work_dir/case-probe" "$work_dir/CASE-PROBE"
if [ "$(find "$work_dir" -maxdepth 1 -iname case-probe | wc -l | tr -d ' ')" = 2 ]; then
  expect_check_fails names-differ-only-by-case \
    'plugins/redocly/skills/redocly/Guide.md and plugins/redocly/skills/redocly/guide.md' touch redocly/Guide.md redocly/guide.md
else
  echo '# check-plugin-names-differ-only-by-case: skipped, because this file system ignores case'
fi

# Each case replaces the skills of a copy with one skill. The body is the text after the closing --- line of the front matter.
expect_skill_size() {
  case_name="check-plugin-skill-size-$1"
  echo "# $case_name"
  local copy="$work_dir/cases/$case_name" expected="$2" extra_front_matter="$3" body_bytes="$4" closing_line="${5:----}" line_ending="${6:-lf}"
  cp -R "$checkout" "$copy"
  rm -rf "$copy/plugins/redocly/skills"
  mkdir -p "$copy/plugins/redocly/skills/redocly"
  {
    printf -- '---\nname: redocly\ndescription: A fixture skill.\n%s%s\n' "$extra_front_matter" "$closing_line"
    head -c "$((body_bytes - 1))" /dev/zero | tr '\0' a
    echo
  } > "$copy/plugins/redocly/skills/redocly/SKILL.md"
  [ "$line_ending" != crlf ] || { sed 's/$/\r/' "$copy/plugins/redocly/skills/redocly/SKILL.md" > "$copy.crlf" && mv "$copy.crlf" "$copy/plugins/redocly/skills/redocly/SKILL.md"; }
  status=0
  (cd "$copy" && "$SCRIPTS/check-plugin.sh") > /dev/null 2> "$copy.stderr" || status=$?
  if [ "$expected" = pass ]; then
    expect 'the check passes' [ "$status" -eq 0 ]
  else
    expect 'the check fails' [ "$status" -ne 0 ]
    expect 'the error names the skill and the limit' grep -qE -- 'redocly has a body of [0-9]+ bytes. The limit is 24000 bytes.' "$copy.stderr"
  fi
}

expect_skill_size at-the-limit pass '' 24000
expect_skill_size over-the-limit fail '' 24001
long_front_matter="$(printf 'note: %s\n' "$(head -c 30000 /dev/zero | tr '\0' a)")"
expect_skill_size crlf-over-the-limit fail '' 24001 --- crlf
expect_skill_size closing-line-with-trailing-space fail '' 24001 '--- '
expect_skill_size long-front-matter pass "$long_front_matter" 100

# Each case replaces the skills of a copy with one skill whose SKILL.md has one link, and creates the file when a fourth argument names it.
expect_skill_link() {
  case_name="check-plugin-skill-link-$1"
  echo "# $case_name"
  local copy="$work_dir/cases/$case_name" expected="$2" target="$3" existing_file="${4:-}"
  cp -R "$checkout" "$copy"
  rm -rf "$copy/plugins/redocly/skills"
  mkdir -p "$copy/plugins/redocly/skills/redocly"
  printf -- '---\nname: redocly\ndescription: A fixture skill.\n---\nRead [the page](%s).\n' "$target" > "$copy/plugins/redocly/skills/redocly/SKILL.md"
  [ -z "$existing_file" ] || { mkdir -p "$(dirname "$copy/plugins/redocly/skills/redocly/$existing_file")" && touch "$copy/plugins/redocly/skills/redocly/$existing_file"; }
  status=0
  (cd "$copy" && "$SCRIPTS/check-plugin.sh") > /dev/null 2> "$copy.stderr" || status=$?
  if [ "$expected" = pass ]; then
    expect 'the check passes' [ "$status" -eq 0 ]
  else
    expect 'the check fails' [ "$status" -ne 0 ]
    expect 'the error names the skill and the missing file' grep -qF -- 'redocly links to references/x.md, which is not in the skill folder.' "$copy.stderr"
    expect 'the error names the fix' grep -qF -- 'Fix it at the skill source or in the sync' "$copy.stderr"
  fi
}

expect_skill_link existing-file pass references/x.md references/x.md
expect_skill_link missing-file fail references/x.md
expect_skill_link missing-asset-with-title fail 'references/x.md "Title"'
expect_skill_link existing-file-with-fragment pass 'references/x.md#part' references/x.md
expect_skill_link missing-file-with-fragment fail 'references/x.md#part'
expect_skill_link https-url pass https://example.com/references/x.md
expect_skill_link anchor pass '#anchor'
expect_skill_link other-folder pass other/page.md
expect_skill_link dot-slash pass ./page.md
expect_skill_link dot-slash-references pass ./references/x.md

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
