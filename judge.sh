set -u
bad=0; round=0
while [ "$round" -lt "$ROUNDS" ]; do
  tag=three-hosts-proof-$((FIRST + round))
  echo "== $tag"
  gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" --jq '.[] | select(.tag_name == "'"$tag"'")
    | "release \(.id) draft \(.draft)", (.assets[] | "\(.name) \(.digest) [\(.label)]")' > release.txt
  echo "releases with this tag: $(grep -c "^release " release.txt)"
  cat release.txt
  green=0; red=0; lost=0; guarded=0
  for result in result/"$tag".*.result; do
    read -r host code asset digest < "$result"
    echo "$host exit $code $asset $digest"
    if [ "$code" -eq 0 ]; then
      green=$((green + 1))
      grep -qF "$asset sha256:$digest" release.txt || { echo "LOST: $host was green and its file is not there"; lost=$((lost + 1)); }
    else
      red=$((red + 1))
      grep -q "would replace the one" "result/$tag.$host.log" && guarded=$((guarded + 1))
    fi
  done
  files=$(grep -c "sha256:" release.txt)
  echo "$tag: green $green red $red guarded $guarded lost $lost files $files, $(grep "^release " release.txt | tr "\n" " ")" | tee -a "$GITHUB_STEP_SUMMARY"
  public=$(grep -c "^release .* draft false" release.txt); releases=$(grep -c "^release " release.txt)
  [ "$EXPECT" = nothing ] || [ "$public $releases" = "1 1" ] || bad=1
  case $EXPECT in
    complete) [ "$green $lost $files" = "3 0 3" ] || bad=1 ;;
    guard) [ "$guarded" -ge 1 ] && [ "$lost" -eq 0 ] && [ "$red" -eq "$guarded" ] || bad=1 ;;
  esac
  round=$((round + 1))
done
exit $bad
