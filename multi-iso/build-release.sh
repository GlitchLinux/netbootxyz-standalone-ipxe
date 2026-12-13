#!/bin/bash
# build-release.sh - build + publish both iPXE MultiBoot ISOs from a fresh clone
#
#   1. iPXE-MultiBoot-MM-DD.iso         public: netboot.xyz menus only
#                                       -> committed to the git repo (multi-iso/)
#   2. Glitch-iPXE-MultiBoot-MM-DD.iso  complete: + glitchlinux.wtf/ipxe menu
#                                       -> glitchlinux.wtf/ipxe/Bootloaders/IPXE-BOOT/
#
# Steps: git clone repo -> update iPXE source -> scrape boot.netboot.xyz ->
#        regenerate standalone/ (only if menus changed) -> build both ISOs ->
#        commit + push (git token, /tmp/.token) -> deploy full ISO + republish
#        the glitchlinux.wtf/ipxe menu so it shows up under Bootloaders.
#
# usage: ./build-release.sh
#   env WORK=/tmp/ipxe-multiboot-release   work dir (wiped each run)
#   env IPXE_SRC=/tmp/ipxe                  iPXE checkout (cloned/updated)
#   env NOSCRAPE=1    keep the menus already in the repo
#   env NOPUSH=1      build + commit locally, no git push
#   env NODEPLOY=1    don't copy the Glitch ISO to glitchlinux.wtf/ipxe
#   env KEEP=3        Glitch-iPXE-MultiBoot-*.iso builds kept in IPXE-BOOT/
#   env DEPLOY_SSH=x@glitchserver.com DEPLOY_PORT=2222   (when not run on gLiTcH-SERVER)
set -euo pipefail

REPO_URL=${REPO_URL:-https://github.com/GlitchLinux/netbootxyz-standalone-ipxe.git}
WORK=${WORK:-/tmp/ipxe-multiboot-release}
export IPXE_SRC=${IPXE_SRC:-/tmp/ipxe}
KEEP=${KEEP:-3}
DEPLOY_DIR=/IPXE/Bootloaders/IPXE-BOOT
DEPLOY_SSH=${DEPLOY_SSH:-x@glitchserver.com}
DEPLOY_PORT=${DEPLOY_PORT:-2222}
TOKEN=/tmp/.token
DATE=$(date +%m-%d)
PUB=iPXE-MultiBoot-$DATE
FULL=Glitch-iPXE-MultiBoot-$DATE

STEP=start
log() { STEP=$*; printf '\n==== %s\n' "$*"; }
trap 'echo; echo "==== FAILED during: $STEP (line $LINENO) - see the error above" >&2' ERR
die() { echo "ERROR: $*" >&2; exit 1; }

########## 1. fresh clone ##########
log "clone $REPO_URL -> $WORK/repo"
rm -rf "$WORK"
mkdir -p "$WORK"
# sparse + blob-less: only the build inputs, not iso/ efi/ krn/ multiboot/ refind/
git clone -q --depth 1 --filter=blob:none --no-checkout "$REPO_URL" "$WORK/repo"
R=$WORK/repo
cd "$R"
git sparse-checkout set --no-cone /ipxe/ /standalone/ /tools/ /multi-iso/ \
    /README.md /LICENSE /NOTICE /.gitignore
git checkout -q

########## 2. latest iPXE ##########
if [ -d "$IPXE_SRC/.git" ]; then
    log "update iPXE ($IPXE_SRC)"
    git -C "$IPXE_SRC" checkout -q -- src/image/embedded.c   # re-patched by build-multi-iso.sh
    git -C "$IPXE_SRC" pull -q --ff-only || echo "warning: iPXE pull failed, building current checkout"
fi

########## 3. latest netboot.xyz menus ##########
if [ "${NOSCRAPE:-0}" != 1 ]; then
    log "scrape boot.netboot.xyz"
    python3 -I tools/scrape.py ipxe
    if [ -n "$(git status --porcelain ipxe)" ]; then
        log "menus changed - regenerating standalone/"
        python3 -I tools/make-standalone.py ipxe standalone | tail -1
        python3 -I tools/validate.py standalone | tail -2 || true   # live-q4os dup :6.10 is upstream
        sed -i "s|^https://boot.netboot.xyz/ (last refresh [0-9-]*)|https://boot.netboot.xyz/ (last refresh $(date +%F))|" README.md
    else
        echo "no menu changes upstream"
    fi
fi

########## 4. build both ISOs ##########
log "build $PUB.iso (public)"
GLITCH=0 NAME=$PUB ./multi-iso/build-multi-iso.sh "$WORK/out-public"
log "build $FULL.iso (complete)"
GLITCH=1 NAME=$FULL ./multi-iso/build-multi-iso.sh "$WORK/out-full"

########## 5. commit public ISO + menus ##########
log "commit"
git rm -q --ignore-unmatch multi-iso/iPXE-MultiBoot-*.iso
cp "$WORK/out-public/$PUB.iso" multi-iso/
(cd multi-iso && sha256sum "$PUB.iso" > SHA256SUMS)
git add -A ipxe standalone README.md multi-iso/"$PUB.iso" multi-iso/SHA256SUMS
if git diff --cached --quiet; then
    echo "nothing to commit"
else
    changed=$(git diff --cached --name-only ipxe | xargs -r -n1 basename | sed 's/\.ipxe$//' | tr '\n' ' ')
    git commit -q -m "iPXE MultiBoot release $DATE" \
        -m "Public ISO: multi-iso/$PUB.iso${changed:+
Updated netboot.xyz menus: $changed}"
    git --no-pager show --stat --format="%h %s" HEAD | tail -6

    if [ "${NOPUSH:-0}" = 1 ]; then
        echo "NOPUSH=1 - not pushed. Push later: cd $R && git push origin HEAD"
    else
        [ -f "$TOKEN" ] || die "no $TOKEN - ask the server admin to run git-token-get, then: cd $R && git push"
        if [ "$(stat -c%s "$TOKEN")" -gt 80 ]; then        # 113 B placeholder -> extract real token
            sudo -n /tmp/token-timer >/tmp/token-timer.log 2>&1 &
            for _ in 1 2 3 4 5; do [ "$(stat -c%s "$TOKEN" 2>/dev/null || echo 999)" -lt 80 ] && break; sleep 1; done
        fi
        [ "$(stat -c%s "$TOKEN" 2>/dev/null || echo 999)" -lt 80 ] || die "git token not available (see /tmp/token-timer.log)"
        log "push"
        git -c credential.helper= \
            -c 'credential.helper=!f() { echo username=x-access-token; echo "password=$(cat /tmp/.token)"; }; f' \
            push -q origin HEAD
        git ls-remote origin -h refs/heads/main | cut -c1-12
    fi
fi

########## 6. deploy complete ISO to glitchlinux.wtf/ipxe ##########
if [ "${NODEPLOY:-0}" = 1 ]; then
    log "NODEPLOY=1 - $WORK/out-full/$FULL.iso not deployed"
else
    log "deploy $FULL.iso -> glitchlinux.wtf/ipxe/Bootloaders/IPXE-BOOT/"
    # keep the newest $KEEP Glitch-iPXE-MultiBoot builds, then rebuild the menu
    remote_tail="cd $DEPLOY_DIR && ls -1t Glitch-iPXE-MultiBoot-*.iso | tail -n +$((KEEP + 1)) | xargs -r rm -f --
                 sudo -n -u www-data /usr/local/bin/ipxe-menu-build --publish | tail -3"
    if [ -d "$DEPLOY_DIR" ]; then
        install -m 644 "$WORK/out-full/$FULL.iso" "$DEPLOY_DIR/"
        bash -c "$remote_tail"
    else
        scp -q -P "$DEPLOY_PORT" "$WORK/out-full/$FULL.iso" "$DEPLOY_SSH:$DEPLOY_DIR/$FULL.iso"
        ssh -p "$DEPLOY_PORT" "$DEPLOY_SSH" "chmod 644 $DEPLOY_DIR/$FULL.iso; $remote_tail"
    fi
fi

log "done"
ls -lh "$WORK/out-public/$PUB.iso" "$WORK/out-full/$FULL.iso"
echo "public  : $R/multi-iso/$PUB.iso"
echo "complete: http://glitchlinux.wtf/ipxe/Bootloaders/IPXE-BOOT/$FULL.iso"
