{
  lib,
  writeShellApplication,
  writeCBin,
  symlinkJoin,
  bubblewrap,
  socat,
  jq,
  coreutils,
  util-linux,
  git,
  bash,
  findutils,
  gnugrep,
  gnused,
  gawk,
  diffutils,
  gnutar,
  gzip,
  ripgrep,
  curl,
  xz,
  unzip,
  file,
  unixtools,
  procps,
  gnupatch,
}:
let
  scopeSource = ''
    #define _GNU_SOURCE
    #include <errno.h>
    #include <stdint.h>
    #include <stdio.h>
    #include <string.h>
    #include <sys/prctl.h>
    #include <sys/syscall.h>
    #include <unistd.h>

    #ifndef __NR_landlock_create_ruleset
    #define __NR_landlock_create_ruleset 444
    #endif
    #ifndef __NR_landlock_restrict_self
    #define __NR_landlock_restrict_self 446
    #endif

    #define LANDLOCK_CREATE_RULESET_VERSION (1U << 0)
    #define LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET (1ULL << 0)

    struct landlock_ruleset_attr {
        uint64_t handled_access_fs;
        uint64_t handled_access_net;
        uint64_t scoped;
    };

    int main(int argc, char **argv) {
        if (argc < 2) {
            fprintf(stderr, "eca-jail: usage: eca-jail-scope CMD ARG...\n");
            return 2;
        }

        long abi = syscall(__NR_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
        if (abi < 6) {
            fprintf(stderr, "eca-jail: landlock abstract unix socket scoping unavailable (ABI %ld)\n", abi < 0 ? 0 : abi);
            return 126;
        }

        struct landlock_ruleset_attr attr;
        memset(&attr, 0, sizeof(attr));
        attr.scoped = LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET;
        int ruleset_fd = (int) syscall(__NR_landlock_create_ruleset, &attr, sizeof(attr), 0);
        if (ruleset_fd < 0) {
            fprintf(stderr, "eca-jail: landlock abstract unix socket scoping unavailable (ABI %ld)\n", abi);
            return 126;
        }

        if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
            fprintf(stderr, "eca-jail: landlock abstract unix socket scoping unavailable (ABI %ld)\n", abi);
            return 126;
        }

        if (syscall(__NR_landlock_restrict_self, ruleset_fd, 0) != 0) {
            fprintf(stderr, "eca-jail: landlock abstract unix socket scoping unavailable (ABI %ld)\n", abi);
            return 126;
        }
        close(ruleset_fd);

        execvp(argv[1], argv + 1);
        fprintf(stderr, "eca-jail: eca-jail-scope: exec %s failed: %s\n", argv[1], strerror(errno));
        return 126;
    }
  '';

  eca-jail-scope = writeCBin "eca-jail-scope" scopeSource;

  bwrapBin = "${bubblewrap}/bin/bwrap";
  bashBin = "${bash}/bin/bash";
  scopeBin = "${eca-jail-scope}/bin/eca-jail-scope";
  jailToolsPath = lib.makeBinPath [
    bash
    coreutils
    findutils
    gnugrep
    gnused
    gawk
    diffutils
    gnutar
    gzip
    git
    ripgrep
    curl
    jq
    xz
    unzip
    file
    unixtools.xxd
    procps
    gnupatch
  ];

  eca-jail-shell = writeShellApplication {
    name = "eca-jail-shell";
    text = ''
      if [ "$#" -ne 2 ] || [ "$1" != "-c" ]; then
        echo "eca-jail: usage: eca-jail-shell -c SCRIPT" >&2
        exit 2
      fi
      cwd=$(pwd -P)
      exec "${coreutils}/bin/env" -i "${bwrapBin}" --args 3 --chdir "$cwd" -- "${bashBin}" --noprofile --norc -c "$2" 3</run/eca-jail/inner.args
    '';
  };

  eca-jail-launch = writeShellApplication {
    name = "eca-jail-launch";
    runtimeInputs = [
      bubblewrap
      socat
      jq
      coreutils
      util-linux
      git
      bash
      findutils
      gnugrep
      gnused
      gawk
      diffutils
      gnutar
      gzip
      ripgrep
    ];
    excludeShellChecks = [
      "SC2174"
      "SC2329"
    ];
    text = ''
      die() {
        code=$1
        shift
        printf 'eca-jail: %s\n' "$*" >&2
        exit "$code"
      }
      die2() { die 2 "$@"; }
      die3() { die 3 "$@"; }
      die4() { die 4 "$@"; }

      H=
      USERNAME=
      CONFIG=
      CHECK=0
      outerpid=
      sessionid=
      DOCKERACTIVE=0

      H=$(printenv HOME || true)
      [ -n "$H" ] || die2 "HOME is not set"
      H=$(realpath -e -- "$H") || die2 "HOME does not resolve"
      USERNAME=$(id -un)

      checkflag=0
      for a in "$@"; do
        case "$a" in --check) checkflag=1 ;; esac
      done
      if [ "$checkflag" -eq 0 ]; then
        scoped=$(printenv ECA_JAIL_SCOPED || true)
        if [ "$scoped" != "1" ]; then
          "${scopeBin}" true >/dev/null || exit 4
          export ECA_JAIL_SCOPED=1
          exec "${scopeBin}" "$0" "$@"
        fi
      fi

      TMPD=$(mktemp -d)
      trap 'rm -rf "$TMPD"' EXIT
      ROOTSRAW=$TMPD/roots-raw
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --config)
            [ "$#" -ge 2 ] || die2 "usage: eca-jail-launch --config FILE [--check] --root R [--root R]... [-- ECA_CMD...]"
            CONFIG=$2
            shift 2
            ;;
          --check)
            CHECK=1
            shift
            ;;
          --root)
            [ "$#" -ge 2 ] || die2 "usage: eca-jail-launch --config FILE [--check] --root R [--root R]... [-- ECA_CMD...]"
            printf '%s\n' "$2" >> "$ROOTSRAW"
            shift 2
            ;;
          --)
            shift
            break
            ;;
          *)
            die2 "usage: eca-jail-launch --config FILE [--check] --root R [--root R]... [-- ECA_CMD...]"
            ;;
        esac
      done

      [ -n "$CONFIG" ] || die2 "usage: eca-jail-launch --config FILE [--check] --root R [--root R]... [-- ECA_CMD...]"
      [ -s "$ROOTSRAW" ] || die2 "usage: eca-jail-launch --config FILE [--check] --root R [--root R]... [-- ECA_CMD...]"

      if [ "$CHECK" -eq 0 ]; then
        [ "$#" -ge 1 ] || die2 "usage: eca-jail-launch --config FILE [--check] --root R [--root R]... [-- ECA_CMD...]"
        case "$1" in
          /nix/store/*) ;;
          *) die2 "ECA_CMD must start with an absolute /nix/store path" ;;
        esac
        for a in "$@"; do
          case "$a" in
            --config-file) die2 "ECA_CMD must not contain --config-file" ;;
          esac
        done
      fi

      [ -f "$CONFIG" ] || die2 "invalid config"
      jq -e 'type=="object" and .schemaVersion==1 and (.ecaConfig|type)=="string" and (.agentsFile|type)=="string" and (.cacheDir|type)=="string" and (.nix|type)=="string" and (.mcp|type)=="object"' "$CONFIG" >/dev/null 2>&1 || die2 "invalid config"

      ECACONFIGFILE=$(jq -r '.ecaConfig' "$CONFIG")
      AGENTSFILE=$(jq -r '.agentsFile' "$CONFIG")
      CACHEDIR=$(jq -r '.cacheDir' "$CONFIG")
      NIXBIN=$(jq -r '.nix' "$CONFIG")
      REVIEWFILE=$(jq -r 'if .reviewStandardsFile == null then "" else .reviewStandardsFile end' "$CONFIG")

      [ -f "$ECACONFIGFILE" ] || die2 "invalid config"
      [ -f "$AGENTSFILE" ] || die2 "invalid config"
      case "$CACHEDIR" in /*) ;; *) die2 "invalid config" ;; esac
      [ -x "$NIXBIN" ] || die2 "invalid config"
      if [ -n "$REVIEWFILE" ] && [ ! -e "$REVIEWFILE" ]; then
        REVIEWFILE=
      fi

      NIXMCP=0
      jq -e '(.mcp.nix // null) != null' "$CONFIG" >/dev/null 2>&1 && NIXMCP=1
      GHMCP=0
      jq -e '(.mcp.gh // null) != null' "$CONFIG" >/dev/null 2>&1 && GHMCP=1
      BUSMCP=0
      jq -e '(.mcp.bus // null) != null' "$CONFIG" >/dev/null 2>&1 && BUSMCP=1
      GITMCP=0
      jq -e '(.mcp.git // null) != null' "$CONFIG" >/dev/null 2>&1 && GITMCP=1
      DOCKERCFG=0
      jq -e '(.mcp.docker // null) != null' "$CONFIG" >/dev/null 2>&1 && DOCKERCFG=1

      emit() {
        f=$1
        shift
        for a in "$@"; do
          printf '%s\0' "$a" >> "$f"
        done
      }

      base_bwrap_args=(--unshare-all --share-net --die-with-parent --new-session --ro-bind /nix/store /nix/store --proc /proc --dev /dev)

      emit_base_etc() {
        f=$1
        emit "$f" "''${base_bwrap_args[@]}"
        for e in /etc/passwd /etc/group /etc/hosts /etc/resolv.conf /etc/nsswitch.conf /etc/localtime /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-bundle.crt; do
          emit "$f" --ro-bind-try "$e" "$e"
        done
        emit "$f" --symlink "${bash}/bin/sh" /bin/sh
        emit "$f" --symlink "${coreutils}/bin/env" /usr/bin/env
      }

      emit_gitro() {
        f=$1
        d=$2
        emit "$f" --ro-bind-try "$d/config" "$d/config" --ro-bind "$d/hooks" "$d/hooks" --ro-bind-try "$d/config.worktree" "$d/config.worktree"
      }

      to_json_array() {
        jq -R -s 'split("\n") | map(select(length>0))' "$1"
      }

      canon_root() {
        r=$1
        case "$r" in *[[:cntrl:]]*) die3 "root $r is not canonical (resolves to $r); open the project by its canonical path" ;; esac
        canon=$(realpath -m -- "$r")
        if [ "$canon" != "$r" ]; then
          die3 "root $r is not canonical (resolves to $canon); open the project by its canonical path"
        fi
        case "$canon" in
          "$H"/*) ;;
          *) die3 "root $r is not strictly below \$HOME" ;;
        esac
        hlen=$(printf '%s' "$H" | wc -c)
        start=$((hlen + 2))
        rel=$(printf '%s' "$canon" | cut -c"$start"-)
        first=$(printf '%s' "$rel" | cut -d/ -f1)
        case "$first" in .*) die3 "root $r is inside a dot-directory of \$HOME" ;; esac
        if [ ! -f "$canon/flake.nix" ] || [ -L "$canon/flake.nix" ]; then
          die3 "root $r has no flake.nix"
        fi
        CANON=$canon
      }

      git_info() {
        R=$1
        GITDIR=
        COMMONDIR=
        ISLINKED=0
        if [ -L "$R/.git" ]; then
          die3 "$R/.git is a symlink; refusing to start"
        fi
        if [ ! -e "$R/.git" ]; then
          return 0
        fi
        if [ -d "$R/.git" ]; then
          GITDIR=$R/.git
          COMMONDIR=$R/.git
          return 0
        fi
        content=$(cat "$R/.git")
        case "$content" in
          "gitdir: "*) ;;
          *) die3 "$R/.git is a file but not a valid linked worktree" ;;
        esac
        g=$(printf '%s' "$content" | cut -c9-)
        case "$g" in
          /*) ;;
          *) g=$R/$g ;;
        esac
        gcanon=$(realpath -e -- "$g" 2>/dev/null) || die3 "$R/.git is a file but not a valid linked worktree"
        [ -f "$gcanon/commondir" ] || die3 "$R/.git is a file but not a valid linked worktree"
        cdcontent=$(cat "$gcanon/commondir")
        case "$cdcontent" in
          /*) c=$cdcontent ;;
          *) c=$gcanon/$cdcontent ;;
        esac
        ccanon=$(realpath -e -- "$c" 2>/dev/null) || die3 "$R/.git is a file but not a valid linked worktree"
        case "$gcanon" in
          "$ccanon"/worktrees/*) ;;
          *) die3 "$R/.git is a file but not a valid linked worktree" ;;
        esac
        [ -f "$gcanon/gitdir" ] || die3 "$R/.git is a file but not a valid linked worktree"
        gdcontent=$(cat "$gcanon/gitdir")
        [ "$gdcontent" = "$R/.git" ] || die3 "$R/.git is a file but not a valid linked worktree"
        case "$ccanon" in
          "$H"/*) ;;
          *) die3 "$R/.git is a file but not a valid linked worktree" ;;
        esac
        chlen=$(printf '%s' "$H" | wc -c)
        cstart=$((chlen + 2))
        crel=$(printf '%s' "$ccanon" | cut -c"$cstart"-)
        cfirst=$(printf '%s' "$crel" | cut -d/ -f1)
        case "$cfirst" in .*) die3 "$R/.git is a file but not a valid linked worktree" ;; esac
        GITDIR=$gcanon
        COMMONDIR=$ccanon
        ISLINKED=1
        return 0
      }

      ROOTSCANON=$TMPD/roots-canon
      while IFS= read -r rawroot; do
        canon_root "$rawroot"
        printf '%s\n' "$CANON" >> "$ROOTSCANON"
      done < "$ROOTSRAW"

      cacheCanon=$(realpath -m -- "$CACHEDIR")
      while IFS= read -r rc; do
        case "$cacheCanon" in
          "$rc"|"$rc"/*) die3 "cacheDir $CACHEDIR is inside root $rc" ;;
        esac
      done < "$ROOTSCANON"

      GITDIRSFILE=$TMPD/gitdirs
      COMMONDIRSFILE=$TMPD/commondirs
      LINKEDFILE=$TMPD/linked
      : > "$GITDIRSFILE"
      : > "$COMMONDIRSFILE"
      : > "$LINKEDFILE"
      while IFS= read -r rc; do
        git_info "$rc"
        if [ -n "$GITDIR" ]; then
          printf '%s\n' "$GITDIR" >> "$GITDIRSFILE"
          printf '%s\n' "$COMMONDIR" >> "$COMMONDIRSFILE"
          if [ "$ISLINKED" -eq 1 ]; then
            printf '%s\n' "$rc" >> "$LINKEDFILE"
          fi
        fi
      done < "$ROOTSCANON"

      ALLGITDIRS=$TMPD/allgitdirs
      cat "$GITDIRSFILE" "$COMMONDIRSFILE" | sort -u > "$ALLGITDIRS"
      sort -u "$COMMONDIRSFILE" -o "$COMMONDIRSFILE"

      EXTRACOMMON=$TMPD/extracommon
      : > "$EXTRACOMMON"
      while IFS= read -r c; do
        under=0
        while IFS= read -r rc; do
          case "$c" in "$rc"|"$rc"/*) under=1; break ;; esac
        done < "$ROOTSCANON"
        [ "$under" -eq 0 ] && printf '%s\n' "$c" >> "$EXTRACOMMON"
      done < "$COMMONDIRSFILE"

      while IFS= read -r d; do
        if [ -L "$d" ]; then
          die3 "$d is a symlink; refusing to start"
        fi
        for sub in hooks config config.worktree; do
          p="$d/$sub"
          if [ -L "$p" ]; then
            die3 "$p is a symlink; refusing to start"
          fi
          if [ -e "$p" ]; then
            prc=$(realpath -e -- "$p") || die3 "$p is a symlink; refusing to start"
            case "$prc" in
              "$d"|"$d"/*) ;;
              *) die3 "$p is a symlink; refusing to start" ;;
            esac
          fi
        done
        [ "$CHECK" -eq 1 ] || mkdir -p "$d/hooks"
      done < "$ALLGITDIRS"

      R0=$(head -n1 "$ROOTSCANON")

      XDGRUNTIME=$(printenv XDG_RUNTIME_DIR || true)
      [ -n "$XDGRUNTIME" ] && [ -d "$XDGRUNTIME" ] || die4 "XDG_RUNTIME_DIR is not set"
      case "$XDGRUNTIME" in
        /*) ;;
        *) die4 "XDG_RUNTIME_DIR $XDGRUNTIME is not an absolute path" ;;
      esac
      case "$XDGRUNTIME" in
        *[!A-Za-z0-9/._-]*) die4 "XDG_RUNTIME_DIR $XDGRUNTIME contains unsafe characters" ;;
      esac

      if [ "$CHECK" -eq 1 ]; then
        # Nested bwrap needs a writable procfs to set up its UID/GID maps.
        probe_args=("''${base_bwrap_args[@]}" --tmpfs /tmp --chdir /tmp)
        if ! out=$("${bwrapBin}" "''${probe_args[@]}" -- "${coreutils}/bin/true" 2>&1 >/dev/null); then
          die4 "bubblewrap failed: $out"
        fi
        if ! out=$("${bwrapBin}" "''${probe_args[@]}" -- "${bwrapBin}" "''${probe_args[@]}" -- "${coreutils}/bin/true" 2>&1 >/dev/null); then
          die4 "nested bubblewrap failed: $out"
        fi
        "${scopeBin}" true >/dev/null || exit 4
        exit 0
      fi

      ID=$(LC_ALL=C sort "$ROOTSCANON" | sha256sum | cut -c1-16)
      S=$CACHEDIR/$ID
      PID=$$
      RT=$XDGRUNTIME/eca-jail/$ID.$PID

      mkdir -m700 -p "$S/eca-home" "$S/home" "$S/tmp"

      JAILROOT=$XDGRUNTIME/eca-jail
      mkdir -m700 -p "$JAILROOT"
      for d in "$JAILROOT"/*; do
        [ -d "$d" ] || continue
        base=$(basename -- "$d")
        stalepid=$(printf '%s' "$base" | cut -d. -f2)
        [ -n "$stalepid" ] || continue
        case "$stalepid" in *[!0-9]*) continue ;; esac
        if kill -0 "$stalepid" 2>/dev/null; then
          continue
        fi
        if [ -f "$d/docker-mcp.json" ] && [ "$DOCKERCFG" -eq 1 ]; then
          mapfile -d ''' -t stalecleanup < <(jq -j '.mcp.docker.cleanupCommand[] | . + "\u0000"' "$CONFIG")
          timeout 60 "''${stalecleanup[@]}" --config "$d/docker-mcp.json" >&2 || true
        fi
        rm -rf "$d"
      done
      for d in "$S"/tmp/*; do
        [ -e "$d" ] || continue
        pid=$(basename -- "$d")
        [ -n "$pid" ] || continue
        case "$pid" in *[!0-9]*) continue ;; esac
        if ! kill -0 "$pid" 2>/dev/null; then
          rm -rf "$d"
        fi
      done

      mkdir -m700 -p "$RT" "$RT/mcp" "$RT/runtime" "$S/tmp/$PID"

      LISTENERPIDS=$RT/.listener-pids
      : > "$LISTENERPIDS"

      cleanup() {
        while IFS= read -r p; do
          kill -TERM "$p" 2>/dev/null || true
          wait "$p" 2>/dev/null || true
        done < "$LISTENERPIDS"
        if [ -n "$outerpid" ] && kill -0 "$outerpid" 2>/dev/null; then
          kill -TERM "$outerpid" 2>/dev/null || true
          wait "$outerpid" 2>/dev/null || true
        fi
        if [ "$DOCKERACTIVE" -eq 1 ]; then
          mapfile -d ''' -t cleanupcmd < <(jq -j '.mcp.docker.cleanupCommand[] | . + "\u0000"' "$CONFIG")
          if ! timeout 60 "''${cleanupcmd[@]}" --config "$RT/docker-mcp.json" >&2; then
            printf 'eca-jail: warning: docker cleanup incomplete for session %s\n' "$sessionid" >&2
          fi
        fi
        rm -rf "$RT" "$S/tmp/$PID" "$TMPD" 2>/dev/null || true
      }
      trap cleanup EXIT INT TERM HUP

      gname=$(env -i PATH="$PATH" GIT_CONFIG_NOSYSTEM=1 HOME="$H" git -C "$R0" config --get user.name 2>/dev/null || true)
      gemail=$(env -i PATH="$PATH" GIT_CONFIG_NOSYSTEM=1 HOME="$H" git -C "$R0" config --get user.email 2>/dev/null || true)
      : > "$RT/gitconfig"
      [ -n "$gname" ] && git config -f "$RT/gitconfig" user.name "$gname"
      [ -n "$gemail" ] && git config -f "$RT/gitconfig" user.email "$gemail"
      chmod 600 "$RT/gitconfig"

      OUTERARGS=$RT/outer.args
      INNERARGS=$RT/inner.args
      NIXJAILARGS=$RT/nix-jail.args
      GITJAILARGS=$RT/git-jail.args
      : > "$OUTERARGS"
      : > "$INNERARGS"
      : > "$NIXJAILARGS"
      : > "$GITJAILARGS"

      hostcache=$(printenv XDG_CACHE_HOME || true)
      [ -n "$hostcache" ] || hostcache=$H/.cache

      # ECA's global cache holds the logins every ECA process shares and
      # rotates under db.transit.json.lock; its saves rename a sibling temp
      # file over db.transit.json, so the whole directory must be the host's.
      # Everything else in it stays private to this project.
      hostecacache=$hostcache/eca
      privecacache=$S/eca-home/.cache/eca
      mkdir -p "$hostecacache" "$privecacache"
      if [ ! -f "$privecacache/models-dev.json" ] && [ -f "$hostecacache/models-dev.json" ]; then
        cp -- "$hostecacache/models-dev.json" "$privecacache/models-dev.json"
      fi

      ecawspaths=$TMPD/eca-workspace-paths
      : > "$ecawspaths"
      while IFS= read -r rc; do
        git_info "$rc"
        if [ "$ISLINKED" -eq 1 ] && [ "''${COMMONDIR##*/}" = .git ]; then
          printf '%s\n' "''${COMMONDIR%/*}" >> "$ecawspaths"
        else
          printf '%s\n' "$rc" >> "$ecawspaths"
        fi
      done < "$ROOTSCANON"
      LC_ALL=C sort -u "$ecawspaths" -o "$ecawspaths"
      wshash=$(paste -sd: "$ecawspaths" | tr -d '\n' | sha256sum | cut -c1-64 | tr a-f A-F | basenc --base16 -d | basenc --base64url -w0 | cut -c1-8)
      wsfirst=$(head -n1 "$ecawspaths")
      wsprefix=$(printf '%s' "''${wsfirst##*/}" | LC_ALL=C sed 's/[^a-zA-Z0-9._-]/_/g' | cut -c1-30)
      privnames=$TMPD/eca-private-names
      printf '%s\n' toolCallOutputs plugins "''${wsprefix:+''${wsprefix}_}$wshash" > "$privnames"

      emit_base_etc "$OUTERARGS"
      emit "$OUTERARGS" --bind "$S/eca-home" "$H"
      emit "$OUTERARGS" --bind "$hostecacache" "$H/.cache/eca"
      (
        shopt -s dotglob nullglob
        for entry in "$hostecacache"/*; do
          name=''${entry##*/}
          case "$name" in db.transit.json | db.transit.json.*) continue ;; esac
          grep -qxF -- "$name" "$privnames" && continue
          if [ "$name" = models-dev.json ] && [ -f "$privecacache/models-dev.json" ]; then
            continue
          fi
          if [ -L "$entry" ]; then
            die4 "unexpected symlink in ECA cache: $entry"
          elif [ -d "$entry" ]; then
            emit "$OUTERARGS" --tmpfs "$H/.cache/eca/$name"
          else
            emit "$OUTERARGS" --ro-bind /dev/null "$H/.cache/eca/$name"
          fi
        done
      )
      while IFS= read -r name; do
        mkdir -p "$privecacache/$name"
        emit "$OUTERARGS" --bind "$privecacache/$name" "$H/.cache/eca/$name"
      done < "$privnames"
      if [ -f "$privecacache/models-dev.json" ]; then
        emit "$OUTERARGS" --bind "$privecacache/models-dev.json" "$H/.cache/eca/models-dev.json"
      fi
      eca_config_dir=$H/.config/eca
      emit "$OUTERARGS" --tmpfs "$eca_config_dir"
      (
        shopt -s dotglob nullglob
        for entry in "$eca_config_dir"/*; do
          case "''${entry##*/}" in AGENTS.md|config.json) continue ;; esac
          if [ -L "$entry" ]; then
            target=$(readlink -- "$entry") || die4 "cannot read ECA config symlink: $entry"
            emit "$OUTERARGS" --symlink "$target" "$entry"
          else
            emit "$OUTERARGS" --ro-bind "$entry" "$entry"
          fi
        done
      )
      emit "$OUTERARGS" --ro-bind "$AGENTSFILE" "$eca_config_dir/AGENTS.md"
      emit "$OUTERARGS" --ro-bind "$RT/eca-config.json" "$eca_config_dir/config.json"
      emit "$OUTERARGS" --remount-ro "$eca_config_dir"
      while IFS= read -r r; do emit "$OUTERARGS" --bind "$r" "$r"; done < "$ROOTSCANON"
      while IFS= read -r c; do emit "$OUTERARGS" --bind "$c" "$c"; done < "$EXTRACOMMON"
      while IFS= read -r d; do emit_gitro "$OUTERARGS" "$d"; done < "$ALLGITDIRS"
      while IFS= read -r r; do emit "$OUTERARGS" --ro-bind "$r/.git" "$r/.git"; done < "$LINKEDFILE"
      [ -n "$REVIEWFILE" ] && emit "$OUTERARGS" --bind "$REVIEWFILE" "$REVIEWFILE"
      emit "$OUTERARGS" --bind "$S/tmp/$PID" /tmp
      emit "$OUTERARGS" --ro-bind "$RT/mcp" /run/eca-jail/mcp
      emit "$OUTERARGS" --ro-bind "$RT/eca-config.json" /run/eca-jail/eca-config.json
      emit "$OUTERARGS" --ro-bind "$RT/session.json" /run/eca-jail/session.json
      emit "$OUTERARGS" --ro-bind "$RT/inner.args" /run/eca-jail/inner.args
      emit "$OUTERARGS" --ro-bind "$RT/gitconfig" /run/eca-jail/gitconfig
      emit "$OUTERARGS" --bind "$RT/runtime" /run/eca-jail/runtime
      emit "$OUTERARGS" --bind "$S/home" /run/eca-jail/inner-home
      emit "$OUTERARGS" --chdir "$R0"
      emit "$OUTERARGS" --unsetenv SSH_AUTH_SOCK
      emit "$OUTERARGS" --unsetenv SSH_AGENT_PID
      emit "$OUTERARGS" --unsetenv GPG_AGENT_INFO
      emit "$OUTERARGS" --unsetenv DBUS_SESSION_BUS_ADDRESS
      emit "$OUTERARGS" --unsetenv DISPLAY
      emit "$OUTERARGS" --unsetenv WAYLAND_DISPLAY
      emit "$OUTERARGS" --unsetenv XAUTHORITY
      emit "$OUTERARGS" --unsetenv ECA_CONFIG
      emit "$OUTERARGS" --unsetenv ECA_JAIL_SCOPED
      emit "$OUTERARGS" --unsetenv NIX_REMOTE
      emit "$OUTERARGS" --unsetenv GH_TOKEN
      emit "$OUTERARGS" --unsetenv GITHUB_TOKEN
      emit "$OUTERARGS" --unsetenv GH_CONFIG_DIR
      emit "$OUTERARGS" --setenv HOME "$H"
      emit "$OUTERARGS" --setenv XDG_CONFIG_HOME "$H/.config"
      emit "$OUTERARGS" --setenv XDG_CACHE_HOME "$H/.cache"
      emit "$OUTERARGS" --setenv XDG_DATA_HOME "$H/.local/share"
      emit "$OUTERARGS" --setenv XDG_STATE_HOME "$H/.local/state"
      emit "$OUTERARGS" --setenv XDG_RUNTIME_DIR /run/eca-jail/runtime
      emit "$OUTERARGS" --setenv TMPDIR /tmp
      emit "$OUTERARGS" --setenv SHELL "${bashBin}"
      outerPath="${jailToolsPath}"
      oldifs=$IFS
      IFS=:
      for p in $PATH; do
        case "$p" in /nix/store/*) outerPath=$outerPath:$p ;; esac
      done
      IFS=$oldifs
      emit "$OUTERARGS" --setenv PATH "$outerPath"

      emit_base_etc "$NIXJAILARGS"
      emit "$NIXJAILARGS" --bind "$S/home" "$H"
      while IFS= read -r r; do emit "$NIXJAILARGS" --bind "$r" "$r"; done < "$ROOTSCANON"
      while IFS= read -r c; do emit "$NIXJAILARGS" --bind "$c" "$c"; done < "$EXTRACOMMON"
      while IFS= read -r d; do emit_gitro "$NIXJAILARGS" "$d"; done < "$ALLGITDIRS"
      while IFS= read -r r; do emit "$NIXJAILARGS" --ro-bind "$r/.git" "$r/.git"; done < "$LINKEDFILE"
      [ -n "$REVIEWFILE" ] && emit "$NIXJAILARGS" --bind "$REVIEWFILE" "$REVIEWFILE"
      emit "$NIXJAILARGS" --bind "$S/tmp/$PID" /tmp

      emit_base_etc "$GITJAILARGS"
      emit "$GITJAILARGS" --tmpfs /tmp
      while IFS= read -r r; do emit "$GITJAILARGS" --bind "$r" "$r"; done < "$ROOTSCANON"
      while IFS= read -r c; do emit "$GITJAILARGS" --bind "$c" "$c"; done < "$EXTRACOMMON"
      emit "$GITJAILARGS" --ro-bind-try "$H/.ssh/known_hosts" "$H/.ssh/known_hosts"
      sshsock=$(printenv SSH_AUTH_SOCK || true)
      [ -n "$sshsock" ] && [ -S "$sshsock" ] && emit "$GITJAILARGS" --bind "$sshsock" "$sshsock"

      emit_base_etc "$INNERARGS"
      emit "$INNERARGS" --bind /run/eca-jail/inner-home "$H"
      while IFS= read -r r; do emit "$INNERARGS" --bind "$r" "$r"; done < "$ROOTSCANON"
      while IFS= read -r c; do emit "$INNERARGS" --bind "$c" "$c"; done < "$EXTRACOMMON"
      while IFS= read -r d; do emit_gitro "$INNERARGS" "$d"; done < "$ALLGITDIRS"
      while IFS= read -r r; do emit "$INNERARGS" --ro-bind "$r/.git" "$r/.git"; done < "$LINKEDFILE"
      [ -n "$REVIEWFILE" ] && emit "$INNERARGS" --bind "$REVIEWFILE" "$REVIEWFILE"
      emit "$INNERARGS" --bind /tmp /tmp
      emit "$INNERARGS" --ro-bind /run/eca-jail/gitconfig /run/eca-jail/gitconfig

      DEVPROFILE=$S/devenv-profile
      DUMPFILE=$RT/devenv-dump
      : > "$DUMPFILE"
      hostssl=$(printenv NIX_SSL_CERT_FILE || true)

      step8ok=1
      if ! timeout 900 env -i PATH="$(dirname -- "$NIXBIN")" HOME="$H" XDG_CACHE_HOME="$hostcache" NIX_SSL_CERT_FILE="$hostssl" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 LANG=C.UTF-8 \
        "$NIXBIN" --option pure-eval true --option accept-flake-config false --option use-registries false --option allow-import-from-derivation true --option sandbox true \
        print-dev-env --no-update-lock-file --no-write-lock-file --profile "$DEVPROFILE" "$R0" \
        >"$RT/devenv.sh" 2>"$RT/.devenv.err"; then
        step8ok=0
      fi

      step9ok=0
      if [ "$step8ok" -eq 1 ]; then
        exec 9< "$NIXJAILARGS"
        if timeout 300 "${coreutils}/bin/env" -i "${bwrapBin}" --args 9 --ro-bind "$RT/devenv.sh" /run/eca-jail/devenv.sh \
          --clearenv \
          --setenv HOME "$H" --setenv USER "$USERNAME" --setenv LOGNAME "$USERNAME" --setenv SHELL "${bashBin}" \
          --setenv TERM dumb --setenv LANG C.UTF-8 --setenv TMPDIR /tmp \
          --setenv XDG_CACHE_HOME "$H/.cache" --setenv XDG_CONFIG_HOME "$H/.config" --setenv XDG_DATA_HOME "$H/.local/share" --setenv XDG_STATE_HOME "$H/.local/state" \
          --setenv GIT_CONFIG_GLOBAL /run/eca-jail/gitconfig --setenv GIT_TERMINAL_PROMPT 0 \
          --setenv SSL_CERT_FILE /etc/ssl/certs/ca-certificates.crt --setenv NIX_SSL_CERT_FILE /etc/ssl/certs/ca-certificates.crt \
          --chdir "$R0" -- "${bashBin}" --noprofile --norc -c 'source /run/eca-jail/devenv.sh >&2 </dev/null; exec '"${coreutils}"'/bin/env -0' \
          >"$DUMPFILE" 2>"$RT/.devenv.err"; then
          step9ok=1
        fi
        exec 9<&-
      fi

      if [ "$step8ok" -eq 0 ] || [ "$step9ok" -eq 0 ]; then
        tailmsg=$(tail -c 4000 "$RT/.devenv.err" 2>/dev/null || true)
        printf 'eca-jail: warning: dev environment evaluation failed for %s; starting with the base environment: %s\n' "$R0" "$tailmsg" >&2
        : > "$DUMPFILE"
      fi

      emit "$INNERARGS" --clearenv
      emit "$INNERARGS" --setenv HOME "$H"
      emit "$INNERARGS" --setenv USER "$USERNAME"
      emit "$INNERARGS" --setenv LOGNAME "$USERNAME"
      emit "$INNERARGS" --setenv SHELL "${bashBin}"
      emit "$INNERARGS" --setenv TERM dumb
      emit "$INNERARGS" --setenv LANG C.UTF-8
      emit "$INNERARGS" --setenv TMPDIR /tmp
      emit "$INNERARGS" --setenv XDG_CACHE_HOME "$H/.cache"
      emit "$INNERARGS" --setenv XDG_CONFIG_HOME "$H/.config"
      emit "$INNERARGS" --setenv XDG_DATA_HOME "$H/.local/share"
      emit "$INNERARGS" --setenv XDG_STATE_HOME "$H/.local/state"
      emit "$INNERARGS" --setenv GIT_CONFIG_GLOBAL /run/eca-jail/gitconfig
      emit "$INNERARGS" --setenv GIT_TERMINAL_PROMPT 0
      emit "$INNERARGS" --setenv SSL_CERT_FILE /etc/ssl/certs/ca-certificates.crt
      emit "$INNERARGS" --setenv NIX_SSL_CERT_FILE /etc/ssl/certs/ca-certificates.crt

      devpath=
      while IFS= read -r -d ''' rec; do
        key=''${rec%%=*}
        value=''${rec#*=}
        [ -n "$key" ] || continue
        case "$key" in
          *[!A-Za-z0-9_]*) continue ;;
        esac
        case "$key" in
          [0-9]*) continue ;;
        esac
        case "$key" in
          PATH) devpath=$value; continue ;;
          HOME|USER|LOGNAME|SHELL|TERM|TMPDIR|TMP|TEMP|TEMPDIR|GIT_CONFIG_GLOBAL|SSH_AUTH_SOCK|PWD|OLDPWD|SHLVL|_) continue ;;
          XDG_*) continue ;;
        esac
        emit "$INNERARGS" --setenv "$key" "$value"
      done < "$DUMPFILE"

      if [ -n "$devpath" ]; then
        emit "$INNERARGS" --setenv PATH "$devpath:${jailToolsPath}"
      else
        emit "$INNERARGS" --setenv PATH "${jailToolsPath}"
      fi

      rootsjson=$(to_json_array "$ROOTSCANON")
      gitdirsjson=$(to_json_array "$ALLGITDIRS")
      reviewjson=null
      [ -n "$REVIEWFILE" ] && reviewjson=$(jq -n --arg r "$REVIEWFILE" '$r')
      jq -n --argjson roots "$rootsjson" --argjson gitDirs "$gitdirsjson" --argjson reviewStandardsFile "$reviewjson" \
        '{schemaVersion:1,roots:$roots,gitDirs:$gitDirs,reviewStandardsFile:$reviewStandardsFile}' > "$RT/session.json"
      chmod 600 "$RT/session.json"

      NIXROOTSFILE=$RT/.nix-roots
      : > "$NIXROOTSFILE"
      if [ "$NIXMCP" -eq 1 ]; then
        NIXPARENTSFILE=$RT/.nix-parents
        jq -r '(.mcp.nix.rootParents // [])[]' "$CONFIG" > "$NIXPARENTSFILE"
        while IFS= read -r r; do
          if jq -e --arg r "$r" '(.mcp.nix.roots // []) | index($r) != null' "$CONFIG" >/dev/null 2>&1; then
            printf '%s\n' "$r" >> "$NIXROOTSFILE"
            continue
          fi
          under=0
          while IFS= read -r p; do
            case "$r" in "$p"/*) under=1; break ;; esac
          done < "$NIXPARENTSFILE"
          [ "$under" -eq 1 ] && printf '%s\n' "$r" >> "$NIXROOTSFILE"
        done < "$ROOTSCANON"
      fi
      NIXACTIVE=0
      [ -s "$NIXROOTSFILE" ] && NIXACTIVE=1

      reposjson='[]'
      GITACTIVE=0
      if [ "$GITMCP" -eq 1 ]; then
        tmprepos=$TMPD/repos
        : > "$tmprepos"
        while IFS= read -r r; do
          git_info "$r"
          if [ -n "$GITDIR" ]; then
            jq -n --arg root "$r" --arg gitDir "$GITDIR" --arg commonDir "$COMMONDIR" '{root:$root,gitDir:$gitDir,commonDir:$commonDir}' >> "$tmprepos"
          fi
        done < "$ROOTSCANON"
        reposjson=$(jq -s '.' "$tmprepos")
        reposcount=$(printf '%s' "$reposjson" | jq 'length')
        [ "$reposcount" -gt 0 ] && GITACTIVE=1
      fi

      if [ "$DOCKERCFG" -eq 1 ] && [ "$NIXACTIVE" -eq 1 ]; then
        dockerupstream=$(jq -r '.mcp.docker.upstream' "$CONFIG")
        if [ -S "$dockerupstream" ] && [ -w "$dockerupstream" ]; then
          DOCKERACTIVE=1
        else
          printf 'eca-jail: warning: docker proxy socket %s not usable; docker tools are disabled for this session\n' "$dockerupstream" >&2
        fi
      fi

      delfilter=.
      [ "$NIXACTIVE" -eq 1 ] || delfilter="$delfilter | del(.mcpServers.nix)"
      [ "$GHMCP" -eq 1 ] || delfilter="$delfilter | del(.mcpServers.gh)"
      [ "$BUSMCP" -eq 1 ] || delfilter="$delfilter | del(.mcpServers.bus)"
      [ "$GITACTIVE" -eq 1 ] || delfilter="$delfilter | del(.mcpServers.git)"
      [ "$DOCKERACTIVE" -eq 1 ] || delfilter="$delfilter | del(.mcpServers.docker)"
      jq "$delfilter" "$ECACONFIGFILE" > "$RT/eca-config.json"
      chmod 600 "$RT/eca-config.json"

      mkfifoscript() {
        name=$1
        cfgpath=$2
        mapfile -d ''' -t cmd < <(jq -j --arg n "$name" '.mcp[$n].command[] | . + "\u0000"' "$CONFIG")
        {
          printf '#!%s\n' "${bashBin}"
          printf 'exec'
          for a in "''${cmd[@]}"; do
            printf ' %q' "$a"
          done
          if [ -n "$cfgpath" ]; then
            printf ' --config %q' "$cfgpath"
          fi
          printf '\n'
        } > "$RT/mcp-$name.sh"
        chmod 700 "$RT/mcp-$name.sh"
      }

      [ "$GHMCP" -eq 1 ] && mkfifoscript gh ""
      [ "$BUSMCP" -eq 1 ] && mkfifoscript bus ""

      if [ "$NIXACTIVE" -eq 1 ]; then
        nixrootsjson=$(to_json_array "$NIXROOTSFILE")
        mcj=$(jq -n --argjson roots "$nixrootsjson" \
          --argjson maxConcurrentJobs "$(jq '.mcp.nix.maxConcurrentJobs' "$CONFIG")" \
          --argjson slice "$(jq '.mcp.nix.slice' "$CONFIG")" \
          --arg bwrap "${bwrapBin}" --arg bash "${bashBin}" --arg argsFile "$NIXJAILARGS" --arg home "$H" \
          '{roots:$roots,maxConcurrentJobs:$maxConcurrentJobs,slice:$slice,jail:{bwrap:$bwrap,bash:$bash,argsFile:$argsFile,home:$home}}')
        if [ "$DOCKERACTIVE" -eq 1 ]; then
          mcj=$(printf '%s' "$mcj" | jq --arg d "$RT/docker" '.jail.docker = {socketDir:$d}')
        fi
        printf '%s' "$mcj" > "$RT/nix-mcp.json"
        chmod 600 "$RT/nix-mcp.json"
        mkfifoscript nix "$RT/nix-mcp.json"
      fi

      if [ "$GITACTIVE" -eq 1 ]; then
        ownersjson=$(jq -c '(.mcp.git.owners // [])' "$CONFIG")
        sshjson=null
        [ -n "$sshsock" ] && sshjson=$(jq -n --arg s "$sshsock" '$s')
        identityjson=null
        [ -n "$gname" ] && [ -n "$gemail" ] && identityjson=$(jq -n --arg n "$gname" --arg e "$gemail" '{name:$n,email:$e}')
        mcj=$(jq -n --argjson repos "$reposjson" --argjson owners "$ownersjson" --argjson sshAuthSock "$sshjson" \
          --argjson identity "$identityjson" \
          --arg knownHosts "$H/.ssh/known_hosts" --arg bwrap "${bwrapBin}" --arg argsFile "$GITJAILARGS" \
          '{repos:$repos,owners:$owners,sshAuthSock:$sshAuthSock,identity:$identity,knownHosts:$knownHosts,jail:{bwrap:$bwrap,argsFile:$argsFile}}')
        printf '%s' "$mcj" > "$RT/git-mcp.json"
        chmod 600 "$RT/git-mcp.json"
        mkfifoscript git "$RT/git-mcp.json"
      fi

      if [ "$DOCKERACTIVE" -eq 1 ]; then
        mkdir -m700 -p "$RT/docker"
        sessionhex=$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')
        sessionid=$ID.$PID.$sessionhex
        allowhn=$(jq '.mcp.docker.allowHostNetwork' "$CONFIG")
        jq -n --arg labelValue "$sessionid" --arg upstream "$dockerupstream" --arg listen "$RT/docker/docker.sock" --argjson allowHostNetwork "$allowhn" \
          '{schemaVersion:1,role:"session",labelKey:"eca-jail.session",labelValue:$labelValue,upstream:$upstream,listen:$listen,socketMode:"0600",allowHostNetwork:$allowHostNetwork}' \
          > "$RT/docker-mcp.json"
        chmod 600 "$RT/docker-mcp.json"
        mkfifoscript docker "$RT/docker-mcp.json"
      fi

      start_listener() {
        name=$1
        setpriv --pdeathsig TERM socat UNIX-LISTEN:"$RT/mcp/$name.sock",fork,mode=600,unlink-early EXEC:"$RT/mcp-$name.sh" </dev/null >&2 &
        printf '%s\n' "$!" >> "$LISTENERPIDS"
        i=0
        while [ "$i" -lt 50 ]; do
          [ -S "$RT/mcp/$name.sock" ] && return 0
          sleep 0.1
          i=$((i + 1))
        done
        die4 "MCP listener $name did not start"
      }

      if [ "$DOCKERACTIVE" -eq 1 ]; then
        mapfile -d ''' -t proxycmd < <(jq -j '.mcp.docker.proxyCommand[] | . + "\u0000"' "$CONFIG")
        setpriv --pdeathsig TERM "''${proxycmd[@]}" --config "$RT/docker-mcp.json" </dev/null >&2 &
        printf '%s\n' "$!" >> "$LISTENERPIDS"
        i=0
        while [ "$i" -lt 50 ]; do
          [ -S "$RT/docker/docker.sock" ] && break
          sleep 0.1
          i=$((i + 1))
        done
        [ -S "$RT/docker/docker.sock" ] || die4 "docker proxy did not start"
        start_listener docker
      fi

      [ "$GHMCP" -eq 1 ] && start_listener gh
      [ "$BUSMCP" -eq 1 ] && start_listener bus
      [ "$NIXACTIVE" -eq 1 ] && start_listener nix
      [ "$GITACTIVE" -eq 1 ] && start_listener git

      exec 8< "$OUTERARGS"
      "${bwrapBin}" --args 8 -- "$@" --config-file /run/eca-jail/eca-config.json <&0 &
      outerpid=$!
      exec 8<&-
      wait "$outerpid"
      status=$?
      exit "$status"
    '';
  };
in
symlinkJoin {
  name = "eca-jail";
  paths = [
    eca-jail-launch
    eca-jail-shell
    eca-jail-scope
  ];
}
