#!/bin/bash
set -euo pipefail

resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
source_root="$SRCROOT/main/Resources"
localizations_plist="$SRCROOT/main/Info.plist"
locales=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleLocalizations' "$localizations_plist" \
    | /usr/bin/awk '/^[[:space:]]+[A-Za-z0-9-]+$/ { gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print }')

for bundled_locale in "$resources"/*.lproj; do
    [ -d "$bundled_locale" ] || continue
    locale="${bundled_locale##*/}"
    locale="${locale%.lproj}"
    case " $locales " in
        *" $locale "*) ;;
        *) /bin/rm -rf "$bundled_locale" ;;
    esac
done

for locale in $locales; do
    bundle="$source_root/$locale.lproj"
    if [ ! -d "$bundle" ]; then
        echo "Missing localization source bundle: $locale" >&2
        exit 1
    fi
    /usr/bin/ditto "$bundle" "$resources/$locale.lproj"
done

for locale in $locales; do
    strings_file="$resources/$locale.lproj/Localizable.strings"
    if [ ! -f "$strings_file" ]; then
        echo "Missing localized strings for CFBundleLocalizations entry: $locale" >&2
        exit 1
    fi
    /usr/bin/plutil -lint "$strings_file" >/dev/null
done

echo "Verified $(printf '%s\n' "$locales" | /usr/bin/wc -l | /usr/bin/tr -d ' ') localized resource bundles."
