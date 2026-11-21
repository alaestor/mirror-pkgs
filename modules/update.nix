{ self, ... }:
{
  /**
    Refresh flake inputs, then bulk-update packages via nix-update.

    > [!note]
    > Alternatively, to target a single package, you can run:
    > `nix run nixpkgs#nix-update -- --flake mpv-cycleCommands`

    Usage:
      nix run .#update
      nix run .#update -- --verbose
      nix run .#update -- --help

    > **Implementation notes**
    >
    > - Lives in `modules/update.nix`
    > - Runs `nix flake update` first and stops if it fails.
    > - Iterates all `self'.packages` and calls nix-update on each.
    > - Passes `--use-update-script` only for packages whose source host
    >   nix-update can't auto-detect (e.g. gist.github.com). For common
    >   hosts (GitHub, GitLab, etc.) nix-update handles detection itself.
    > - Passes `--version=branch` when the version contains `-unstable-`.
    > - Passes `--version=unstable` when the version looks like a
    >   pre-release (e.g. `-rc.N`, `-alpha`, `-beta`), matching
    >   nix-update's own `is_unstable` heuristic, so it doesn't refuse to
    >   update to a newer pre-release.
    > - Passes `--version-regex <regex>` when a package sets
    >   `passthru.updateVersionRegex`, for hosts that tag releases with a
    >   non-version prefix (e.g. `dsh-v0.1.0-rc.8`) that nix-update can't
    >   strip on its own.
    > - Passes `--custom-dep` for each `passthru.updateCustomDeps` entry so
    >   packages with additional source archives update their hashes too.
    > - Builds every candidate with `nix build --no-link`, including unchanged
    >   candidates, before reporting success. Failed builds make the command
    >   fail; candidate edits remain in the working tree for repair.
  */
  perSystem =
    {
      pkgs,
      lib,
      self',
      ...
    }:
    let
      # nix-update can auto-detect latest versions from these hosts.
      # Anything else (e.g. gist.github.com) must use passthru.updateScript.
      autoDetectableHosts = [
        "github.com"
        "gitlab.com"
        "codeberg.org"
        "crates.io"
        "pypi.org"
        "registry.npmjs.org"
        "rubygems.org"
        "download.savannah.gnu.org"
        "git.sr.ht"
        "bitbucket.org"
        "git.0x04.cc"
      ];

      scriptName = "smart-updater";

      getHost =
        url:
        builtins.head (lib.splitString "/" (lib.removePrefix "http://" (lib.removePrefix "https://" url)));

      updatePackages = builtins.filter (p: p != null) (
        lib.mapAttrsToList (
          name: pkg:
          let
            hasUpdateScript = (pkg.passthru or { }) ? updateScript && pkg.passthru.updateScript != null;
            srcUrl = pkg.src.url or "";
            isAutoDetectable = builtins.elem (getHost srcUrl) autoDetectableHosts;
            # Only pass --use-update-script for hosts nix-update can't
            # auto-detect. Scripts like gitUpdater assume a nixpkgs tree and
            # break under --use-update-script in a flake-parts layout.
            useUpdateScript = hasUpdateScript && !isAutoDetectable;
            # Skip packages with no source URL (e.g. script-only wrappers).
            canUpdate = srcUrl != "" && (isAutoDetectable || hasUpdateScript);
            version = lib.getVersion pkg;
            # Mirrors nix-update's own `is_unstable` heuristic (see
            # nix_update.version.is_unstable) so we preempt its refusal to
            # update to a newer pre-release without an explicit flag.
            isPrerelease = builtins.match ".*(alpha|beta|canary|m[0-9]+|nightly|prerelease|preview|rc).*" version != null;
            versionRegex = pkg.passthru.updateVersionRegex or null;
            customDeps = pkg.passthru.updateCustomDeps or [ ];
          in
          if canUpdate then
            {
              args = [
                "--flake"
                name
              ]
              ++ lib.optional useUpdateScript "--use-update-script"
              ++ lib.optional (lib.hasInfix "-unstable-" version) "--version=branch"
              ++ lib.optional (!lib.hasInfix "-unstable-" version && isPrerelease) "--version=unstable"
              ++ lib.optionals (versionRegex != null) [
                "--version-regex"
                versionRegex
              ]
              ++ lib.concatMap (dep: [
                "--custom-dep"
                dep
              ]) customDeps;
            }
          else
            null
        ) self'.packages
      );

      # nix-update assumes the path printed by flake metadata exists on disk.
      # Nix 2.35 can report that path without copying the source to the store.
      # If checks.update-workaround reports that stock nix-update works, remove
      # this override, the check, and tests/update-workaround.sh. Then rerun checks.update.
      nixUpdateWithWorkaround = pkgs.nix-update.override { nix = pkgs.nixVersions.nix_2_34; };

      updateApp = pkgs.writeShellApplication {
        name = scriptName;
        runtimeInputs = [
          pkgs.coreutils
          pkgs.git
          pkgs.nix
          nixUpdateWithWorkaround
        ];
        text = ''
          set -euo pipefail
          export NIX_PATH=nixpkgs=${pkgs.path}

          verbose=0
          while [[ $# -gt 0 ]]; do
            case "$1" in
              -v|--verbose)
                verbose=1
                shift
                ;;
              -h|--help)
                printf '%s\n' \
                  "Usage: update [options]" \
                  "" \
                  "Refresh flake inputs, then update and build all flake packages." \
                  "" \
                  "Options:" \
                  "  -v, --verbose   Show nix-update output and detailed summary" \
                  "  -h, --help      Show this help"
                exit 0
                ;;
              *)
                echo "Unknown option: $1" >&2
                echo "Try 'update --help'" >&2
                exit 1
                ;;
            esac
          done

          root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
          cd "$root"
          if [[ ! -f flake.nix ]]; then
            echo "error: must be run from the flake repository (no flake.nix in $root)" >&2
            exit 1
          fi

          if ! nix flake update; then
            echo "error: failed to update flake.lock; package updates skipped" >&2
            exit 1
          fi

          updated=()
          unchanged=()
          failed=()

          update_package() {
            local name="$2"
            local before after logfile status phase
            local -a args=("$@")

            if [[ "$verbose" -ne 1 ]]; then
              args+=(--quiet)
            else
              echo "==> $name"
            fi

            before="$(git diff)"
            logfile="$(mktemp)"
            status=0
            phase=update

            if [[ "$verbose" -eq 1 ]]; then
              nix-update "''${args[@]}" || status=$?
            else
              nix-update "''${args[@]}" >"$logfile" 2>&1 || status=$?
            fi

            if [[ "$status" -eq 0 ]]; then
              phase=build
              if [[ "$verbose" -eq 1 ]]; then
                echo "    validating build"
                nix build --no-link ".#$name" || status=$?
              else
                nix build --no-link ".#$name" >>"$logfile" 2>&1 || status=$?
              fi
            fi

            if [[ "$status" -eq 0 ]]; then
              after="$(git diff)"
              if [[ "$before" == "$after" ]]; then
                unchanged+=("$name")
                [[ "$verbose" -eq 1 ]] && echo "    unchanged"
              else
                updated+=("$name")
                [[ "$verbose" -eq 1 ]] && echo "    updated"
              fi
            else
              failed+=("$name")
              echo "error: failed to $phase $name; candidate edits retained" >&2
              [[ "$verbose" -ne 1 && -s "$logfile" ]] && cat "$logfile" >&2
            fi

            rm -f "$logfile"
            if [[ "$verbose" -eq 1 ]]; then
              echo
            fi
          }

          # Commands and their arguments are generated at evaluation time.
          ${lib.concatMapStrings (p: "update_package ${lib.escapeShellArgs p.args}\n") updatePackages}

          # Summary
          if [[ "$verbose" -eq 1 ]]; then
            echo "Updated: ''${#updated[@]}"
            [[ "''${#updated[@]}" -gt 0 ]] && printf '  %s\n' "''${updated[@]}"
            echo
            echo "Unchanged: ''${#unchanged[@]}"
            [[ "''${#unchanged[@]}" -gt 0 ]] && printf '  %s\n' "''${unchanged[@]}"
            [[ "''${#failed[@]}" -gt 0 ]] && echo && echo "Failed: ''${#failed[@]}" && printf '  %s\n' "''${failed[@]}"
          else
            echo "updated: ''${#updated[@]}"
            echo "unchanged: ''${#unchanged[@]}"
            [[ "''${#failed[@]}" -gt 0 ]] && echo "failed: ''${#failed[@]}"
          fi

          if [[ "''${#failed[@]}" -gt 0 ]]; then
            exit 1
          fi
        '';
      };
    in
    {
      apps.update = {
        type = "app";
        program = "${updateApp}/bin/${scriptName}";
        meta.description = "Refresh flake inputs, then update and build packages.";
      };
      checks.update = pkgs.runCommand "update-test"
        {
          nativeBuildInputs = [ pkgs.bash ];
        }
        ''
          bash ${self}/tests/update.sh ${updateApp}/bin/${scriptName}
          touch "$out"
        '';
      checks.update-workaround = pkgs.runCommand "update-workaround-test"
        {
          nativeBuildInputs = [
            pkgs.bash
            pkgs.git
          ];
        }
        ''
          bash ${../tests/update-workaround.sh} \
            ${lib.getExe pkgs.nix-update} \
            ${lib.getExe nixUpdateWithWorkaround}
          touch "$out"
        '';
    };
}
