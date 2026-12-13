#!/usr/bin/env bash
# Read-only verification of the known APK set. Output stays outside the Git checkout.
set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 APK_DIRECTORY EXISTING_PRIVATE_OUTPUT_PARENT" >&2
    exit 2
fi

input=$(cd -- "$1" && pwd -P)
output_parent=$(cd -- "$2" && pwd -P)
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
case "$output_parent/" in
    "$repo/"*) echo 'Choose an output directory outside the Git checkout.' >&2; exit 2 ;;
esac

for tool in apksigner aapt2 dexdump apktool jadx unzip sha256sum readelf; do
    command -v "$tool" >/dev/null || { echo "Tool missing: $tool" >&2; exit 2; }
done

umask 077
out=$(mktemp -d "$output_parent/apk-audit.XXXXXXXX")
printf 'Private output: %s\n' "$out"
{
    apksigner version
    aapt2 version
    apktool --version
    jadx --version
    readelf --version | sed -n '1p'
} > "$out/versions.txt"

cat > "$out/expected.sha256" <<'HASHES'
7635609ed403a64e3120f85211cccc8715f3959a5942b979c6a689e4c7d0962c  base.apk
8450e51bbc80015fd477e90101cb36f73edb9de89aea55374157159345b676b5  split_config.arm64_v8a.apk
1de4c2d02f460f37b09e3cb0baf6292249b830975f07de687119a63cfa71af66  split_config.ru.apk
78928eba6318ab1c29978daf02b06f3fb1ae012015a3ef3829421f2d2685ac5b  split_config.xxhdpi.apk
HASHES

(cd -- "$input" && sha256sum --strict -c "$out/expected.sha256") | tee "$out/hash-check.txt"
failed=0
printf 'bytes\tfile\n' > "$out/sizes.tsv"
while read -r _ file; do
    apk="$input/$file"
    dir="$out/${file%.apk}"
    mkdir -- "$dir"
    printf '%s\t%s\n' "$(wc -c < "$apk")" "$file" >> "$out/sizes.tsv"
    unzip -tq "$apk" > "$dir/crc.txt" 2>&1 || failed=1
    unzip -Z -1 "$apk" > "$dir/zip-entries.txt"
    apksigner verify --verbose --print-certs "$apk" > "$dir/signature.txt" 2>&1 || failed=1
    aapt2 dump xmltree "$apk" --file AndroidManifest.xml > "$dir/manifest.txt" 2>&1 || failed=1
    if grep -Fxq 'resources.arsc' "$dir/zip-entries.txt"; then
        aapt2 dump configurations "$apk" > "$dir/configurations.txt" 2>&1 || failed=1
        aapt2 dump resources "$apk" > "$dir/resources.txt" 2>&1 || failed=1
    fi
    grep -E '^classes([0-9]+)?[.]dex$' "$dir/zip-entries.txt" > "$dir/dex-entries.txt" || true
    if [[ -s "$dir/dex-entries.txt" ]]; then
        while IFS= read -r entry; do
            printf '%s\n' "$entry" >> "$dir/dex-check.txt"
            if unzip -p "$apk" "$entry" > "$dir/dex-file.tmp"; then
                dexdump -c "$dir/dex-file.tmp" >> "$dir/dex-check.txt" 2>&1 || failed=1
            else
                failed=1
            fi
        done < "$dir/dex-entries.txt"
        rm -- "$dir/dex-file.tmp"
    fi
    grep -E '^lib/[a-zA-Z0-9_-]+/[a-zA-Z0-9_.+-]+[.]so$' "$dir/zip-entries.txt" > "$dir/native-entries.txt" || true
    if [[ -s "$dir/native-entries.txt" ]]; then
        mkdir -- "$dir/native"
        while IFS= read -r entry; do
            abi=$(basename -- "$(dirname -- "$entry")")
            name=$(basename -- "$entry")
            library="$dir/native/$abi/$name"
            mkdir -p -- "$(dirname -- "$library")"
            if unzip -p "$apk" "$entry" > "$library"; then
                readelf -h -d --dyn-syms --wide "$library" > "$library.txt" 2>&1 || failed=1
            else
                failed=1
            fi
        done < "$dir/native-entries.txt"
    fi
    apktool d -s -p "$out/framework" -o "$dir/apktool" "$apk" > "$dir/apktool.txt" 2>&1 || failed=1
done < "$out/expected.sha256"

awk 'NR > 1 { total += $1 } END { printf "%.0f\tTOTAL\n", total }' "$out/sizes.tsv" >> "$out/sizes.tsv"
aapt2 dump badging "$input/base.apk" > "$out/base-badging.txt" 2>&1 || failed=1
mkdir -p -- "$out/jadx-state"/{cache,config,tmp}
JADX_CACHE_DIR="$out/jadx-state/cache" JADX_CONFIG_DIR="$out/jadx-state/config" \
    JADX_TMP_DIR="$out/jadx-state/tmp" jadx --no-res --threads-count 2 --output-dir "$out/jadx" \
    "$input/base.apk" > "$out/jadx.txt" 2>&1 || failed=1
(cd -- "$input" && sha256sum --strict -c "$out/expected.sha256") > "$out/hash-recheck.txt" || failed=1
if (( failed )); then
    echo 'At least one tool returned an error. Inspect its log and retain partial output.' >&2
fi
exit "$failed"
