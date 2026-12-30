# The Test workflow's retry wrapper (.github/scripts/retry-transient), tested in the sandbox with
# GNU grep - what the CI runner uses, and not necessarily the `grep` on a dev machine.
{
  perSystem = { pkgs, ... }: {
    checks.retry-transient = pkgs.runCommand "retry-transient-test" { } ''
      bash ${../.github/scripts/retry-transient-test} ${../.github/scripts/retry-transient}
      touch $out
    '';
  };
}
