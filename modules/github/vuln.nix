# Generated workflows that run `nix run .#vuln` for every `ci.vuln.targets` entry.
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  github = config.ci.github;
  cfg = github.vuln;
  steps = import ./steps.nix {inherit (github) extraNixConfig inputTokens;};

  # Only the names: reading a target's contents would tie the committed workflow to the inputs it
  # is built from, and a lock-only change would then make the workflow file stale.
  targets = builtins.attrNames (config.allSystems.${cfg.system}.ci.vuln.targets or {});

  hestiaCache = github.cache == "hestia";
  checkout = steps.checkout // {"with".persist-credentials = false;};
  # vuln runs nix itself, so the settings go in the environment, not on one command line.
  scanEnv.NIX_CONFIG = steps.inputNixConfig + "accept-flake-config = false\n";
  # scan <out> <vuln argument>...: one scan, its summary on the run page, its exit code in `status`.
  scanFunction = ''
    scan() {
      status=0
      nix run .#vuln -- "''${@:2}" --out "$1" || status=$?
      if [[ -f $1/summary.md ]]; then
        cat "$1/summary.md" >>"$GITHUB_STEP_SUMMARY"
      fi
    }
  '';
  # Also after a failed scan: the findings are why it failed.
  uploadFindings = name: path:
    steps.uploadArtifact
    // {
      name = "Upload findings (v7.0.2)";
      "if" = "\${{ !cancelled() }}";
      "with" = {
        inherit name path;
        if-no-files-found = "ignore";
      };
    };
  concurrency = {
    group = "\${{ github.workflow }}-\${{ github.event.pull_request.number || github.ref }}";
    cancel-in-progress = "\${{ github.event_name == 'pull_request' }}";
  };

  full = {
    name = "Vulnerability scan";
    on =
      {
        schedule = [{cron = cfg.schedule;}];
        workflow_dispatch = {};
      }
      // lib.optionalAttrs (cfg.fullScanPaths != []) {
        push = {
          branches = ["main"];
          paths = cfg.fullScanPaths;
        };
        pull_request.paths = cfg.fullScanPaths;
      };
    permissions = {};
    inherit concurrency;
    jobs =
      {
        scan = {
          name = "scan";
          strategy = {
            fail-fast = false;
            matrix.target = targets;
          };
          runs-on = cfg.runner;
          timeout-minutes = cfg.timeoutMinutes;
          permissions = {contents = "read";} // lib.optionalAttrs hestiaCache {actions = "read";};
          steps =
            [checkout]
            ++ steps.inputTokens
            ++ lib.optional cfg.nothingButNix steps.nothingButNix
            ++ [
              steps.installNix
              (
                if hestiaCache
                then steps.hestia
                else steps.magicCache
              )
              ({
                  name = "Scan target";
                  env = scanEnv // {TARGET = "\${{ matrix.target }}";};
                  # grype unpacks its database under ~/.cache, on the root disk. nothing-but-nix leaves
                  # about 3 GB free there, too little for it, and points TMPDIR at the Nix volume.
                  run =
                    scanFunction
                    + ''
                      export GRYPE_DB_CACHE_DIR="''${TMPDIR:-$RUNNER_TEMP}/grype-db"
                      scan "$RUNNER_TEMP/vuln" "$TARGET"
                      exit "$status"
                    '';
                }
                # hestia uploads for up to 300 s after the step; keep that inside the job timeout.
                // lib.optionalAttrs hestiaCache {timeout-minutes = cfg.timeoutMinutes - 10;})
              (uploadFindings "vuln-\${{ matrix.target }}" "\${{ runner.temp }}/vuln/findings.json")
            ];
        };
      }
      // lib.optionalAttrs (cfg.nixpkgsKeys != []) {
        # Its own job, so a stale pin does not hide the scan results.
        staleness = {
          name = "staleness";
          "if" = "github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'";
          runs-on = github.runner;
          timeout-minutes = 5;
          permissions.contents = "read";
          steps = [
            checkout
            (steps.flakeChecker
              // {
                "with" = {
                  fail-mode = true;
                  nixpkgs-keys = lib.concatStringsSep "," cfg.nixpkgsKeys;
                  send-statistics = false;
                };
              })
          ];
        };
      };
  };

  quick = {
    name = "Vulnerability scan (lockfiles)";
    on =
      {workflow_dispatch = {};}
      // lib.optionalAttrs cfg.quick.pullRequests {pull_request = {};}
      // lib.optionalAttrs (cfg.quick.schedule != null) {schedule = [{cron = cfg.quick.schedule;}];};
    permissions = {};
    inherit concurrency;
    jobs = {
      lockfiles = {
        name = "lockfiles";
        runs-on = github.runner;
        timeout-minutes = 20;
        permissions.contents = "read";
        steps =
          [checkout]
          ++ steps.inputTokens
          ++ [
            steps.installNix
            {
              name = "Scan lockfiles";
              env = scanEnv;
              # Every target, so one finding does not hide another target's.
              run =
                scanFunction
                + ''
                  rc=0
                  for target in ${lib.escapeShellArgs targets}; do
                    scan "$RUNNER_TEMP/vuln/$target" "$target" --quick
                    if ((status > rc)); then
                      rc=$status
                    fi
                  done
                  exit "$rc"
                '';
            }
            (uploadFindings "vuln-quick" "\${{ runner.temp }}/vuln/*/findings.json")
          ];
      };
    };
  };
in {
  options.ci.github.vuln = {
    enable = lib.mkEnableOption "generated workflows that scan every `ci.vuln.targets` entry";

    system = mkOption {
      type = types.str;
      default = "x86_64-linux";
      description = "System whose `ci.vuln.targets` names the workflows scan. It must be the runner's.";
    };

    schedule = mkOption {
      type = types.str;
      default = "41 5 * * *";
      description = "Cron schedule (UTC) of the full scan of every target.";
    };

    fullScanPaths = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["flake.lock" "modules/**"];
      description = ''
        Opt into full scans on pull requests and pushes to `main` that touch these paths.
        The default `[]` leaves automatic full scans to the schedule only.
      '';
    };

    quick.pullRequests = mkOption {
      type = types.bool;
      default = false;
      description = "Opt into `vuln <target> --quick` for every target on each pull request. It builds nothing.";
    };

    quick.schedule = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "11 */4 * * *";
      description = ''
        Cron schedule (UTC) for `--quick` on every target, e.g. several times a day: osv.dev lists
        an advisory within the hour, and this lane needs no build.
      '';
    };

    nixpkgsKeys = mkOption {
      type = types.listOf types.str;
      default = ["nixpkgs"];
      example = ["nixpkgs" "nixpkgs-small"];
      description = ''
        Flake inputs the scheduled run fails on once they are older than 30 days or off a supported
        branch. `[]` removes the job.
      '';
    };

    runner = mkOption {
      type = types.str;
      default = github.runner;
      defaultText = lib.literalExpression "config.ci.github.runner";
      description = "Runner for the full-scan jobs.";
    };

    timeoutMinutes = mkOption {
      type = types.ints.positive;
      default = 60;
      example = 120;
      description = "Timeout in minutes of one target's full scan, which builds or downloads what the target lists.";
    };

    nothingButNix = lib.mkEnableOption ''
      wimpysworld/nothing-but-nix before the full scan, for targets whose closure does not fit the
      runner's free disk
    '';
  };

  config = lib.mkIf (github.enable && cfg.enable) {
    ci.github.workflows =
      lib.throwIf (targets == []) "ci.github.vuln.enable needs at least one ci.vuln.targets entry for ${cfg.system}"
      lib.throwIf (hestiaCache && cfg.timeoutMinutes <= 10) "ci.github.vuln.timeoutMinutes must be above 10 with ci.github.cache = \"hestia\""
      ({vuln = full;} // lib.optionalAttrs (cfg.quick.pullRequests || cfg.quick.schedule != null) {vuln-quick = quick;});
  };
}
