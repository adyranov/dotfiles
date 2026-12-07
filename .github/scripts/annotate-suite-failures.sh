#!/usr/bin/env sh
# Publish the failures of a captured CI log as GitHub check-run annotations.
#
# Runs only from an `if: failure()` step. Annotations are served by
# api.github.com, so they stay readable where the raw log blob store is not.
# Reads the log on stdin, or from an optional first argument, and writes
# ::error workflow commands to stdout. A CELL name in the environment labels
# every annotation with the CI cell that produced it.
# GitHub keeps at most 10 annotations per step.
set -eu

# "-" is awk's stdin, so an omitted argument keeps the piping call site working.
exec awk '
function esc(s) {
  # % first, so the escapes below are not rewritten themselves.
  gsub(/%/, "%25", s)
  gsub(/\r/, "%0D", s)
  gsub(/\n/, "%0A", s)
  return s
}

# A property list ends at a comma, so a comma inside a title must be escaped.
function prop(s) {
  s = esc(s)
  gsub(/,/, "%2C", s)
  return s
}

# The cell name leads the title, which is all a check-run summary shows.
function title(s) {
  return prop(ENVIRON["CELL"] == "" ? s : ENVIRON["CELL"] ": " s)
}

# A `docker buildx` log fronts every line with a coloured `#15 44.73 ` step prefix,
# which would hide the markers below; strip it (and the colour) from the copy of the
# line used for matching and captured text.
function norm(s) {
  gsub(/\033\[[0-9;]*m/, "", s)
  sub(/^#[0-9]+ ([0-9]+\.[0-9]+ )?/, "", s)
  return s
}

# A line that names the failure itself rather than a command echo or a header.
function failure(s) {
  s = tolower(s)
  return s ~ /failed|= |denied|allowed|error|not found|unsupported|no such|diff/
}

function join(a, b) { return a == "" ? b : a " | " b }

function flush(   i, m, k) {
  if (!inblock) return
  inblock = 0
  # The location, tags and separators are skipped, so what is left is the command
  # echo and the message. Name both, failure-shaped lines first.
  m = ""
  k = 0
  for (i = 1; i <= nbody && k < 2; i++)
    if (failure(bodies[i])) { m = join(m, bodies[i]); k++ }
  for (i = 1; i <= nbody && k < 2; i++)
    if (!failure(bodies[i])) { m = join(m, bodies[i]); k++ }
  count++
  names[count] = name
  files[count] = file
  lines[count] = line
  msgs[count] = m == "" ? "test failed" : substr(m, 1, 400)
}

{
  rec = norm($0)
  if (rec ~ /[^ \t]/) {
    # Rolling tail of the last non-empty lines, for the non-Bats fallback.
    tail[tn % 6] = rec
    tn++
    # Doubling as the last few error lines, where an install or build failure
    # prints its real cause before the wrapper that failed on it.
    if (tolower(rec) ~ /error|failed|not found|denied|unsupported|invalid|no such file/) {
      if (en < 4) errs[en++] = rec
      else { for (i = 1; i < 4; i++) errs[i - 1] = errs[i]; errs[3] = rec }
    }
  }
}

rec ~ /^not ok [0-9]+ / {
  flush()
  inblock = 1
  nbody = 0
  name = rec
  sub(/^not ok [0-9]+ /, "", name)
  file = ""
  line = ""
  next
}

rec ~ /^ok [0-9]+ / || rec ~ /^1\.\.[0-9]+$/ { flush(); next }

inblock && rec ~ /^#/ {
  body = rec
  sub(/^#[ \t]*/, "", body)
  if (body ~ /^[ \t]*$/) next
  if (body ~ /^[-=*_#][-=*_# \t]*$/ || body ~ /^(---|\+\+\+) /) next
  if (body ~ /^tags:/ || body ~ /^\(from function /) next
  if (body ~ /^\(in test file /) {
    loc = body
    sub(/^\(in test file /, "", loc)
    sub(/\)$/, "", loc)
    if (match(loc, /, line [0-9]+$/)) {
      line = substr(loc, RSTART + 7) + 0
      loc = substr(loc, 1, RSTART - 1)
    }
    file = loc
    next
  }
  if (nbody < 8) bodies[++nbody] = substr(body, 1, 400)
  next
}

END {
  flush()
  if (count > 0) {
    # The tenth annotation is the overflow note once more than ten failed.
    shown = count <= 10 ? count : 9
    for (i = 1; i <= shown; i++) {
      props = ""
      if (files[i] != "") props = "file=" esc(files[i]) ","
      if (lines[i] != "") props = props "line=" lines[i] ","
      print "::error " props "title=" title(names[i]) "::" esc(msgs[i])
    }
    if (count > 10) {
      print "::error title=" title(count " test failures") "::" \
        esc("… and " (count - 9) " more failing tests, see the job log")
    }
    exit 0
  }
  # An install or build failure: the error lines say more than the log tail,
  # which usually ends on the wrapper ("failed to solve").
  if (en > 0) {
    tailstr = errs[0]
    for (i = 1; i < en; i++) tailstr = tailstr " | " errs[i]
    print "::error title=" title("CI failure") "::" esc(substr(tailstr, 1, 800))
    exit 0
  }
  n = tn < 6 ? tn : 6
  tailstr = ""
  for (i = tn - n; i < tn; i++) {
    tailstr = tailstr == "" ? tail[i % 6] : tailstr "\n" tail[i % 6]
  }
  if (tailstr == "") exit 0
  print "::error title=" title("CI failure") "::" esc(substr(tailstr, 1, 800))
}
' "${1:--}"
