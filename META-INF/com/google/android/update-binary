#!/system/bin/sh
# $id Installer/Upgrader
# Copyright 2019-2024, ElDavoo
# License: GPLv3+
#
# devs: triple hashtags (###) mark non-generic code


# override the official Magisk module installer
SKIPUNZIP=1
SKIPMOUNT=false


echo
id=kbs
domain=eldavoo
data_dir=/data/adb/modules/$id/data/install


# log
[ -z "${LINENO-}" ] || export PS4='$LINENO: '
mkdir -p $data_dir/logs
exec 2>$data_dir/logs/install.log
set -x


exxit() {
  local e=$?
  set +eu
  cd /
  rm -rf /data/adb/modules/$id/tmp-install
  $KSU || {
    rm -rf /data/adb/modules_update/$id
    (abort) > /dev/null
  }
  echo
  exit $e
} 2>/dev/null

trap exxit EXIT


# set up busybox
#BB#
bin_dir=/data/adb/modules/$id/bin
busybox_dir=/data/adb/modules/$id/busybox
magisk_busybox="$(ls /data/adb/*/bin/busybox /data/adb/magisk/busybox 2>/dev/null || :)"
[ -x $busybox_dir/ls ] || {
  mkdir -p $busybox_dir $bin_dir
  chmod 0755 $busybox_dir $bin_dir $bin_dir/busybox 2>/dev/null || :
  for f in $bin_dir/busybox $magisk_busybox /system/*bin/busybox*; do
    [ -e "$f" ] || continue
    [ -x "$f" ] || chmod 0755 "$f" 2>/dev/null || :
    "$f" --install -s "$busybox_dir/" >/dev/null 2>&1 && break || :
  done
  [ -x $busybox_dir/ls ] || {
    echo "Install busybox or simply place it in $bin_dir/"
    echo
    exit 3
  }
}
case $PATH in
  $bin_dir:*) ;;
  *) export PATH="$bin_dir:$busybox_dir:$PATH";;
esac
unset f bin_dir busybox_dir magisk_busybox
#/BB#


# root check
[ $(id -u) -ne 0 ] && {
  echo "$0 must run as root (su)"
  exit 4
}


get_prop() { sed -n "s|^$1=||p" ${2:-$srcDir/module.prop}; }

# Batched, since spawning several processes per file takes ages on slow devices.
# Symlinks are skipped: busybox applets link to the root solution's own binary.
set_perms_recursive() {
  local owner=${2-0}
  find $1 -type d -exec chmod 0755 {} +
  find $1 -type f \( -name '*.sh' -o -name kbs-sleep \) -exec chmod 0755 {} +
  find $1 -type f ! -name '*.sh' ! -name kbs-sleep -exec chmod 0644 {} +
  find $1 \( -type d -o -type f \) -exec chown $owner:$owner {} +
  find $1 \( -type d -o -type f \) -exec chcon u:object_r:system_file:s0 {} + 2>/dev/null || :
}

set -eu


# set source code directory
srcDir="$(cd "${0%/*}" 2>/dev/null || :; echo "$PWD")"

# extract flashable zip if source code is unavailable
[ -d $srcDir/install ] || {
  srcDir=/data/adb/modules/$id/tmp-install
  rm -rf $srcDir 2>/dev/null || :
  mkdir -p $srcDir
  unzip "${APK:-${ZIPFILE:-$3}}" -d $srcDir/ >&2
}


name=$(get_prop name)
author=$(get_prop author)
version=$(get_prop version)
magiskModDir=/data/adb/modules
versionCode=$(get_prop versionCode)
appFiles=/data/data/github.eldavoo.keyboxscavenger/files ###
: ${installDir:=$appFiles} ###


# install in front-end's internal path by default
if [ "$installDir" != "$appFiles" ]; then
  case "$installDir" in
    /data/data/*|/data/user/*)
      appFiles="$installDir"
    ;;
  esac
fi


[ -d $magiskModDir ] && magisk=true || magisk=false
ls -d ${appFiles%/*}* > /dev/null 2>&1 && frontend=true || frontend=false ###


# ensure front-end files/ exists - to prevent unwanted downgrades ###
if $frontend && [ ! -d $appFiles ]; then
  if mkdir $appFiles 2>/dev/null; then
    chown $(stat -c %u:%g ${appFiles%/*}) $appFiles
    chmod $(stat -c %a ${appFiles%/*}) $appFiles
    /system/bin/restorecon $appFiles
  fi
fi


# check/change parent installation directory
! $magisk || installDir=$magiskModDir
[ $installDir != $magiskModDir ] || mkdir -p $installDir
[ -d $installDir ] || {
  installDir=$magiskModDir
  mkdir -p $installDir
}


###
echo "$name $version ($versionCode)
Copyright 2017-2024, $author
GPLv3+

Installing in $installDir/$id/..."


# backup
rm -rf $data_dir/backup 2>/dev/null || :
mkdir -p $data_dir/backup
cp -aH /data/adb/modules/$id/* $data_dir/backup/ 2>/dev/null || :


export KSU=${KSU:-false}
$KSU || { [ ! -f /data/adb/*/bin/busybox ] || KSU=true; }
/system/bin/sh $srcDir/install/uninstall.sh install
mkdir -p $installDir/$id
cp -R $srcDir/install/* $installDir/$id/
installDir=$(readlink -f $installDir/$id)
cp $srcDir/module.prop $installDir/
cp $srcDir/action.sh $installDir/
cp -f $srcDir/README.* $data_dir/

tmpd=/data/adb/modules/$id/run/install
mkdir -p $tmpd


###
! $magisk || {

  # create executable wrappers to avoid rebooting unnecessarily
  mkdir -p $installDir/system/bin

  for i in ${id}.sh:$id ${id}.sh:${id}d, ${id}.sh:${id}d. ${id}a.sh:${id}a service.sh:${id}d; do
    j=$installDir/system/bin/${i#*:}
    [ ! -h $j ] || rm $j
    echo "#!/system/bin/sh
#exec_wrapper
if [ -f $tmpd/.updated ]; then
  exec /dev/${i#*:} \"\$@\"
else
  exec . /data/adb/modules/$id/${i%:*} "\$@"
fi" > $j
  done
}


###
if $frontend; then

  ! $magisk || {

    ln -fs $installDir $appFiles/

    # front-end post-uninstall cleanup script
    mkdir -p /data/adb/service.d || {
      rm /data/adb/service.d
      mkdir /data/adb/service.d
    }
    echo "#!/system/bin/sh
      # kbs front-end post-uninstall cleanup script

      boottime_sleep() {
        if [ -x /data/adb/modules/$id/bin/kbs-sleep ]; then
          /data/adb/modules/$id/bin/kbs-sleep "\$1" && return 0
        fi
        sleep "\$1"
      }

      until test -d /sdcard/Android \\
        && test .\$(getprop sys.boot_completed) = .1
      do
        boottime_sleep 60
      done

      boottime_sleep 60

      [ -e $appFiles/$id ] || rm -rf \$0 /data/adb/modules/$id 2>/dev/null

      exit 0" | sed 's/^      //' > /data/adb/service.d/${id}-cleanup.sh
    chmod 0755 /data/adb/service.d/${id}-cleanup.sh
  }
fi


# install binaries
cp -f $srcDir/bin/${id}_flashable_uninstaller.zip $data_dir/
mkdir -p $installDir/bin

sleepBinary=
abi=$(getprop ro.product.cpu.abi 2>/dev/null || :)
case "$abi" in
  arm64-v8a) sleepBinary=$srcDir/bin/kbs-sleep.arm64-v8a ;;
  armeabi-v7a|armeabi) sleepBinary=$srcDir/bin/kbs-sleep.armeabi-v7a ;;
  x86_64) sleepBinary=$srcDir/bin/kbs-sleep.x86_64 ;;
esac

[ -n "$sleepBinary" ] && [ -f "$sleepBinary" ] || {
  for f in \
    $srcDir/bin/kbs-sleep.arm64-v8a \
    $srcDir/bin/kbs-sleep.armeabi-v7a \
    $srcDir/bin/kbs-sleep.x86_64
  do
    [ -f "$f" ] && { sleepBinary=$f; break; }
  done
}

[ -z "$sleepBinary" ] || cp -f "$sleepBinary" "$installDir/bin/kbs-sleep"


# Termux, fix shebang
termux=false
case "$installDir" in
  */com.termux*)
    termux=true
    for f in $installDir/*.sh; do
      ! grep -q '^#\!/.*/sh' $f \
        || sed -i 's|^#!/.*/sh|#!/data/data/com.termux/files/usr/bin/bash|' $f
    done
  ;;
esac


# set perms
case $installDir in
  /data/data/*|/data/user/*)
    set_perms_recursive $installDir $(stat -c %u ${installDir%/$id})

    # Termux:Boot
    ! $termux || {
      mkdir -p ${installDir%/*}/.termux/boot
      ln -sf $installDir/service.sh ${installDir%/*}/.termux/boot/${id}-init.sh
      chown -R $(stat -c %u:%g /data/data/com.termux) ${installDir%/*}/.termux
      /system/bin/restorecon -R ${installDir%/*}/.termux > /dev/null 2>&1 || :
    }
  ;;
  *)
    set_perms_recursive $installDir
    chmod 0755 $installDir/system/bin/* 2>/dev/null || :
  ;;
esac


! $KSU || {
  upModDir=${magiskModDir}_update
  rm -rf $upModDir/$id 2>/dev/null || :
  cp -a $installDir $upModDir/
  touch $installDir/update
}


set +eu
printf "Done\n\n\n"


# print links and changelog
sed -En "\|^## LINKS|,\$p" $srcDir/README.md \
  | grep -v '^---' | sed 's/^## //'

printf "\n\nCHANGELOG\n\n"
cat $srcDir/changelog.md


_echo() {
  echo "$@" | tee -a $tmpd/.install-notes
}


printf "\n\n"
printf "$version ($versionCode) installed and running!\n\nUse $id --daemon status to verify services.\n\n" | tee $tmpd/.install-notes
if [ -x /sbin/${id}d ] || grep -q '#exec_wrapper' /system/bin/${id}d 2>/dev/null; then
  _echo "Rebooting is unnecessary."
else
  _echo "Note: If you're not rebooting now, prefix all $id executables with /dev/ (as in /dev/${id} --daemon status, /dev/${id}d). Reasoning: Magisk, KernelSU and similar, don't [re]mount/update modules without a reboot."
fi


case $installDir in
  /data/adb/modules*) ;;
  *) $KSU || echo "
Non-Magisk users can enable $id auto-start by running /data/adb/modules/$id/service.sh, a copy of, or a link to it - with init.d or an app that emulates it.";;
esac


# initialize $id
rm $data_dir/disable 2>/dev/null
/data/adb/modules/$id/service.sh --init


# magic_overlayfs support

OVERLAY_IMAGE_EXTRA=0     # number of kb need to be added to overlay.img
OVERLAY_IMAGE_SHRINK=true # shrink overlay.img or not?

# only use OverlayFS if Magisk_OverlayFS is installed
if [ -f "/data/adb/modules/magisk_overlayfs/util_functions.sh" ] && \
    /data/adb/modules/magisk_overlayfs/overlayfs_system --test; then
  ui_print ""
  ui_print "- Add support for overlayfs"
  . /data/adb/modules/magisk_overlayfs/util_functions.sh
  support_overlayfs && rm -rf "$MODPATH"/system
fi

exit 0
