# took inspiration from nixos/tests/nixos-rebuild-target-host.nix
{
  self,
  comin,

  testers,
  pkgs,
  lib,

  hello,
  git,
  writeText,
}:
let
  inherit (import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs) snakeOilPrivateKey snakeOilPublicKey;
in
testers.runNixOSTest {
  name = "comin-e2e";
  nodes = {
    remote = {
      environment.systemPackages = [ git ];
      services.gitDaemon = {
        enable = true;
        basePath = "/root";
        exportAll = true;
      };
      services.openssh.enable = true;
      users.users.root.openssh.authorizedKeys.keys = [ snakeOilPublicKey ];
    };
    target =
      { nodes, ... }:
      let
        targetConfig = {
          # TODO: try without
          # system.includeBuildDependencies = true;
          system.extraDependencies = [ hello ];

          services.openssh.enable = true;

          services.comin = {
            enable = true;
            package = comin;
            repositoryType = "nix";
            systemAttr = "config.system.build"; # minus the toplevel, appended by internal/executor/utils.go:showDerivationWithNix
            remotes = lib.singleton {
              name = "main";
              url = "git://remote:${toString nodes.remote.services.gitDaemon.port}/target-config";
            };
          };
        };
      in
      {
        imports = [ self.nixosModules.comin ];
        config = lib.mkMerge [
          targetConfig
          {
            system.switch.enable = true;
            system.build = { inherit targetConfig; };
            environment.systemPackages = [ hello ];
          }
        ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      sshConfig = builtins.toFile "ssh.conf" ''
        UserKnownHostsFile=/dev/null
        StrictHostKeyChecking=no
      '';

      targetConfigJSON = writeText "target-configuration.json" (
        builtins.toJSON nodes.target.system.build.targetConfig
      );

      defaultNix =
        builtins.toFile "default.nix"
          # nix
          ''
            import "${pkgs.path}/lib/eval-config.nix" {
              system = "${pkgs.system}";
              modules = [
                (
                  { modulesPath, lib, ... }:
                  {
                    imports = [
                      (lib.importJSON ./target-configuration.json)
                      (lib.importJSON ./target-network.json)
                      (modulesPath + "/virtualisation/qemu-vm.nix")
                      (modulesPath + "/testing/test-instrumentation.nix")
                      (modulesPath + "/../tests/common/user-account.nix")
                      ./hardware-configuration.nix
                    ];
                  }
                )
              ];
            }
          '';

      targetNetworkJSON = writeText "target-network.json" (
        builtins.toJSON nodes.target.system.build.networkConfig
      );
    in
    # python
    ''
      start_all()
      target.wait_for_unit("comin.service")
      # remote doesn't exist yet, also indirectly test that suspending and resuming works
      target.succeed("comin suspend")
      target.wait_until_succeeds("ping -c1 remote")
      target.succeed("install -Dm 600 ${snakeOilPrivateKey} ~root/.ssh/id_ecdsa")
      target.succeed("install ${sshConfig} ~root/.ssh/config")

      target.succeed("hello")

      # setup the remote
      target.succeed("nixos-generate-config")

      remote.succeed("mkdir -p /root/target-config; pushd ~root/target-config; git init; popd")
      remote.copy_from_host("${defaultNix}", "/root/target-config/default.nix")
      remote.copy_from_host("${targetNetworkJSON}", "/root/target-config/target-network.json")
      remote.copy_from_host("${targetConfigJSON}", "/root/target-config/target-configuration.json")
      remote.wait_for_open_port(22)
      target.succeed("scp /etc/nixos/hardware-configuration.nix root@remote:/root/target-config/hardware-configuration.nix")
      remote.succeed("git config --global user.name remote")
      remote.succeed("git config --global user.email root@localhost")
      remote.succeed("pushd /root/target-config; git add .; git commit -m initial; popd")

      # now we can resume since we've committed something
      target.succeed("comin resume")

      # when target rebuilt itself it should not have hello available anymore
      target.wait_until_fails("hello")
      # target should still be able to access remote
      target.succeed("ping -c1 remote")
    '';

  meta = { inherit (comin.meta) maintainers; };
}
