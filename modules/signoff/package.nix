{
  pkgs,
  name ? "signoff",
  check ? true,
  skipChecks ? [],
  reusePullRequestChecks ? false,
}: let
  ghSignoff = pkgs.fetchFromGitHub {
    owner = "basecamp";
    repo = "gh-signoff";
    rev = "a8d5ce1cab7f88848f9962e047d26c5cd75f7b92";
    hash = "sha256-gfEPoW1FpWuLSkVwGnF7GNWUeQ1mDyJIsTxQafWJgNk=";
  };
  inherit (pkgs.stdenv.hostPlatform) system;
  nixOptions = "-L --option accept-flake-config false";
in
  pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [
      pkgs.gh
      pkgs.git
      pkgs.jujutsu
    ];
    text = ''
      ${pkgs.lib.optionalString reusePullRequestChecks ''
        force_local=false
        if [[ "''${1:-}" == --local ]]; then
          force_local=true
          shift
        fi
      ''}
      if (( $# != 0 )); then
        echo "Usage: ${name}${pkgs.lib.optionalString reusePullRequestChecks " [--local]"}" >&2
        exit 1
      fi

      if workspace_root="$(jj workspace root 2>/dev/null)" && git_dir="$(jj git root 2>/dev/null)"; then
        mode=jj
        export GIT_DIR="$git_dir"
      else
        mode=git
        unset GIT_DIR
        if ! workspace_root="$(git rev-parse --show-toplevel 2>/dev/null)"; then
          echo "signoff must run from a Jujutsu workspace or Git repository" >&2
          exit 1
        fi
      fi
      cd "$workspace_root"

      snapshot() {
        local status tested_commit tested_tree workspace_commit workspace_tree

        if [[ "$mode" == jj ]]; then
          if ! tested_commit="$(jj log --no-graph -r '@-' -T 'commit_id ++ "\n"')"; then
            echo "Could not resolve Jujutsu parent commit" >&2
            return 1
          fi
          if [[ -z "$tested_commit" || "$tested_commit" == *$'\n'* ]]; then
            echo "Jujutsu parent must resolve to exactly one commit" >&2
            return 1
          fi
          if ! workspace_commit="$(jj log --no-graph -r '@' -T 'commit_id ++ "\n"')"; then
            echo "Could not resolve Jujutsu workspace commit" >&2
            return 1
          fi
          if [[ -z "$workspace_commit" || "$workspace_commit" == *$'\n'* ]]; then
            echo "Jujutsu workspace must resolve to exactly one commit" >&2
            return 1
          fi
          if ! tested_tree="$(git rev-parse "$tested_commit^{tree}")"; then
            echo "Could not resolve Jujutsu parent tree" >&2
            return 1
          fi
          if ! workspace_tree="$(git rev-parse "$workspace_commit^{tree}")"; then
            echo "Could not resolve Jujutsu workspace tree" >&2
            return 1
          fi
        else
          if ! status="$(git status --porcelain)"; then
            echo "Could not inspect Git worktree" >&2
            return 1
          fi
          if [[ -n "$status" ]]; then
            echo "Git worktree is dirty" >&2
            return 1
          fi
          if ! tested_commit="$(git rev-parse --verify 'HEAD^{commit}')"; then
            echo "Could not resolve Git HEAD commit" >&2
            return 1
          fi
          if ! tested_tree="$(git rev-parse "$tested_commit^{tree}")"; then
            echo "Could not resolve Git HEAD tree" >&2
            return 1
          fi
          workspace_tree="$tested_tree"
        fi

        printf '%s %s %s\n' "$tested_commit" "$tested_tree" "$workspace_tree"
      }

      if ! before="$(snapshot)"; then
        exit 1
      fi
      read -r tested_commit tested_tree workspace_tree <<< "$before"
      if [[ "$workspace_tree" != "$tested_tree" ]]; then
        echo "Current workspace tree differs from the commit to test" >&2
        exit 1
      fi

      if [[ "$mode" == git ]]; then
        if ! upstream_commit="$(git rev-parse --verify '@{upstream}^{commit}')"; then
          echo "Could not resolve Git HEAD upstream commit" >&2
          exit 1
        fi
        if [[ "$tested_commit" != "$upstream_commit" ]]; then
          echo "Git HEAD differs from its configured upstream; push before signing off" >&2
          exit 1
        fi
      fi

      ${pkgs.lib.optionalString reusePullRequestChecks ''
        if [[ "$force_local" == false ]]; then
          if [[ "$(gh api "repos/{owner}/{repo}/commits/$tested_commit/status" \
            --jq '.statuses[] | select(.context == "signoff" and .state == "success") | .state' 2>/dev/null)" == success ]]; then
            echo "Already signed off: $tested_commit"
            exit 0
          fi
          if run_url="$(gh api --method GET "repos/{owner}/{repo}/actions/workflows/nix-check-pr.yaml/runs" \
            -f head_sha="$tested_commit" -f event=pull_request \
            --jq '[.workflow_runs[] | select(.status != "completed") | .html_url][0] // empty' 2>/dev/null)" && [[ -n "$run_url" ]]; then
            echo "Nix PR checks are pending: $run_url" >&2
            echo "Use signoff --local to run the checks locally." >&2
            exit 75
          fi
        fi
      ''}

      ${pkgs.lib.optionalString (check && skipChecks == []) ''
        if ! nix flake check ${nixOptions}; then
          echo "nix flake check failed; signoff is refused" >&2
          exit 1
        fi
      ''}
      ${pkgs.lib.optionalString (check && skipChecks != []) ''
        if ! nix flake check --no-build ${nixOptions}; then
          echo "nix flake check --no-build failed; signoff is refused" >&2
          exit 1
        fi
        if ! check_names="$(nix eval --raw ${nixOptions} '.#checks.${system}' \
          --apply 'checks: builtins.concatStringsSep "\n" (builtins.attrNames checks)')"; then
          echo "Could not list checks.${system}; signoff is refused" >&2
          exit 1
        fi
        declare -A skip=(${pkgs.lib.concatMapStrings (name: "[${pkgs.lib.escapeShellArg name}]=1 ") skipChecks})
        installables=()
        skipped=()
        while IFS= read -r name; do
          if [[ -n "''${skip[$name]:-}" ]]; then
            skipped+=("$name")
          else
            installables+=(".#checks.${system}.\"$name\"")
          fi
        done <<< "$check_names"
        echo "signoff skips these checks; main's nix flake check runs them: ''${skipped[*]:-none}" >&2
        if (( ''${#installables[@]} )) && ! nix build --no-link ${nixOptions} "''${installables[@]}"; then
          echo "nix build of the checks failed; signoff is refused" >&2
          exit 1
        fi
      ''}

      if ! after="$(snapshot)"; then
        echo "Repository state could not be verified; signoff is refused" >&2
        exit 1
      fi
      read -r post_commit post_tree post_workspace_tree <<< "$after"
      if [[ "$post_commit" != "$tested_commit" ]]; then
        echo "Tested commit changed while checking; signoff is refused" >&2
        exit 1
      fi
      if [[ "$post_tree" != "$tested_tree" ]]; then
        echo "Tested tree changed while checking; signoff is refused" >&2
        exit 1
      fi
      if [[ "$post_workspace_tree" != "$workspace_tree" ]]; then
        echo "Current workspace tree changed while checking; signoff is refused" >&2
        exit 1
      fi
      if [[ "$post_workspace_tree" != "$post_tree" ]]; then
        echo "Current workspace tree differs from the tested tree after checking; signoff is refused" >&2
        exit 1
      fi

      ${pkgs.runtimeShell} ${ghSignoff}/gh-signoff create --commit "$tested_commit"
      ${pkgs.lib.optionalString (check && reusePullRequestChecks) ''
        # Queued runs will see our signoff after reporting the title themselves.
        runs=$(gh api --method GET "repos/{owner}/{repo}/actions/workflows/nix-check-pr.yaml/runs" \
          -f head_sha="$tested_commit" -f event=pull_request -f status=in_progress \
          --jq '.workflow_runs[] | select(.head_repository.id == .repository.id) | .id') || exit 0
        for run in $runs; do
          reported=$(gh api "repos/{owner}/{repo}/actions/runs/$run/jobs" \
            --jq 'any(.jobs[].steps[]?; .name == "Lint PR title" and .conclusion == "success")') || continue
          if [[ $reported == true ]]; then
            gh api --method POST "repos/{owner}/{repo}/actions/runs/$run/cancel" ||
              echo "Could not cancel Nix PR run $run" >&2
          fi
        done
      ''}
    '';
  }
