#!/usr/bin/env bash
# Distributable app permissions only. Never apply these to signing scratch.

throttle_bundle_executable() {
    local executable
    executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Contents/Info.plist")" || return 1
    case "$executable" in
        ''|.|..|*/*) echo 'invalid CFBundleExecutable' >&2; return 1 ;;
    esac
    [ -f "$1/Contents/MacOS/$executable" ] || { echo 'missing bundle executable' >&2; return 1; }
    printf '%s\n' "$executable"
}

throttle_normalize_app_permissions() {
    local app="$1" executable path mode
    executable="$(throttle_bundle_executable "$app")" || return 1
    # find does not follow symlinks. Keep nested code executable even when a
    # restrictive cached product retained only its owner's execute bit.
    while IFS= read -r -d '' path; do
        mode="$(stat -f '%Lp' "$path")" || return 1
        if (( (8#$mode & 0111) != 0 )) || [ "$path" = "$app/Contents/MacOS/$executable" ]; then
            chmod 0755 "$path" || return 1
        else
            chmod 0644 "$path" || return 1
        fi
    done < <(find "$app" -type f -print0)
    find "$app" -type d -exec chmod 0755 {} + || return 1
    throttle_verify_app_permissions "$app"
}

# Both stat and lsbom report octal type + permission bits. Check the shipped
# metadata, not access(2) as the builder (who owns even a broken 0700 product).
throttle_check_payload_mode() {
    local path="$1" mode="$2" executable="$3" bits type permissions expected
    [[ "$mode" =~ ^[0-7]+$ ]] || return 1
    bits=$((8#$mode))
    type=$((bits & 0170000))
    permissions=$((bits & 07777))
    case "$type" in
        16384) expected=$((0755)) ;;
        32768)
            if [ "$path" = "./Throttle.app/Contents/MacOS/$executable" ] || (( (permissions & 0111) != 0 )); then
                expected=$((0755))
            else
                expected=$((0644))
            fi
            ;;
        40960) return 0 ;; # Preserve symlink metadata; never chmod its target.
        *) echo "unsupported payload type: $path ($mode)" >&2; return 1 ;;
    esac
    if [ "$permissions" -ne "$expected" ]; then
        printf 'unsafe payload permissions: %s (%s, expected %o)\n' "$path" "$mode" "$expected" >&2
        return 1
    fi
}

throttle_verify_app_permissions() {
    local app="$1" executable path relative mode
    executable="$(throttle_bundle_executable "$app")" || return 1
    [ ! -L "$app" ] || { echo 'bundle root must not be a symlink' >&2; return 1; }
    while IFS= read -r -d '' path; do
        relative="./Throttle.app${path#"$app"}"
        mode="$(stat -f '%p' "$path")" || return 1
        throttle_check_payload_mode "$relative" "$mode" "$executable" || return 1
    done < <(find "$app" -print0)
}

throttle_verify_bom_permissions() {
    local bom="$1" executable="$2" listing path mode found_app=0 found_executable=0
    listing="$(lsbom -p fm "$bom")" || return 1
    while IFS=$'\t' read -r path mode; do
        # The staging root is not an application payload entry.
        [ "$path" = . ] && continue
        case "$path" in
            ./Applications|./Applications/*)
                echo 'payload must not own /Applications metadata' >&2; return 1 ;;
        esac
        [ "$path" != './Throttle.app' ] || found_app=1
        if [ "$path" = "./Throttle.app/Contents/MacOS/$executable" ]; then
            found_executable=1
            [ "$mode" = 100755 ] || { echo 'BOM bundle executable must be a regular 0755 file' >&2; return 1; }
        fi
        throttle_check_payload_mode "$path" "$mode" "$executable" || return 1
    done <<< "$listing"
    [ "$found_app" -eq 1 ] && [ "$found_executable" -eq 1 ] || {
        echo 'BOM is missing the app or its declared executable' >&2; return 1;
    }
}
