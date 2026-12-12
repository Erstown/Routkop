#!/bin/sh
# Routkop rule-set manager. Downloads and validates selected binary SRS files.
# Commands: update <sing-box-binary> | commit | rollback
. /usr/libexec/vpnpool/lib.sh

BASE_URL="${VPNPOOL_SRS_BASE:-https://github.com/itdoginfo/allow-domains/releases/latest/download}"
LIVE="$CONF_DIR/rulesets"
NEXT="$CONF_DIR/.rulesets.next"
PREV="$CONF_DIR/.rulesets.previous"
TXN="$SB_DATA/.rulesets-transaction"

valid_name() {
	case "$1" in
		russia_inside|russia_outside|geoblock|block|porn|news|anime|youtube|hdrezka|tiktok|google_ai|google_play|google_meet|hodca|discord|meta|twitter|cloudflare|cloudfront|digitalocean|hetzner|ovh|telegram|roblox)
			return 0 ;;
		*) return 1 ;;
	esac
}

validate_srs() { # $1=sing-box binary $2=file $3=tag
	local bin="$1" file="$2" tag="$3" cfg
	cfg="$SB_DATA/.ruleset-check.$$.json"
	jq -n --arg path "$file" --arg tag "$tag" '{
		log:{disabled:true},
		outbounds:[{type:"direct",tag:"direct"}],
		route:{
			rule_set:[{type:"local",tag:$tag,format:"binary",path:$path}],
			rules:[{rule_set:[$tag],outbound:"direct"}],
			final:"direct"
		}
	}' > "$cfg" || { rm -f "$cfg"; return 1; }
	local err="$cfg.err"
	"$bin" check -c "$cfg" >"$err" 2>&1
	local rc=$?
	if [ "$rc" -ne 0 ]; then
		log "rulesets: sing-box rejected $file (tag $tag): $(tr '\n' ' ' < "$err" | cut -c1-240)"
	fi
	rm -f "$cfg" "$err"
	return "$rc"
}

update_sets() {
	local bin="$1" name file tmp selected=0
	[ -x "$bin" ] || { log "rulesets: sing-box binary is not executable: $bin"; return 1; }
	# Recover an interrupted previous build before touching its rollback directory. This also
	# covers power loss between swapping LIVE/NEXT and the later config validation/commit.
	if [ -f "$TXN" ]; then rollback_sets || return 1; fi
	rm -rf "$NEXT"
	mkdir -p "$NEXT" || return 1

	# Read list values through OpenWrt's UCI shell API rather than parsing
	# "uci show" output: section aliases and quoting differ across UCI builds.
	local list_file="$SB_DATA/.rulesets-selected.$"
	mkdir -p "$SB_DATA" || { rm -rf "$NEXT"; return 1; }
	: > "$list_file" || { rm -rf "$NEXT"; return 1; }
	[ -r /lib/functions.sh ] || { log "rulesets: UCI shell library is unavailable"; rm -f "$list_file"; rm -rf "$NEXT"; return 1; }
	. /lib/functions.sh
	_ruleset_add_community() {
		local item
		# config_list_foreach implementations may pass a whitespace/newline-
		# separated aggregate instead of one callback per list item.
		for item in $1; do
			[ -n "$item" ] && printf '%s\\n' "$item" >> "$list_file"
		done
	}
	config_load vpnpool
	config_list_foreach routing community _ruleset_add_community
	while IFS= read -r name || [ -n "$name" ]; do
		[ -n "$name" ] || continue
		valid_name "$name" || {
			log "rulesets: invalid community name: $name"
			rm -f "$list_file"
			rm -rf "$NEXT"
			return 1
		}
		selected=$((selected + 1))
		file="$NEXT/$name.srs"
		tmp="$file.part"
		# A transient HTTP/network failure OR a broken upstream asset must not disable
		# a previously working list. Accept a download only after the selected engine
		# validates it; otherwise try the old cache with that same engine.
		if curl -fLsS --connect-timeout 10 --max-time 120 "$BASE_URL/$name.srs" -o "$tmp" \
			&& [ -s "$tmp" ] && validate_srs "$bin" "$tmp" "download-$name"; then
			:
		else
			rm -f "$tmp"
			if [ -s "$LIVE/$name.srs" ] && validate_srs "$bin" "$LIVE/$name.srs" "cached-$name"; then
				cp "$LIVE/$name.srs" "$tmp" || { rm -f "$list_file"; rm -rf "$NEXT"; return 1; }
				log "rulesets: download unavailable or invalid for $name; retaining validated cached copy"
			else
				log "rulesets: download unavailable/invalid and no valid cache exists: $name"
				rm -f "$list_file"
				rm -rf "$NEXT"
				return 1
			fi
		fi
		mv -f "$tmp" "$file" || { rm -f "$list_file"; rm -rf "$NEXT"; return 1; }
	done < "$list_file"
	rm -f "$list_file"

	# Keep an explicit empty directory when no communities are selected: generator will emit
	# no rule-set references and the previous selection must not remain active.
	rm -f "$NEXT"/*.part
	mkdir -p "$SB_DATA" || { rm -rf "$NEXT"; return 1; }
	rm -rf "$PREV"
	# Write the transaction marker BEFORE changing LIVE. On interruption, rollback checks
	# whether PREV exists: if not, the original LIVE directory was never moved.
	: > "$TXN" || { rm -rf "$NEXT"; return 1; }
	if [ -d "$LIVE" ]; then
		mv "$LIVE" "$PREV" || { rm -rf "$NEXT" "$TXN"; return 1; }
	else
		mkdir -p "$PREV" || { rm -rf "$NEXT" "$TXN"; return 1; }
	fi
	mv "$NEXT" "$LIVE" || {
		rm -rf "$LIVE"
		[ -d "$PREV" ] && mv "$PREV" "$LIVE"
		rm -f "$TXN"
		return 1
	}
	log "rulesets: staged $selected selected rule-set(s)"
	return 0
}

commit_sets() {
	rm -rf "$PREV" "$NEXT" "$TXN"
	return 0
}

rollback_sets() {
	[ -f "$TXN" ] || return 0
	# PREV is created only after the marker. If it is absent, interruption happened
	# before LIVE was moved and the current LIVE directory must be left untouched.
	if [ -d "$PREV" ]; then
		rm -rf "$LIVE"
		mv "$PREV" "$LIVE" || return 1
	fi
	rm -rf "$NEXT"
	rm -f "$TXN"
	log "rulesets: previous rule-set cache restored"
	return 0
}

case "${1:-}" in
	update) [ -n "${2:-}" ] || exit 2; update_sets "$2" ;;
	commit) commit_sets ;;
	rollback) rollback_sets ;;
	*) echo "Usage: $0 {update <sing-box-binary>|commit|rollback}" >&2; exit 2 ;;
esac
