{ testers, docker-mcp, dockerTools, busybox, curl, docker, buildEnv, writeText, ... }:
let
  busyboxImage = dockerTools.buildImage {
    name = "busybox-test";
    tag = "latest";
    copyToRoot = buildEnv {
      name = "busybox-test-root";
      paths = [ busybox ];
      pathsToLink = [ "/bin" ];
    };
    extraCommands = ''
      mkdir -p www tmp data
      echo ok > www/index.html
    '';
    config.Cmd = [ "/bin/sh" ];
  };

  aliceLabelValue = "0123456789abcdef.12345.fedcba9876543210";

  aliceSessionConfig = writeText "alice-docker-mcp-config.json" (
    builtins.toJSON {
      schemaVersion = 1;
      role = "session";
      labelKey = "eca-jail.session";
      labelValue = aliceLabelValue;
      upstream = "/run/eca-docker-proxy/docker.sock";
      listen = "/home/alice/proxy/docker.sock";
      socketMode = "0600";
      allowHostNetwork = true;
    }
  );
in
testers.runNixOSTest {
  name = "docker-mcp-vm";

  nodes.machine =
    { ... }:
    {
      imports = [ ./nixos-module.nix ];
      virtualisation.docker.enable = true;
      virtualisation.memorySize = 2048;
      virtualisation.diskSize = 4096;
      services.eca-docker-proxy = {
        enable = true;
        package = docker-mcp;
        users = [ "alice" ];
      };
      users.users.alice = {
        isNormalUser = true;
      };
      environment.systemPackages = [
        docker
        curl
        busybox
      ];
    };

  testScript = ''
    machine.wait_for_unit("docker.service")
    machine.wait_for_unit("eca-docker-proxy.service")

    machine.succeed("docker load < ${busyboxImage}")

    alice_groups = machine.succeed("id -nG alice").split()
    assert "docker" not in alice_groups, "alice must not be a member of the docker group"
    assert "eca-docker" in alice_groups, "alice must be a member of the eca-docker group"

    machine.fail("su -l alice -c 'docker -H unix:///run/docker.sock version'")

    machine.succeed("install -d -m 0700 -o alice -g users /home/alice/proxy")
    machine.copy_from_host("${aliceSessionConfig}", "/home/alice/proxy/config.json")
    machine.succeed("chown alice:users /home/alice/proxy/config.json")
    machine.succeed(
        "su -l alice -c '"
        "nohup ${docker-mcp}/bin/docker-mcp proxy --config /home/alice/proxy/config.json "
        ">/home/alice/proxy/proxy.log 2>&1 & disown'"
    )
    machine.wait_for_file("/home/alice/proxy/docker.sock")

    def alice(cmd):
        return machine.succeed(
            "su -l alice -c 'export DOCKER_HOST=unix:///home/alice/proxy/docker.sock; " + cmd + "'"
        )

    def alice_fail(cmd):
        machine.fail(
            "su -l alice -c 'export DOCKER_HOST=unix:///home/alice/proxy/docker.sock; " + cmd + "'"
        )

    alice("docker run -d --name web -p 8080:80 busybox-test busybox httpd -f -p 80 -h /www")
    machine.wait_for_open_port(8080)
    machine.succeed("curl -sf http://127.0.0.1:8080/ >/dev/null")

    out = alice("docker exec web echo hi")
    assert out.strip() == "hi", out
    out = alice("echo hi | docker exec -i web cat")
    assert out.strip() == "hi", out

    alice("docker logs web")

    machine.succeed("echo marker123 > /tmp/cpfile.txt")
    alice("docker cp /tmp/cpfile.txt web:/tmp/x")
    out = alice("docker exec web cat /tmp/x")
    assert out.strip() == "marker123", out

    alice("docker network create testnet")
    alice("docker run -d --name web2 --network testnet --network-alias web2alias busybox-test busybox httpd -f -p 80 -h /www")
    out = alice("docker run --rm --network testnet busybox-test busybox wget -qO- -T 5 http://web2alias/")
    assert out.strip() == "ok", out

    alice("docker volume create vol1")
    alice('docker run --rm -v vol1:/data busybox-test busybox sh -c "echo stored > /data/f"')
    out = alice("docker run --rm -v vol1:/data busybox-test busybox cat /data/f")
    assert out.strip() == "stored", out

    alice("docker run -d --name hostnet --network host busybox-test busybox httpd -f -p 18080 -h /www")
    machine.wait_for_open_port(18080)
    machine.succeed("curl -sf http://127.0.0.1:18080/ >/dev/null")
    caps = alice('docker inspect --format "{{json .HostConfig.CapDrop}}" hostnet')
    for cap in ("NET_RAW", "NET_ADMIN", "NET_BIND_SERVICE"):
        assert cap in caps, caps

    for cmd in (
        "docker run --rm -v /home/alice:/h busybox-test true",
        "docker run --rm --privileged busybox-test true",
        "docker run --rm --cap-add NET_ADMIN busybox-test true",
        "docker run --rm --device /dev/kvm busybox-test true",
        "docker run --rm --pid host busybox-test true",
        "docker run --rm --security-opt seccomp=unconfined busybox-test true",
        "docker run --rm -p 0.0.0.0:9000:80 busybox-test true",
        "docker run --rm --network host -p 80:80 busybox-test true",
    ):
        alice_fail(cmd)

    machine.succeed("docker run -d --name unlabelled busybox-test busybox sleep 999")
    out = alice("docker ps -a")
    assert "unlabelled" not in out, out
    out = machine.succeed(
        "curl -s --unix-socket /run/eca-docker-proxy/docker.sock http://localhost/containers/json?all=1"
    )
    assert "unlabelled" not in out, out

    machine.succeed("su -l alice -c '${docker-mcp}/bin/docker-mcp cleanup --config /home/alice/proxy/config.json'")
    out = machine.succeed("docker ps -a --filter name=unlabelled --format '{{.Names}}'")
    assert "unlabelled" in out, out

    user_property = machine.succeed("systemctl show eca-docker-proxy --property=User").strip()
    assert user_property == "User=eca-docker-proxy", user_property

    socket_mode = machine.succeed("stat -c '%a %G' /run/eca-docker-proxy/docker.sock").strip()
    assert socket_mode == "660 eca-docker", socket_mode
  '';
}
