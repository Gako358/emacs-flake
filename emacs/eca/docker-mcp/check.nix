{ docker-mcp, python3, runCommand, writeTextFile, ... }:
let
  supportSource = writeTextFile {
    name = "docker-mcp-test-support";
    destination = "/support.py";
    text = ''
      import json
      import os
      import re
      import shutil
      import socket
      import subprocess
      import tempfile
      import threading
      import time
      import urllib.parse


      def unique_id():
          return os.urandom(32).hex()


      def read_line(f):
          line = f.readline()
          if not line:
              raise ConnectionError("peer closed")
          return line


      def parse_request_line(f):
          line = read_line(f).decode("latin-1").rstrip("\r\n")
          method, raw_target, _version = line.split(" ", 2)
          return method, raw_target


      def parse_headers(f):
          headers = {}
          while True:
              line = read_line(f)
              if line in (b"\r\n", b"\n"):
                  break
              name, _, value = line.decode("latin-1").partition(":")
              headers[name.strip().lower()] = value.strip()
          return headers


      def read_body(f, headers, on_chunk=None):
          transfer = headers.get("transfer-encoding", "").lower()
          if "chunked" in transfer:
              parts = []
              while True:
                  size_line = read_line(f).strip()
                  size = int(size_line.split(b";")[0], 16)
                  if size == 0:
                      while True:
                          trailer = read_line(f)
                          if trailer in (b"\r\n", b"\n"):
                              break
                      break
                  chunk = f.read(size)
                  f.read(2)
                  parts.append(chunk)
                  if on_chunk is not None:
                      on_chunk(chunk)
              return b"".join(parts)
          length = int(headers.get("content-length", "0") or "0")
          if length == 0:
              return b""
          if on_chunk is None:
              return f.read(length)
          remaining = length
          parts = []
          while remaining > 0:
              chunk = f.read(min(remaining, 65536))
              if not chunk:
                  raise ConnectionError("short body")
              parts.append(chunk)
              remaining -= len(chunk)
              on_chunk(chunk)
          return b"".join(parts)


      def write_response(conn, status, reason, headers, body=b""):
          out_headers = dict(headers)
          if body or "content-length" not in {k.lower() for k in out_headers}:
              out_headers.setdefault("Content-Length", str(len(body)))
          lines = [f"HTTP/1.1 {status} {reason}\r\n".encode()]
          for key, value in out_headers.items():
              lines.append(f"{key}: {value}\r\n".encode())
          lines.append(b"\r\n")
          conn.sendall(b"".join(lines))
          if body:
              conn.sendall(body)


      def json_response(conn, status, reason, obj):
          write_response(conn, status, reason, {"Content-Type": "application/json"}, json.dumps(obj).encode())


      def write_chunked_response(conn, status, reason, headers, body, chunk_size=16):
          out_headers = dict(headers)
          out_headers["Transfer-Encoding"] = "chunked"
          lines = [f"HTTP/1.1 {status} {reason}\r\n".encode()]
          for key, value in out_headers.items():
              lines.append(f"{key}: {value}\r\n".encode())
          lines.append(b"\r\n")
          conn.sendall(b"".join(lines))
          for offset in range(0, len(body), chunk_size):
              piece = body[offset:offset + chunk_size]
              conn.sendall(f"{len(piece):x}\r\n".encode() + piece + b"\r\n")
          conn.sendall(b"0\r\n\r\n")


      def extract_label_values(parsed_filters):
          if not isinstance(parsed_filters, dict):
              return []
          raw = parsed_filters.get("label")
          if raw is None:
              return []
          if isinstance(raw, list):
              return list(raw)
          if isinstance(raw, dict):
              return [key for key, enabled in raw.items() if enabled]
          return []


      def label_matches(labels, required):
          for item in required:
              key, _, value = item.partition("=")
              if labels.get(key) != value:
                  return False
          return True


      class FakeDaemon:
          def __init__(self):
              self.dir = tempfile.mkdtemp(prefix="fake-docker-")
              self.path = os.path.join(self.dir, "docker.sock")
              self.lock = threading.Lock()
              self.requests = []
              self.containers = {}
              self.networks = {}
              self.volumes = {}
              self.execs = {}
              self.filter_labels = True
              self.fail_delete_ids = set()
              self.on_logs_delay = 0.2
              self.last_archive_chunks = []
              self.chunked_inspect = False
              self.malformed_chunked_inspect = False
              self.oversized_chunk_image = False
              self.oversized_trailer_image = False
              self.oversized_trailer_inspect_ids = set()
              self.raw_response_overrides = {}
              self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
              self.server.bind(self.path)
              self.server.listen(32)
              self.running = True
              self.thread = threading.Thread(target=self._serve, daemon=True)
              self.thread.start()

          def stop(self):
              self.running = False
              try:
                  self.server.close()
              except OSError:
                  pass
              shutil.rmtree(self.dir, ignore_errors=True)

          def _serve(self):
              while self.running:
                  try:
                      conn, _ = self.server.accept()
                  except OSError:
                      return
                  threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

          def log(self, method, path, headers, body):
              with self.lock:
                  self.requests.append({"method": method, "path": path, "headers": dict(headers), "body": body})

          def _handle(self, conn):
              f = conn.makefile("rb", buffering=0)
              try:
                  method, raw_target = parse_request_line(f)
                  headers = parse_headers(f)
                  chunks = []
                  on_chunk = (lambda c: chunks.append((time.time(), len(c)))) if method == "PUT" and "/archive" in raw_target else None
                  body = read_body(f, headers, on_chunk=on_chunk)
                  self.log(method, raw_target, headers, body)
                  self._dispatch(conn, f, method, raw_target, headers, body, chunks)
              except (ConnectionError, OSError, ValueError):
                  pass
              finally:
                  try:
                      conn.close()
                  except OSError:
                      pass

          def _resolve(self, table, ident):
              if ident in table:
                  return table[ident]
              for obj in table.values():
                  names = obj.get("Names") or []
                  if ident in names or f"/{ident}" in names or obj.get("Name") == ident:
                      return obj
              return None

          def _inspect(self, conn, table, ident, kind):
              obj = self._resolve(table, ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such {kind}: {ident}"})
                  return
              if self.malformed_chunked_inspect and kind == "container":
                  conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
                  conn.sendall(b"not-hex\r\n")
                  return
              if kind == "container" and obj.get("Id") in self.oversized_trailer_inspect_ids:
                  conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
                  conn.sendall(b"0\r\n" + b"x" * ((1 << 20) + 65536))
                  return
              if self.chunked_inspect and kind == "container":
                  write_chunked_response(conn, 200, "OK", {"Content-Type": "application/json"}, json.dumps(obj).encode())
                  return
              json_response(conn, 200, "OK", obj)

          def _container_action(self, conn, ident):
              obj = self._resolve(self.containers, ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such container: {ident}"})
                  return
              write_response(conn, 204, "No Content", {}, b"")

          def _delete(self, conn, table, ident, kind):
              obj = self._resolve(table, ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such {kind}: {ident}"})
                  return
              key = obj.get("Id") or obj.get("Name")
              if key in self.fail_delete_ids:
                  json_response(conn, 500, "Server Error", {"message": f"{kind} delete failed: {key}"})
                  return
              del table[key]
              write_response(conn, 204, "No Content", {}, b"")

          def _create_container(self, conn, qs, body):
              data = json.loads(body) if body else {}
              ident = unique_id()
              name = qs("name")
              names = [f"/{name}"] if name else [f"/{ident[:12]}"]
              obj = {
                  "Id": ident,
                  "Names": names,
                  "Config": {"Image": data.get("Image")},
                  "HostConfig": data.get("HostConfig", {}),
                  "NetworkingConfig": data.get("NetworkingConfig", {}),
                  "Labels": dict(data.get("Labels") or {}),
                  "NetworkSettings": {"Networks": {}},
                  "State": {"Running": False},
              }
              self.containers[ident] = obj
              json_response(conn, 201, "Created", {"Id": ident, "Warnings": []})

          def _apply_filter(self, items):
              return items

          def _list(self, conn, query, table):
              items = list(table.values())
              if self.filter_labels:
                  raw = query.get("filters")
                  if raw:
                      parsed = json.loads(raw[0])
                      labels = extract_label_values(parsed)
                      if labels:
                          items = [item for item in items if label_matches(item.get("Labels", {}), labels)]
              summaries = [{"Id": item.get("Id"), "Names": item.get("Names"), "Labels": item.get("Labels", {})} for item in items]
              json_response(conn, 200, "OK", summaries)

          def _list_volumes(self, conn, query):
              items = list(self.volumes.values())
              if self.filter_labels:
                  raw = query.get("filters")
                  if raw:
                      parsed = json.loads(raw[0])
                      labels = extract_label_values(parsed)
                      if labels:
                          items = [item for item in items if label_matches(item.get("Labels", {}), labels)]
              json_response(conn, 200, "OK", {"Volumes": items, "Warnings": None})

          def _create_network(self, conn, body):
              data = json.loads(body) if body else {}
              ident = unique_id()
              obj = {"Id": ident, "Name": data.get("Name"), "Labels": dict(data.get("Labels") or {})}
              self.networks[ident] = obj
              json_response(conn, 201, "Created", {"Id": ident, "Warning": ""})

          def _network_inspect(self, conn, ident):
              if ident in ("bridge", "host", "none"):
                  json_response(conn, 200, "OK", {"Id": ident, "Name": ident, "Labels": {}})
                  return
              self._inspect(conn, self.networks, ident, "network")

          def _network_connect(self, conn, ident, body):
              obj = self._resolve(self.networks, ident)
              if obj is None and ident not in ("bridge", "host", "none"):
                  json_response(conn, 404, "Not Found", {"message": f"network {ident} not found"})
                  return
              write_response(conn, 200, "OK", {}, b"")

          def _create_volume(self, conn, body):
              data = json.loads(body) if body else {}
              name = data.get("Name") or unique_id()[:16]
              obj = {
                  "Name": name,
                  "Driver": data.get("Driver") or "local",
                  "Labels": dict(data.get("Labels") or {}),
                  "Mountpoint": f"/var/lib/docker/volumes/{name}/_data",
              }
              self.volumes[name] = obj
              json_response(conn, 201, "Created", obj)

          def _volume_inspect(self, conn, ident):
              obj = self.volumes.get(ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"get {ident}: no such volume"})
                  return
              json_response(conn, 200, "OK", obj)

          def _exec_create(self, conn, container_id, body):
              obj = self._resolve(self.containers, container_id)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such container: {container_id}"})
                  return
              ident = unique_id()
              self.execs[ident] = {"Id": ident, "ContainerID": obj["Id"]}
              json_response(conn, 201, "Created", {"Id": ident})

          def _exec_inspect(self, conn, ident):
              obj = self.execs.get(ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such exec instance: {ident}"})
                  return
              json_response(conn, 200, "OK", {"ID": ident, "ContainerID": obj["ContainerID"], "Running": False, "ExitCode": 0})

          def _archive(self, conn, method, ident, qs, body, chunks):
              obj = self._resolve(self.containers, ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such container: {ident}"})
                  return
              if method == "PUT":
                  self.last_archive_chunks = chunks
                  write_response(conn, 200, "OK", {}, b"")
                  return
              if method == "HEAD":
                  write_response(conn, 200, "OK", {"X-Docker-Container-Path-Stat": "e30="}, b"")
                  return
              write_response(conn, 200, "OK", {"Content-Type": "application/x-tar"}, b"tar-bytes-placeholder")

          def _logs(self, conn, ident):
              obj = self._resolve(self.containers, ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such container: {ident}"})
                  return
              conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/vnd.docker.raw-stream\r\n\r\n")
              for index in range(4):
                  payload = f"line {index}\n".encode()
                  frame = bytes([1, 0, 0, 0]) + len(payload).to_bytes(4, "big") + payload
                  try:
                      conn.sendall(frame)
                  except OSError:
                      return
                  time.sleep(self.on_logs_delay)

          def _raw_pipe(self, conn, f, headers):
              upgrade = "upgrade" in headers.get("connection", "").lower()
              if upgrade:
                  conn.sendall(
                      b"HTTP/1.1 101 UPGRADE\r\nContent-Type: application/vnd.docker.raw-stream\r\n"
                      b"Connection: Upgrade\r\nUpgrade: tcp\r\n\r\n"
                  )
              else:
                  conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/vnd.docker.raw-stream\r\n\r\n")
              received = bytearray()
              try:
                  while True:
                      chunk = f.read(4096)
                      if not chunk:
                          break
                      received.extend(chunk)
              except OSError:
                  pass
              try:
                  conn.sendall(b"echo:" + bytes(received))
              except OSError:
                  pass
              try:
                  conn.shutdown(socket.SHUT_WR)
              except OSError:
                  pass

          def _attach(self, conn, f, headers, ident):
              obj = self._resolve(self.containers, ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such container: {ident}"})
                  return
              self._raw_pipe(conn, f, headers)

          def _exec_start(self, conn, f, headers, ident, body):
              obj = self.execs.get(ident)
              if obj is None:
                  json_response(conn, 404, "Not Found", {"message": f"No such exec instance: {ident}"})
                  return
              data = json.loads(body) if body else {}
              if data.get("Detach"):
                  write_response(conn, 200, "OK", {}, b"")
                  return
              self._raw_pipe(conn, f, headers)

          def _dispatch(self, conn, f, method, raw_target, headers, body, chunks):
              parsed = urllib.parse.urlsplit(raw_target)
              path = parsed.path
              query = urllib.parse.parse_qs(parsed.query)

              def qs(name, default=None):
                  values = query.get(name)
                  return values[0] if values else default

              override = self.raw_response_overrides.get(path)
              if override is not None:
                  conn.sendall(override)
                  return

              if path == "/_ping" and method in ("GET", "HEAD"):
                  write_response(conn, 200, "OK", {"Content-Type": "text/plain"}, b"" if method == "HEAD" else b"OK")
                  return
              if path == "/version" and method == "GET":
                  json_response(conn, 200, "OK", {"ApiVersion": "1.44", "Version": "25.0.0"})
                  return
              if path == "/info" and method == "GET":
                  json_response(conn, 200, "OK", {})
                  return
              if path == "/images/json" and method == "GET":
                  json_response(conn, 200, "OK", [])
                  return
              match = re.match(r"^/images/(?P<img>.+)/json$", path)
              if match and method == "GET":
                  if self.oversized_chunk_image:
                      conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
                      conn.sendall(b"9" * ((1 << 20) + 65536))
                      return
                  if self.oversized_trailer_image:
                      conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
                      conn.sendall(b"0\r\n" + b"x" * ((1 << 20) + 65536))
                      return
                  json_response(conn, 200, "OK", {"Id": "sha256:" + unique_id()})
                  return
              if path == "/images/create" and method == "POST":
                  write_response(conn, 200, "OK", {"Content-Type": "application/json"}, json.dumps({"status": "Pull complete"}).encode() + b"\n")
                  return

              if path == "/containers/create" and method == "POST":
                  self._create_container(conn, qs, body)
                  return
              if path == "/containers/json" and method == "GET":
                  self._list(conn, query, self.containers)
                  return
              match = re.match(r"^/containers/(?P<id>[^/]+)/json$", path)
              if match and method == "GET":
                  self._inspect(conn, self.containers, match.group("id"), "container")
                  return
              match = re.match(r"^/containers/(?P<id>[^/]+)/(start|stop|restart|kill|pause|unpause|resize)$", path)
              if match and method == "POST":
                  self._container_action(conn, match.group("id"))
                  return
              match = re.match(r"^/containers/(?P<id>[^/]+)/wait$", path)
              if match and method == "POST":
                  obj = self._resolve(self.containers, match.group("id"))
                  if obj is None:
                      json_response(conn, 404, "Not Found", {"message": f"No such container: {match.group('id')}"})
                  else:
                      json_response(conn, 200, "OK", {"StatusCode": 0})
                  return
              match = re.match(r"^/containers/(?P<id>[^/]+)/attach$", path)
              if match and method == "POST":
                  self._attach(conn, f, headers, match.group("id"))
                  return
              match = re.match(r"^/containers/(?P<id>[^/]+)/logs$", path)
              if match and method == "GET":
                  self._logs(conn, match.group("id"))
                  return
              match = re.match(r"^/containers/(?P<id>[^/]+)/archive$", path)
              if match and method in ("GET", "HEAD", "PUT"):
                  self._archive(conn, method, match.group("id"), qs, body, chunks)
                  return
              match = re.match(r"^/containers/(?P<id>[^/]+)/exec$", path)
              if match and method == "POST":
                  self._exec_create(conn, match.group("id"), body)
                  return
              match = re.match(r"^/containers/(?P<id>[^/]+)$", path)
              if match and method == "DELETE":
                  self._delete(conn, self.containers, match.group("id"), "container")
                  return

              match = re.match(r"^/exec/(?P<id>[^/]+)/start$", path)
              if match and method == "POST":
                  self._exec_start(conn, f, headers, match.group("id"), body)
                  return
              match = re.match(r"^/exec/(?P<id>[^/]+)/resize$", path)
              if match and method == "POST":
                  write_response(conn, 201, "Created", {}, b"")
                  return
              match = re.match(r"^/exec/(?P<id>[^/]+)/json$", path)
              if match and method == "GET":
                  self._exec_inspect(conn, match.group("id"))
                  return

              if path == "/networks" and method == "GET":
                  self._list(conn, query, self.networks)
                  return
              if path == "/networks/create" and method == "POST":
                  self._create_network(conn, body)
                  return
              match = re.match(r"^/networks/(?P<id>[^/]+)/(connect|disconnect)$", path)
              if match and method == "POST":
                  self._network_connect(conn, match.group("id"), body)
                  return
              match = re.match(r"^/networks/(?P<id>[^/]+)$", path)
              if match and method == "GET":
                  self._network_inspect(conn, match.group("id"))
                  return
              match = re.match(r"^/networks/(?P<id>[^/]+)$", path)
              if match and method == "DELETE":
                  self._delete(conn, self.networks, match.group("id"), "network")
                  return

              if path == "/volumes" and method == "GET":
                  self._list_volumes(conn, query)
                  return
              if path == "/volumes/create" and method == "POST":
                  self._create_volume(conn, body)
                  return
              match = re.match(r"^/volumes/(?P<id>[^/]+)$", path)
              if match and method == "GET":
                  self._volume_inspect(conn, match.group("id"))
                  return
              match = re.match(r"^/volumes/(?P<id>[^/]+)$", path)
              if match and method == "DELETE":
                  self._delete(conn, self.volumes, match.group("id"), "volume")
                  return

              json_response(conn, 404, "Not Found", {"message": "no such route in fake daemon"})


      class ProxyClient:
          def __init__(self, path):
              self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
              self.sock.connect(path)
              self.f = self.sock.makefile("rb", buffering=0)

          def close(self):
              try:
                  self.sock.close()
              except OSError:
                  pass

          def send_head(self, method, path, headers):
              lines = [f"{method} {path} HTTP/1.1\r\n".encode()]
              for key, value in headers.items():
                  lines.append(f"{key}: {value}\r\n".encode())
              lines.append(b"\r\n")
              self.sock.sendall(b"".join(lines))

          def read_status(self):
              line = read_line(self.f).decode("latin-1").rstrip("\r\n")
              return int(line.split(" ", 2)[1])

          def read_headers(self):
              return parse_headers(self.f)

          def read_body(self, headers, on_chunk=None):
              return read_body(self.f, headers, on_chunk=on_chunk)

          def request(self, method, path, headers=None, body=None):
              headers = dict(headers or {})
              if body is not None:
                  headers.setdefault("Content-Length", str(len(body)))
              self.send_head(method, path, headers)
              if body:
                  self.sock.sendall(body)
              status = self.read_status()
              resp_headers = self.read_headers()
              resp_body = self.read_body(resp_headers)
              return status, resp_headers, resp_body

          def request_with_continue(self, method, path, headers, body):
              headers = dict(headers)
              headers["Expect"] = "100-continue"
              headers["Content-Length"] = str(len(body))
              self.send_head(method, path, headers)
              interim = self.read_status()
              self.read_headers()
              self.sock.sendall(body)
              status = self.read_status()
              resp_headers = self.read_headers()
              resp_body = self.read_body(resp_headers)
              return interim, status, resp_headers, resp_body

          def send_chunked(self, method, path, headers, chunk_iter):
              headers = dict(headers)
              headers["Transfer-Encoding"] = "chunked"
              self.send_head(method, path, headers)
              for chunk in chunk_iter:
                  self.sock.sendall(f"{len(chunk):x}\r\n".encode() + chunk + b"\r\n")
              self.sock.sendall(b"0\r\n\r\n")
              status = self.read_status()
              resp_headers = self.read_headers()
              resp_body = self.read_body(resp_headers)
              return status, resp_headers, resp_body

          def request_hijack(self, method, path, headers):
              self.send_head(method, path, headers)
              status = self.read_status()
              resp_headers = self.read_headers()
              return status, resp_headers

          def read_raw_until_close(self, timeout=5.0):
              self.sock.settimeout(timeout)
              events = []
              try:
                  while True:
                      chunk = self.sock.recv(4096)
                      events.append((time.time(), chunk))
                      if not chunk:
                          break
              except socket.timeout:
                  pass
              finally:
                  self.sock.settimeout(None)
              return events


      SESSION_LABEL_KEY = "eca-jail.session"
      SYSTEM_LABEL_KEY = "eca-jail.managed"


      def session_label_value():
          return f"{os.urandom(8).hex()}.{os.getpid() % 10 ** 9}.{os.urandom(8).hex()}"


      def make_config(role, upstream, listen, allow_host_network=True, label_value=None):
          if role == "session":
              label_key = SESSION_LABEL_KEY
              label_value = label_value or session_label_value()
              socket_mode = "0600"
          else:
              label_key = SYSTEM_LABEL_KEY
              label_value = "1"
              socket_mode = "0660"
          config = {
              "schemaVersion": 1,
              "role": role,
              "labelKey": label_key,
              "labelValue": label_value,
              "upstream": upstream,
              "listen": listen,
              "socketMode": socket_mode,
              "allowHostNetwork": allow_host_network,
          }
          return config, label_key, label_value


      def write_config(path, config):
          with open(path, "w", encoding="utf-8") as stream:
              json.dump(config, stream)


      def start_proxy(binary, config_path, listen_path):
          process = subprocess.Popen([binary, "proxy", "--config", config_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
          deadline = time.time() + 5
          while time.time() < deadline:
              if process.poll() is not None:
                  raise AssertionError("proxy exited early: " + process.stderr.read().decode())
              if os.path.exists(listen_path):
                  try:
                      probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                      probe.connect(listen_path)
                      probe.close()
                      return process
                  except OSError:
                      pass
              time.sleep(0.05)
          raise AssertionError("proxy socket did not appear")


      def stop_proxy(process):
          process.terminate()
          try:
              process.wait(5)
          except subprocess.TimeoutExpired:
              process.kill()
              process.wait(5)
    '';
  };
  testProxySource = writeTextFile {
    name = "docker-mcp-test-test_proxy";
    destination = "/test_proxy.py";
    text = ''
      import json
      import os
      import socket
      import tempfile
      import time
      import unittest

      from support import FakeDaemon, ProxyClient, make_config, write_config, start_proxy, stop_proxy

      DOCKER_MCP = os.environ["DOCKER_MCP_BIN"]


      def message_of(body):
          return json.loads(body).get("message", "")


      def raw_head(method, path, header_lines):
          lines = [f"{method} {path} HTTP/1.1\r\n".encode()]
          for line in header_lines:
              lines.append(line.encode() + b"\r\n")
          lines.append(b"\r\n")
          return b"".join(lines)


      class ProxyTestCase(unittest.TestCase):
          role = "session"
          allow_host_network = True

          def setUp(self):
              self.tmp = tempfile.mkdtemp(prefix="docker-mcp-check-")
              self.daemon = FakeDaemon()
              self.listen = os.path.join(self.tmp, "listen.sock")
              self.config, self.label_key, self.label_value = make_config(self.role, self.daemon.path, self.listen, self.allow_host_network)
              self.config_path = os.path.join(self.tmp, "config.json")
              write_config(self.config_path, self.config)
              self.process = start_proxy(DOCKER_MCP, self.config_path, self.listen)

          def tearDown(self):
              stop_proxy(self.process)
              self.daemon.stop()

          def client(self):
              return ProxyClient(self.listen)

          def test_allowlist_table_allowed_and_denied(self):
              c = self.client()
              try:
                  self.assertEqual(c.request("GET", "/_ping")[0], 200)
                  self.assertEqual(c.request("GET", "/version")[0], 200)
                  self.assertEqual(c.request("GET", "/info")[0], 200)
                  self.assertEqual(c.request("GET", "/images/json")[0], 200)
                  status, _, body = c.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  self.assertEqual(status, 201)
                  container_id = json.loads(body)["Id"]
                  self.assertEqual(c.request("GET", f"/containers/{container_id}/json")[0], 200)
                  self.assertEqual(c.request("POST", f"/containers/{container_id}/start")[0], 204)
                  self.assertEqual(c.request("GET", f"/containers/{container_id}/archive?path=/x")[0], 200)
                  status, _, body = c.request(
                      "POST", f"/containers/{container_id}/exec",
                      body=json.dumps({"Cmd": ["true"], "AttachStdout": True, "AttachStderr": True}).encode(),
                  )
                  self.assertEqual(status, 201)
                  exec_id = json.loads(body)["Id"]
                  self.assertEqual(c.request("GET", f"/exec/{exec_id}/json")[0], 200)
                  status, _, body = c.request("POST", "/networks/create", body=json.dumps({"Name": "net1"}).encode())
                  self.assertEqual(status, 201)
                  network_id = json.loads(body)["Id"]
                  self.assertEqual(c.request("GET", f"/networks/{network_id}")[0], 200)
                  self.assertEqual(c.request("GET", "/networks/bridge")[0], 200)
                  status, _, body = c.request("POST", "/volumes/create", body=json.dumps({"Name": "vol1"}).encode())
                  self.assertEqual(status, 201)
                  self.assertEqual(c.request("GET", "/volumes/vol1")[0], 200)
                  self.assertEqual(c.request("DELETE", f"/containers/{container_id}?force=1")[0], 204)
              finally:
                  c.close()
              denied = self.client()
              try:
                  for method, path in (
                      ("GET", "/containers/json/extra"),
                      ("POST", "/build"),
                      ("GET", "/swarm"),
                      ("DELETE", "/images/busybox"),
                      ("POST", "/containers/x/commit"),
                      ("GET", "/containers/x/top"),
                      ("GET", "/events"),
                      ("POST", "/networks/prune"),
                      ("POST", "/volumes/prune"),
                      ("GET", "/auth"),
                      ("POST", "/containers/x/update"),
                  ):
                      status, _, body = denied.request(method, path)
                      self.assertEqual(status, 403, (method, path))
                      self.assertEqual(message_of(body), f"eca-jail docker proxy: {method} {path} is not allowed", (method, path))
              finally:
                  denied.close()

          def test_version_prefix_stripped(self):
              c = self.client()
              try:
                  for prefix in ("", "/v1.0", "/v1.44", "/v1.999"):
                      self.assertEqual(c.request("GET", prefix + "/_ping")[0], 200, prefix)
                  self.assertEqual(c.request("GET", "/v2.0/_ping")[0], 403)
              finally:
                  c.close()

          def test_bad_path_characters_are_rejected(self):
              c = self.client()
              try:
                  for raw in ("/containers/../json", "//version", "/version%00"):
                      status, _, body = c.request("GET", raw)
                      self.assertEqual(status, 400, raw)
                      self.assertTrue(message_of(body).startswith("eca-jail docker proxy: "), raw)
              finally:
                  c.close()

          def test_create_body_hostconfig_rules(self):
              c = self.client()
              try:
                  _, _, body = c.request("POST", "/volumes/create", body=json.dumps({"Name": "ownedvol"}).encode())
                  self.assertEqual(json.loads(body)["Name"], "ownedvol")
                  _, _, body = c.request("POST", "/networks/create", body=json.dumps({"Name": "ownednet"}).encode())
                  owned_network = json.loads(body)["Id"]
                  foreign_network = "foreignnetwork0000000000000000000"
                  self.daemon.networks[foreign_network] = {"Id": foreign_network, "Name": "foreign", "Labels": {}}

                  def create(host_config, extra=None, expect_ok=True, message=None, expect_requests=0):
                      before = len(self.daemon.requests)
                      body_obj = {"Image": "busybox", "HostConfig": host_config}
                      if extra:
                          body_obj.update(extra)
                      status, _, resp_body = c.request("POST", "/containers/create", body=json.dumps(body_obj).encode())
                      if expect_ok:
                          self.assertEqual(status, 201, body_obj)
                          return json.loads(resp_body)
                      self.assertEqual(status, 403, body_obj)
                      self.assertEqual(len(self.daemon.requests) - before, expect_requests, body_obj)
                      if message:
                          self.assertIn(message, message_of(resp_body), body_obj)
                      return None

                  create({"Binds": ["ownedvol:/data"]})
                  create({"Binds": ["/etc:/data"]}, expect_ok=False, message="host bind mounts are not allowed")
                  create({"Binds": ["./etc:/data"]}, expect_ok=False, message="host bind mounts are not allowed")
                  create({"Binds": ["~/x:/data"]}, expect_ok=False, message="host bind mounts are not allowed")

                  create({"Mounts": [{"Type": "volume", "Source": "ownedvol", "Target": "/data", "VolumeOptions": {"NoCopy": True}}]})
                  create({"Mounts": [{"Type": "bind", "Source": "/etc", "Target": "/data"}]}, expect_ok=False)
                  create({"Mounts": [{"Type": "tmpfs", "Target": "/t", "TmpfsOptions": {"SizeBytes": 1024, "Mode": 493}}]})
                  create({"Mounts": [{"Type": "tmpfs", "Target": "/t", "TmpfsOptions": {"SizeBytes": 1024, "Extra": 1}}]}, expect_ok=False)

                  create({"Tmpfs": {"/t": "size=10m"}})
                  create({"Tmpfs": {"/t": "size=10m;evil"}}, expect_ok=False)

                  created = create({"PortBindings": {"8080/tcp": [{"HostIp": "", "HostPort": ""}]}}, extra={"ExposedPorts": {"8080/tcp": {}}})
                  self.assertEqual(self.daemon.containers[created["Id"]]["HostConfig"]["PortBindings"]["8080/tcp"][0]["HostIp"], "127.0.0.1")
                  create({"PortBindings": {"99999/tcp": [{"HostIp": "", "HostPort": ""}]}}, expect_ok=False)
                  create({"PortBindings": {"8080/tcp": [{"HostIp": "10.0.0.1", "HostPort": ""}]}}, expect_ok=False)
                  create({"PortBindings": {"8080/tcp": [{"HostIp": "", "HostPort": "80"}]}}, expect_ok=False)

                  created = create({"PublishAllPorts": True}, extra={"ExposedPorts": {"9090/tcp": {}}})
                  port_bindings = self.daemon.containers[created["Id"]]["HostConfig"].get("PortBindings", {})
                  self.assertEqual(port_bindings.get("9090/tcp", [{}])[0].get("HostIp"), "127.0.0.1")

                  for mode in ("", "default", "bridge", "none", owned_network):
                      create({"NetworkMode": mode})
                  create({"NetworkMode": foreign_network}, expect_ok=False, expect_requests=1)
                  create({"NetworkMode": "container:other"}, expect_ok=False)
                  create({"NetworkMode": "weird"}, expect_ok=False, expect_requests=1)

                  if self.allow_host_network:
                      created = create({"NetworkMode": "host"})
                      cap_drop = self.daemon.containers[created["Id"]]["HostConfig"]["CapDrop"]
                      self.assertTrue({"NET_RAW", "NET_ADMIN", "NET_BIND_SERVICE"} <= set(cap_drop))
                      create({"NetworkMode": "host", "PortBindings": {"80/tcp": [{"HostPort": "8080"}]}}, expect_ok=False)
                  else:
                      create({"NetworkMode": "host"}, expect_ok=False, message="network mode host is not allowed")

                  create({"ExtraHosts": ["example:1.2.3.4"]})
                  create({"ExtraHosts": ["example:host-gateway"]})
                  create({"ExtraHosts": ["bad!:1.2.3.4"]}, expect_ok=False)

                  create({"RestartPolicy": {"Name": ""}})
                  create({"RestartPolicy": {"Name": "no"}})
                  create({"RestartPolicy": {"Name": "always"}}, expect_ok=False)

                  create({"Privileged": True}, expect_ok=False)
                  create({"OomKillDisable": True}, expect_ok=False)
                  create({"CapAdd": ["NET_ADMIN"]}, expect_ok=False)
                  create({"CapDrop": ["ALL"]})

                  create({"SecurityOpt": ["no-new-privileges"]})
                  create({"SecurityOpt": ["no-new-privileges:true"]})
                  create({"SecurityOpt": ["seccomp=unconfined"]}, expect_ok=False)

                  create({"IpcMode": "private"})
                  create({"IpcMode": "host"}, expect_ok=False)
                  create({"CgroupnsMode": "private"})
                  create({"CgroupnsMode": "host"}, expect_ok=False)

                  create({"LogConfig": {"Type": "json-file", "Config": {"max-size": "10m"}}})
                  create({"LogConfig": {"Type": "syslog"}}, expect_ok=False)
                  create({"LogConfig": {"Type": "json-file", "Config": {"extra": "1"}}}, expect_ok=False)

                  created = create({"MaskedPaths": ["/proc/x"], "ReadonlyPaths": ["/proc/y"]})
                  self.assertNotIn("MaskedPaths", self.daemon.containers[created["Id"]]["HostConfig"])
                  self.assertNotIn("ReadonlyPaths", self.daemon.containers[created["Id"]]["HostConfig"])

                  create({"PidMode": "host"}, expect_ok=False)
                  create({"Devices": [{"PathOnHost": "/dev/kvm"}]}, expect_ok=False)
                  create({"Sysctls": {"net.foo": "1"}}, expect_ok=False)

                  create({}, extra={"NetworkingConfig": {"EndpointsConfig": {owned_network: {"Aliases": ["alias1"]}}}})
                  create({}, extra={"NetworkingConfig": {"EndpointsConfig": {owned_network: {"IPAMConfig": {"IPv4Address": "1.2.3.4"}}}}}, expect_ok=False, expect_requests=1)
                  create({}, extra={"NetworkingConfig": {"EndpointsConfig": {foreign_network: {}}}}, expect_ok=False, expect_requests=1)

                  create({}, extra={"Foo": "bar"}, expect_ok=False, message="Foo is not allowed")
                  create({}, extra={"Foo": None})

                  created = create({"IpcMode": None, "CgroupnsMode": None, "LogConfig": {"Type": None, "Config": None}, "RestartPolicy": {"Name": None}, "PortBindings": {"8080/tcp": [{"HostIp": None, "HostPort": None}]}}, extra={"ExposedPorts": {"8080/tcp": {}}})
                  self.assertEqual(self.daemon.containers[created["Id"]]["HostConfig"]["PortBindings"]["8080/tcp"][0]["HostIp"], "127.0.0.1")
              finally:
                  c.close()

          def test_label_injection_overwrites_client_value(self):
              c = self.client()
              try:
                  status, _, body = c.request(
                      "POST", "/containers/create",
                      body=json.dumps({"Image": "busybox", "Labels": {self.label_key: "evil", "keep": "me"}}).encode(),
                  )
                  self.assertEqual(status, 201)
                  container_id = json.loads(body)["Id"]
                  status, _, body = c.request("GET", f"/containers/{container_id}/json")
                  labels = json.loads(body)["Labels"]
                  self.assertEqual(labels[self.label_key], self.label_value)
                  self.assertEqual(labels["keep"], "me")

                  status, _, body = c.request("POST", "/networks/create", body=json.dumps({"Name": "n1", "Labels": {self.label_key: "evil"}}).encode())
                  self.assertEqual(status, 201)
                  network_id = json.loads(body)["Id"]
                  status, _, body = c.request("GET", f"/networks/{network_id}")
                  self.assertEqual(json.loads(body)["Labels"][self.label_key], self.label_value)

                  status, _, body = c.request("POST", "/volumes/create", body=json.dumps({"Name": "v1", "Labels": {self.label_key: "evil"}}).encode())
                  self.assertEqual(status, 201)
                  status, _, body = c.request("GET", "/volumes/v1")
                  self.assertEqual(json.loads(body)["Labels"][self.label_key], self.label_value)
              finally:
                  c.close()

          def test_list_filter_injection_both_forms(self):
              c = self.client()
              try:
                  c.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  c.request("GET", "/containers/json?filters=" + json.dumps({"status": ["running"]}))
                  query = self.daemon.requests[-1]["path"]
                  self.assertIn(self.label_key, query)
                  self.assertIn(self.label_value, query)

                  c.request("GET", "/containers/json?filters=" + json.dumps({"label": {"other=value": True}}))
                  query = self.daemon.requests[-1]["path"]
                  self.assertIn("other", query)
                  self.assertIn(self.label_value, query)
              finally:
                  c.close()

          def test_list_post_filtering_hides_unlabelled_results(self):
              c = self.client()
              try:
                  status, _, body = c.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  owned_id = json.loads(body)["Id"]
                  foreign_id = "foreignlist00000000000000000000000000000000000000000000000000"
                  self.daemon.containers[foreign_id] = {"Id": foreign_id, "Names": ["/foreign"], "Labels": {}}
                  self.daemon.filter_labels = False
                  status, _, body = c.request("GET", "/containers/json")
                  ids = [item["Id"] for item in json.loads(body)]
                  self.assertIn(owned_id, ids)
                  self.assertNotIn(foreign_id, ids)
              finally:
                  c.close()

          def test_ownership_404_without_upstream_mutation(self):
              foreign_id = "foreignownership00000000000000000000000000000000000000000000000"
              self.daemon.containers[foreign_id] = {"Id": foreign_id, "Names": ["/f"], "Labels": {}}
              c = self.client()
              try:
                  before = len(self.daemon.requests)
                  status, _, body = c.request("DELETE", f"/containers/{foreign_id}")
                  self.assertEqual(status, 404)
                  self.assertEqual(message_of(body), f"No such container: {foreign_id}")
                  self.assertIn(foreign_id, self.daemon.containers)
                  self.assertTrue(all(entry["method"] != "DELETE" for entry in self.daemon.requests[before:]))
              finally:
                  c.close()

          def test_name_to_id_substitution(self):
              c = self.client()
              try:
                  status, _, body = c.request("POST", "/containers/create?name=foo", body=json.dumps({"Image": "busybox"}).encode())
                  self.assertEqual(status, 201)
                  container_id = json.loads(body)["Id"]
                  status, _, _ = c.request("POST", "/containers/foo/start")
                  self.assertEqual(status, 204)
                  self.assertIn(container_id, self.daemon.requests[-1]["path"])
                  self.assertNotIn("/containers/foo/", self.daemon.requests[-1]["path"])
              finally:
                  c.close()

          def test_archive_put_is_streamed(self):
              c = self.client()
              try:
                  status, _, body = c.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  container_id = json.loads(body)["Id"]
                  chunks = [b"x" * 65536 for _ in range(4)]

                  def paced():
                      for chunk in chunks:
                          yield chunk
                          time.sleep(0.3)

                  status, _, _ = c.send_chunked("PUT", f"/containers/{container_id}/archive?path=/x", {}, paced())
                  self.assertEqual(status, 200)
                  received = self.daemon.last_archive_chunks
                  self.assertGreaterEqual(len(received), 2)
                  spread = received[-1][0] - received[0][0]
                  self.assertGreater(spread, 0.5)
              finally:
                  c.close()

          def test_expect_100_continue_is_answered_by_proxy(self):
              c = self.client()
              try:
                  body = json.dumps({"Image": "busybox"}).encode()
                  interim, status, _, _ = c.request_with_continue("POST", "/containers/create", {}, body)
                  self.assertEqual(interim, 100)
                  self.assertEqual(status, 201)
                  self.assertNotIn("expect", {key.lower() for key in self.daemon.requests[-1]["headers"]})
              finally:
                  c.close()

          def test_keep_alive_after_framed_response(self):
              c = self.client()
              try:
                  self.assertEqual(c.request("GET", "/_ping")[0], 200)
                  self.assertEqual(c.request("GET", "/version")[0], 200)
              finally:
                  c.close()

          def test_incremental_logs_are_flushed(self):
              c = self.client()
              try:
                  status, _, body = c.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  container_id = json.loads(body)["Id"]
                  c.send_head("GET", f"/containers/{container_id}/logs?stdout=1", {})
                  status = c.read_status()
                  self.assertEqual(status, 200)
                  c.read_headers()
                  events = c.read_raw_until_close(timeout=3.0)
                  arrivals = [t for t, chunk in events if chunk]
                  self.assertGreaterEqual(len(arrivals), 2)
                  self.assertGreater(arrivals[-1] - arrivals[0], 0.3)
              finally:
                  c.close()

          def test_hijack_with_and_without_upgrade_and_half_close(self):
              c = self.client()
              try:
                  status, _, body = c.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  container_id = json.loads(body)["Id"]
                  status, _ = c.request_hijack("POST", f"/containers/{container_id}/attach", {"Connection": "Upgrade", "Upgrade": "tcp"})
                  self.assertEqual(status, 101)
                  c.sock.sendall(b"hello")
                  c.sock.shutdown(socket.SHUT_WR)
                  received = b""
                  while True:
                      chunk = c.sock.recv(4096)
                      if not chunk:
                          break
                      received += chunk
                  self.assertEqual(received, b"echo:hello")
              finally:
                  c.close()
              c2 = self.client()
              try:
                  status, _, body = c2.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  container_id = json.loads(body)["Id"]
                  status, _ = c2.request_hijack("POST", f"/containers/{container_id}/attach", {})
                  self.assertEqual(status, 200)
                  c2.sock.sendall(b"world")
                  c2.sock.shutdown(socket.SHUT_WR)
                  received = b""
                  while True:
                      chunk = c2.sock.recv(4096)
                      if not chunk:
                          break
                      received += chunk
                  self.assertEqual(received, b"echo:world")
              finally:
                  c2.close()

          def test_chunked_upstream_response_is_relayed_with_header_intact(self):
              c = self.client()
              try:
                  status, _, body = c.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  container_id = json.loads(body)["Id"]
                  self.daemon.chunked_inspect = True
                  status, headers, body = c.request("GET", f"/containers/{container_id}/json")
                  self.assertEqual(status, 200)
                  self.assertEqual(headers.get("transfer-encoding"), "chunked")
                  self.assertNotIn("content-length", headers)
                  self.assertEqual(json.loads(body)["Id"], container_id)
                  status, _, _ = c.request("GET", "/_ping")
                  self.assertEqual(status, 200)
              finally:
                  c.close()

          def test_bad_gateway_when_upstream_unreachable(self):
              tmp2 = tempfile.mkdtemp(prefix="docker-mcp-502-")
              listen2 = os.path.join(tmp2, "listen.sock")
              config, _, _ = make_config("session", os.path.join(tmp2, "nonexistent.sock"), listen2)
              config_path = os.path.join(tmp2, "config.json")
              write_config(config_path, config)
              process = start_proxy(DOCKER_MCP, config_path, listen2)
              try:
                  c = ProxyClient(listen2)
                  try:
                      status, _, body = c.request("GET", "/_ping")
                      self.assertEqual(status, 502)
                      self.assertTrue(message_of(body).startswith("eca-jail docker proxy: "))
                  finally:
                      c.close()
              finally:
                  stop_proxy(process)

          def test_content_length_and_chunked_both_present_is_rejected(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  before = len(self.daemon.requests)
                  body = json.dumps({"Image": "busybox"}).encode()
                  c.send_head("POST", "/containers/create", {"Content-Length": str(len(body)), "Transfer-Encoding": "chunked"})
                  c.sock.sendall(body)
                  try:
                      status = c.read_status()
                  except (socket.timeout, ConnectionError, OSError):
                      self.fail("proxy hung or reset without a response for Content-Length + chunked")
                  headers = c.read_headers()
                  resp_body = c.read_body(headers)
                  self.assertEqual(status, 400)
                  self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                  self.assertEqual(len(self.daemon.requests), before)
              finally:
                  c.close()

          def test_transfer_encoding_other_than_chunked_is_rejected(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  before = len(self.daemon.requests)
                  c.send_head("POST", "/containers/create", {"Transfer-Encoding": "gzip"})
                  c.sock.sendall(json.dumps({"Image": "busybox"}).encode())
                  try:
                      status = c.read_status()
                  except (socket.timeout, ConnectionError, OSError):
                      self.fail("proxy hung or reset without a response for Transfer-Encoding: gzip")
                  headers = c.read_headers()
                  resp_body = c.read_body(headers)
                  self.assertEqual(status, 400)
                  self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                  self.assertEqual(len(self.daemon.requests), before)
              finally:
                  c.close()

          def test_malformed_client_chunk_size_is_rejected_without_hang(self):
              for label, raw_chunk_header in (("non_hex", b"zzz\r\n"), ("empty", b"\r\n")):
                  with self.subTest(label):
                      c = self.client()
                      c.sock.settimeout(5.0)
                      try:
                          c.send_head("POST", "/containers/create", {"Transfer-Encoding": "chunked"})
                          c.sock.sendall(raw_chunk_header + b"0\r\n\r\n")
                          try:
                              status = c.read_status()
                          except (socket.timeout, ConnectionError, OSError):
                              self.fail(f"proxy hung or reset without a response for a malformed ({label}) client chunk size")
                          headers = c.read_headers()
                          resp_body = c.read_body(headers)
                          self.assertEqual(status, 400)
                          self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                      finally:
                          c.close()

          def test_malformed_upstream_chunk_size_closes_connection(self):
              # The ownership check for an id-addressed container route does its own upstream
              # GET before anything is forwarded, so a malformed upstream chunk size here is
              # caught before any head is sent to the client: a clean 502, not a mid-stream close.
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  status, _, body = c.request("POST", "/containers/create", body=json.dumps({"Image": "busybox"}).encode())
                  container_id = json.loads(body)["Id"]
                  self.daemon.malformed_chunked_inspect = True
                  try:
                      status, _, body = c.request("GET", f"/containers/{container_id}/json")
                  except (socket.timeout, ConnectionError, OSError):
                      self.fail("proxy hung or reset without a response for a malformed upstream chunk size")
                  self.assertEqual(status, 502)
                  self.assertTrue(message_of(body).startswith("eca-jail docker proxy: "))
              finally:
                  c.close()
              self.daemon.malformed_chunked_inspect = False
              c2 = self.client()
              try:
                  status, _, _ = c2.request("GET", "/_ping")
                  self.assertEqual(status, 200)
              finally:
                  c2.close()

          def test_duplicate_content_length_headers_rejected(self):
              for label, first, second in (("equal", "5", "5"), ("differing", "5", "9")):
                  with self.subTest(label):
                      c = self.client()
                      c.sock.settimeout(5.0)
                      try:
                          before = len(self.daemon.requests)
                          raw = raw_head("POST", "/containers/create", [f"Content-Length: {first}", f"Content-Length: {second}"])
                          c.sock.sendall(raw)
                          try:
                              status = c.read_status()
                          except (socket.timeout, ConnectionError, OSError):
                              self.fail(f"proxy hung or reset without a response for duplicate ({label}) Content-Length headers")
                          headers = c.read_headers()
                          resp_body = c.read_body(headers)
                          self.assertEqual(status, 400)
                          self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                          self.assertEqual(len(self.daemon.requests), before)
                      finally:
                          c.close()

          def test_duplicate_transfer_encoding_headers_rejected(self):
              for label, first, second in (("both_chunked", "chunked", "chunked"), ("chunked_and_identity", "chunked", "identity")):
                  with self.subTest(label):
                      c = self.client()
                      c.sock.settimeout(5.0)
                      try:
                          before = len(self.daemon.requests)
                          raw = raw_head("POST", "/containers/create", [f"Transfer-Encoding: {first}", f"Transfer-Encoding: {second}"])
                          c.sock.sendall(raw)
                          try:
                              status = c.read_status()
                          except (socket.timeout, ConnectionError, OSError):
                              self.fail(f"proxy hung or reset without a response for duplicate ({label}) Transfer-Encoding headers")
                          headers = c.read_headers()
                          resp_body = c.read_body(headers)
                          self.assertEqual(status, 400)
                          self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                          self.assertEqual(len(self.daemon.requests), before)
                      finally:
                          c.close()

          def test_client_chunk_size_line_over_limit_is_rejected_without_hang(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  before = len(self.daemon.requests)
                  c.send_head("POST", "/containers/create", {"Transfer-Encoding": "chunked"})
                  oversized = b"1" * ((1 << 20) + 65536)
                  try:
                      c.sock.sendall(oversized)
                  except (BrokenPipeError, ConnectionError, OSError):
                      pass
                  try:
                      status = c.read_status()
                  except (socket.timeout, ConnectionError, OSError):
                      self.fail("proxy hung or reset without a response for an over-long client chunk-size line")
                  headers = c.read_headers()
                  resp_body = c.read_body(headers)
                  self.assertEqual(status, 400)
                  self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                  self.assertEqual(len(self.daemon.requests), before)
              finally:
                  c.close()

          def test_upstream_chunk_size_line_over_limit_after_head_closes_without_second_response(self):
              # /images/{img}/json has no ownership-check preamble, so this is the one forwarded
              # upstream call: the head is already on the wire before the over-long chunk-size
              # line is read, so the proxy must close rather than write a second response.
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  self.daemon.oversized_chunk_image = True
                  c.send_head("GET", "/images/busybox/json", {})
                  events = c.read_raw_until_close(timeout=5.0)
              finally:
                  c.close()
                  self.daemon.oversized_chunk_image = False
              self.assertTrue(events, "no bytes were ever received for the over-long upstream chunk-size line")
              self.assertEqual(events[-1][1], b"", "connection never closed (EOF) after the over-long upstream chunk-size line")
              data = b"".join(chunk for _, chunk in events)
              head, _, rest = data.partition(b"\r\n\r\n")
              self.assertTrue(head.startswith(b"HTTP/1.1 200"))
              self.assertNotIn(b"HTTP/1.1", rest, "a second response was written onto the connection after the first head")
              c2 = self.client()
              try:
                  status, _, _ = c2.request("GET", "/_ping")
                  self.assertEqual(status, 200)
              finally:
                  c2.close()

          def test_client_chunk_trailer_line_over_limit_is_rejected_without_hang(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  before = len(self.daemon.requests)
                  c.send_head("POST", "/containers/create", {"Transfer-Encoding": "chunked"})
                  oversized = b"0\r\n" + b"x" * ((1 << 20) + 65536)
                  try:
                      c.sock.sendall(oversized)
                  except (BrokenPipeError, ConnectionError, OSError):
                      pass
                  try:
                      status = c.read_status()
                  except (socket.timeout, ConnectionError, OSError):
                      self.fail("proxy hung or reset without a response for an over-long client trailer line")
                  headers = c.read_headers()
                  resp_body = c.read_body(headers)
                  self.assertEqual(status, 400)
                  self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                  self.assertEqual(len(self.daemon.requests), before)
              finally:
                  c.close()

          def test_upstream_chunk_trailer_line_over_limit_after_head_closes_without_second_response(self):
              # Same rationale as the chunk-size-line case above, but the over-long line is the
              # trailer that follows the terminating "0\r\n" chunk, after the "0\r\n" line itself
              # has already been relayed to the client.
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  self.daemon.oversized_trailer_image = True
                  c.send_head("GET", "/images/busybox/json", {})
                  events = c.read_raw_until_close(timeout=5.0)
              finally:
                  c.close()
                  self.daemon.oversized_trailer_image = False
              self.assertTrue(events, "no bytes were ever received for the over-long upstream trailer line")
              self.assertEqual(events[-1][1], b"", "connection never closed (EOF) after the over-long upstream trailer line")
              data = b"".join(chunk for _, chunk in events)
              head, _, rest = data.partition(b"\r\n\r\n")
              self.assertTrue(head.startswith(b"HTTP/1.1 200"))
              self.assertNotIn(b"HTTP/1.1", rest, "a second response was written onto the connection after the first head")
              c2 = self.client()
              try:
                  status, _, _ = c2.request("GET", "/_ping")
                  self.assertEqual(status, 200)
              finally:
                  c2.close()

          def test_hostconfig_tmpfs_as_list_is_rejected(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  before = len(self.daemon.requests)
                  body = json.dumps({"Image": "busybox", "HostConfig": {"Tmpfs": ["/t"]}}).encode()
                  try:
                      status, _, resp_body = c.request("POST", "/containers/create", body=body)
                  except (socket.timeout, ConnectionError, OSError):
                      self.fail("proxy hung or reset without a response for HostConfig.Tmpfs as a list")
                  self.assertEqual(status, 400)
                  self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                  self.assertEqual(len(self.daemon.requests), before)
              finally:
                  c.close()

          def test_portbindings_non_numeric_key_is_rejected_with_no_upstream_create(self):
              c = self.client()
              try:
                  before = len(self.daemon.requests)
                  body = json.dumps({"Image": "busybox", "HostConfig": {"PortBindings": {"abc/tcp": [{"HostPort": ""}]}}}).encode()
                  status, _, resp_body = c.request("POST", "/containers/create", body=body)
                  self.assertIn(status, (400, 403))
                  self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                  self.assertEqual(len(self.daemon.requests), before)
              finally:
                  c.close()

          def test_query_string_invalid_utf8_is_rejected(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  before = len(self.daemon.requests)
                  c.send_head("GET", "/containers/json?x=%ff", {})
                  try:
                      status = c.read_status()
                  except (socket.timeout, ConnectionError, OSError):
                      self.fail("proxy hung or reset without a response for invalid UTF-8 in the query string")
                  headers = c.read_headers()
                  resp_body = c.read_body(headers)
                  self.assertEqual(status, 400)
                  self.assertTrue(message_of(resp_body).startswith("eca-jail docker proxy: "))
                  self.assertEqual(len(self.daemon.requests), before)
              finally:
                  c.close()

          def test_malformed_upstream_status_line_without_code_is_rejected(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  self.daemon.raw_response_overrides["/version"] = b"HTTP/1.1\r\n\r\n"
                  status, headers, body = c.request("GET", "/version")
                  self.assertEqual(status, 502)
                  self.assertTrue(message_of(body).startswith("eca-jail docker proxy: "))
              finally:
                  self.daemon.raw_response_overrides.pop("/version", None)
                  c.close()

          def test_malformed_upstream_status_line_non_numeric_code_is_rejected(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  self.daemon.raw_response_overrides["/version"] = b"HTTP/1.1 abc\r\n\r\n"
                  status, headers, body = c.request("GET", "/version")
                  self.assertEqual(status, 502)
                  self.assertTrue(message_of(body).startswith("eca-jail docker proxy: "))
              finally:
                  self.daemon.raw_response_overrides.pop("/version", None)
                  c.close()

          def test_malformed_upstream_content_length_is_rejected_with_single_response(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  self.daemon.raw_response_overrides["/version"] = (
                      b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: abc\r\n\r\n{}"
                  )
                  status, headers, body = c.request("GET", "/version")
                  self.assertEqual(status, 502)
                  self.assertTrue(message_of(body).startswith("eca-jail docker proxy: "))
                  self.assertNotIn("connection", headers, "no head was sent yet, so no Connection: close is owed")
                  c.sock.settimeout(0.3)
                  try:
                      extra = c.sock.recv(1)
                      self.assertEqual(extra, b"", "a second response was written after the invalid Content-Length error")
                  except socket.timeout:
                      pass
                  c.sock.settimeout(5.0)
                  status2, _, _ = c.request("GET", "/_ping")
                  self.assertEqual(status2, 200, "connection was closed even though it was not marked Connection: close")
              finally:
                  self.daemon.raw_response_overrides.pop("/version", None)
                  c.close()

          def test_connection_header_matches_actual_close_behavior(self):
              c = self.client()
              c.sock.settimeout(5.0)
              try:
                  raw = raw_head("POST", "/containers/create", ["Content-Length: 5", "Content-Length: 5"])
                  c.sock.sendall(raw)
                  status = c.read_status()
                  headers = c.read_headers()
                  c.read_body(headers)
                  self.assertEqual(status, 400)
                  self.assertEqual(headers.get("connection"), "close")
                  tail = c.sock.recv(1)
                  self.assertEqual(tail, b"", "proxy said Connection: close but kept the connection open")
              finally:
                  c.close()
              c2 = self.client()
              c2.sock.settimeout(5.0)
              try:
                  self.daemon.raw_response_overrides["/version"] = b"HTTP/1.1 abc\r\n\r\n"
                  status, headers, _ = c2.request("GET", "/version")
                  self.assertEqual(status, 502)
                  self.assertNotIn("connection", headers)
                  status2, _, _ = c2.request("GET", "/_ping")
                  self.assertEqual(status2, 200, "proxy omitted Connection: close but closed the connection anyway")
              finally:
                  self.daemon.raw_response_overrides.pop("/version", None)
                  c2.close()


      class ProxySystemRoleTestCase(ProxyTestCase):
          role = "system"


      class ProxyHostNetworkDisabledTestCase(unittest.TestCase):
          def setUp(self):
              self.tmp = tempfile.mkdtemp(prefix="docker-mcp-hostnet-")
              self.daemon = FakeDaemon()
              self.listen = os.path.join(self.tmp, "listen.sock")
              self.config, self.label_key, self.label_value = make_config("session", self.daemon.path, self.listen, allow_host_network=False)
              self.config_path = os.path.join(self.tmp, "config.json")
              write_config(self.config_path, self.config)
              self.process = start_proxy(DOCKER_MCP, self.config_path, self.listen)

          def tearDown(self):
              stop_proxy(self.process)
              self.daemon.stop()

          def test_host_network_rejected_without_allow_flag(self):
              c = ProxyClient(self.listen)
              try:
                  before = len(self.daemon.requests)
                  status, _, body = c.request(
                      "POST", "/containers/create",
                      body=json.dumps({"Image": "busybox", "HostConfig": {"NetworkMode": "host"}}).encode(),
                  )
                  self.assertEqual(status, 403)
                  self.assertIn("network mode host is not allowed", message_of(body))
                  self.assertEqual(len(self.daemon.requests), before)
              finally:
                  c.close()


      if __name__ == "__main__":
          unittest.main()
    '';
  };
  testServerSource = writeTextFile {
    name = "docker-mcp-test-test_server";
    destination = "/test_server.py";
    text = ''
      import asyncio
      import json
      import os
      import subprocess
      import tempfile
      import unittest

      from support import FakeDaemon, make_config, write_config

      DOCKER_MCP = os.environ["DOCKER_MCP_BIN"]


      class CleanupTestCase(unittest.TestCase):
          def setUp(self):
              self.tmp = tempfile.mkdtemp(prefix="docker-mcp-cleanup-")
              self.daemon = FakeDaemon()
              self.listen = os.path.join(self.tmp, "listen.sock")
              self.config, self.label_key, self.label_value = make_config("session", self.daemon.path, self.listen)
              self.config_path = os.path.join(self.tmp, "config.json")
              write_config(self.config_path, self.config)

          def tearDown(self):
              self.daemon.stop()

          def run_cleanup(self, config_path=None):
              return subprocess.run(
                  [DOCKER_MCP, "cleanup", "--config", config_path or self.config_path],
                  capture_output=True, text=True, timeout=30,
              )

          def owned(self, extra=None):
              return {self.label_key: self.label_value, **(extra or {})}

          def test_cleanup_removes_only_labelled_objects_in_order(self):
              owned_container = "ownedcontainer00000000000000000000000000000000000000000000000"
              foreign_container = "foreigncontainer0000000000000000000000000000000000000000000000"
              owned_network = "ownednetwork00000000000000000000"
              foreign_network = "foreignnetwork0000000000000000000"
              self.daemon.containers[owned_container] = {"Id": owned_container, "Names": ["/c"], "Labels": self.owned()}
              self.daemon.containers[foreign_container] = {"Id": foreign_container, "Names": ["/f"], "Labels": {}}
              self.daemon.networks[owned_network] = {"Id": owned_network, "Name": "n", "Labels": self.owned()}
              self.daemon.networks[foreign_network] = {"Id": foreign_network, "Name": "f", "Labels": {}}
              self.daemon.volumes["owned-vol"] = {"Name": "owned-vol", "Labels": self.owned()}
              self.daemon.volumes["foreign-vol"] = {"Name": "foreign-vol", "Labels": {}}

              result = self.run_cleanup()
              self.assertEqual(result.returncode, 0, result.stderr)
              self.assertNotIn(owned_container, self.daemon.containers)
              self.assertIn(foreign_container, self.daemon.containers)
              self.assertNotIn(owned_network, self.daemon.networks)
              self.assertIn(foreign_network, self.daemon.networks)
              self.assertNotIn("owned-vol", self.daemon.volumes)
              self.assertIn("foreign-vol", self.daemon.volumes)

              deletes = [entry["path"] for entry in self.daemon.requests if entry["method"] == "DELETE"]
              container_index = next(i for i, p in enumerate(deletes) if "/containers/" in p)
              network_index = next(i for i, p in enumerate(deletes) if "/networks/" in p)
              volume_index = next(i for i, p in enumerate(deletes) if "/volumes/" in p)
              self.assertLess(container_index, network_index)
              self.assertLess(network_index, volume_index)

          def test_cleanup_exits_zero_when_nothing_owned(self):
              result = self.run_cleanup()
              self.assertEqual(result.returncode, 0, result.stderr)

          def test_cleanup_exits_zero_with_note_when_upstream_missing(self):
              config, _, _ = make_config("session", os.path.join(self.tmp, "missing.sock"), self.listen)
              config_path = os.path.join(self.tmp, "missing-config.json")
              write_config(config_path, config)
              result = self.run_cleanup(config_path)
              self.assertEqual(result.returncode, 0, result.stderr)
              self.assertTrue(result.stderr.strip())

          def test_cleanup_reports_one_line_per_failure(self):
              first = "failingcontainer000000000000000000000000000000000000000000000000"
              second = "failingcontainer100000000000000000000000000000000000000000000000"
              self.daemon.containers[first] = {"Id": first, "Names": ["/a"], "Labels": self.owned()}
              self.daemon.containers[second] = {"Id": second, "Names": ["/b"], "Labels": self.owned()}
              self.daemon.fail_delete_ids = {first, second}
              result = self.run_cleanup()
              self.assertNotEqual(result.returncode, 0)
              failure_lines = [line for line in result.stderr.splitlines() if line.strip()]
              self.assertEqual(len(failure_lines), 2)

          def test_cleanup_single_failure_still_deletes_remaining_owned(self):
              failing = "singlefailurecontainer00000000000000000000000000000000000000000"
              other = "singlefailureother0000000000000000000000000000000000000000000000"
              self.daemon.containers[failing] = {"Id": failing, "Names": ["/a"], "Labels": self.owned()}
              self.daemon.containers[other] = {"Id": other, "Names": ["/b"], "Labels": self.owned()}
              self.daemon.fail_delete_ids = {failing}
              result = self.run_cleanup()
              self.assertEqual(result.returncode, 1, result.stderr)
              failure_lines = [line for line in result.stderr.splitlines() if line.strip()]
              self.assertEqual(len(failure_lines), 1)
              self.assertIn(failing, self.daemon.containers)
              self.assertNotIn(other, self.daemon.containers)

          def test_cleanup_oversized_trailer_during_inspect_reports_one_failure_and_continues(self):
              # check_owned's per-item inspect (not the list call, which FakeDaemon always
              # answers with Content-Length) is where a chunked response's trailer can be
              # corrupted; cleanup must isolate that one item and still delete the rest.
              failing = "trailercontainer00000000000000000000000000000000000000000000000"
              other = "trailerother000000000000000000000000000000000000000000000000000"
              self.daemon.containers[failing] = {"Id": failing, "Names": ["/a"], "Labels": self.owned()}
              self.daemon.containers[other] = {"Id": other, "Names": ["/b"], "Labels": self.owned()}
              self.daemon.oversized_trailer_inspect_ids = {failing}
              result = self.run_cleanup()
              self.assertEqual(result.returncode, 1, result.stderr)
              failure_lines = [line for line in result.stderr.splitlines() if line.strip()]
              self.assertEqual(len(failure_lines), 1)
              self.assertIn(failing, self.daemon.containers)
              self.assertNotIn(other, self.daemon.containers)

          def test_cleanup_non_object_list_body_reports_one_failure_and_continues(self):
              # The containers list body is valid JSON but the wrong shape (an object instead
              # of an array); that one kind must fail cleanly with one line while networks and
              # volumes are still listed, scanned for ownership and deleted.
              owned_network = "ownednetwork00000000000000000000"
              owned_volume = "owned-vol-nonobj"
              self.daemon.networks[owned_network] = {"Id": owned_network, "Name": "n", "Labels": self.owned()}
              self.daemon.volumes[owned_volume] = {"Name": owned_volume, "Labels": self.owned()}
              bad_body = b'{"not":"a list"}'
              self.daemon.raw_response_overrides["/containers/json"] = (
                  b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
                  + str(len(bad_body)).encode() + b"\r\n\r\n" + bad_body
              )
              result = self.run_cleanup()
              self.assertEqual(result.returncode, 1, result.stderr)
              failure_lines = [line for line in result.stderr.splitlines() if line.strip()]
              self.assertEqual(len(failure_lines), 1, result.stderr)
              self.assertIn("container", failure_lines[0])
              self.assertNotIn(owned_network, self.daemon.networks)
              self.assertNotIn(owned_volume, self.daemon.volumes)


      class JsonRpcClient:
          def __init__(self, process):
              self.process = process
              self.ident = 0

          async def send(self, method, params=None):
              self.ident += 1
              message = {"jsonrpc": "2.0", "id": self.ident, "method": method}
              if params is not None:
                  message["params"] = params
              self.process.stdin.write((json.dumps(message) + "\n").encode())
              await self.process.stdin.drain()
              return self.ident

          async def notify(self, method, params=None):
              message = {"jsonrpc": "2.0", "method": method}
              if params is not None:
                  message["params"] = params
              self.process.stdin.write((json.dumps(message) + "\n").encode())
              await self.process.stdin.drain()

          async def request(self, method, params=None, timeout=10):
              ident = await self.send(method, params)
              while True:
                  raw = await asyncio.wait_for(self.process.stdout.readline(), timeout)
                  if not raw:
                      raise AssertionError("server closed stdout")
                  message = json.loads(raw)
                  if message.get("id") == ident:
                      return message


      class McpTestCase(unittest.IsolatedAsyncioTestCase):
          async def asyncSetUp(self):
              self.tmp = tempfile.mkdtemp(prefix="docker-mcp-mcp-")
              self.daemon = FakeDaemon()
              self.listen = os.path.join(self.tmp, "listen.sock")
              self.config, self.label_key, self.label_value = make_config("session", self.daemon.path, self.listen)
              self.config_path = os.path.join(self.tmp, "config.json")
              write_config(self.config_path, self.config)
              self.process = await asyncio.create_subprocess_exec(
                  DOCKER_MCP, "mcp", "--config", self.config_path,
                  stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
              )
              self.client = JsonRpcClient(self.process)

          async def asyncTearDown(self):
              if self.process.stdin and not self.process.stdin.is_closing():
                  self.process.stdin.close()
              try:
                  await asyncio.wait_for(self.process.wait(), 5)
              except asyncio.TimeoutError:
                  self.process.kill()
                  await self.process.wait()
              self.daemon.stop()

          async def initialize(self):
              await self.client.request(
                  "initialize",
                  {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}},
              )
              await self.client.notify("notifications/initialized")

          async def test_initialize_tools_list_rm_not_found_and_eof(self):
              await self.initialize()
              listed = (await self.client.request("tools/list"))["result"]["tools"]
              self.assertEqual({tool["name"] for tool in listed}, {"ps", "logs", "rm"})
              for tool in listed:
                  self.assertFalse(tool["inputSchema"]["additionalProperties"])

              foreign = "mcpforeigncontainer0000000000000000000000000000000000000000000"
              self.daemon.containers[foreign] = {"Id": foreign, "Names": ["/f"], "Labels": {}}
              result = await self.client.request("tools/call", {"name": "rm", "arguments": {"container": foreign}})
              content = json.loads(result["result"]["content"][0]["text"])
              self.assertEqual(content["status"], "not_found")
              self.assertTrue(result["result"]["isError"])

              self.process.stdin.close()
              try:
                  await asyncio.wait_for(self.process.wait(), 5)
              except asyncio.TimeoutError:
                  self.fail("server did not exit after stdin EOF")
              self.assertIsNotNone(self.process.returncode)

          async def test_ps_logs_rm_round_trip_for_owned_container(self):
              await self.initialize()
              owned = "mcpownedcontainer00000000000000000000000000000000000000000000000"
              self.daemon.containers[owned] = {"Id": owned, "Names": ["/owned"], "Labels": {self.label_key: self.label_value}}

              listed = await self.client.request("tools/call", {"name": "ps", "arguments": {}})
              content = json.loads(listed["result"]["content"][0]["text"])
              self.assertEqual(content["status"], "ok")
              ids = [item.get("Id") for item in content["result"]]
              self.assertIn(owned, ids)

              logged = await self.client.request("tools/call", {"name": "logs", "arguments": {"container": owned}})
              logged_content = json.loads(logged["result"]["content"][0]["text"])
              self.assertEqual(logged_content["status"], "ok")

              removed = await self.client.request("tools/call", {"name": "rm", "arguments": {"container": owned}})
              removed_content = json.loads(removed["result"]["content"][0]["text"])
              self.assertEqual(removed_content["status"], "ok")
              self.assertNotIn(owned, self.daemon.containers)

          async def test_ps_with_non_json_upstream_body_is_upstream_error(self):
              await self.initialize()
              self.daemon.raw_response_overrides["/containers/json"] = (
                  b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 9\r\n\r\nnot-json!"
              )
              result = await self.client.request("tools/call", {"name": "ps", "arguments": {}})
              content = json.loads(result["result"]["content"][0]["text"])
              self.assertEqual(content["status"], "upstream_error")
              self.assertTrue(result["result"]["isError"])


      class BadConfigTestCase(unittest.TestCase):
          def setUp(self):
              self.tmp = tempfile.mkdtemp(prefix="docker-mcp-badconfig-")

          def test_system_config_rejected_for_session_only_modes(self):
              daemon = FakeDaemon()
              try:
                  listen = os.path.join(self.tmp, "listen.sock")
                  config, _, _ = make_config("system", daemon.path, listen)
                  config_path = os.path.join(self.tmp, "system-config.json")
                  write_config(config_path, config)
                  for mode in ("mcp", "cleanup"):
                      result = subprocess.run([DOCKER_MCP, mode, "--config", config_path], capture_output=True, text=True, timeout=10)
                      self.assertEqual(result.returncode, 2, (mode, result.stderr))
              finally:
                  daemon.stop()

          def test_malformed_config_exits_with_invalid_config_message(self):
              config_path = os.path.join(self.tmp, "bad.json")
              with open(config_path, "w", encoding="utf-8") as stream:
                  stream.write("not json")
              result = subprocess.run([DOCKER_MCP, "proxy", "--config", config_path], capture_output=True, text=True, timeout=10)
              self.assertNotEqual(result.returncode, 0)
              self.assertIn("invalid config", result.stderr)

          def test_unknown_mode_and_missing_argv_exit_two(self):
              result = subprocess.run([DOCKER_MCP], capture_output=True, text=True, timeout=10)
              self.assertEqual(result.returncode, 2)
              result = subprocess.run([DOCKER_MCP, "bogus"], capture_output=True, text=True, timeout=10)
              self.assertEqual(result.returncode, 2)


      if __name__ == "__main__":
          unittest.main()
    '';
  };
  testSource = runCommand "docker-mcp-test-source" { } ''
    mkdir -p $out
    cp ${supportSource}/support.py $out/support.py
    cp ${testProxySource}/test_proxy.py $out/test_proxy.py
    cp ${testServerSource}/test_server.py $out/test_server.py
  '';
in
runCommand "docker-mcp-check"
  {
    src = testSource;
    nativeBuildInputs = [ python3 docker-mcp ];
  }
  ''
    export PYTHONDONTWRITEBYTECODE=1
    export PYTHONPATH=$src
    export DOCKER_MCP_BIN=${docker-mcp}/bin/docker-mcp
    test_log=$(mktemp)
    if ! ${python3.interpreter} -B -m unittest discover -s $src -v 2>&1 | tee "$test_log"; then
      exit 1
    fi
    if grep -E '(^| )[0-9]+ skipped|skipped ' "$test_log"; then
      echo 'skipped tests are not allowed' >&2
      exit 1
    fi
    touch $out
  ''
