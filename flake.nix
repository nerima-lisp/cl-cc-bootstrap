{
  description = "Pre-interned bootstrap symbols and the backend registration protocol for the cl-cc Common Lisp compiler";

  inputs = {
    # nixos-unstable, not nixpkgs-unstable: it advances only after the NixOS
    # release tests pass, so it is less likely to land a broken build.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Pinned to a release tag. A bare `github:nerima-lisp/cl-weave` follows
    # that repository's default branch, so an upstream push to main would
    # break this repository's CI without warning.
    cl-weave = {
      url = "github:nerima-lisp/cl-weave/v1.7.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Test-only: host-kit:quit, called by run-tests.lisp in place of
    # uiop:quit. Same pin-to-release-tag rule as cl-weave above.
    cl-host-kit = {
      url = "github:nerima-lisp/cl-host-kit/v0.3.1";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # The org flake preset. Everything this file used to spell out by hand --
    # the `.asd` version extraction, `forAllSystems`, the treefmt eval wired to
    # both `formatter` and `checks.formatting`, the orgsite docs package plus
    # its check, the run-tests.lisp gate, and the `apps.test`/`apps.default` pair
    # -- is one `mkPackageFlake` call below. Pinned to a release TAG, never to
    # the branch: a bare `github:nerima-lisp/cl-nix-forge` follows that
    # repository's default branch and would change this build without
    # warning.
    #
    cl-nix-forge = {
      url = "github:nerima-lisp/cl-nix-forge/v0.8.0";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.orgsite.follows = "orgsite";
    };

    # The static site generator behind `packages.docs` and `checks.docs`.
    # Pinned to a release tag for the same reason as every input above.
    orgsite = {
      url = "github:nerima-lisp/orgsite/v0.1.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      cl-nix-forge,
      orgsite,
      cl-weave,
      cl-host-kit,
      treefmt-nix,
      ...
    }:
    let
      lib = nixpkgs.lib;

      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];

      testSourceRegistry = "${cl-weave}/:${cl-host-kit}/";

      testTimeoutSeconds = 120;
      coverageTimeoutSeconds = 180;
      timeoutGraceSeconds = 15;

      writableFaslOutputTranslationsPrefix = ''
        export ASDF_OUTPUT_TRANSLATIONS="(:output-translations (t \"$TMPDIR/fasl-cache/\") :ignore-inherited-configuration)"
        mkdir -p "$TMPDIR/fasl-cache"
      '';
    in
    cl-nix-forge.lib.${builtins.head systems}.mkPackageFlake {
      inherit self systems nixpkgs;
      pname = "cl-cc-bootstrap";

      # The ONLY place a version comes from; there is deliberately no
      # `version` argument on this preset.
      asd = ./cl-cc-bootstrap.asd;

      meta = {
        description = "Pre-interned bootstrap symbols and the backend registration protocol for the cl-cc Common Lisp compiler";
        homepage = "https://github.com/nerima-lisp/cl-cc-bootstrap";
        license = lib.licenses.mit;
        platforms = lib.platforms.unix;
      };

      root = ./.;

      lispCheckDependencies = ctx: [
        cl-weave.packages.${ctx.system}.cl-weave
        cl-host-kit.packages.${ctx.system}.cl-host-kit
      ];

      timeoutSeconds = testTimeoutSeconds;
      killAfterSeconds = timeoutGraceSeconds;

      # Rendered documentation site. The preset builds it with orgsite and
      # gates it on link and navigation errors in `checks.docs`.
      docs = {
        root = ./docs;
        orgsite = orgsite;
      };

      # ONE treefmt evaluation drives `nix fmt` and the `checks.formatting`
      # gate, so the formatter and CI can never disagree about what
      # "formatted" means. Scope is Nix only, per PACKAGE_STANDARD.org's
      # default: nixfmt (RFC-style) is a zero-footgun, low-diff formatter,
      # whereas YAML formatters mangle the GitHub Actions `on:` key and
      # Markdown reformatting would churn the whole docs tree.
      treefmt = {
        evalModule = treefmt-nix.lib.evalModule;
      };

      # `checks.coverage`: cl-weave's own delivered CLI (not
      # `ctx.cl.mkCoverageReport`), run with `--coverage` against a writable
      # copy of the source -- the store path itself is read-only, and the CLI
      # writes its coverage output and report next to the system it ran.
      # Mirrors the pattern cl-weave's own flake.nix and cl-prolog-kit's
      # apps.test use: `cl-weave run <system>/test --coverage`.
      #
      # The root and feature package files contain DEFPACKAGE forms, and
      # backend-protocol/state.lisp contains only DEFVAR declarations. SB-COVER
      # reports these load-time declarations as unexecuted top-level forms;
      # excluding those exact files keeps the threshold focused on executable
      # source. The store path is used because FIND-SYSTEM resolves the
      # immutable flake input, and --coverage-exclude matches the exact pathname
      # ASDF loaded rather than this derivation's writable copy.
      #
      # 95% remains the expression and branch floor. Functional source files
      # retain their IN-PACKAGE form; SB-COVER reports that form as unexecuted,
      # so it remains the fixed per-file coverage overhead.
      extraOutputs =
        ctx:
        let
          cl = ctx.cl;
          pkgs = ctx.pkgs;
        in
        {
          checks.coverage =
            pkgs.runCommand "cl-cc-bootstrap-coverage"
              {
                nativeBuildInputs = [
                  pkgs.sbcl
                  pkgs.coreutils
                ];
                # `${self}//` (the immutable, unfiltered flake input) has to be
                # on the registry here, not just cl-weave/cl-host-kit: FIND-
                # SYSTEM resolves "cl-cc-bootstrap" through the FIRST matching
                # tree it sees, and `--coverage-exclude` below names a path
                # under `${self}` -- so the pathname FIND-SYSTEM resolves and
                # the pathname the exclude flag names must be the same tree.
                # Without this, package.lisp resolves through the writable
                # `source` copy instead, the exclude silently stops matching,
                # and package.lisp's declarative-only forms (see below) drag
                # the percentage down by double digits.
                CL_SOURCE_REGISTRY = "${testSourceRegistry}:${self}//";
              }
              ''
                export HOME="$TMPDIR/home"
                mkdir -p "$HOME"
                cp -r ${self} source
                chmod -R u+w source
                cd source
                timeout ${toString coverageTimeoutSeconds} ${cl-weave.packages.${ctx.system}.default}/bin/cl-weave \
                  run cl-cc-bootstrap/test \
                  --coverage \
                  --coverage-output cl-cc-bootstrap.coverage \
                  --coverage-report-directory cl-cc-bootstrap-coverage-report/ \
                  --coverage-system cl-cc-bootstrap \
                  --coverage-exclude ${self}/src/package.lisp \
                  --coverage-exclude ${self}/src/symbols/package.lisp \
                  --coverage-exclude ${self}/src/backend-protocol/package.lisp \
                  --coverage-exclude ${self}/src/backend-protocol/state.lisp \
                  --coverage-min-expression 95 \
                  --coverage-min-branch 95
                mkdir -p "$out"
                cp -r cl-cc-bootstrap-coverage-report "$out/report"
                cp cl-cc-bootstrap.coverage "$out/"
              '';

          checks.feature-lint = cl.mkFeatureLintCheck {
            src = ./.;
            featureDefinitions = "nix/feature-dependencies.sexp";
            glossary = "docs/src/reference/glossary.org";
            glossaryHeadingPrefix = "* ";
            exportSurface = "t/export-surface.txt";
            mode = "strict";
            legacyInternalRefs = "t/legacy-internal-refs.sexp";
            forbiddenNames = [
              "phases"
              "misc"
              "utils"
              "helpers"
            ];
            numberedPrefixes = [
              "FR-"
              "W"
            ];
            packagePrefix = "cl-cc/bootstrap/";
            infraSuffix = "/infra";
          };

          checks.orphan-tests = cl.mkOrphanTestCheck {
            src = ./.;
            testRoots = [ "t" ];
            testSystems = [ "cl-cc-bootstrap/test" ];
          };
        };

      overrideOutputs = ctx: {
        checks.default = ctx.generated.checks.default.overrideAttrs (old: {
          checkPhase = writableFaslOutputTranslationsPrefix + old.checkPhase;
        });
      };
    };
}
