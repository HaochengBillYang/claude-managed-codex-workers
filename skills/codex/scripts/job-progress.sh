#!/bin/bash
# Print a summary of the latest progress reported by each part.
if [ "$#" -ne 1 ]; then
  printf 'usage: job-progress.sh <log-file>\n' >&2
  exit 2
fi

[ -f "$1" ] && [ -r "$1" ] || exit 0

LC_ALL=C awk '
BEGIN { FS = "[[:space:]]+" }
function field(value) {
  summary = summary (summary == "" ? "" : " · ") value
}
{
  token = index($0, "[progress]")
  if (!token) next
  rest = substr($0, token + length("[progress]"))
  if (rest !~ /^[[:space:]]/) next

  for (key in fields) delete fields[key]
  n = split(rest, words, FS)
  for (i = 1; i <= n; i++) {
    eq = index(words[i], "=")
    if (eq) {
      key = substr(words[i], 1, eq - 1)
      fields[key] = substr(words[i], eq + 1)
    }
  }

  stage_word = fields["stage"]
  if (("done" in fields) && ("total" in fields) &&
      fields["done"] ~ /^[0-9]+$/ && fields["total"] ~ /^[0-9]+$/) {
    part = fields["part"]
    if (part == "") part = "main"
    done[part] = fields["done"] + 0
    total[part] = fields["total"] + 0
    if (fields["s"] ~ /^([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$/) {
      seconds[part] = fields["s"] + 0
    } else {
      delete seconds[part]
    }
    stage = stage_word
  } else if (stage_word != "" && ! ("done" in fields) && ! ("total" in fields) &&
             ! ("part" in fields) && ! ("s" in fields)) {
    stage = stage_word
  }
}
END {
  for (part in done) {
    sum_done += done[part]
    sum_total += total[part]
    have_counts = 1
    if (part in seconds) {
      remaining = (total[part] - done[part]) * seconds[part]
      if (!have_eta || remaining > eta) eta = remaining
      have_eta = 1
    }
  }
  if (stage != "") field(stage)
  if (have_counts) field(sprintf("%.0f/%.0f", sum_done, sum_total))
  if (sum_total > 0) field(sprintf("%.0f%%", int(100 * sum_done / sum_total)))
  if (have_eta) {
    eta = eta > 0 ? int(eta) : 0
    if (eta >= 3600) {
      field(sprintf("ETA %.0fh%02dm", int(eta / 3600), int(eta / 60) % 60))
    } else {
      field(sprintf("ETA %d:%02d", int(eta / 60), eta % 60))
    }
  }
  if (summary != "") print summary
}' < "$1"
