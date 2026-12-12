# Generated workflows that run `nix run .#vuln` for every `ci.vuln.targets` entry.
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  github = config.ci.github;
  cfg = github.vuln;
  steps = import ./steps.nix {inherit (github) extraNixConfig;};

  # Only the names: reading a target's contents would tie the committed workflow to the inputs it
  # is built from, and a lock-only change would then make the workflow file stale.
  targets = builtins.attrNames (config.allSystems.${cfg.system}.ci.vuln.targets or {});

  hestiaCache = github.cache == "hestia";
  checkout = steps.checkout // {"with".persist-credentials = false;};
  appOptions = {
    clientIdVariable = mkOption {
      type = types.str;
      description = "Repository variable with the App client ID.";
    };
    privateKeySecret = mkOption {
      type = types.str;
      description = "Repository secret with the App private key.";
    };
    repositories = mkOption {
      type = types.listOf types.str;
      example = ["platform"];
      description = "Repositories of this owner the token can read.";
    };
  };
  tokenStep = name: id: app: owner:
    steps.appToken name {inherit (app) clientIdVariable privateKeySecret;} {
      inherit owner;
      repositories = lib.concatStringsSep "," app.repositories;
      permission-contents = "read";
    }
    // {inherit id;};
  extraTokenId = extra: "app-token-${extra.owner}";
  tokenSteps =
    lib.optional (cfg.inputToken != null) (tokenStep "input" "app-token" cfg.inputToken "\${{ github.repository_owner }}")
    ++ map (extra: tokenStep "${extra.owner} input" (extraTokenId extra) extra extra.owner) cfg.extraInputTokens;
  # Nix prefers a github.com/<owner> token over the github.com one for that owner's URLs.
  accessTokens =
    lib.optional (cfg.inputToken != null) "github.com=\${{ steps.app-token.outputs.token }}"
    ++ map (extra: "github.com/${extra.owner}=\${{ steps.${extraTokenId extra}.outputs.token }}") cfg.extraInputTokens;
  # vuln runs nix itself, so the settings go in the environment, not on one command line.
  scanEnv.NIX_CONFIG =
    lib.optionalString (accessTokens != []) "access-tokens = ${lib.concatStringsSep " " accessTokens}\n"
    + "accept-flake-config = false\n";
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

  # A push to main is scanned only when the pull request it merged did not already scan the same tree.
  skipScannedMerges = cfg.fullScanPaths != [];
  # One job of a pull request's matrix records the tree it checked out, in the name of an artifact
  # the push's `merged` job can list. The tree is that of the merge commit GitHub made for the run.
  recordsTree = "github.event_name == 'pull_request' && strategy.job-index == 0";
  recordTree = lib.optionals skipScannedMerges [
    {
      id = "tree";
      name = "Record the scanned tree";
      "if" = recordsTree;
      run = ''
        tree=$(git rev-parse 'HEAD^{tree}')
        echo "$tree" >"$RUNNER_TEMP/scanned-tree"
        echo "tree=$tree" >>"$GITHUB_OUTPUT"
      '';
    }
    (steps.uploadArtifact
      // {
        name = "Upload the scanned tree's record (v7.0.2)";
        "if" = recordsTree;
        "with" = {
          name = "vuln-tree-\${{ steps.tree.outputs.tree }}";
          path = "\${{ runner.temp }}/scanned-tree";
        };
      })
  ];
  # A null name omits the attribute.
  whenSkipping = name:
    if skipScannedMerges
    then name
    else null;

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
          ${whenSkipping "needs"} = "merged";
          # Also when `merged` was skipped or failed without an answer: only a found scan skips this one.
          ${whenSkipping "if"} = "\${{ !cancelled() && needs.merged.outputs.scanned != 'true' }}";
          strategy = {
            fail-fast = false;
            matrix.target = targets;
          };
          runs-on = cfg.runner;
          timeout-minutes = cfg.timeoutMinutes;
          permissions = {contents = "read";} // lib.optionalAttrs hestiaCache {actions = "read";};
          steps =
            [checkout]
            ++ recordTree
            ++ tokenSteps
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
      // lib.optionalAttrs skipScannedMerges {
        # One short job per push, instead of one full scan per target.
        merged = {
          name = "scanned on pull request";
          "if" = "github.event_name == 'push'";
          runs-on = github.runner;
          timeout-minutes = 5;
          permissions = {
            actions = "read";
            contents = "read";
            pull-requests = "read";
          };
          outputs.scanned = "\${{ steps.scanned.outputs.scanned }}";
          steps = [
            {
              id = "scanned";
              name = "Find the merged pull request's scan";
              env = {
                GH_TOKEN = "\${{ github.token }}";
                WORKFLOW = "vuln.yaml";
              };
              run = builtins.readFile ./scanned-merge.sh;
            }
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
          ++ tokenSteps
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
      default = ["flake.lock"];
      example = ["flake.lock" "modules/**"];
      description = ''
        Paths that change what a target ships. A pull request or a push to `main` that touches one
        runs the full scan, so a change is scanned when it is made instead of at the next schedule.
        A push that merged a pull request is not scanned again when the pull request's scan checked
        out the same tree: a one-minute job finds that run and takes its result. `[]` leaves the
        full scan to the schedule.
      '';
    };

    quick.pullRequests = mkOption {
      type = types.bool;
      default = true;
      description = "Run `vuln <target> --quick` for every target on each pull request. It builds nothing.";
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

    inputToken = mkOption {
      default = null;
      description = ''
        GitHub App whose token lets Nix fetch private flake inputs during a scan. The App needs
        contents read on the repositories. Pull requests from forks get no secrets, so their scans fail.
      '';
      type = types.nullOr (types.submodule {options = appOptions;});
    };

    extraInputTokens = mkOption {
      default = [];
      description = ''
        GitHub Apps for private flake inputs of other owners than the repository's own, one per
        owner. Nix uses each token only for that owner's `github.com/<owner>/` URLs.
      '';
      type = types.listOf (types.submodule {
        options =
          appOptions
          // {
            owner = mkOption {
              type = types.strMatching "[A-Za-z0-9-]+";
              example = "other-org";
              description = "Organisation or user that owns the repositories.";
            };
          };
      });
    };
  };

  config = lib.mkIf (github.enable && cfg.enable) {
    ci.github.workflows =
      lib.throwIf (targets == []) "ci.github.vuln.enable needs at least one ci.vuln.targets entry for ${cfg.system}"
      lib.throwIf (hestiaCache && cfg.timeoutMinutes <= 10) "ci.github.vuln.timeoutMinutes must be above 10 with ci.github.cache = \"hestia\""
      ({vuln = full;} // lib.optionalAttrs (cfg.quick.pullRequests || cfg.quick.schedule != null) {vuln-quick = quick;});
  };
}
