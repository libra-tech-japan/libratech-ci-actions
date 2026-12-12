# shellcheck shell=bash
# scripts/lib/slack-mrkdwn.sh — shared Slack mrkdwn link formatting.
#
# Slack mrkdwn link syntax is `<url|label>`. This one-liner is duplicated across the shell-based
# Slack payload formatters (push-failure/stale-queued-run/window-notify); centralizing it keeps
# them from drifting into inconsistent link styles (bare URL vs mrkdwn vs Block Kit) -- the
# mobile-tappable-link requirement for Slack notifications ("生 URL の
# 羅列にしない").
#
# Usage: source this file, then call `mrkdwn_link "$url" "$label"`.
#
# Not `set -e`/`set -u` here: this file is sourced into callers that already set their own shell
# options, and a library file changing the caller's options is a surprise callers shouldn't have
# to guard against.

# mrkdwn_link URL LABEL — prints "<URL|LABEL>" with mrkdwn's reserved characters (& < >) escaped
# in the label only (Slack does not require escaping inside the URL segment).
#
# Uses sed rather than bash `${var//pat/rep}` parameter substitution for the escaping itself
# (実機で発覚): Bash 5.2+ turns on `patsub_replacement` by default, which makes an
# unescaped `&` inside the replacement string mean "the whole match" (ksh93/zsh-style
# backreference) instead of a literal ampersand. That silently corrupts this exact
# &/</> -> &amp;/&lt;/&gt; escaping — `<` became `<lt;` — on any bash >=5.2 (observed on the
# CodeBuild CI runner and on Homebrew bash 5.3; macOS's bundled bash 3.2 predates the option and
# was not affected, which is why this went unnoticed locally). `shopt -u patsub_replacement`
# would fix it too, but this file is sourced into callers' shells and its own header comment
# already commits to never mutating caller shell options, so sed avoids the version-dependent
# footgun entirely instead of relying on the flag.
mrkdwn_link() {
  local url="$1" label="$2"
  label="$(printf '%s' "$label" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')"
  printf '<%s|%s>' "$url" "$label"
}
