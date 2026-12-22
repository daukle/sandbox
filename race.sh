set -u
chmod +x bin/* daukle
root=$PWD
mkdir -p result
digest() { if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

case $HOST in windows*) name=windows-x86_64 ;; macos*) name=macos-aarch64 ;; *) name=linux-x86_64 ;; esac
entry=$FILE
[ "$PLUGIN" = plugin-1.1.0 ] && [ "$FILE" != greeter.txt ] && entry=greeter-$name.txt

project() {
  rm -rf "$2"; mkdir -p "$2"
  cp toolchain.lua "$2/"; cp -R "$PLUGIN" "$2/plugin"
  sed -e "s/@TAG@/$1/" -e "s/greeter-{os}-{arch}.txt/$entry/" -e '/^once/d' daukle.toml > "$2/daukle.toml"
}

project warm-up warm-up
sed -i.bak 's#daukle/sandbox"#daukle/no-such-repository-probe"#' warm-up/daukle.toml
(cd warm-up && GITHUB_TOKEN=not-a-real-token "$root/daukle" publish > /dev/null 2>&1)

round=0
while [ "$round" -lt "$ROUNDS" ]; do
  tag=three-hosts-proof-$((FIRST + round))
  project "$tag" "$tag"
  (cd "$tag" && "$root/daukle" fixture:pack > /dev/null 2>&1)
  at=$((START + round * 90)); now=$(date +%s)
  if [ "$now" -lt "$at" ]; then sleep $((at - now)); else echo "$tag: late by $((now - at))s"; fi
  begun=$(date +%s); code=0
  (cd "$tag" && "$root/daukle" publish --verbose > "$root/result/$tag.$HOST.log" 2>&1) || code=$?
  echo "$tag $HOST exit $code, $begun to $(date +%s)"; cat "result/$tag.$HOST.log"
  asset=greeter-$name.txt; [ "$FILE" = greeter.txt ] && asset=greeter.txt
  echo "$HOST $code $asset $(digest "$tag/build/daukle/fixture/$asset")" > "result/$tag.$HOST.result"
  round=$((round + 1))
done
