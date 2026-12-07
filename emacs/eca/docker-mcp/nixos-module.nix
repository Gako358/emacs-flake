{ config, lib, pkgs, ... }:
let
  cfg = config.services.eca-docker-proxy;
in
{
  options.services.eca-docker-proxy = {
    enable = lib.mkEnableOption "the eca-docker-proxy system Docker filtering proxy";
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./default.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./default.nix { }";
      description = "The docker-mcp package providing the eca-docker-proxy CLI.";
    };
    users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Users granted membership in the eca-docker group, allowing access to the proxy socket.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.virtualisation.docker.enable;
        message = "services.eca-docker-proxy requires virtualisation.docker.enable";
      }
    ];

    users.groups.eca-docker.members = cfg.users;
    users.users.eca-docker-proxy = {
      isSystemUser = true;
      group = "eca-docker";
    };

    environment.etc."eca-docker-proxy/config.json".text = builtins.toJSON {
      schemaVersion = 1;
      role = "system";
      labelKey = "eca-jail.managed";
      labelValue = "1";
      upstream = "/run/docker.sock";
      listen = "/run/eca-docker-proxy/docker.sock";
      socketMode = "0660";
      allowHostNetwork = true;
    };

    systemd.services.eca-docker-proxy = {
      wantedBy = [ "multi-user.target" ];
      after = [ "docker.service" "docker.socket" ];
      wants = [ "docker.socket" ];
      serviceConfig = {
        ExecStart = "${lib.getExe cfg.package} proxy --config /etc/eca-docker-proxy/config.json";
        User = "eca-docker-proxy";
        Group = "eca-docker";
        SupplementaryGroups = [ "docker" ];
        RuntimeDirectory = "eca-docker-proxy";
        RuntimeDirectoryMode = "0750";
        UMask = "0007";
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        Restart = "on-failure";
      };
    };
  };
}
