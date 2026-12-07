{
  description = "Standalone packages and Hjem configuration for util-scripts";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    restish-src = { url = "github:rest-sh/restish/v2.3.0"; flake = false; };
    toolhive-src = { url = "github:stacklok/toolhive/v0.51.4"; flake = false; };
    remoteit-ssh-src = { url = "github:conor-f/remoteit-ssh"; flake = false; };
    atuin-src = { url = "github:atuinsh/atuin/4ca8b77c8a526b8c294eb864a2b74c95c685c983"; flake = false; };
    vscode-nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    hjem.url = "github:feel-co/hjem/e5e30b4320a8cbcd6cdfc65f044763669a8f0363";
  };

  outputs = { self, nixpkgs, vscode-nixpkgs, hjem, restish-src, toolhive-src, remoteit-ssh-src, atuin-src }:
    let
      systems = [ "aarch64-darwin" "aarch64-linux" "x86_64-linux" ];
      importPkgs = system: import nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: nixpkgs.lib.getName pkg == "vscode";
      };
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f (importPkgs system));
      defaultUser = "hwangsehyun";
      defaultHomes = {
        aarch64-darwin = "/Users/${defaultUser}";
        x86_64-darwin = "/Users/${defaultUser}";
        aarch64-linux = "/home/${defaultUser}";
        x86_64-linux = "/home/${defaultUser}";
      };

      mkOutputs = system: pkgs:
        let
          lib = pkgs.lib;
          hjemLib = hjem.hjem-lib.${system};
          hjemCli = hjem.packages.${system}.hjem;
          runtimePackages = with pkgs; [
            bash coreutils findutils git hostname rsync gnumake python3
          ];
          runtimePath = lib.makeBinPath runtimePackages;

          goPkgs = import vscode-nixpkgs {
            inherit system;
            config.allowUnfree = false;
          };

          atuinTargetPkgs = if pkgs.stdenv.hostPlatform.isDarwin
            then goPkgs.pkgsCross.aarch64-multiplatform
            else goPkgs;

          atuinServer = atuinTargetPkgs.rustPlatform.buildRustPackage {
            pname = "atuin-server-pg13";
            version = "18.24.0";
            src = atuin-src;
            cargoLock.lockFile = "${atuin-src}/Cargo.lock";
            cargoBuildFlags = [ "--package" "atuin-server" "--bin" "atuin-server" ];
            nativeBuildInputs = [ atuinTargetPkgs.pkg-config ];
            buildInputs = [ atuinTargetPkgs.openssl ];
            preBuild = lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
              export NIX_LDFLAGS_arm64_apple_darwin="''${NIX_LDFLAGS_arm64_apple_darwin:-} -L${lib.getLib goPkgs.libiconv}/lib"
            '';
            postPatch = ''
              # The final migration drops this unused counter; keep its table until then
              # for the intervening ALTER TABLE, but omit the incompatible triggers.
              migrations=crates/atuin-server/src/db/postgres/migrations
              sed -i '/^create or replace function user_history_count()/,$d' \
                "$migrations/20220419082412_add_count_trigger.sql"
              for migration in 20220421073605_fix_count_trigger_delete 20230515221038_trigger-delete-only; do
                printf 'SELECT 1;\n' > "$migrations/$migration.sql"
              done
              substituteInPlace crates/atuin-server/src/db/postgres/mod.rs \
                --replace-fail 'const MIN_PG_VERSION: u32 = 14;' 'const MIN_PG_VERSION: u32 = 13;' \
                --replace-fail 'db::migrate!(&pool, "src/db/postgres/migrations")' \
                  'db::migrate!(&pool, "src/db/postgres/migrations", std::env::var("ATUIN_DISABLE_PG_MIGRATION_LOCK").as_deref() != Ok("true"))'
              substituteInPlace crates/atuin-common/src/db/mod.rs \
                --replace-fail '($pool:expr, $dir:literal) => {{' \
                  '($pool:expr, $dir:literal) => { $crate::db::migrate!($pool, $dir, true) };
                   ($pool:expr, $dir:literal, $locking:expr) => {{' \
                --replace-fail '::sqlx::migrate!($dir).run(pool).await?;' \
                  '::sqlx::migrate!($dir).set_locking($locking).run(pool).await?;'
            '';
            doCheck = false; # Upstream integration tests require external database services.
            doInstallCheck = atuinTargetPkgs.stdenv.buildPlatform.canExecute atuinTargetPkgs.stdenv.hostPlatform;
            installCheckPhase = ''
              "$out/bin/atuin-server" --version
              "$out/bin/atuin-server" start --help >/dev/null
            '';
          };

          atuinServerImage = goPkgs.dockerTools.buildLayeredImage {
            name = "atuin-server-pg13";
            tag = "4ca8b77";
            architecture = if atuinTargetPkgs.stdenv.hostPlatform.isAarch64 then "arm64" else "amd64";
            contents = [ goPkgs.dockerTools.fakeNss ];
            extraCommands = ''
              mkdir -p config
            '';
            fakeRootCommands = ''
              chown 65534:65534 config
            '';
            config = {
              User = "65534:65534";
              Entrypoint = [ "${lib.getExe' atuinServer "atuin-server"}" ];
              Cmd = [ "start" ];
              Env = [
                "ATUIN_CONFIG_DIR=/config"
                "ATUIN_HOST=0.0.0.0"
                "ATUIN_PORT=8888"
                "RUST_LOG=atuin_server=info"
                "SSL_CERT_FILE=${goPkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              ];
              ExposedPorts."8888/tcp" = {};
            };
          };

          npmGlobalManifest = builtins.fromJSON (builtins.readFile ./npm-global/package.json);
          npmGlobalLock = builtins.fromJSON (builtins.readFile ./npm-global/package-lock.json);
          npmGlobalCommands = lib.concatMap (name:
            let bin = npmGlobalLock.packages."node_modules/${name}".bin or {};
            in if builtins.isString bin then [ (lib.last (lib.splitString "/" name)) ]
            else builtins.attrNames bin
          ) (builtins.attrNames npmGlobalManifest.dependencies);
          npmGlobal = goPkgs.buildNpmPackage {
            pname = "npm-global";
            version = npmGlobalManifest.version;
            src = ./npm-global;
            npmDepsHash = "sha256-ALdUMqPOruQNQ4jwLSPCEazW1UFfVSo1oi/L1ei+ALc=";
            npmDepsFetcherVersion = 2;
            nodejs = goPkgs.nodejs_24;
            dontNpmBuild = true;
            dontNpmPrune = true;
            nativeBuildInputs = [ goPkgs.makeWrapper ];
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/lib" "$out/bin"
              cp -r node_modules package.json package-lock.json "$out/lib/"
              for file in "$out"/lib/node_modules/.bin/*; do
                makeWrapper "$file" "$out/bin/$(basename "$file")" \
                  --prefix PATH : ${lib.makeBinPath [ goPkgs.nodejs_24 ]}
              done
              runHook postInstall
            '';
          };

          restish230 = goPkgs.buildGoModule {
            pname = "restish";
            version = "2.3.0";
            src = restish-src;
            vendorHash = "sha256-Y0GwgrkD09WAlmyI6Oe3Kw6L62E7QRTCIThZGXbbn74=";
            subPackages = [ "cmd/restish" ];
            ldflags = [
              "-s"
              "-w"
              "-X github.com/rest-sh/restish/v2/internal/cli.Version=2.3.0"
            ];
            meta = {
              description = "CLI for interacting with REST APIs";
              homepage = "https://rest.sh/";
              license = lib.licenses.mit;
              mainProgram = "restish";
            };
          };

          toolhivePatched = goPkgs.buildGo127Module {
            pname = "thv-patched";
            version = "0.51.4";
            src = toolhive-src;
            patches = [ ./patches/toolhive-explicit-oauth.patch ];
            vendorHash = "sha256-EsjBo+vhCmHTKuboe4ATSBAqgOI1vFLoI6W8DI+OHZI=";
            subPackages = [ "cmd/thv" ];
            ldflags = [
              "-s"
              "-w"
              "-X github.com/stacklok/toolhive/pkg/versions.Version=v0.51.4-patched"
              "-X github.com/stacklok/toolhive/pkg/versions.Commit=${toolhive-src.rev}"
              "-X github.com/stacklok/toolhive/pkg/versions.BuildType=development"
            ];
            postInstall = ''
              mv "$out/bin/thv" "$out/bin/thv-patched-unwrapped"
              makeWrapper "$out/bin/thv-patched-unwrapped" "$out/bin/thv-patched" \
                --set-default TOOLHIVE_SKIP_DESKTOP_CHECK 1
            '';
            nativeBuildInputs = [ pkgs.makeWrapper ];
            meta = {
              description = "ToolHive CLI patched to prefer explicit OAuth configuration";
              homepage = "https://github.com/stacklok/toolhive";
              license = lib.licenses.asl20;
              mainProgram = "thv-patched";
            };
          };

          mkScript = name: source: pkgs.stdenvNoCC.mkDerivation {
            pname = name;
            version = "1.0.0";
            src = source;
            dontUnpack = true;
            installPhase = ''
              runHook preInstall
              install -Dm755 "$src" "$out/bin/${name}"
              patchShebangs "$out/bin/${name}"
              wrapProgram "$out/bin/${name}" --prefix PATH : ${runtimePath}
              runHook postInstall
            '';
            nativeBuildInputs = [ pkgs.makeWrapper ];
          };

          backupGitWip = mkScript "backup-git-wip.sh" ./backup-workflow/backup-git-wip.sh;

          backupWorkflow = pkgs.stdenvNoCC.mkDerivation {
            pname = "backup-workflow";
            version = "1.0.0";
            dontUnpack = true;
            installPhase = ''
              install -Dm755 ${./backup-workflow/backup-workflow.sh} "$out/bin/backup-workflow.sh"
              install -Dm644 ${./backup-workflow/backup.mk} "$out/share/util-scripts/backup.mk"
              substituteInPlace "$out/bin/backup-workflow.sh" \
                --replace-fail 'wip=$script_dir/backup-git-wip.sh' 'wip=${backupGitWip}/bin/backup-git-wip.sh' \
                --replace-fail 'inventory_makefile=$script_dir/backup.mk' "inventory_makefile=$out/share/util-scripts/backup.mk"
              patchShebangs "$out/bin/backup-workflow.sh"
              wrapProgram "$out/bin/backup-workflow.sh" --prefix PATH : ${runtimePath}
            '';
            nativeBuildInputs = [ pkgs.makeWrapper ];
          };

          requestsHttpSignature010 = pkgs.python3Packages.buildPythonPackage rec {
            pname = "requests-http-signature";
            version = "0.1.0";
            format = "setuptools";
            src = pkgs.fetchPypi {
              inherit pname version;
              hash = "sha256-DjnZKEaebxQR47/8p0ooCsk3XU+lvwNVKXTwuk/0w3o=";
            };
            propagatedBuildInputs = [ pkgs.python3Packages.requests ];
            pythonImportsCheck = [ "requests_http_signature" ];
          };

          remoteitSsh = pkgs.python3Packages.buildPythonApplication {
            pname = "remoteit-ssh";
            version = "0.3.1";
            format = "setuptools";
            src = remoteit-ssh-src;
            propagatedBuildInputs = [
              pkgs.python3Packages.requests
              requestsHttpSignature010
            ];
            preBuild = ''
              export HOME="$TMPDIR"
            '';
            postInstall = ''
              mv "$out/bin/_remoteit-ssh" "$out/bin/remoteit-ssh"
            '';
            pythonImportsCheck = [ "remoteit_ssh.client" ];
          };

          resilio = pkgs.stdenvNoCC.mkDerivation {
            pname = "resilio-restish";
            version = "1.1.0";
            dontUnpack = true;
            installPhase = ''
              install -Dm755 ${./resilio/resilio-lifecycle} "$out/libexec/resilio-lifecycle"
              install -Dm755 ${./resilio/resilio.10m.py} "$out/share/swiftbar/resilio.10m.py"
              install -Dm755 ${./resilio/resilio-restish-auth.py} "$out/libexec/resilio-restish-auth"
              install -Dm755 ${./resilio/resilio-restish-response.py} "$out/libexec/resilio-restish-response"
              substituteInPlace "$out/libexec/resilio-restish-response" \
                --replace-fail '#!/usr/bin/env python3' '#!${pkgs.python3}/bin/python3'
              install -Dm644 ${./resilio/openapi.yaml} "$out/share/resilio/openapi.yaml"
              ${pkgs.python3}/bin/python3 - ${./resilio/restish.json} "$out/share/resilio/restish.json" \
                "$out/share/resilio/openapi.yaml" "$out/libexec/resilio-restish-auth" <<'PY'
              import json, sys
              source, target, schema, helper = sys.argv[1:]
              with open(source, encoding="utf-8") as stream:
                  config = json.load(stream)
              api = config["apis"]["resilio"]
              api["spec_files"] = [schema]
              api["profiles"]["default"]["auth"]["params"]["commandline"] = helper
              with open(target, "w", encoding="utf-8") as stream:
                  json.dump(config, stream, indent=2)
                  stream.write("\n")
              PY
              install -Dm755 ${./resilio/resilio-restish} "$out/bin/resilio-restish"
              chmod 755 "$out/bin/resilio-restish" "$out/libexec/resilio-restish-auth" "$out/libexec/resilio-restish-response"
              substituteInPlace "$out/share/swiftbar/resilio.10m.py" \
                --replace-fail '#!/usr/bin/env python3' '#!${pkgs.python3}/bin/python3' \
                --replace-fail 'CLIENT = pathlib.Path.home() / ".local/bin/resilio-restish"' "CLIENT = pathlib.Path(\"$out/bin/resilio-restish\")"
              patchShebangs "$out/bin/resilio-restish" "$out/libexec/resilio-restish-auth" "$out/libexec/resilio-restish-response"
              wrapProgram "$out/bin/resilio-restish" \
                --prefix PATH : ${lib.makeBinPath [ pkgs.bash pkgs.coreutils pkgs.jq ]} \
                --set-default RESTISH_BIN '${restish230}/bin/restish' \
                --set-default RESILIO_RESTISH_AUTH_HELPER "$out/libexec/resilio-restish-auth" \
                --set-default RESILIO_RESTISH_RESPONSE_CHECKER "$out/libexec/resilio-restish-response" \
                --set-default RESILIO_RESTISH_LIFECYCLE "$out/libexec/resilio-lifecycle"
              wrapProgram "$out/libexec/resilio-restish-auth" --prefix PATH : ${lib.makeBinPath [ pkgs.lsof ]}
            '';
            nativeBuildInputs = [ pkgs.makeWrapper ];
          };

          vscodePkgs = import vscode-nixpkgs {
            inherit system;
            config.allowUnfreePredicate = pkg: lib.getName pkg == "vscode";
          };
          vscodeVersion = vscodePkgs.vscode.version;
          vscodeCommit = vscodePkgs.vscode.rev;
          vscodeSource = builtins.fetchTree {
            type = "github";
            owner = "microsoft";
            repo = "vscode";
            rev = vscodeCommit;
          };
          vscodeAppRoot = if pkgs.stdenv.hostPlatform.isDarwin
            then "${vscodePkgs.vscode}/Applications/Visual Studio Code.app/Contents/Resources/app"
            else "${vscodePkgs.vscode}/lib/vscode/resources/app";

          vscodeCli = vscodePkgs.rustPlatform.buildRustPackage {
            pname = "vscode-cli";
            version = vscodeVersion;
            src = vscodeSource;
            cargoRoot = "cli";
            buildAndTestSubdir = "cli";
            cargoLock = {
              lockFile = "${vscodeSource.outPath}/cli/Cargo.lock";
              allowBuiltinFetchGit = true;
            };
            nativeBuildInputs = [ pkgs.jq pkgs.pkg-config ];
            buildInputs = [ pkgs.openssl pkgs.zlib ];
            VSCODE_CLI_PRODUCT_JSON = "${vscodeAppRoot}/product.json";
            preBuild = ''
              test "$(jq -r .version "${vscodeAppRoot}/package.json")" = "$version"
              test "$(jq -r .commit "${vscodeAppRoot}/product.json")" = "${vscodeCommit}"
              test "$(jq -r .version package.json)" = "$version"
            '';
            nativeCheckInputs = [ pkgs.jq ];
            doCheck = false;
            installPhase = ''
              runHook preInstall
              install -Dm755 target/${pkgs.stdenv.hostPlatform.rust.rustcTarget}/release/code "$out/bin/code"
              runHook postInstall
            '';
            postInstall = ''
              cliVersion=$("$out/bin/code" --version)
              printf '%s\n' "$cliVersion"
              printf '%s\n' "$cliVersion" | grep -F "$version"
              printf '%s\n' "$cliVersion" | grep -F "${vscodeCommit}"
              "$out/bin/code" tunnel --help >/dev/null
            '';
            meta = {
              description = "Standalone Visual Studio Code CLI built with Microsoft's product metadata";
              homepage = "https://code.visualstudio.com/";
              license = lib.licenses.mit;
              mainProgram = "code";
              platforms = systems;
            };
          };

          committingWithCommitlintSkillMd = pkgs.fetchurl {
            url = "https://raw.githubusercontent.com/conventional-changelog/commitlint/ef4eabc80d13b323d77ab29b686cf43606b04d0e/skills/committing-with-commitlint/SKILL.md";
            hash = "sha256-5/BHwXggGmGDMgY0umU3Ea+ivIZxcZIxvzl6IGdqEYo=";
          };

          committingWithCommitlint = pkgs.runCommand "committing-with-commitlint" {} ''
            mkdir -p "$out/committing-with-commitlint"
            cp ${committingWithCommitlintSkillMd} "$out/committing-with-commitlint/SKILL.md"
          '';

          committingWithCommitlintOCI = let
            image = pkgs.dockerTools.buildImage {
              name = "committing-with-commitlint";
              tag = "latest";
              created = "1970-01-01T00:00:00Z";
              copyToRoot = pkgs.runCommand "skill-files" {} ''
                mkdir -p $out
                cp ${committingWithCommitlintSkillMd} $out/SKILL.md
              '';
              config.Labels = {
                "dev.toolhive.skills.name" = "committing-with-commitlint";
                "dev.toolhive.skills.description" = "Use when writing a git commit message in a repository that uses commitlint — read the enforced convention first, write a compliant message, and self-correct from hook rejections instead of bypassing them";
                "dev.toolhive.skills.version" = "";
                "dev.toolhive.skills.files" = builtins.toJSON [ "SKILL.md" ];
                "dev.toolhive.skills.allowedTools" = "null";
                "dev.toolhive.skills.license" = "";
              };
            };
          in pkgs.runCommand "committing-with-commitlint-oci" {
            nativeBuildInputs = [ pkgs.skopeo pkgs.jq ];
          } ''
            skopeo --insecure-policy copy docker-archive:${image} oci:$out:committing-with-commitlint
            jq '.manifests[0].annotations["dev.stacklok.toolhive.local-build"] = "true"' \
              $out/index.json > index.tmp && mv index.tmp $out/index.json
          '';

          starshipConfig = pkgs.runCommand "starship.toml" {
            nativeBuildInputs = [ pkgs.starship (pkgs.python3.withPackages (p: [ p.toml ])) ];
          } ''
            starship preset no-nerd-font -o no-nerd-font.toml
            starship preset no-runtime-versions -o no-runtime-versions.toml
            python ${./shell/merge-starship.py} no-nerd-font.toml no-runtime-versions.toml ${./shell/starship.toml} "$out"
          '';

          atuinConfig = (pkgs.formats.toml {}).generate "atuin.toml" (lib.recursiveUpdate
            (builtins.fromTOML (builtins.readFile ./shell/atuin.toml))
            ({ daemon.autostart = pkgs.stdenv.hostPlatform.isLinux; }
              // lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
                sync_address = "http://atuin.orb.local:8888";
              }));

          gitConfig = pkgs.writeText "util-scripts-git-config" (
            builtins.replaceStrings [ "%s" ] [ (lib.getExe pkgs.gh) ]
              (builtins.readFile ./shell/gitconfig)
          );

          amphetamineHelper = lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
            app = pkgs.stdenv.mkDerivation {
              pname = "amphetamine-helper";
              version = "1.0.0";
              dontUnpack = true;
              buildPhase = ''
                runHook preBuild
                $CC -fobjc-arc -framework AppKit -framework Foundation ${./amphetamine-helper/main.m} -o AmphetamineHelper
                runHook postBuild
              '';
              installPhase = ''
                app="$out/Applications/Amphetamine Helper.app/Contents"
                install -Dm755 AmphetamineHelper "$app/MacOS/AmphetamineHelper"
                install -m644 ${./amphetamine-helper/Info.plist} "$app/Info.plist"
              '';
              meta.platforms = lib.platforms.darwin;
            };
          };

          statusPlugin = pkgs.runCommand "status.1m.py" {
            nativeBuildInputs = [ pkgs.makeWrapper ];
          } ''
            makeWrapper ${pkgs.python3}/bin/python3 "$out" \
              --add-flags ${./swiftbar/status.1m.py} \
              --set-default AWS_BIN '${pkgs.awscli2}/bin/aws' \
              --set-default RESILIO_CLIENT '${resilio}/bin/resilio-restish'
          '';

          homeSources = lib.genAttrs (map (name: ".local/bin/${name}") npmGlobalCommands) (path: {
            source = "${npmGlobal}/bin/${builtins.baseNameOf path}";
            permissions = "0755";
          }) // {
            ".bash_profile" = { source = ./shell/bash_profile.sh; permissions = "0644"; };
            ".config/fish/conf.d/util-scripts.fish" = { source = ./shell/config.fish; permissions = "0644"; };
            ".config/git/ignore" = { source = ./shell/gitignore; permissions = "0644"; };
            ".config/git/config" = { source = gitConfig; permissions = "0644"; };
            ".config/atuin/config.toml" = { source = atuinConfig; permissions = "0644"; };
            ".config/starship.toml" = { source = starshipConfig; permissions = "0644"; };
            ".local/bin/code" = { source = "${vscodeCli}/bin/code"; permissions = "0755"; };
            ".local/bin/remoteit-ssh" = { source = "${remoteitSsh}/bin/remoteit-ssh"; permissions = "0755"; };
            ".local/bin/restish" = { source = "${restish230}/bin/restish"; permissions = "0755"; };
            ".local/bin/thv-patched" = { source = "${toolhivePatched}/bin/thv-patched"; permissions = "0755"; };
            ".local/bin/backup-workflow.sh" = { source = "${backupWorkflow}/bin/backup-workflow.sh"; permissions = "0755"; };
            ".local/bin/backup-git-wip.sh" = { source = "${backupGitWip}/bin/backup-git-wip.sh"; permissions = "0755"; };
            ".config/restish/restish.json" = { source = "${resilio}/share/resilio/restish.json"; permissions = "0600"; };
            ".local/bin/resilio-restish" = { source = "${resilio}/bin/resilio-restish"; permissions = "0755"; };
            ".local/libexec/resilio-restish-auth" = { source = "${resilio}/libexec/resilio-restish-auth"; permissions = "0755"; };
            ".claude/skills/committing-with-commitlint/SKILL.md" = { source = "${committingWithCommitlint}/committing-with-commitlint/SKILL.md"; permissions = "0644"; };
            ".copilot/instructions/byok-subagents.instructions.md" = { source = ./copilot/byok-subagents.instructions.md; permissions = "0600"; };
            ".copilot/hooks/byok-subagent-policy.json" = { source = ./copilot/byok-subagent-policy.json; permissions = "0600"; };
            ".copilot/hooks/atuin.json" = { source = ./copilot/atuin.json; permissions = "0600"; };
            ".copilot/hooks/atuin-wrapper.sh" = { source = ./copilot/atuin-wrapper.sh; permissions = "0700"; };
            ".copilot/local-plugins/byok-subagent-policy/plugin.json" = { source = ./copilot/local-plugins/byok-subagent-policy/plugin.json; permissions = "0600"; };
            ".copilot/local-plugins/byok-subagent-policy/com.github.copilot/hooks/hooks.json" = { source = ./copilot/local-plugins/byok-subagent-policy/com.github.copilot/hooks/hooks.json; permissions = "0600"; };
            ".copilot/local-plugins/byok-subagent-policy/scripts/byok-subagent-policy.sh" = { source = ./copilot/local-plugins/byok-subagent-policy/scripts/byok-subagent-policy.sh; permissions = "0700"; };
            ".copilot/hooks/byok-subagent-policy.sh" = { source = ./copilot/local-plugins/byok-subagent-policy/scripts/byok-subagent-policy.sh; permissions = "0700"; };
          } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
            "SwiftBar/status.1m.py" = { source = statusPlugin; permissions = "0755"; };
            "Applications/Amphetamine Helper.app/Contents/MacOS/AmphetamineHelper" = { source = "${amphetamineHelper.app}/Applications/Amphetamine Helper.app/Contents/MacOS/AmphetamineHelper"; permissions = "0755"; };
            "Applications/Amphetamine Helper.app/Contents/Info.plist" = { source = "${amphetamineHelper.app}/Applications/Amphetamine Helper.app/Contents/Info.plist"; permissions = "0644"; };
            ".copilot/hooks/amphetamine-helper.json" = { source = ./amphetamine-helper/hook.json; permissions = "0600"; };
            ".copilot/hooks/amphetamine-helper.sh" = { source = ./amphetamine-helper/launch.sh; permissions = "0700"; };
          };

          mkHjemConfiguration = { homeDirectory ? defaultHomes.${system} }:
            let
              evaluated = lib.evalModules {
                specialArgs = { inherit pkgs; hjem-lib = hjemLib; };
                modules = [
                  (hjem + "/modules/common/user.nix")
                  {
                    user = defaultUser;
                    directory = homeDirectory;
                    clobberFiles = false;
                    files = lib.mapAttrs (_: file: file // { type = "copy"; }) homeSources;
                  }
                ];
              };
              config = evaluated.config;
              files = config.files // config.xdg.cache.files // config.xdg.config.files
                // config.xdg.data.files // config.xdg.state.files;
            in {
              manifest = {
                version = 3;
                files = map hjemLib.fileToJson (lib.attrValues (lib.filterAttrs (_: file: file.enable) files));
              };
            };

          hjemConfiguration = mkHjemConfiguration {};
          manifest = pkgs.writeTextFile {
            name = "util-scripts-hjem-manifest.json";
            text = builtins.toJSON hjemConfiguration.manifest;
            checkPhase = ''
              ${lib.getExe hjemCli} manifest validate --manifest "$target"
            '';
          };

          hjemConfig = pkgs.writeText "util-scripts-hjem.nix" ''
            { manifest = builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.readFile "${manifest}")); }
          '';

        in {
          packages = {
            npm-global = npmGlobal;
            backup-git-wip = backupGitWip;
            backup-workflow = backupWorkflow;
            remoteit-ssh = remoteitSsh;
            resilio = resilio;
            starship-config = starshipConfig;
            vscode-cli = vscodeCli;
            restish = restish230;
            thv-patched = toolhivePatched;
            committing-with-commitlint = committingWithCommitlint;
            committing-with-commitlint-oci = committingWithCommitlintOCI;
            hjem = hjemCli;
            hjem-config = hjemConfig;
            hjem-manifest = manifest;
          } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
            amphetamine-helper = amphetamineHelper.app;
          } // lib.optionalAttrs (pkgs.stdenv.hostPlatform.isLinux || pkgs.stdenv.hostPlatform.isDarwin) {
            atuin-server-pg13 = atuinServer;
            atuin-server-pg13-image = atuinServerImage;
          } // {
            inherit (pkgs) awscli2;
          };
          inherit mkHjemConfiguration hjemConfiguration;
        };
    in {
      packages = forAllSystems (pkgs: (mkOutputs pkgs.system pkgs).packages);
      lib.mkHjemConfiguration = system: (mkOutputs system (importPkgs system)).mkHjemConfiguration;
      hjemConfigurations.${defaultUser} = forAllSystems (pkgs: (mkOutputs pkgs.system pkgs).hjemConfiguration);
    };
}
