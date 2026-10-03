#/bin/bash
# update flatpak manifest by using flatpak-flutter

#set -e
long_sha=`git rev-parse main`
local_repo="/home/solstice/prog/dvcs/anzan"
dist_repo="https://github.com/solsticedhiver/anzan.git"
# modify manifest to use local repo
sed -i "/url:/s|https.*$|file://${local_repo}|" org.sorobanexam.anzan.yml
sed -i "/commit:/s|: .*$|: $long_sha|" org.sorobanexam.anzan.yml

pushd ~/prog/dvcs/flatpak-flutter
echo ":: flatpak-flutter #1: generate flatpak-flutter.yml"
rm -f flatpak-flutter.yml
uv run flatpak-flutter.py --template file://${local_repo}/ --id org.sorobanexam.anzan --command anzan flatpak-flutter.yml
# use the git source for final manifest
sed -i "/url:/s|file://${local_repo}.git|${dist_repo}|" flatpak-flutter.yml
# just use our latest version of flutter
flutter_version=`flutter --version|grep ^Flutter|awk '{print $2}'`
sed -i "/tag:/s|: .*$|: ${flutter_version}|" flatpak-flutter.yml
echo ":: flatpak-flutter #2: generate final org.sorobanexam.yml"
# add missing finish-args
sed -i "/dri/a\  - --socket=pulseaudio\\
  - --share=network" flatpak-flutter.yml
# add missing  install commands
sed -i "/\/app\/bin/a\      - install -Dm0644 flatpak/org.sorobanexam.anzan.png /app/share/icons/hicolor/256x256/apps/org.sorobanexam.anzan.png\\
      - install -Dm0644 flatpak/org.sorobanexam.anzan.desktop /app/share/applications/org.sorobanexam.anzan.desktop\\
      - install -Dm0644 flatpak/org.sorobanexam.anzan.metainfo.xml /app/share/metainfo/org.sorobanexam.anzan.metainfo.xml" flatpak-flutter.yml
rm -f org.sorobanexam.anzan.yml
uv run flatpak-flutter.py flatpak-flutter.yml
sed -i "s|file://${local_repo}/.git|${dist_repo}|" org.sorobanexam.anzan.yml
# add snippet about latest commit
sed -i '/build-commands/a\      # update commit version to latest HEAD\
      - |\
        commit=`git rev-parse --short HEAD`\
        sed -i "/.*commit/s/HEAD/$commit/" lib/config.dart'  org.sorobanexam.anzan.yml
popd

mv ~/prog/dvcs/flatpak-flutter/org.sorobanexam.anzan.yml .
rm -rf generated
mv ~/prog/dvcs/flatpak-flutter/generated .
